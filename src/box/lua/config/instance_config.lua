local schema = require('experimental.config.utils.schema')
local descriptions = require('internal.config.descriptions')
local urilib = require('uri')
local file = require('internal.config.utils.file')
local log = require('internal.config.utils.log')
local validators = require('internal.config.validators')
local discriminators = require('internal.config.discriminators')
local funcutils = require('internal.config.utils.funcutils')
local network = require('internal.config.utils.network')
local loaders = require('internal.loaders')
local expression = require('internal.config.utils.expression')

local TIMEOUT_INFINITY = 500 * 365 * 86400

-- Available only in Tarantool Enterprise Edition.
local enterprise_edition = schema._enterprise_edition

-- List of annotations:
--
-- * vshard_since (string)
--
--   The minimum vshard version that accepts this sharding option.
--   The option's default value is applied only when the installed
--   vshard accepts the option. An explicitly set option (or the
--   sharding section as a whole) is verified against the installed
--   vshard version by the sharding applier before box.cfg().
--
-- * default (any)
--
--   Default value.
--
-- * scope ('global', 'group', 'replicaset', 'instance')
--
--   A place of an instance config option in the cluster config
--   hierarchy.
--
-- * box_cfg (string)
--
--   A name of the corresponding box.cfg() option.
--
-- * box_cfg_nondynamic (boolean)
--
--   `true` if the option can only be set at first box.cfg() call
--   and cannot be changed by a subsequent box.cfg() call.
--
-- * apply_stage (function)
--
--   Currently supported only for compat options. Select the applier stage on
--   reload: 'stage_1' before box.cfg(), or 'stage_2' after it. The argument is
--   the desired effective value ('old' or 'new'). Without this annotation,
--   'stage_1' is used. On startup, all compat options are applied before the
--   initial box.cfg() regardless of the annotation.
--
-- * allowed_values
--
--   A list of allowed values.
--
-- * mkdir (boolean)
--
--   Create the given directory before box.cfg().
--
-- * mk_parent_dir (boolean)
--
--   Create a parent directory for the given file before box.cfg().
--
-- * sensitive (boolean)
--
--   Hide the value from diagnostic configuration dumps.

local function sensitive(schema_node)
    schema_node.sensitive = true
    return schema_node
end

local function vshard_since_apply_default_if(_data, w)
    -- Apply the default only when the installed vshard accepts the option.
    --
    -- Note: it is not the place to verify the module availability: the
    -- defaults are evaluated on every instance, while the module is needed
    -- only on instances with a sharding role. The availability is verified
    -- by the sharding applier.
    local ok, vshard = pcall(loaders.require_first, 'vshard', 'vshard-ee')
    if not ok then
        return false
    end
    return not expression.eval('v < '..w.schema.vshard_since,
                               {v = vshard.consts.VERSION})
end

-- Accepted by vshard only since the given version (an option or the whole
-- sharding section). A default value of the annotated node is not applied
-- when the installed vshard is older.
local function vshard_since(version, schema_node)
    schema_node.vshard_since = version

    schema_node.apply_default_if = funcutils.chain2(
        schema_node.apply_default_if,
        vshard_since_apply_default_if)

    return schema_node
end

-- Mark a schema node as representing a byte size value.
local function byte_size(schema_node)
    schema_node.byte_size = true
    return schema_node
end

-- Mark a schema node as representing a duration value.
local function duration(schema_node)
    schema_node.duration = true
    return schema_node
end

-- Accept a value of 'iproto.listen' option and return the first URI
-- that is suitable to create a client socket (not just to listen
-- on the server as, say, 0.0.0.0:3301 or localhost:0).
--
-- See the uri_is_suitable_to_connect() method in the instance
-- schema object for details.
local function find_suitable_uri_to_connect(listen, opts)
    local opts = opts or {}
    assert(opts.log_prefix == nil or type(opts.log_prefix) == 'string')

    for _, u in ipairs(listen) do
        assert(u.uri ~= nil)
        local uri = urilib.parse(u.uri)
        if uri ~= nil then
            local ok, err = network.uri_is_suitable_to_connect(uri)
            if ok then
                -- The urilib.format() call has the second optional
                -- argument `write_password`. Let's assume that the
                -- given URIs are to listen on them and so have no
                -- user/password.
                --
                -- NB: We need to format the URI back to construct the
                -- 'uri' field. urilib.parse() creates separate 'host'
                -- and 'service'.
                return urilib.format(uri), u.params
            elseif opts.log_prefix then
                log.warn(("%sunsuitable URI %q: %s")
                                :format(opts.log_prefix, u.uri, err))
            end
        end
    end
    return nil
end

local function find_password(self, iconfig, username)
    -- The guest user can't have a password.
    if username == 'guest' then
        return nil
    end

    -- Find a user definition in the config.
    local user_def = self:get(iconfig, 'credentials.users.' .. username)
    if user_def == nil then
        error(('Cannot find user %s in the config to use its password in a '..
               'replication peer URI'):format(username), 0)
    end

    -- There is a user definition without a password. Let's assume
    -- that the user has no password.
    if user_def.password ~= nil then
        return user_def.password
    end
    return nil
end

local function enhance_uri_ssl_params(self, iconfig, uri)
    if uri.params == nil or uri.params.transport ~= 'ssl' then
        return uri
    end

    local uri = table.copy(uri)
    uri.params = table.copy(uri.params)

    local ssl = self:get(iconfig, 'iproto.ssl') or {}
    local ssl_params = {
        ssl_ca_file = ssl.ca_file,
        ssl_key_file = ssl.ssl_key,
        ssl_cert_file = ssl.ssl_cert,
        ssl_ciphers = ssl.ssl_ciphers,
        ssl_password = ssl.ssl_password,
        ssl_password_file = ssl.ssl_password_file,
    }

    for k, v in pairs(ssl_params) do
        if uri.params[k] == nil then
            uri.params[k] = v
        end
    end

    return uri
end

local function instance_uri(self, iconfig, advertise_type, opts)
    assert(advertise_type == 'peer' or advertise_type == 'sharding' or
           advertise_type == 'listen')

    -- An effective value of iproto.advertise.sharding defaults to
    -- iproto.advertise.peer.
    local uri
    if advertise_type == 'sharding' then
        uri = self:get(iconfig, 'iproto.advertise.sharding')
        if uri == nil then
            advertise_type = 'peer'
        end
    end
    if advertise_type == 'peer' then
        uri = self:get(iconfig, 'iproto.advertise.peer')
    end
    -- If there is no uri field, look it in iproto.listen.
    uri = uri ~= nil and uri or {}
    if uri.uri == nil then
        assert(uri.params == nil)
        local listen = self:get(iconfig, 'iproto.listen')
        if listen == nil then
            return nil
        end
        uri = table.copy(uri)
        uri.uri, uri.params = find_suitable_uri_to_connect(listen, opts)
    end
    -- No URI found for the given instance.
    if uri.uri == nil then
        return nil
    end

    if opts and opts.login ~= nil then
        uri = table.copy(uri)
        uri.login = opts.login
        uri.password = opts.password
    end

    -- If there is a login. but there are no password: lookup the
    -- credentials section.
    if uri.password == nil and uri.login ~= nil then
        uri = table.copy(uri)
        uri.password = find_password(self, iconfig, uri.login)
    end

    -- enhance_uri_ssl_params() below still fills any ssl_* gaps.
    if opts and opts.params ~= nil then
        uri = table.copy(uri)
        uri.params = table.copy(uri.params or {})
        for k, v in pairs(opts.params) do
            uri.params[k] = v
        end
    end

    if opts and opts.self_iconfig then
        uri = enhance_uri_ssl_params(self, opts.self_iconfig, uri)
    end

    return uri
end

-- Substitute {{ var_name }} tokens in a string. ctx.vars holds the
-- static template variables; ctx.context resolves
-- config.context.<name> on demand, raising on a read failure.
local function apply_vars_f(data, w, ctx)
    if type(data) ~= 'string' then
        return data
    end
    return (data:gsub('{{ *(.-) *}}', function(var_name)
        if ctx.vars[var_name] ~= nil then
            return ctx.vars[var_name]
        end
        local name = var_name:match('^context%.(.+)$')
        if name ~= nil then
            return ctx.context(name, w)
        end
        w.error(('Unknown variable %q'):format(var_name))
    end))
end

-- The file path is interpreted as relative to `process.work_dir`.
-- The first box.cfg() call sets a current working directory to this path.
--
-- However, we should prepend paths manually before the first
-- box.cfg() call.
--
-- This function returns the prefix to add into config's paths.
--
-- TODO: Glue all such code from applier/mkdir.lua and
-- utils/snapshot.lua.
local function base_dir(self, iconfig)
    local work_dir = self:get(iconfig, 'process.work_dir')
    return type(box.cfg) == 'function' and work_dir or nil
end

-- Interpret the given path as relative to the given working
-- directory from the config.
--
-- This function takes care to the chdir performed by the first
-- box.cfg() call if the working directory is set.
local function prepare_file_path(self, iconfig, path)
    local base_dir = self:base_dir(iconfig)
    return file.rebase_file_path(base_dir, path)
end

-- Read a config.context[name] variable depending on its "from"
-- type. Returns (true, value) on success or (false, err_msg) on a
-- read failure (an unset 'env' variable or an unreadable 'file').
local function read_context_var_noexc(base_dir, def)
    -- Scalar shorthand: the value is defined right in
    -- config.context.
    if type(def) ~= 'table' then
        if type(def) == 'boolean' then
            return true, def and 'true' or 'false'
        elseif type(def) == 'number' then
            return true, tostring(def)
        end
        assert(type(def) == 'string')
        return true, def
    end
    -- Record form: resolve the value from env/file.
    local ok, value
    if def.from == 'env' then
        value = os.getenv(def.env)
        if value == nil then
            value = ('no %q environment variable'):format(def.env)
            ok = false
        else
            ok = true
        end
    elseif def.from == 'file' then
        local path = file.rebase_file_path(base_dir, def.file)
        ok, value = pcall(file.universal_read, path, 'file')
    else
        assert(false)
    end
    if ok and def.rstrip then
        value = value:rstrip()
    end
    return ok, value
end

-- opts.warn, when true, logs a warning for each declared
-- config.context variable that is unreferenced and cannot be read
-- (such variables no longer abort startup; referenced ones still do).
-- Set only for the real apply, not the defaults-only one, to avoid
-- duplicate warnings (see build_iconfig() in configdata.lua).
local function apply_vars(self, iconfig, vars, opts)
    vars = table.copy(vars)

    local base_dir = self:base_dir(iconfig)
    local context_vars = self:get(iconfig, 'config.context') or {}

    -- Names of the config.context variables that got referenced.
    local used = {}
    -- Per-call cache of resolved variables ({ok, res} by name).
    local cache = {}

    -- Read a declared config.context.<name>, at most once per call.
    local function resolve_cached(name)
        local cached = cache[name]
        if cached == nil then
            cached = {read_context_var_noexc(base_dir, context_vars[name])}
            cache[name] = cached
        end
        return cached[1], cached[2]
    end

    -- Resolve a config.context.<name> reference, raising if it is
    -- declared but cannot be read.
    local function context(name, w)
        used[name] = true
        if context_vars[name] == nil then
            w.error(('Unknown variable "context.%s"'):format(name))
        end
        local ok, res = resolve_cached(name)
        if not ok then
            w.error(('Unable to read config.context.%s variable value: %s')
                :format(name, res))
        end
        return res
    end

    local res = self:map(iconfig, apply_vars_f,
                         {vars = vars, context = context})

    -- Warn about unreferenced variables that can't be read.
    if opts ~= nil and opts.warn then
        for name in pairs(context_vars) do
            if not used[name] then
                local ok, err = resolve_cached(name)
                if not ok then
                    log.warn(('config.context.%s: cannot read the variable ' ..
                        'value: %s, it is left unset'):format(name, err))
                end
            end
        end
    end

    return res
end

local function feedback_apply_default_if(_data, _w)
    return box.internal.feedback_daemon ~= nil
end

--
-- The coordinator may manage several replicasets. Derive the synchronous
-- policy from the managed replicaset's configuration.
--
local function is_supervised_sync(self, iconfig, replicaset_name)
    if self:get(iconfig, 'compat.box_cfg_replication_mode') == 'new' then
        return self:get(iconfig, 'replication.mode') == 'sync'
    end
    return self:get(iconfig,
        {'failover', 'replicasets', replicaset_name, 'synchro_mode'}) == true
end

return schema.new('instance_config', schema.record({
    config = schema.record({
        reload = schema.enum({
            'auto',
            'manual',
        }, {
            default = 'auto',
        }),
        reload_jitter = enterprise_edition(duration(schema.scalar({
            type = 'number',
            default = 0,
        }))),
        -- Defaults can't be set there, because the `validate`
        -- annotation expects either no data or data with existing
        -- prefix field. The prefix field has no default. So,
        -- applying defaults to an empty data would make the data
        -- invalid.
        etcd = enterprise_edition(schema.record({
            prefix = schema.scalar({
                type = 'string',
                validate = validators['config.etcd.prefix'],
            }),
            endpoints = schema.array({
                items = schema.scalar({
                    type = 'string',
                }),
            }),
            username = schema.scalar({
                type = 'string',
            }),
            password = sensitive(schema.scalar({
                type = 'string',
            })),
            http = schema.record({
                request = schema.record({
                    timeout = duration(schema.scalar({
                        type = 'number',
                        -- default = 0.3 is applied right in the
                        -- etcd source. See a comment above
                        -- regarding defaults in config.etcd.
                    })),
                    unix_socket = schema.scalar({
                        type = 'string',
                    }),
                    verbose = schema.scalar({
                        type = 'boolean',
                    }),
                    interface = schema.scalar({
                        type = 'string',
                    }),
                }),
            }),
            watchers = schema.record({
                reconnect_timeout = duration(schema.scalar({
                    type = 'number',
                    -- default = 1.0 is applied right in the
                    -- etcd source. See a comment above
                    -- regarding defaults in config.etcd.
                })),
                reconnect_max_attempts = schema.scalar({
                    type = 'integer',
                    -- default = 10 is applied right in the
                    -- etcd source. See a comment above
                    -- regarding defaults in config.etcd.
                }),
            }),
            ssl = schema.record({
                ssl_key = schema.scalar({
                    type = 'string',
                }),
                ssl_cert = schema.scalar({
                    type = 'string',
                }),
                ca_path = schema.scalar({
                    type = 'string',
                }),
                ca_file = schema.scalar({
                    type = 'string',
                }),
                verify_peer = schema.scalar({
                    type = 'boolean',
                }),
                verify_host = schema.scalar({
                    type = 'boolean',
                }),
            }),
        }, {
            validate = validators['config.etcd'],
        })),
        storage = enterprise_edition(schema.record({
            prefix = schema.scalar({
                type = 'string',
                validate = validators['config.storage.prefix'],
            }),
            endpoints = schema.array({
                items = schema.record({
                    uri = schema.scalar({
                        type = 'string',
                    }),
                    login = schema.scalar({
                        type = 'string',
                    }),
                    password = sensitive(schema.scalar({
                        type = 'string',
                    })),
                    params = schema.record({
                        transport = schema.enum({
                            'plain',
                            'ssl',
                        }),
                        ssl_key_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_cert_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_ca_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_ciphers = schema.scalar({
                            type = 'string',
                        }),
                        ssl_password = sensitive(schema.scalar({
                            type = 'string',
                        })),
                        ssl_password_file = sensitive(schema.scalar({
                            type = 'string',
                        })),
                    }),
                }),
                validate = validators['config.storage.endpoints'],
            }),
            timeout = duration(schema.scalar({
                type = 'number',
                default = 3,
            })),
            reconnect_after = duration(schema.scalar({
                type = 'number',
                default = 3,
            }))
        }, {
            validate = validators['config.storage'],
        })),
        context = schema.map({
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.union({
                variants = {
                    -- Scalar shorthand
                    schema.scalar({type = 'string'}),
                    schema.scalar({type = 'number'}),
                    schema.scalar({type = 'boolean'}),
                    -- Record form (env/file source)
                    schema.record({
                        from = schema.enum({'env', 'file'}),
                        env = schema.scalar({type = 'string'}),
                        file = schema.scalar({type = 'string'}),
                        rstrip = schema.scalar({
                            type = 'boolean',
                            default = false
                        }),
                    })
                },
                discriminator = discriminators['config.context.*'],
                validate = validators['config.context.*'],
            }),
        }),
    }),
    process = schema.record({
        strip_core = schema.scalar({
            type = 'boolean',
            box_cfg = 'strip_core',
            box_cfg_nondynamic = true,
            default = true,
        }),
        coredump = schema.scalar({
            type = 'boolean',
            box_cfg = 'coredump',
            box_cfg_nondynamic = true,
            default = false,
        }),
        background = schema.scalar({
            type = 'boolean',
            box_cfg = 'background',
            box_cfg_nondynamic = true,
            default = false,
        }),
        title = schema.scalar({
            type = 'string',
            box_cfg = 'custom_proc_title',
            default = 'tarantool - {{ instance_name }}',
        }),
        username = schema.scalar({
            type = 'string',
            box_cfg = 'username',
            box_cfg_nondynamic = true,
            default = box.NULL,
        }),
        work_dir = schema.scalar({
            type = 'string',
            box_cfg = 'work_dir',
            box_cfg_nondynamic = true,
            -- The mkdir annotation is not present here, because
            -- otherwise the directory would be created
            -- unconditionally. Instead, mkdir applier creates it
            -- only before the first box.cfg() call.
            default = box.NULL,
        }),
        pid_file = schema.scalar({
            type = 'string',
            box_cfg = 'pid_file',
            box_cfg_nondynamic = true,
            mk_parent_dir = true,
            default = 'var/run/{{ instance_name }}/tarantool.pid',
        }),
    }),
    lua = schema.record({
        -- Maximum allowed memory allocated by Lua.
        -- The value can't be less than 256MB and can't be
        -- changed without restarting the Tarantool instance.
        memory = byte_size(schema.scalar({
            type = 'integer',
            -- Default value: 2GB.
            default = 2 * 1024 * 1024 * 1024,
            validate = validators['lua.memory'],
        })),
    }),
    console = schema.record({
        enabled = schema.scalar({
            type = 'boolean',
            default = true,
        }),
        socket = schema.scalar({
            type = 'string',
            -- The mk_parent_dir annotation is not present here,
            -- because otherwise the directory would be created
            -- unconditionally. Instead, mkdir applier creates it
            -- if console.enabled is true.
            default = 'var/run/{{ instance_name }}/tarantool.control',
        }),
    }),
    fiber = schema.record({
        io_collect_interval = duration(schema.scalar({
            type = 'number',
            box_cfg = 'io_collect_interval',
            default = box.NULL,
        })),
        too_long_threshold = duration(schema.scalar({
            type = 'number',
            box_cfg = 'too_long_threshold',
            default = 0.5,
        })),
        worker_pool_threads = schema.scalar({
            type = 'number',
            box_cfg = 'worker_pool_threads',
            default = 4,
        }),
        tx_user_pool_size = schema.scalar({
            type = 'integer',
            default = 768,
        }),
        slice = schema.record({
            warn = duration(schema.scalar({
                type = 'number',
                default = 0.5,
            })),
            err = duration(schema.scalar({
                type = 'number',
                default = 1,
            })),
        }),
        top = schema.record({
            enabled = schema.scalar({
                type = 'boolean',
                default = false,
            }),
        }),
    }),
    log = schema.record({
        -- The logger destination is handled separately in the
        -- box_cfg applier, so there are no explicit box_cfg and
        -- box_cfg_nondynamic annotations.
        --
        -- The reason is that there is no direct-no-transform
        -- mapping from, say, `log.file` to `box_cfg.log`.
        -- The applier should add the `file:` prefix.
        to = schema.enum({
            'stderr',
            'file',
            'pipe',
            'syslog',
        }, {
            default = 'stderr',
        }),
        file = schema.scalar({
            type = 'string',
            -- The mk_parent_dir annotation is not present here,
            -- because otherwise the directory would be created
            -- unconditionally. Instead, mkdir applier creates it
            -- if log.to is 'file'.
            default = 'var/log/{{ instance_name }}/tarantool.log',
        }),
        pipe = schema.scalar({
            type = 'string',
            default = box.NULL,
        }),
        syslog = schema.record({
            identity = schema.scalar({
                type = 'string',
                default = 'tarantool',
            }),
            facility = schema.scalar({
                type = 'string',
                default = 'local7',
            }),
            server = schema.scalar({
                type = 'string',
                -- The logger tries /dev/log and then
                -- /var/run/syslog if no server is provided.
                default = box.NULL,
            }),
            format = schema.enum({
                'rfc3164',
                'rfc5424',
            }, {
                default = 'rfc3164',
            }),
        }),
        nonblock = schema.scalar({
            type = 'boolean',
            box_cfg = 'log_nonblock',
            box_cfg_nondynamic = true,
            default = false,
        }),
        level = schema.union({
            variants = {
                schema.scalar({type = 'number'}),
                schema.scalar({type = 'string'}),
            },
            box_cfg = 'log_level',
            default = 5,
            allowed_values = {
                0, 'fatal',
                1, 'syserror',
                2, 'error',
                3, 'crit',
                4, 'warn',
                5, 'info',
                6, 'verbose',
                7, 'debug',
            },
        }),
        format = schema.enum({
            'plain',
            'json',
        }, {
            box_cfg = 'log_format',
            default = 'plain',
        }),
        -- box.cfg({log_modules = <...>}) replaces the previous
        -- value without any merging.
        --
        -- If a key in this map is removed in the provided
        -- configuration, then it will be removed in the actually
        -- applied configuration.
        --
        -- It is exactly what we need there to make the
        -- configuration independent of previously applied values.
        modules = schema.map({
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.union({
                variants = {
                    schema.scalar({type = 'number'}),
                    schema.scalar({type = 'string'}),
                },
            }),
            box_cfg = 'log_modules',
            default = box.NULL,
        }),
    }, {
        validate = validators['log'],
    }),
    iproto = schema.record({
        listen = schema.array({
            items = schema.record({
                uri = schema.scalar({
                    type = 'string',
                    validate = validators['iproto.listen.*.uri'],
                }),
                params = schema.record({
                    transport = schema.enum({
                        'plain',
                        'ssl',
                    }),
                    -- Mandatory server options for TLS.
                    ssl_key_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_cert_file = schema.scalar({
                        type = 'string',
                    }),
                    -- Optional server options for TLS.
                    ssl_ca_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_ciphers = schema.scalar({
                        type = 'string',
                    }),
                    ssl_password = sensitive(schema.scalar({
                        type = 'string',
                    })),
                    ssl_password_file = sensitive(schema.scalar({
                        type = 'string',
                    })),
                }),
            }, {
                validate = validators['iproto.listen.*'],
            }),
            default = box.NULL,
        }),
        -- URIs for clients to let them know where to connect.
        --
        -- There are several possibly different URIs:
        --
        -- * client
        --
        --   The informational value for clients. It is not used
        --   in tarantool anyhow (only validated). Contains only
        --   host:port: no user, no password.
        --
        --   Must be suitable to connect (no INADDR_ANY, no
        --   in6addr_any, no zero port).
        --
        --   Note: the host:port part may represent a Unix domain
        --   socket: host = 'unix/', port = '/path/to/socket'.
        --
        -- * peer
        --
        --   The general purpose peer URI, used for connections
        --   within the cluster (replica -> master, router ->
        --   storage, rebalancer -> storage).
        --
        --   Usually points to a user with the 'replication' role.
        --
        -- * sharding
        --
        --   The URI for router and rebalancer.
        --
        --   If unset, the general peer URI should be used.
        --
        -- The iproto.advertise.{peer,sharding} options have the
        -- following syntax variants:
        --
        -- With URI:
        -- {uri = ...}
        -- {uri = ..., params = ...}
        -- {login = ..., uri = ...}
        -- {login = ..., password = ..., uri = ...}
        -- {login = ..., uri = ..., params = ...}
        -- {login = ..., password = ..., uri = ..., params = ...}
        --
        -- Without URI:
        --
        -- {login = ...}
        -- {login = ..., password = ...}
        --
        -- where uri is host:port.
        --
        -- Note: the host:port part may represent a Unix domain
        -- socket: host = 'unix/', port = '/path/to/socket'.
        --
        -- If there is no uri field, it is to be looked in
        -- iproto.listen.
        --
        -- If there is a user, but no password, the password is to
        -- be looked in the `credentials` section of the
        -- configuration (except user 'guest', which can't  have a
        -- password).
        advertise = schema.record({
            client = schema.scalar({
                type = 'string',
                default = box.NULL,
                validate = validators['iproto.advertise.client'],
            }),
            peer = schema.record({
                login = schema.scalar({
                    type = 'string',
                }),
                password = sensitive(schema.scalar({
                    type = 'string',
                })),
                uri = schema.scalar({
                    type = 'string',
                    validate = validators['iproto.advertise.peer.uri'],
                }),
                params = schema.record({
                    transport = schema.enum({
                        'plain',
                        'ssl',
                    }),
                    ssl_ca_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_cert_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_ciphers = schema.scalar({
                        type = 'string',
                    }),
                    ssl_key_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_password = sensitive(schema.scalar({
                        type = 'string',
                    })),
                    ssl_password_file = sensitive(schema.scalar({
                        type = 'string',
                    })),
                }),
            }, {
                validate = validators['iproto.advertise.peer'],
            }),
            sharding = schema.record({
                login = schema.scalar({
                    type = 'string',
                }),
                password = sensitive(schema.scalar({
                    type = 'string',
                })),
                uri = schema.scalar({
                    type = 'string',
                    validate = validators['iproto.advertise.sharding.uri'],
                }),
                params = schema.record({
                    transport = schema.enum({
                        'plain',
                        'ssl',
                    }),
                    ssl_ca_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_cert_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_ciphers = schema.scalar({
                        type = 'string',
                    }),
                    ssl_key_file = schema.scalar({
                        type = 'string',
                    }),
                    ssl_password = sensitive(schema.scalar({
                        type = 'string',
                    })),
                    ssl_password_file = sensitive(schema.scalar({
                        type = 'string',
                    })),
                }),
            }, {
                validate = validators['iproto.advertise.sharding'],
            }),
        }),
        threads = schema.scalar({
            type = 'integer',
            box_cfg = 'iproto_threads',
            box_cfg_nondynamic = true,
            default = 1,
        }),
        net_msg_max = schema.scalar({
            type = 'integer',
            box_cfg = 'net_msg_max',
            default = 768,
        }),
        readahead = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'readahead',
            default = 16320,
        })),
        drop_stale_connections = schema.scalar({
            type = 'boolean',
            default = false,
        }),
        ssl = schema.record({
            ca_file = schema.scalar({
                type = 'string',
            }),
            ssl_cert = schema.scalar({
                type = 'string',
            }),
            ssl_ciphers = schema.scalar({
                type = 'string',
            }),
            ssl_key = schema.scalar({
                type = 'string',
            }),
            ssl_password = sensitive(schema.scalar({
                type = 'string',
            })),
            ssl_password_file = sensitive(schema.scalar({
                type = 'string',
            })),
        }),
    }),
    session = schema.record({
        -- Per-user client IPROTO session options.
        -- Currently supports only `idle_timeout` after each inactive user
        -- is disconnected, zero value disables it.
        users = schema.map({
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.record({
                idle_timeout = schema.scalar({
                    type = 'number',
                    validate = validators['session.users.*.idle_timeout'],
                }),
            }),
            default = box.NULL,
        }),
    }),
    database = schema.record({
        instance_uuid = schema.scalar({
            type = 'string',
            box_cfg = 'instance_uuid',
            default = box.NULL,
            validate = validators['database.instance_uuid'],
        }),
        replicaset_uuid = schema.scalar({
            type = 'string',
            box_cfg = 'replicaset_uuid',
            default = box.NULL,
            validate = validators['database.replicaset_uuid'],
        }),
        hot_standby = schema.scalar({
            type = 'boolean',
            box_cfg = 'hot_standby',
            box_cfg_nondynamic = true,
            default = false,
        }),
        -- Applied to box_cfg.read_only.
        --
        -- The effective default depends on amount of instances in
        -- a replicaset.
        --
        -- A singleton instance (the only instance in the
        -- replicaset) is in the 'rw' mode by default.
        --
        -- If the replicaset contains several (more than one)
        -- instances, the default is 'ro'.
        mode = schema.enum({
            'ro',
            'rw',
        }, {
            default = box.NULL,
        }),
        txn_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'txn_timeout',
            default = 365 * 100 * 86400,
        })),
        txn_synchro_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'txn_synchro_timeout',
            default = 5,
        })),
        txn_isolation = schema.enum({
            'read-committed',
            'read-confirmed',
            'best-effort',
        }, {
            box_cfg = 'txn_isolation',
            default = 'best-effort',
        }),
        use_mvcc_engine = schema.scalar({
            type = 'boolean',
            box_cfg = 'memtx_use_mvcc_engine',
            box_cfg_nondynamic = true,
            default = false,
        }),
    }),
    sql = schema.record({
        cache_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'sql_cache_size',
            default = 5 * 1024 * 1024,
        })),
    }),
    memtx = schema.record({
        memory = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'memtx_memory',
            default = 256 * 1024 * 1024,
        })),
        allocator = schema.enum({
            'small',
            'system',
        }, {
            box_cfg = 'memtx_allocator',
            box_cfg_nondynamic = true,
            default = 'small',
        }),
        slab_alloc_granularity = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'slab_alloc_granularity',
            box_cfg_nondynamic = true,
            default = 8,
        })),
        slab_alloc_factor = schema.scalar({
            type = 'number',
            box_cfg = 'slab_alloc_factor',
            box_cfg_nondynamic = true,
            default = 1.05,
        }),
        min_tuple_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'memtx_min_tuple_size',
            box_cfg_nondynamic = true,
            default = 16,
        })),
        max_tuple_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'memtx_max_tuple_size',
            default = 1024 * 1024,
        })),
        sort_threads = schema.scalar({
            type = 'integer',
            box_cfg = 'memtx_sort_threads',
            box_cfg_nondynamic = true,
            default = box.NULL,
        }),
        use_sort_data = schema.scalar({
            type = 'boolean',
            box_cfg = 'memtx_use_sort_data',
            default = false,
        }),
    }),
    vinyl = schema.record({
        bloom_fpr = schema.scalar({
            type = 'number',
            box_cfg = 'vinyl_bloom_fpr',
            box_cfg_nondynamic = true,
            default = 0.05,
        }),
        cache = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_cache',
            default = 128 * 1024 * 1024,
        })),
        defer_deletes = schema.scalar({
            type = 'boolean',
            box_cfg = 'vinyl_defer_deletes',
            default = false,
        }),
        dir = schema.scalar({
            type = 'string',
            box_cfg = 'vinyl_dir',
            box_cfg_nondynamic = true,
            mkdir = true,
            default = 'var/lib/{{ instance_name }}',
        }),
        max_tuple_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_max_tuple_size',
            default = 1024 * 1024,
        })),
        memory = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_memory',
            default = 128 * 1024 * 1024,
        })),
        page_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_page_size',
            box_cfg_nondynamic = true,
            default = 8 * 1024,
        })),
        range_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_range_size',
            box_cfg_nondynamic = true,
            default = box.NULL,
        })),
        read_threads = schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_read_threads',
            box_cfg_nondynamic = true,
            default = 1,
        }),
        run_count_per_level = schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_run_count_per_level',
            box_cfg_nondynamic = true,
            default = 2,
        }),
        run_size_ratio = schema.scalar({
            type = 'number',
            box_cfg = 'vinyl_run_size_ratio',
            box_cfg_nondynamic = true,
            default = 3.5,
        }),
        timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'vinyl_timeout',
            default = 60,
        })),
        write_threads = schema.scalar({
            type = 'integer',
            box_cfg = 'vinyl_write_threads',
            box_cfg_nondynamic = true,
            default = 4,
        }),
    }),
    memcs = enterprise_edition(schema.record({
        dir = enterprise_edition(schema.scalar({
            type = 'string',
            box_cfg = 'memcs_dir',
            box_cfg_nondynamic = true,
            mkdir = true,
            default = 'var/lib/{{ instance_name }}',
        })),
    })),
    quiver = enterprise_edition(schema.record({
        dir = enterprise_edition(schema.scalar({
            type = 'string',
            box_cfg = 'quiver_dir',
            box_cfg_nondynamic = true,
            mkdir = true,
            default = 'var/lib/{{ instance_name }}',
        })),
        memory = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'quiver_memory',
            default = 128 * 1024 * 1024,
        }))),
        run_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'quiver_run_size',
            default = 16 * 1024 * 1024,
        }))),
    })),
    wal = schema.record({
        dir = schema.scalar({
            type = 'string',
            box_cfg = 'wal_dir',
            box_cfg_nondynamic = true,
            mkdir = true,
            default = 'var/lib/{{ instance_name }}',
        }),
        mode = schema.enum({
            'none',
            'write',
            'fsync',
        }, {
            box_cfg = 'wal_mode',
            box_cfg_nondynamic = true,
            default = 'write',
        }),
        max_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'wal_max_size',
            box_cfg_nondynamic = true,
            default = 256 * 1024 * 1024,
        })),
        dir_rescan_delay = duration(schema.scalar({
            type = 'number',
            box_cfg = 'wal_dir_rescan_delay',
            default = 2,
        })),
        queue_max_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'wal_queue_max_size',
            default = 16 * 1024 * 1024,
        })),
        cleanup_delay = duration(schema.scalar({
            type = 'number',
            box_cfg = 'wal_cleanup_delay',
            -- No default value here - the option is deprecated
            -- and shouldn't be used by default.
        })),
        retention_period = enterprise_edition(duration(schema.scalar({
            type = 'number',
            box_cfg = 'wal_retention_period',
            default = 0,
        }))),
        -- box.cfg({wal_ext = <...>}) replaces the previous
        -- value without any merging. See explanation why it is
        -- important in the log.modules description.
        ext = enterprise_edition(schema.record({
            old = schema.scalar({
                type = 'boolean',
                -- TODO: This default is applied despite the outer
                -- apply_default_if, because the annotation has no
                -- effect on child schema nodes.
                --
                -- This default is purely informational: lack of the
                -- value doesn't break configuration applying
                -- idempotence.
                -- default = false,
            }),
            new = schema.scalar({
                type = 'boolean',
                -- TODO: See wal.ext.old.
                -- default = false,
            }),
            spaces = schema.map({
                key = schema.scalar({
                    type = 'string',
                }),
                value = schema.record({
                    old = schema.scalar({
                        type = 'boolean',
                        default = false,
                    }),
                    new = schema.scalar({
                        type = 'boolean',
                        default = false,
                    }),
                }),
            }),
        }, {
            box_cfg = 'wal_ext',
            default = box.NULL,
        })),
    }),
    snapshot = schema.record({
        dir = schema.scalar({
            type = 'string',
            box_cfg = 'memtx_dir',
            box_cfg_nondynamic = true,
            mkdir = true,
            default = 'var/lib/{{ instance_name }}',
        }),
        by = schema.record({
            interval = duration(schema.scalar({
                type = 'number',
                box_cfg = 'checkpoint_interval',
                default = 3600,
            })),
            wal_size = byte_size(schema.scalar({
                type = 'integer',
                box_cfg = 'checkpoint_wal_threshold',
                default = 1e18,
            })),
        }),
        count = schema.scalar({
            type = 'integer',
            box_cfg = 'checkpoint_count',
            default = 2,
        }),
        snap_io_rate_limit = schema.scalar({
            type = 'number',
            box_cfg = 'snap_io_rate_limit',
            default = box.NULL,
        }),
    }),
    replication = schema.record({
        mode = schema.enum({'async', 'sync'}, {
            default = 'async',
            box_cfg = 'replication_mode',
            validate = validators['replication.mode'],
        }),
        failover = schema.enum({
            -- No failover ('off').
            --
            -- The leadership in replicasets is controlled using
            -- the database.mode options. It is allowed to have
            -- several writable instances in a replicaset.
            --
            -- The default database.mode is determined as follows.
            --
            -- * 1 instance in a replicaset: 'rw'.
            -- * >1 instances in a replicaset: 'ro'.
            'off',
            -- Manual failover ('manual').
            --
            -- The leadership is controlled using the 'leader'
            -- option of a replicaset. Master-master configuration
            -- is forbidden.
            --
            -- The database.mode option can't be set directly in
            -- the manual failover mode. The leader is configured
            -- in the read-write mode, all the other instances are
            -- read-only.
            'manual',
            -- Automatic leader election ('election').
            --
            -- Uses a RAFT based algorithm for the leader election.
            --
            -- No database.mode or 'leader' options should be set.
            'election',
            -- Automatic leader appointment by an external
            -- failover agent ('supervised').
            --
            -- The default database.mode is 'ro' (but there is an
            -- exception during a replicaset bootstrapping, see
            -- applier/box_cfg.lua).
            --
            -- The failover agent assigns the 'rw' mode to one
            -- instance in the replicaset.
            --
            -- No database.mode or 'leader' options should be set.
            --
            -- TODO: Raise an error if this value is set on
            -- Tarantool Community Edition. The instance side code
            -- that handles failover agent commands is part of
            -- Tarantool Enterprise Edition, so there is no much
            -- sense to enable this mode on the Community Edition.
            'supervised',
        }, {
            default = 'off',
            validate = validators['replication.failover'],
        }),
        -- XXX: needs more validation
        peers = schema.array({
            items = schema.scalar({
                type = 'string',
            }),
            box_cfg = 'replication',
            default = box.NULL,
        }),
        anon = schema.scalar({
            type = 'boolean',
            box_cfg = 'replication_anon',
            default = false,
        }),
        anon_ttl = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_anon_ttl',
            default = 60 * 60,
        })),
        threads = schema.scalar({
            type = 'integer',
            box_cfg = 'replication_threads',
            box_cfg_nondynamic = true,
            default = 1,
        }),
        timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_timeout',
            default = 1,
        })),
        reconnect_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_reconnect_timeout',
            -- The effective default is replication_timeout.
            default = box.NULL,
        })),
        synchro_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_synchro_timeout',
            default = 5,
        })),
        synchro_queue_max_size = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'replication_synchro_queue_max_size',
            default = 16 * 1024 * 1024,
        })),
        connect_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_connect_timeout',
            default = 30,
        })),
        sync_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_sync_timeout',
            -- The effective default is determined depending on
            -- the compat.box_cfg_replication_sync_timeout option.
            default = box.NULL,
        })),
        sync_lag = duration(schema.scalar({
            type = 'number',
            box_cfg = 'replication_sync_lag',
            default = 10,
        })),
        synchro_quorum = schema.union({
            variants = {
                schema.scalar({type = 'string'}),
                schema.scalar({type = 'number'}),
            },
            box_cfg = 'replication_synchro_quorum',
            default = 'N / 2 + 1',
        }),
        linearizable_quorum = schema.union({
            variants = {
                schema.scalar({type = 'string'}),
                schema.scalar({type = 'number'}),
            },
            box_cfg = 'replication_linearizable_quorum',
            default = 'N - Q + 1',
        }),
        skip_conflict = schema.scalar({
            type = 'boolean',
            box_cfg = 'replication_skip_conflict',
            default = false,
        }),
        election_mode = schema.enum({
            'off',
            'voter',
            'manual',
            'candidate',
        }, {
            box_cfg = 'election_mode',
            -- The effective default is determined depending on
            -- the replication.failover option.
            default = box.NULL,
        }),
        election_timeout = duration(schema.scalar({
            type = 'number',
            box_cfg = 'election_timeout',
            default = 5,
        })),
        election_fencing_mode = schema.enum({
            'off',
            'soft',
            'strict',
        }, {
            box_cfg = 'election_fencing_mode',
            default = 'soft',
        }),
        bootstrap_strategy = schema.enum({
            'auto',
            'config',
            'supervised',
            'native',
            'legacy',
        }, {
            box_cfg = 'bootstrap_strategy',
            default = 'auto',
            validate = validators['replication.bootstrap_strategy'],
        }),
        autoexpel = schema.record({
            enabled = schema.scalar({
                type = 'boolean',
                default = false,
            }),
            -- There is no default value for the 'by' field, so
            -- users have to set it explicitly to use the
            -- autoexpelling machinery.
            --
            -- It means that we can provide a better criterion
            -- later and set it by default without affecting
            -- existing users.
            --
            -- There is an idea to track configured instances in
            -- the database, so we can determine instance that
            -- were in the configuration previously without a need
            -- to ask a user for the prefix or another filtering
            -- rule.
            by = schema.enum({
                'prefix',
            }),
            prefix = schema.scalar({
                type = 'string',
            }),
        }, {
            validate = validators['replication.autoexpel'],
        }),
    }),
    -- Unlike other sections, credentials contains the append-only
    -- parameters. It means that deletion of a value from the
    -- config doesn't delete the corresponding user/role/privilege.
    credentials = schema.record({
        roles = schema.map({
            -- Name of the role.
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.record({
                -- Privileges granted to the role.
                privileges = schema.array({
                    items = schema.record({
                        permissions = schema.set({
                            'read',
                            'write',
                            'execute',
                            'create',
                            'alter',
                            'drop',
                            'usage',
                            'session',
                        }),
                        universe = schema.scalar({
                            type = 'boolean',
                        }),
                        spaces = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        functions = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        sequences = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        lua_eval = schema.scalar({
                            type = 'boolean',
                        }),
                        lua_call = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        sql = schema.array({
                            items = schema.scalar({
                                type = 'string',
                                allowed_values = {'all'},
                            }),
                        }),
                    }, {
                        validate =
                            validators['credentials.roles.*.privileges.*'],
                    }),
                }),
                -- The given role has all the privileges from
                -- these underlying roles.
                roles = schema.array({
                    items = schema.scalar({
                        type = 'string',
                    }),
                }),
            }),
        }),
        users = schema.map({
            -- Name of the user.
            key = schema.scalar({
                type = 'string',
            }),
            -- Parameters of the user.
            value = schema.record({
                password = sensitive(schema.scalar({
                    type = 'string',
                })),
                privileges = schema.array({
                    items = schema.record({
                        permissions = schema.set({
                            'read',
                            'write',
                            'execute',
                            'create',
                            'alter',
                            'drop',
                            'usage',
                            'session',
                        }),
                        universe = schema.scalar({
                            type = 'boolean',
                        }),
                        spaces = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        functions = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        sequences = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        lua_eval = schema.scalar({
                            type = 'boolean',
                        }),
                        lua_call = schema.array({
                            items = schema.scalar({
                                type = 'string',
                            }),
                        }),
                        sql = schema.array({
                            items = schema.scalar({
                                type = 'string',
                                allowed_values = {'all'},
                            }),
                        }),
                    }, {
                        validate =
                            validators['credentials.users.*.privileges.*'],
                    }),
                }),
                -- The given user has all the privileges from
                -- these underlying roles.
                roles = schema.array({
                    items = schema.scalar({
                        type = 'string',
                    }),
                }),
            }),
        }),
    }),
    app = schema.record({
        file = schema.scalar({
            type = 'string',
        }),
        module = schema.scalar({
            type = 'string',
        }),
        cfg = schema.map({
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.scalar({
                type = 'any',
            }),
        }),
        thread_group = schema.scalar({
            type = 'string',
            default = 'tx',
        }),
    }, {
        validate = validators['app'],
    }),
    feedback = schema.record({
        enabled = schema.scalar({
            type = 'boolean',
            box_cfg = 'feedback_enabled',
            default = true,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.enabled'],
        }),
        crashinfo = schema.scalar({
            type = 'boolean',
            box_cfg = 'feedback_crashinfo',
            default = true,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.crashinfo'],
        }),
        host = schema.scalar({
            type = 'string',
            box_cfg = 'feedback_host',
            default = 'https://feedback.tarantool.io',
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.host'],
        }),
        metrics_collect_interval = duration(schema.scalar({
            type = 'number',
            box_cfg = 'feedback_metrics_collect_interval',
            default = 60,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.metrics_collect_interval'],
        })),
        send_metrics = schema.scalar({
            type = 'boolean',
            box_cfg = 'feedback_send_metrics',
            default = true,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.send_metrics'],
        }),
        interval = duration(schema.scalar({
            type = 'number',
            box_cfg = 'feedback_interval',
            default = 3600,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.interval'],
        })),
        metrics_limit = byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'feedback_metrics_limit',
            default = 1024 * 1024,
            apply_default_if = feedback_apply_default_if,
            validate = validators['feedback.metrics_limit'],
        })),
    }),
    flightrec = schema.record({
        enabled = enterprise_edition(schema.scalar({
            type = 'boolean',
            box_cfg = 'flightrec_enabled',
            default = false,
        })),
        logs_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_logs_size',
            default = 10485760,
        }))),
        logs_max_msg_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_logs_max_msg_size',
            default = 4096,
        }))),
        logs_log_level = enterprise_edition(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_logs_log_level',
            default = 6,
            allowed_values = {0, 1, 2, 3, 4, 5, 6, 7},
        })),
        metrics_interval = enterprise_edition(duration(schema.scalar({
            type = 'number',
            box_cfg = 'flightrec_metrics_interval',
            default = 1.0,
        }))),
        metrics_period = enterprise_edition(duration(schema.scalar({
            type = 'number',
            box_cfg = 'flightrec_metrics_period',
            default = 60 * 3,
        }))),
        requests_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_requests_size',
            default = 10485760,
        }))),
        requests_max_req_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_requests_max_req_size',
            default = 16384,
        }))),
        requests_max_res_size = enterprise_edition(byte_size(schema.scalar({
            type = 'integer',
            box_cfg = 'flightrec_requests_max_res_size',
            default = 16384,
        }))),
    }),
    security = schema.record({
        auth_type = schema.enum({
            'chap-sha1',
            'pap-sha256',
        }, {
            box_cfg = 'auth_type',
            default = 'chap-sha1',
        }),
        auth_delay = enterprise_edition(duration(schema.scalar({
            type = 'number',
            default = 0,
            box_cfg = 'auth_delay',
        }))),
        auth_retries = enterprise_edition(schema.scalar({
            type = 'integer',
            default = 0,
            box_cfg = 'auth_retries',
        })),
        disable_guest = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'disable_guest',
        })),
        secure_erasing = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'secure_erasing',
        })),
        password_lifetime_days = enterprise_edition(schema.scalar({
            type = 'integer',
            default = 0,
            box_cfg = 'password_lifetime_days',
        })),
        password_min_length = enterprise_edition(schema.scalar({
            type = 'integer',
            default = 0,
            box_cfg = 'password_min_length',
        })),
        password_enforce_uppercase = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'password_enforce_uppercase',
        })),
        password_enforce_lowercase = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'password_enforce_lowercase',
        })),
        password_enforce_digits = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'password_enforce_digits',
        })),
        password_enforce_specialchars = enterprise_edition(schema.scalar({
            type = 'boolean',
            default = false,
            box_cfg = 'password_enforce_specialchars',
        })),
        password_history_length = enterprise_edition(schema.scalar({
            type = 'integer',
            default = 0,
            box_cfg = 'password_history_length',
        })),
    }),
    metrics = schema.record({
        -- Metrics doesn't have box_cfg annotation, because currently nested
        -- options and maps/arrays defaults are not supported.
        --
        -- Keep the enum variant in addition to the plain string scalar so the
        -- generated JSON Schema exposes built-in metric groups as suggestions,
        -- while still allowing custom metric selectors.
        include = schema.array({
            items = schema.union({
                variants = {
                    schema.enum({
                        'all',
                        'network',
                        'operations',
                        'system',
                        'replicas',
                        'info',
                        'failover',
                        'ssl',
                        'slab',
                        'runtime',
                        'memory',
                        'spaces',
                        'fibers',
                        'cpu',
                        'vinyl',
                        'memtx',
                        'luajit',
                        'clock',
                        'event_loop',
                        'cpu_extended',
                        'schema',
                    }),
                    schema.scalar({ type = 'string' }),
                },
                discriminator = discriminators['metrics.include'],
            }),
            validate = validators['metrics.include'],
        }),
        exclude = schema.array({
            items = schema.union({
                variants = {
                    schema.enum({
                        'all',
                        'network',
                        'operations',
                        'system',
                        'replicas',
                        'info',
                        'failover',
                        'ssl',
                        'slab',
                        'runtime',
                        'memory',
                        'spaces',
                        'fibers',
                        'cpu',
                        'vinyl',
                        'memtx',
                        'luajit',
                        'clock',
                        'event_loop',
                        'cpu_extended',
                        'schema',
                    }),
                    schema.scalar({ type = 'string' }),
                },
                discriminator = discriminators['metrics.exclude'],
            }),
            validate = validators['metrics.exclude'],
        }),
        labels = schema.map({
            key = schema.scalar({type = 'string'}),
            value = schema.scalar({type = 'string'}),
        }),
    }),
    sharding = vshard_since('0.1.25', schema.record({
        -- Instance vshard options.
        zone = schema.scalar({type = 'integer'}),
        -- Replicaset vshard options.
        lock = schema.scalar({
            type = 'boolean',
            validate = validators['sharding.lock'],
        }),
        weight = schema.scalar({
            type = 'number',
            default = 1,
            validate = validators['sharding.weight'],
        }),
        roles = schema.set({
            'router',
            'storage',
            'rebalancer',
        }, {
            validate = validators['sharding.roles'],
        }),
        -- Global vshard options.
        shard_index = schema.scalar({
            type = 'string',
            default = 'bucket_id',
            validate = validators['sharding.shard_index'],
        }),
        bucket_count = schema.scalar({
            type = 'integer',
            default = 3000,
            validate = validators['sharding.bucket_count'],
        }),
        rebalancer_mode = schema.enum({
            'manual',
            'auto',
            'off',
        }, {
            default = 'auto',
            validate = validators['sharding.rebalancer_mode'],
        }),
        rebalancer_disbalance_threshold = schema.scalar({
            type = 'number',
            default = 1,
            validate = validators['sharding.rebalancer_disbalance_threshold'],
        }),
        rebalancer_max_receiving = schema.scalar({
            type = 'integer',
            default = 100,
            validate = validators['sharding.rebalancer_max_receiving'],
        }),
        rebalancer_max_sending = schema.scalar({
            type = 'integer',
            default = 1,
            validate = validators['sharding.rebalancer_max_sending'],
        }),
        sync_timeout = duration(schema.scalar({
            type = 'number',
            default = 1,
            validate = validators['sharding.sync_timeout'],
        })),
        connection_outdate_delay = duration(schema.scalar({
            type = 'number',
            validate = validators['sharding.connection_outdate_delay'],
        })),
        failover_ping_timeout = duration(schema.scalar({
            type = 'number',
            default = 5,
            validate = validators['sharding.failover_ping_timeout'],
        })),
        discovery_mode = schema.enum({
            'on',
            'off',
            'once',
        }, {
            default = 'on',
            validate = validators['sharding.discovery_mode'],
        }),
        sched_ref_quota = schema.scalar({
            type = 'number',
            default = 300,
            validate = validators['sharding.sched_ref_quota'],
        }),
        sched_move_quota = schema.scalar({
            type = 'number',
            default = 1,
            validate = validators['sharding.sched_move_quota'],
        }),
        rebalancer_bucket_send_timeout = vshard_since('0.1.41', schema.scalar({
            type = 'number',
            default = TIMEOUT_INFINITY,
            validate = validators['sharding.rebalancer_bucket_send_timeout'],
        })),
        router_thread_group = schema.scalar({
            type = 'string',
            default = 'tx',
        }),
    })),
    audit_log = enterprise_edition(schema.record({
        -- The same as the destination for the logger, audit logger destination
        -- is handled separately in the box_cfg applier, so there are no
        -- explicit box_cfg and box_cfg_nondynamic annotations.
        --
        -- The reason is that there is no direct-no-transform
        -- mapping from, say, `audit_log.file` to `box_cfg.audit_log`.
        -- The applier should add the `file:` prefix.
        to = enterprise_edition(schema.enum({
            'devnull',
            'file',
            'pipe',
            'syslog',
        }, {
            default = 'devnull',
        })),
        file = enterprise_edition(schema.scalar({
            type = 'string',
            -- The mk_parent_dir annotation is not present here,
            -- because otherwise the directory would be created
            -- unconditionally. Instead, mkdir applier creates it
            -- if audit_log.to is 'file'.
            default = 'var/log/{{ instance_name }}/audit.log',
        })),
        pipe = enterprise_edition(schema.scalar({
            type = 'string',
            default = box.NULL,
        })),
        syslog = schema.record({
            identity = enterprise_edition(schema.scalar({
                type = 'string',
                default = 'tarantool',
            })),
            facility = enterprise_edition(schema.scalar({
                type = 'string',
                default = 'local7',
            })),
            format = enterprise_edition(schema.enum({
                'rfc3164',
                'rfc5424',
            }, {
                default = 'rfc3164',
            })),
            server = enterprise_edition(schema.scalar({
                type = 'string',
                -- The logger tries /dev/log and then
                -- /var/run/syslog if no server is provided.
                default = box.NULL,
            })),
        }),
        nonblock = enterprise_edition(schema.scalar({
            type = 'boolean',
            box_cfg = 'audit_nonblock',
            box_cfg_nondynamic = true,
            default = false,
        })),
        format = enterprise_edition(schema.enum({
            'plain',
            'json',
            'csv',
        }, {
            box_cfg = 'audit_format',
            box_cfg_nondynamic = true,
            default = 'json',
        })),
        -- The reason for the absence of the box_cfg and box_cfg_nondynamic
        -- annotations is that this setting needs to be converted to a string
        -- before being set to 'audit_filter'. This will be done in box_cfg
        -- applier.
        --
        -- TODO: Add a validation and a default value. Currently, the audit_log
        -- validation can catch the setting of the option in the CE, but adding
        -- its own validation seems more appropriate.
        filter = schema.set({
            -- Events.
            "audit_enable",
            "custom",
            "auth_ok",
            "auth_fail",
            "disconnect",
            "user_create",
            "user_drop",
            "role_create",
            "role_drop",
            "user_enable",
            "user_disable",
            "user_grant_rights",
            "user_revoke_rights",
            "role_grant_rights",
            "role_revoke_rights",
            "password_change",
            "access_denied",
            "eval",
            "call",
            "space_select",
            "space_arrow_stream",
            "space_create",
            "space_alter",
            "space_drop",
            "space_insert",
            "space_insert_arrow",
            "space_replace",
            "space_delete",
            "space_delete_range",
            "integrity_check_ok",
            "integrity_check_fail",
            -- Groups of events.
            "none",
            "all",
            "audit",
            "auth",
            "priv",
            "ddl",
            "dml",
            "data_operations",
            "compatibility",
            "integrity_check",
        }),
        spaces = enterprise_edition(schema.union({
            variants = {
                schema.array({
                    items = schema.scalar({type = 'string'})
                }),
                schema.map({
                    key = schema.scalar({type = 'string'}),
                    value = schema.record({
                        extract_key = schema.scalar({
                            type = 'boolean',
                        })
                    })
                }),
            },
            discriminator = discriminators['audit_log.spaces'],
            box_cfg_nondynamic = true,
            default = box.NULL,
        })),
        extract_key = enterprise_edition(schema.scalar({
            type = 'boolean',
            box_cfg = 'audit_extract_key',
            box_cfg_nondynamic = true,
            default = false,
        })),
    })),
    roles_cfg = schema.map({
        key = schema.scalar({type = 'string'}),
        value = schema.scalar({type = 'any'}),
    }),
    roles = schema.array({
        items = schema.scalar({type = 'string'})
    }),
    -- Options of the failover coordinator service.
    failover = schema.record({
        probe_interval = duration(schema.scalar({
            type = 'number',
            default = 10,
        })),
        connect_timeout = duration(schema.scalar({
            type = 'number',
            default = 1,
        })),
        call_timeout = duration(schema.scalar({
            type = 'number',
            default = 1,
        })),
        lease_interval = duration(schema.scalar({
            type = 'number',
            default = 30,
        })),
        renew_interval = duration(schema.scalar({
            type = 'number',
            default = 10,
        })),
        replication_lag_threshold = duration(schema.scalar({
            type = 'number',
            default = 1,
        })),
        -- Configure how to work with a remote storage, where
        -- failover coordinators leave its state information.
        --
        -- Currently, the state storage is the same as a remote
        -- configuration storage. The URIs and connection options
        -- are configured in the `config.etcd` or the
        -- `config.storage` section.
        stateboard = schema.record({
            -- Stateboard enabled/disabled status.
            -- A coordinator having stateboard enabled doesn't
            -- start without specifying compatible remote config
            -- storage in the config.
            --
            -- Beware: disabling stateboard leads to the
            -- following consequences:
            -- * Failover commands aren't supported.
            -- * Failover state monitoring isn't provided.
            -- * Multiple coordinators over the same replicaset
            --   behave in an unpredictable way. Two RW instances
            --   are possible.
            enabled = schema.scalar({
                type = 'boolean',
                default = true,
            }),
            -- How often information in the stateboard is updated.
            renew_interval = duration(schema.scalar({
                type = 'number',
                default = 2,
            })),
            -- How long a transient state information is stored.
            --
            -- Beware: it affects how fast a coordinator assumes
            -- that the previous active coordinator is gone.
            --
            -- The option should be smaller than
            -- failover.lease_interval. Otherwise the coordinator
            -- switching causes replicaset leaders to go to the
            -- read-only mode for some time interval.
            keepalive_interval = duration(schema.scalar({
                type = 'number',
                default = 10,
            })),
        }),
        replicasets = schema.map({
            -- Name of the replica.
            key = schema.scalar({
                type = 'string',
            }),
            value = schema.record({
                -- Instances that can't be chosen as a master
                -- by the supervised failover coordinator.
                learners = schema.array({
                    items = schema.scalar({
                        type = 'string',
                    }),
                }),
                -- Priorities for the supervised failover mode.
                priority = schema.map({
                    key = schema.scalar({
                        type = 'string',
                    }),
                    value = schema.scalar({
                        type = 'number',
                    }),
                }),
                -- There are two ways to appoint a leader. One
                -- suits better for async replication mode, the
                -- other one better works for the quorum
                -- synchronous replication.
                synchro_mode = schema.scalar({
                    type = 'boolean',
                    default = false,
                }),
                synchro_min_quorum = schema.scalar({
                    type = 'integer',
                    default = 1,
                }),
            }),
        }),
        log = schema.record({
            to = schema.enum({
                'stderr',
                'file',
            }, {
                default = 'stderr',
            }),
            file = schema.scalar({
                type = 'string',
            }),
        }, {
            validate = validators['failover.log'],
        }),
        http = enterprise_edition(schema.record({
            listen = schema.array({
                items = schema.record({
                    uri = schema.scalar({
                        type = 'string',
                        validate = validators['failover.http.listen.*.uri'],
                    }),
                    params = schema.record({
                        transport = schema.enum({
                            'plain',
                            'ssl',
                        }),
                        ssl_key_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_cert_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_ca_file = schema.scalar({
                            type = 'string',
                        }),
                        ssl_ciphers = schema.scalar({
                            type = 'string',
                        }),
                        ssl_password = sensitive(schema.scalar({
                            type = 'string',
                        })),
                        ssl_password_file = sensitive(schema.scalar({
                            type = 'string',
                        })),
                        ssl_verify_client = schema.enum({
                            'off',
                            'on',
                            'optional',
                        }, {
                            default = 'off',
                        }),
                    }),
                }),
            }),
        }, {
            validate = validators['failover.http'],
        })),
        metrics = enterprise_edition(schema.record({
            exporters = schema.array({
                items = schema.record({
                    path = schema.scalar({
                        type = 'string',
                        validate =
                            validators['failover.metrics.exporters.*.path'],
                    }),
                    format = schema.enum({
                        'prometheus',
                        'zabbix',
                        'telegraf',
                        'json',
                    }, {
                        default = 'prometheus',
                    }),
                }),
            }),
        }, {
            validate = validators['failover.metrics'],
        })),
        iproto = enterprise_edition(schema.record({
            ssl = schema.record({
                ca_file = schema.scalar({ type = 'string' }),
                ssl_cert = schema.scalar({ type = 'string' }),
                ssl_key = schema.scalar({ type = 'string' }),
                ssl_ciphers = schema.scalar({ type = 'string' }),
                ssl_password = sensitive(schema.scalar({ type = 'string' })),
                ssl_password_file = sensitive(schema.scalar({
                    type = 'string',
                })),
            }),
        })),
    }, {
        validate = validators['failover'],
    }),
    -- Compatibility options.
    compat = schema.record({
        box_cfg_replication_mode = schema.enum({'old', 'new'}, {
            default = 'old',
            validate = validators['compat.box_cfg_replication_mode'],
            --
            -- New compat checks mode and election settings, so enable it after
            -- box.cfg() prepares them. Restore old compat first to allow
            -- combinations that the new rules would reject.
            --
            apply_stage = function(value)
                return value == 'new' and 'stage_2' or 'stage_1'
            end,
        }),
        json_escape_forward_slash = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        yaml_pretty_multiline = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        fiber_channel_close_mode = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_cfg_replication_sync_timeout = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        sql_seq_scan_default = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        fiber_slice_default = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_info_cluster_meaning = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        binary_data_decoding = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_tuple_new_vararg = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_session_push_deprecation = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        sql_priv = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        c_func_iproto_multireturn = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_space_execute_priv = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_tuple_extension = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_space_max = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        skip_replication_names = schema.enum({
            'old',
            'new',
        }, {
            default = 'new',
        }),
        box_error_unpack_type_and_code = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        box_error_serialize_verbose = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        console_session_scope_vars = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        datetime_apply_timezone_action = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        box_consider_system_spaces_synchronous = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        wal_cleanup_delay_deprecation = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        replication_synchro_timeout = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        box_recovery_triggers_deprecation = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        datetime_setfn_timestamp_type_check = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
        box_backup_default_ttl = schema.enum({
            'old',
            'new',
        }, {
            default = 'old',
        }),
    }),
    -- Instance labels.
    labels = schema.map({
        key = schema.scalar({
            type = 'string',
        }),
        value = schema.scalar({
            type = 'string',
        }),
    }),
    isolated = schema.scalar({
        type = 'boolean',
        default = false,
        validate = validators['isolated'],
    }),
    -- Options for the stateboard service.
    stateboard = enterprise_edition(schema.record({
        enabled = schema.scalar({
            type = 'boolean',
            default = false,
        }),
        renew_interval = duration(schema.scalar({
            type = 'number',
            default = 2,
        })),
        keepalive_interval = duration(schema.scalar({
            type = 'number',
            default = 10,
        })),
    })),
    connpool = schema.record({
        idle_timeout = duration(schema.scalar({
            type = 'number',
            default = 60,
        })),
    }),
    threads = schema.record({
        groups = schema.array({
            items = schema.record({
                name = schema.scalar({
                    type = 'string',
                }),
                size = schema.scalar({
                    type = 'integer',
                }),
            }),
            validate = validators['threads.groups'],
        })
    }),
}), {
    methods = {
        instance_uri = instance_uri,
        apply_vars = apply_vars,
        base_dir = base_dir,
        prepare_file_path = prepare_file_path,
        enhance_uri_ssl_params = enhance_uri_ssl_params,
        is_supervised_sync = is_supervised_sync,
    },
    _extra_annotations = {
        descriptions = descriptions.instance_descriptions,
    }
})
