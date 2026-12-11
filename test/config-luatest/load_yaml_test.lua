local fio = require('fio')
local t = require('luatest')
local treegen = require('luatest.treegen')
local config = require('config')
local helpers = require('test.config-luatest.helpers')

local g = t.group()

g.test_inspection = function()
    local dir = treegen.prepare_directory({}, {})
    local path = fio.pathjoin(dir, 'cluster.yaml')
    treegen.write_file(dir, 'cluster.yaml', [[
        include: ['conf.d/*.yaml']
        conditional:
          - if: tarantool_version >= 3.0.0
            failover: {probe_interval: 7}
        config:
          context: {service: example}
        process:
          title: >-
            {{ context.service }} {{ group_name }}
            {{ replicaset_name }} {{ instance_name }}
        credentials:
          users:
            client: {password: secret, roles: [sharding]}
            client.peer: {password: peer-secret, roles: [sharding]}
        iproto:
          listen: [{uri: 'unix/:./{{ instance_name }}.iproto'}]
          advertise: {peer: {login: client.peer}}
          ssl: {ssl_cert: target.crt, ssl_key: target.key}
        groups:
          g:
            log: {level: verbose}
            replicasets:
              r:
                sharding: {roles: [storage]}
                instances:
                  a: {}
                  b:
                    log: {level: debug}
                    iproto:
                      advertise:
                        sharding:
                          uri: 'localhost:3303'
                          login: client
                          params: {transport: ssl}
              routers:
                sharding: {roles: [router]}
                instances: {router: {}}
    ]])
    treegen.write_file(dir, 'conf.d/log.yaml', 'log: {level: warn}')
    local cluster = config:load_yaml(path)
    t.assert_equals(cluster:get('failover.probe_interval'), 7)
    t.assert_equals(cluster:get('failover.connect_timeout'), 1)
    t.assert_equals(cluster:get('log.level'), 'warn')
    t.assert_equals(cluster:get('process.title'),
                    'example {{ group_name }} {{ replicaset_name }} ' ..
                    '{{ instance_name }}')
    t.assert_equals(cluster:get('log.level', {instance = 'b'}), 'debug')
    t.assert_error_msg_equals('Expected table, got boolean', cluster.get,
                              cluster, 'log.level', false)
    t.assert_error_msg_equals('Expected string, got number', cluster.get,
                              cluster, 'log.level', {instance = 1})

    local members = {}
    local instances = cluster:instances()
    for name, names in pairs(instances) do
        if names.replicaset_name == 'r' then
            members[name] = names
        end
    end
    t.assert_equals(members, {
        a = {instance_name = 'a', replicaset_name = 'r', group_name = 'g'},
        b = {instance_name = 'b', replicaset_name = 'r', group_name = 'g'},
    })

    local a = cluster:instance('a')
    local b = cluster:instance('b')
    local router = cluster:instance('router')
    t.assert_equals(a:get('log.level'), 'verbose')
    t.assert_equals(a:get({'process', 'title'}), 'example g r a')
    t.assert_equals(a:get('process.pid_file'), 'var/run/a/tarantool.pid')
    t.assert_equals({a:is_storage(), a:is_router()}, {true, false})
    t.assert_equals({router:is_storage(), router:is_router()}, {false, true})

    local peer = {
        uri = 'unix/:./a.iproto', login = 'client.peer',
        password = 'peer-secret',
    }
    t.assert_equals(a:instance_uri(), peer)
    local sharding = {
        uri = 'localhost:3303', login = 'client', password = 'secret',
        params = {transport = 'ssl'},
    }
    t.assert_equals(b:instance_uri('sharding'), sharding)
    local params = {ssl_cert_file = 'caller.crt'}
    local uri = b:instance_uri('sharding', {params = params})
    t.assert_equals(uri.params, {transport = 'ssl', ssl_cert_file = 'caller.crt'})
    uri.params.ssl_cert_file = 'changed'
    t.assert_equals(params.ssl_cert_file, 'caller.crt')

    instances.a.group_name = 'changed'
    cluster:get('log').level = 'changed'
    a:get('credentials').users['client.peer'].password = 'changed'
    a:instance_uri('peer').uri = 'changed'
    t.assert_equals(cluster:instances().a.group_name, 'g')
    t.assert_equals(cluster:get('log.level'), 'warn')
    t.assert_equals(a:instance_uri('peer'), peer)

    treegen.write_file(dir, 'conf.d/log.yaml', 'log: {level: error}')
    local other = config:load_yaml(path)
    t.assert_equals(other:get('log.level'), 'error')
    t.assert_equals(cluster:get('log.level'), 'warn')
    t.assert_error_msg_equals('Unknown instance "missing"', other.instance,
                              other, 'missing')
    t.assert_error_msg_equals('Unknown instance "missing"', other.get,
                              other, 'log.level', {instance = 'missing'})
end

g.test_prepared_yaml = function()
    local dir = treegen.prepare_directory({}, {})
    local path = fio.pathjoin(dir, 'cluster.yaml')
    treegen.write_file(dir, 'cluster.yaml', [[
        include: [included.yaml]
        groups:
          g:
            replicasets:
              r: {leader: i, instances: {i: {}}}
    ]])
    treegen.write_file(dir, 'included.yaml', 'log: {level: 5}')
    local input = config:prepare_yaml(path)
    treegen.write_file(dir, 'included.yaml', 'log: {level: 6}')
    t.assert_equals(input:get('log.level'), 5)
    t.assert_error_msg_contains('replication.failover = "off"',
                                config.load_yaml, config, input)
    local cluster = config:load_yaml(input, {profile = 'failover'})
    t.assert_equals(cluster:instance('i'):get('log.level'), 5)
end

g.test_errors = function()
    t.assert_error_msg_equals('Expected a non-empty file path',
                              config.load_yaml, config, '')
    local dir = treegen.prepare_directory({}, {})
    local path = fio.pathjoin(dir, 'cluster.yaml')
    local prefix = ('Unable to load YAML configuration %q: '):format(path)
    local function check(message)
        local ok, err = pcall(config.load_yaml, config, path)
        t.assert_equals(ok, false)
        t.assert_str_contains(err, prefix)
        t.assert_str_contains(err, message)
    end

    check('No such file or directory')
    treegen.write_file(dir, 'cluster.yaml', "include: ['broken.yaml']")
    treegen.write_file(dir, 'broken.yaml', '{')
    check(('Unable to parse config file %q as YAML'):
          format(fio.pathjoin(dir, 'broken.yaml')))
    treegen.write_file(dir, 'cluster.yaml', 'unknown_option: true')
    check('[cluster_config]')
    treegen.write_file(dir, 'cluster.yaml', 'groups: {g: {replicasets: {}}}')
    check('should include at least one replicaset')

    -- The first instance is valid. No inspection call is needed to
    -- discover the error in the second one.
    treegen.write_file(dir, 'cluster.yaml', [[
        groups:
          g:
            replicasets:
              r:
                instances:
                  a: {}
                  b: {process: {title: '{{ unknown }}'}}
    ]])
    check('instance "b": [instance_config] process.title: ' ..
          'Unknown variable "unknown"')
end

g.test_peer_credentials = function()
    local dir = treegen.prepare_directory({}, {})
    local function load(listen, credentials)
        local path = treegen.write_file(dir, 'cluster.yaml', ([[
            iproto:
              listen: [{uri: '%s'}]
            groups:
              g:
                replicasets:
                  r:
                    instances:
                      a: {}
                      b:
                        iproto:
                          advertise: {peer: {%s}}
        ]]):format(listen, credentials))
        return config:load_yaml(path)
    end

    t.assert_error_msg_contains('instance "b": Cannot find user missing',
                                load, 'localhost:3301', 'login: missing')
    local function peer(listen, credentials)
        return load(listen, credentials):instance('b'):instance_uri('peer')
    end
    t.assert_equals(peer('localhost:3301', 'login: guest'),
                    {uri = 'localhost:3301', login = 'guest'})
    t.assert_equals(peer('localhost:3301', 'login: missing, password: secret'),
                    {uri = 'localhost:3301', login = 'missing',
                     password = 'secret'})
    t.assert_equals(peer('0.0.0.0:3301', 'login: missing'), nil)
end

g.test_global_context_uri = function()
    local dir = treegen.prepare_directory({}, {})
    local path = fio.pathjoin(dir, 'cluster.yaml')
    treegen.write_file(dir, 'cluster.yaml', [[
        config:
          context: {address: '0.0.0.0:3301'}
        iproto:
          advertise: {client: '{{ context.address }}'}
    ]])
    t.assert_error_msg_contains('iproto.advertise.client: bad URI ' ..
                                '"0.0.0.0:3301": INADDR_ANY',
                                config.load_yaml, config, path)

    treegen.write_file(dir, 'cluster.yaml', [[
        config:
          context:
            prefix: '['
            suffix: {from: file, file: suffix.txt}
        iproto:
          advertise:
            client: '{{ context.prefix }}{{ context.suffix }}'
    ]])
    local cluster = config:load_yaml(path)
    t.assert_equals(cluster:get('iproto.advertise.client'),
                    '[{{ context.suffix }}')
end

g.test_context_read_once = helpers.run_as_script(function()
    local config = require('config')
    local fio = require('fio')
    local t = require('myluatest')
    local treegen = require('luatest.treegen')

    local dir = fio.cwd()
    local value_path = fio.pathjoin(dir, 'value.txt')
    local env_name = 'TEST_LOAD_YAML_CONTEXT'
    os.setenv(env_name, 'from env')
    treegen.write_file(dir, 'value.txt', 'from file\n')
    treegen.write_file(dir, 'cluster.yaml', ([=[
        config:
          context:
            absolute: {from: file, file: '%s'}
            relative: {from: file, file: ../value.txt, rstrip: true}
            env: {from: env, env: '%s'}
        process: {work_dir: './{{ instance_name }}'}
        labels:
          absolute: '{{ context.absolute }}'
          relative: '{{ context.relative }}'
          env: '{{ context.env }}'
        groups: {g: {replicasets: {r: {instances: {a: {}, b: {}}}}}}
    ]=]):format(value_path, env_name))

    local open = fio.open
    local file_reads = 0
    fio.open = function(path, flags, ...)
        if flags == nil and fio.abspath(path) == value_path then
            file_reads = file_reads + 1
        end
        return open(path, flags, ...)
    end
    local getenv = os.getenv
    local env_reads = 0
    -- luacheck: ignore 122
    os.getenv = function(name)
        if name == env_name then
            env_reads = env_reads + 1
        end
        return getenv(name)
    end

    local cluster = config:load_yaml('cluster.yaml')
    t.assert_equals(cluster:get('labels.absolute'), 'from file\n')
    t.assert_equals(cluster:get('labels.relative'), '{{ context.relative }}')
    t.assert_equals(cluster:get('labels.env'), 'from env')
    for _, name in ipairs({'a', 'b'}) do
        t.assert_equals(cluster:instance(name):get('labels'), {
            absolute = 'from file\n', relative = 'from file', env = 'from env',
        })
    end
    t.assert_equals({file_reads, env_reads}, {1, 1})

    treegen.write_file(dir, 'value.txt', 'new file')
    os.setenv(env_name, 'new env')
    local newer = config:load_yaml('cluster.yaml')
    t.assert_equals(newer:get('labels.absolute'), 'new file')
    t.assert_equals(newer:get('labels.env'), 'new env')
    t.assert_equals(cluster:get('labels.absolute'), 'from file\n')
    t.assert_equals(cluster:get('labels.env'), 'from env')
    t.assert_equals({file_reads, env_reads}, {2, 2})
    os.exit(0)
end)

g.test_runtime_isolation = helpers.run_as_script(function()
    local config = require('config')
    local fio = require('fio')
    local t = require('myluatest')
    local treegen = require('luatest.treegen')

    local cwd = fio.cwd()
    local searchroot = package.searchroot()
    local watch = box.watch
    box.watch = function() error('Unexpected watcher registration') end
    t.assert_equals(config:info().status, 'uninitialized')

    treegen.write_file(cwd, 'input/cluster.yaml', [[
        log: {level: warn}
        process: {work_dir: './target'}
        wal: {dir: detached-wal}
        app: {file: must-not-run.lua}
        groups:
          g:
            replicasets:
              r:
                instances:
                  detached: {isolated: true}
    ]])
    local path = 'input/cluster.yaml'
    local before = config:load_yaml(path)
    t.assert_equals(before:instance('detached'):get('isolated'), true)
    t.assert_equals(type(box.cfg), 'function')
    t.assert_equals(config:info().status, 'uninitialized')
    t.assert_equals(fio.cwd(), cwd)
    t.assert_equals(package.searchroot(), searchroot)
    t.assert_equals(fio.path.exists('target'), false)
    t.assert_equals(fio.path.exists('detached-wal'), false)

    box.watch = watch
    treegen.write_file(cwd, 'active.yaml', [[
        log: {level: info}
        groups: {g: {replicasets: {r: {instances: {active: {}}}}}}
    ]])
    config:_startup('active', 'active.yaml')
    local info = config:info()
    local active_cwd = fio.cwd()
    local active_root = package.searchroot()
    local level = box.cfg.log_level
    box.watch = function() error('Unexpected watcher registration') end

    os.setenv('TT_LOG_LEVEL', 'error')
    local after = config:load_yaml(path)
    t.assert_equals(after:get('log.level'), 'warn')
    t.assert_equals(config:info(), info)
    t.assert_equals(config:get('log.level'), 'info')
    t.assert_equals(config:get('log.level', {state = 'applied_or_last'}), 'info')
    t.assert_equals(config:get('log.level', {state = 'last'}), 'info')
    t.assert_equals(config:instance_names('last'), {
        instance_name = 'active', replicaset_name = 'r', group_name = 'g',
    })
    t.assert_equals(box.cfg.log_level, level)
    t.assert_equals(fio.cwd(), active_cwd)
    t.assert_equals(package.searchroot(), active_root)
    t.assert_equals(fio.path.exists('target'), false)
    t.assert_equals(fio.path.exists('detached-wal'), false)
    os.exit(0)
end)

g.test_initial_collection = helpers.run_as_script(function()
    local config = require('config')
    local env_source = require('internal.config.source.env')
    local file_source = require('internal.config.source.file')
    local t = require('myluatest')
    local treegen = require('luatest.treegen')
    local cwd = require('fio').cwd()
    local path = 'cluster.yaml'

    os.setenv('TT_LOG_LEVEL', 'warn')
    local env = env_source.new()
    env:sync()
    treegen.write_file(cwd, path, 'log: {level: info}')
    local file = file_source.read(path)

    os.setenv('TT_LOG_LEVEL', 'error')
    treegen.write_file(cwd, path, 'log: {level: debug}')
    config._config_file = path
    config:_initialize()
    local iconfig, cconfig = config:_collect({
        sync_source = 'all', initial_values = {env = env:get(), file = file},
    })
    t.assert_equals(iconfig.log.level, 'warn')
    t.assert_equals(cconfig.log.level, 'info')

    -- Unsynchronized sources still expose the last collected values.
    iconfig, cconfig = config:_collect({})
    t.assert_equals(iconfig.log.level, 'warn')
    t.assert_equals(cconfig.log.level, 'info')

    -- An ordinary refresh does not reuse the startup input.
    iconfig, cconfig = config:_collect({sync_source = 'all'})
    t.assert_equals(iconfig.log.level, 'error')
    t.assert_equals(cconfig.log.level, 'debug')
    os.exit(0)
end)

g.test_collect_cluster = helpers.run_as_script(function()
    local config = require('config')
    local t = require('myluatest')
    local treegen = require('luatest.treegen')
    local cwd = require('fio').cwd()
    local path = 'cluster.yaml'
    local function write(level)
        treegen.write_file(cwd, path, ([[
            log: {level: %s}
            iproto: {listen: [{uri: 'unix/:./{{ instance_name }}.iproto'}]}
            groups: {g: {replicasets: {r: {leader: i, instances: {i: {}}}}}}
        ]]):format(level))
    end

    t.assert_error_msg_equals('Cluster collection requires prepared YAML ' ..
        'input first', config.collect_cluster, config)
    write('info')
    local input = config:prepare_yaml(path)
    write('debug')
    local first = config:collect_cluster(input)
    t.assert_equals(first:get('log.level'), 'info')
    t.assert_equals(first:get('replication.failover'), 'off')
    t.assert_equals(first:get('replication.failover', {use_default = false}), nil)
    t.assert_equals(first:instances().i.replicaset_name, 'r')
    t.assert_equals(first:instance('i'):instance_uri('peer').uri,
                    'unix/:./i.iproto')
    t.assert_equals(config:collect_cluster():get('log.level'), 'debug')
    t.assert_equals(first:get('log.level'), 'info')
    t.assert_equals(config:info().status, 'uninitialized')
    t.assert_equals(type(box.cfg), 'function')
    os.exit(0)
end)
