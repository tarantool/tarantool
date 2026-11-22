local errno = require('errno')
local fiber = require('fiber')
local ffi = require('ffi')
local net = require('net.box')
local socket = require('socket')
local tarantool = require('tarantool')
local trigger = require('trigger')
local utils = require('internal.utils')
local uuid = require('uuid')

ffi.cdef([[
    void
    cord_set_name(const char *name);
]])

-- This module.
local threads = {
    -- Name of the group this thread belongs to.
    group_name = 'tx',
    -- Identifier of this thread in the group, 1 <= N <= group size.
    thread_id = 1,
}

-- Functions used internally.
box.internal.threads = {}

-- Configuration of the threads subsystem copied from the global config.
local threads_cfg

-- Connection used to call threads.
local threads_conn

-- Map: name -> thread group object.
local thread_groups = {}

-- Map: name -> function exported with threads.export().
local exported_functions = {}

-- Install a stub for calling the tx thread directly when thread groups
-- are not configured.
thread_groups.tx = {
    _check_call_eval_opts = function(opts)
        if type(opts.target) == 'number' and opts.target > 1 then
            box.error(box.error.NO_SUCH_THREAD, opts.target, 3)
        end
    end,
    _handle_call_eval_result = function(status, ...)
        if status then
            return {{...}}
        end
        local err = ...
        if not box.error.is(err) then
            err = box.error.new(box.error.PROC_LUA, err)
        end
        box.error(err, 2)
    end,
    call = function(self, func_name, args, opts)
        self._check_call_eval_opts(opts)
        return self._handle_call_eval_result(pcall(box.internal.threads.call,
                                                   func_name, args))
    end,
    eval = function(self, expr, args, opts)
        self._check_call_eval_opts(opts)
        local proc, errmsg = loadstring(expr)
        if proc == nil then
            box.error(box.error.PROC_LUA, errmsg, 2)
        end
        return self._handle_call_eval_result(pcall(proc, unpack(args)))
    end,
}
thread_groups.all = thread_groups.tx

--
-- Creates an IPROTO connection to the local instance over a socket pair.
-- Returns the socket file descriptor of the other end, which can be passed
-- to net.box.from_fd().
--
local function make_conn_fd()
    local s1, s2 = socket.socketpair('AF_UNIX', 'SOCK_STREAM', 0)
    if s1 == nil then
        error('Failed to create socket pair: ' .. errno.strerror())
    end
    local fd1, fd2 = s1:fd(), s2:fd()
    s1:detach()
    s2:detach()
    box.session.new({fd = fd1, user = 'admin'})
    return fd2
end

--
-- Thread group class metatable.
--
-- This is a helper class that is used for dispatching function calls to
-- the threads of a thread group.
--
local thread_group_methods = {}
local thread_group_mt = {__index = thread_group_methods}

--
-- Creates a thread group that spans the specified range of thread ids.
-- The new thread group is registered under the given name.
--
local function create_thread_group(group_name, first_thread_id, last_thread_id)
    assert(thread_groups[group_name] == nil)
    assert(last_thread_id >= first_thread_id)
    thread_groups[group_name] = setmetatable({
        name = group_name,
        first_thread_id = first_thread_id,
        last_thread_id = last_thread_id,
    }, thread_group_mt)
end

--
-- Returns a thread group with the given name. Raises an error if not found.
--
local function find_thread_group(group_name)
    local group = thread_groups[group_name]
    if group == nil then
        box.error(box.error.NO_SUCH_THREAD_GROUP, group_name, 3)
    end
    return group
end

--
-- Initializes thread groups from the config.
--
-- Note that it always creates the 'tx' group with thread 0 for calling
-- the main thread and the 'all' group with all configured threads.
--
local function init_thread_groups(cfg)
    thread_groups.tx = nil
    thread_groups.all = nil
    create_thread_group('tx', 0, 0)
    local thread_id = 1
    for _, group_cfg in ipairs(cfg.groups) do
        local first_thread_id = thread_id
        local last_thread_id = thread_id + group_cfg.size - 1
        create_thread_group(group_cfg.name, first_thread_id, last_thread_id)
        thread_id = last_thread_id + 1
    end
    create_thread_group('all', 0, thread_id - 1)
end

--
-- Dispatches a callback to this thread group.
--
-- The callback is passed the target thread id as the second argument
-- (the first argument is args). It's supposed to return a net.box
-- future object.
--
-- Available options:
-- * target := all | any | N: determines whether the callback is invoked for
--   all threads of the group, just one thread picked randomly, or the thread
--   with the given id N, 1 <= N <= thread group size.
-- * nowait := true | false: whether to wait for the callback execution
--   to complete. Default is false (wait). If set to true (do not wait),
--   the callback execution result is lost and the function returns an empty
--   table immediately. This option is internal and can't be used with the
--   public API functions.
--
-- On success returns an array of future results, one for each target thread.
-- If any of the returned futures fails with an error, re-throws the last
-- error.
--
function thread_group_methods:_dispatch(cb, args, opts)
    local first_thread_id, last_thread_id
    if opts.target == nil or opts.target == 'all' then
        first_thread_id = self.first_thread_id
        last_thread_id = self.last_thread_id
    elseif opts.target == 'any' then
        local thread_id = math.random(self.first_thread_id, self.last_thread_id)
        first_thread_id, last_thread_id = thread_id, thread_id
    else
        local thread_id = self.first_thread_id + opts.target - 1
        if thread_id < self.first_thread_id or
                thread_id > self.last_thread_id then
            box.error(box.error.NO_SUCH_THREAD, opts.target, 2)
        end
        first_thread_id, last_thread_id = thread_id, thread_id
    end
    local futures = {}
    for thread_id = first_thread_id, last_thread_id do
        local future = cb(args, thread_id)
        if opts.nowait then
            future:discard()
        else
            table.insert(futures, future)
        end
    end
    local last_err
    local results = {}
    for i, fut in ipairs(futures) do
        local ret, err = fut:wait_result()
        if err == nil then
            results[i] = ret
        else
            last_err = err
        end
    end
    if last_err ~= nil then
        box.error(last_err, 2)
    end
    return results
end

--
-- Callback for thread_group:init().
--
local function thread_init_cb(args, thread_id)
    assert(threads_conn ~= nil)
    local cfg, group = unpack(args)
    local id_in_group = thread_id - group.first_thread_id + 1
    return threads_conn:call('box.internal.threads.init',
                             {cfg, group.name, id_in_group, make_conn_fd()},
                             {_thread_id = thread_id, is_async = true})
end

--
-- Initializes the subsystem in all threads of this group.
--
function thread_group_methods:init(cfg)
    assert(threads_conn ~= nil)
    return self:_dispatch(thread_init_cb, {cfg, self}, {target = 'all'})
end

--
-- Callback for thread_group:reload_priv().
--
local function thread_reload_priv_cb(args, thread_id)
    assert(threads_conn ~= nil)
    return threads_conn:call('box.internal.threads.reload_priv', args,
                             {_thread_id = thread_id, is_async = true})
end

--
-- Reloads privileges in all threads of this group.
--
-- Note, this function only triggers reload and doesn't wait for it to complete
-- so it's safe to use it in a context where yields are forbidden, for example,
-- in a trigger invoked on commit.
--
function thread_group_methods:reload_priv(priv, source)
    assert(threads_conn ~= nil)
    self:_dispatch(thread_reload_priv_cb, {priv, source},
                   {target = 'all', nowait = true})
end

--
-- Callback for thread_group:call().
--
local function thread_call_cb(args, thread_id)
    assert(threads_conn ~= nil)
    return threads_conn:call('box.internal.threads.call', args,
                             {_thread_id = thread_id, is_async = true})
end

--
-- Calls a function exported with threads.export() on this thread group.
--
-- See thread_group:_dispatch() for the description of available options.
--
function thread_group_methods:call(func_name, args, opts)
    return self:_dispatch(thread_call_cb, {func_name, args}, opts)
end

--
-- Callback for thread_group:eval().
--
local function thread_eval_cb(args, thread_id)
    assert(threads_conn ~= nil)
    return threads_conn:eval(args[1], args[2],
                             {_thread_id = thread_id, is_async = true})
end

--
-- Executes a Lua expression on this thread group.
--
-- See thread_group:_dispatch() for the description of available options.
--
function thread_group_methods:eval(expr, args, opts)
    return self:_dispatch(thread_eval_cb, {expr, args}, opts)
end

local function box_info_init()
    local box_info = {
        package = tarantool.package,
        version = tarantool.version,
        schema_version = 0,
        id = box.NULL,
        uuid = uuid.NULL,
        name = box.NULL,
        replicaset = {
            uuid = uuid.NULL,
            name = box.NULL,
        },
        cluster = {
            name = box.NULL,
        },
    }
    local box_info_call = function()
        return box_info
    end
    box.info = setmetatable({
        package = tarantool.package,
        version = tarantool.version,
    }, {
        __index = box_info,
        __call = box_info_call,
        __serialize = box_info_call,
    })
    local on_box_info_update = fiber.cond()
    threads_conn:watch('box.id', function(_k, v)
        box_info.id = v.id
        box_info.uuid = v.instance_uuid
        box_info.name = v.instance_name
        box_info.replicaset.uuid = v.replicaset_uuid
        box_info.replicaset.name = v.replicaset_name
        box_info.cluster.name = v.cluster_name
        on_box_info_update:broadcast()
    end)
    threads_conn:watch('box.schema', function(_k, v)
        box_info.schema_version = v.version
        on_box_info_update:broadcast()
    end)
    -- Wait until box.info is initialized so that code executed in application
    -- threads can read it right after box.cfg() is done. Note, we have to keep
    -- the watcher since instance, replicaset, and cluster names can be set
    -- after recovery.
    while box_info.id == box.NULL or box_info.schema_version == 0 do
        on_box_info_update:wait()
    end
end

--
-- Initialize from the main thread's snapshot and keep watching it, as compat
-- settings can change after application threads have started.
--
local function iproto_features_init()
    local features = box.iproto.protocol_features
    local is_initialized = false
    local on_update = fiber.cond()
    threads_conn:watch('internal.iproto_features', function(_k, ids)
        local enabled = {}
        for _, id in ipairs(ids) do
            enabled[id] = true
        end
        for name, id in pairs(box.iproto.feature) do
            features[name] = enabled[id]
        end
        is_initialized = true
        on_update:broadcast()
    end)
    while not is_initialized do
        on_update:wait()
    end
end

local function box_session_init()
    ---@diagnostic disable-next-line: missing-fields
    box.session = {
        user = box.internal.runtime_user,
        effective_user = box.internal.runtime_user,
    }
end

--
-- Initializes the subsystem in the current thread.
--
function box.internal.threads.init(cfg, group_name, id_in_group, conn_fd)
    assert(threads_cfg == nil)
    threads_cfg = cfg
    threads.group_name = group_name
    threads.thread_id = id_in_group
    local is_main = (group_name == 'tx')
    if not is_main then
        ffi.C.cord_set_name(string.format('%s%d', group_name, id_in_group))
    end
    threads_conn = net.from_fd(conn_fd, {
        -- We only send CALL/EVAL requests to application threads so
        -- there's no need to sync the database schema.
        fetch_schema = false,
        -- Disable graceful shutdown handling so that connections to
        -- application threads aren't closed while shutdown triggers
        -- are running.
        _disable_graceful_shutdown = true,
    })
    init_thread_groups(cfg)
    if not is_main then
        box_info_init()
        iproto_features_init()
        box_session_init()
    end
end

--
-- Reloads privileges in the current thread.
--
function box.internal.threads.reload_priv(priv, source)
    box.internal.lua_call_runtime_priv_reset(source)
    for user_name, funcs in pairs(priv) do
        for func_name, _ in pairs(funcs) do
            box.internal.lua_call_runtime_priv_grant(user_name, func_name,
                                                     source)
        end
    end
end

--
-- Propagates Lua call privileges stored in the database to all application
-- threads. Called on commit to the _priv system space.
--
local function sync_persistent_priv()
    local priv = box.internal.lua_call_persistent_priv_list()
    box.internal.threads.cfg_priv(priv, 'database')
end

--
-- Configures the threads subsystem. Called once from the main thread.
-- If called without arguments, returns the current configuration.
--
function box.internal.threads.cfg(cfg)
    if cfg == nil then
        return threads_cfg
    end
    assert(threads_cfg == nil)
    box.internal.threads.init(cfg, 'tx', 1, make_conn_fd())
    -- Initialize the subsystem in threads.
    for group_name, group in pairs(thread_groups) do
        if group_name ~= threads.group_name and group_name ~= 'all' then
            group:init(cfg)
        end
    end
    sync_persistent_priv()
    trigger.set('box.on_commit.space._priv', 'box.internal.threads',
                sync_persistent_priv)
end

--
-- Configures runtime privileges in application threads. Note that the main
-- thread is excluded (it's supposed to be configured before box.cfg).
--
function box.internal.threads.cfg_priv(priv, source)
    for group_name, group in pairs(thread_groups) do
        if group_name ~= 'tx' and group_name ~= 'all' then
            group:reload_priv(priv, source)
        end
    end
end

--
-- Calls a function exported with threads.export().
--
function box.internal.threads.call(func_name, args)
    local func = exported_functions[func_name]
    if func == nil then
        box.error(box.error.NO_SUCH_FUNCTION, func_name)
    end
    return func(unpack(args))
end

--
-- Exports a function so that it can be executed with threads.call().
--
function threads.export(func_name, func)
    utils.check_param(func_name, 'function name', 'string', 2)
    utils.check_param(func, 'function object', 'function', 2)
    if exported_functions[func_name] ~= nil then
        box.error(box.error.FUNCTION_EXISTS, func_name, 2)
    end
    exported_functions[func_name] = func
end

-- call/eval options template used with utils.check_param_table().
local CALL_EVAL_OPTS = {
    target = 'string, number',
}

--
-- Raises an error if an option passed to call/eval is unknown or has
-- an invalid type/value.
--
local function check_call_eval_opts(opts)
    utils.check_param_table(opts, CALL_EVAL_OPTS, 3)
    if type(opts.target) == 'string' and
            opts.target ~= 'all' and opts.target ~= 'any' then
        box.error(box.error.ILLEGAL_PARAMS,
                  "unexpected value for option parameter 'target': " ..
                  "got '" .. opts.target .. "', " ..
                  "expected 'any', 'all', or a number", 3)
    end
end

--
-- Calls a function on a thread group. The function must be exported with
-- threads.export() on all target threads.
--
-- On success returns an array of results, one per each target thread.
-- If the function fails on any target thread, the last error is re-thrown.
--
-- See thread_group:_dispatch() for the description of available options.
--
function threads.call(group_name, func_name, args, opts)
    args = args or {}
    opts = opts or {}
    utils.check_param(group_name, 'group name', 'string', 2)
    utils.check_param(func_name, 'function name', 'string', 2)
    utils.check_param(args, 'function arguments', 'table', 2)
    check_call_eval_opts(opts)
    return find_thread_group(group_name):call(func_name, args, opts)
end

--
-- Executes a Lua expression on a thread group.
--
-- On success returns an array of results, one per each target thread.
-- If the function fails on any target thread, the last error is re-thrown.
--
-- See thread_group:_dispatch() for the description of available options.
--
function threads.eval(group_name, expr, args, opts)
    args = args or {}
    opts = opts or {}
    utils.check_param(group_name, 'group name', 'string', 2)
    utils.check_param(expr, 'expression', 'string', 2)
    utils.check_param(args, 'expression arguments', 'table', 2)
    check_call_eval_opts(opts)
    return find_thread_group(group_name):eval(expr, args, opts)
end

--
-- Returns information about configured thread groups.
--
function threads.info()
    local info = {
        thread_id = threads.thread_id,
        group_name = threads.group_name,
        groups = {
            {name = 'tx', size = 1},
        },
    }
    for _, group_cfg in ipairs(threads_cfg and threads_cfg.groups or {}) do
        table.insert(info.groups, {
            name = group_cfg.name,
            size = group_cfg.size,
        })
    end
    return info
end

return threads
