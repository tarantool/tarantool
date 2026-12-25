local datetime = require('datetime')
local decimal = require('decimal')
local ffi = require('ffi')
local fiber = require('fiber')
local net = require('net.box')
local socket = require('socket')
local uuid = require('uuid')
local varbinary = require('varbinary')

local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')
local justrun = require('luatest.justrun')
local server = require('luatest.server')
local treegen = require('luatest.treegen')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({
        box_cfg = {
            iproto_threads = 2,
            app_threads = 4,
        },
        net_box_credentials = {user = 'admin'}
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_no_such_thread = function(cg)
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    t.assert_error_covers({
        type = 'ClientError',
        name = 'NO_SUCH_THREAD',
        thread_id = 99,
    }, conn.eval, conn, 'return true', {}, {_thread_id = 99})
    conn:close()
end

g.test_unable_to_process_in_thread = function(cg)
    local function check(func, ...)
        local args = {...}
        local opts = {}
        table.insert(args, opts)
        -- Check that the request succeeds if thread_id == 0.
        opts._thread_id = 0
        func(unpack(args))
        -- Check that the request fails if thread_id ~= 0.
        opts._thread_id = 1
        local err = {
            type = 'ClientError',
            name = 'UNABLE_TO_PROCESS_IN_THREAD',
            thread_id = 1,
        }
        t.assert_error_covers(err, func, unpack(args))
        -- Check the asynchronous request path.
        opts.is_async = true
        local fut = func(unpack(args))
        t.assert_error_covers(err, function()
            local ok, err = fut:wait_result()
            if not ok then
                error(err)
            end
        end)
    end
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    t.assert(conn:ping())
    t.assert(conn:ping({_thread_id = 0}))
    t.assert_not(conn:ping({_thread_id = 1}))
    check(conn.watch_once, conn, 'foo')
    check(function(opts) return conn:prepare('select true', {}, nil, opts) end)
    check(function(opts) return conn:execute('select true', {}, nil, opts) end)
    local stream = conn:new_stream()
    check(stream.begin, stream, {})
    check(stream.commit, stream, {})
    check(stream.rollback, stream)
    local space = conn.space._schema
    check(space.select, space, {})
    check(space.insert, space, {'foo', 'bar'})
    check(space.replace, space, {'foo', 'buzz'})
    check(space.update, space, {'foo'}, {{'=', 2, 'fuzz'}})
    check(space.upsert, space, {'foo'}, {{'=', 2, 'fuss'}})
    check(space.delete, space, {'foo'})
    conn:close()
end

g.test_call_eval = function(cg)
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    -- Call a box function in the main thread.
    t.assert_equals(conn:call('box.ctl.is_recovery_finished',
                              {}, {_thread_id = 0}), true)
    -- Check that the box function is unavailable in an application thread.
    local err = {
        type = 'ClientError',
        name = 'NO_SUCH_PROC',
        func = 'box.ctl.is_recovery_finished',
    }
    t.assert_error_covers(err, conn.call, conn, 'box.ctl.is_recovery_finished',
                          {}, {_thread_id = 1})
    -- Register a function in an application thread.
    conn:eval([[rawset(_G, 'test_func', function() return 42 end)]], {},
              {_thread_id = 1})
    -- Check that it's available in this thread, but not in other threads.
    t.assert_equals(conn:call('test_func', {}, {_thread_id = 1}), 42)
    err.func = 'test_func'
    t.assert_error_covers(err, conn.call, conn, 'test_func', {},
                          {_thread_id = 0})
    t.assert_error_covers(err, conn.call, conn, 'test_func', {},
                          {_thread_id = 2})
    -- Clear the function and check that it's no longer available.
    conn:eval([[rawset(_G, 'test_func', nil)]], {},
              {_thread_id = 1})
    t.assert_error_covers(err, conn.call, conn, 'test_func', {},
                          {_thread_id = 1})
    conn:close()
end

g.after_test('test_call_eval_access', function(cg)
    cg.server:exec(function()
        box.schema.user.drop('client', {if_exists = true})
    end)
    cg.server:exec(function()
        rawset(_G, 'test_func_1', nil)
        rawset(_G, 'test_func_2', nil)
        box.internal.lua_call_runtime_priv_reset()
    end, {}, {_thread_id = 1})
end)

g.test_call_eval_access = function(cg)
    cg.server:exec(function()
        box.schema.user.create('client', {password = 'secret'})
    end)
    cg.server:exec(function()
        box.internal.lua_call_runtime_priv_grant('client', 'test_func_1')
    end, {}, {_thread_id = 1})
    cg.server:exec(function()
        rawset(_G, 'test_func_1', function() return 1 end)
        rawset(_G, 'test_func_2', function() return 2 end)
    end, {}, {_thread_id = 1})
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    t.assert_equals(conn:call('test_func_1', {}, {_thread_id = 1}), 1)
    t.assert_equals(conn:call('test_func_2', {}, {_thread_id = 1}), 2)
    t.assert_equals(conn:eval([[return 123]], {}, {_thread_id = 1}), 123)
    conn:close()
    conn = net.connect(cg.server.net_box_uri,
                       {user = 'client', password = 'secret'})
    t.assert_equals(conn:call('test_func_1', {}, {_thread_id = 1}), 1)
    t.assert_error_covers({
            type = 'AccessDeniedError',
            access_type = 'Execute',
            object_type = 'function',
            object_name = 'test_func_2',
            user = 'client'
    }, conn.call, conn, 'test_func_2', {}, {_thread_id = 1})
    t.assert_error_covers({
            type = 'AccessDeniedError',
            access_type = 'Execute',
            object_type = 'universe',
            object_name = '',
            user = 'client'
    }, conn.eval, conn, [[return 123]], {}, {_thread_id = 1})
    conn:close()
end

g.test_builtin_types_serialization = function(cg)
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    -- Check basic types.
    local function check(obj)
        local ret_obj = conn:eval([[return ...]], {obj}, {_thread_id = 1})
        t.assert_is(type(ret_obj), type(obj))
        if type(ret_obj) == 'cdata' then
            t.assert_is(ffi.typeof(ret_obj), ffi.typeof(obj))
        end
        t.assert_equals(ret_obj, obj)
    end
    check('foo')
    check(123)
    check(123456789123456789ULL)
    check(-123456789123456789LL)
    check(datetime.new())
    check(datetime.interval.new())
    check(decimal.new(123))
    check(uuid.new())
    check(varbinary.new('foo'))
    check(box.tuple.new({1, 2, 3}))
    -- Check errors.
    local err = box.error.new({
        type = 'CustomType',
        name = 'MyError',
        message = 'foobar',
    })
    local ret_err = conn:eval([[return ...]], {err}, {_thread_id = 1})
    box.error.is(err)
    t.assert_equals(ret_err:unpack(), err:unpack())
    t.assert_error_covers(err:unpack(), conn.eval, conn, [[error(...)]], {err},
                          {_thread_id = 1})
    -- Check formatted tuples.
    local format1 = box.tuple.format.new({
        {'a', 'unsigned'}, {'b', 'unsigned'}, {'c', 'unsigned'}})
    local format2 = box.tuple.format.new({
        {'x', 'string'}, {'y', 'string'},
    })
    local tuple1 = box.tuple.new({10, 20, 30}, {format = format1})
    local tuple2 = box.tuple.new({'foo', 'bar'}, {format = format2})
    local ret_tuple1, ret_tuple2 = conn:eval([[return ...]], {tuple1, tuple2},
                                             {_thread_id = 1})
    t.assert(box.tuple.is(ret_tuple1))
    t.assert(box.tuple.is(ret_tuple2))
    t.assert_equals(ret_tuple1:tomap(), tuple1:tomap())
    t.assert_equals(ret_tuple2:tomap(), tuple2:tomap())
    conn:close()
end

g.test_call_ret_tuple_extension_unset = function(cg)
    t.tarantool.skip_if_not_debug()
    box.error.injection.set('ERRINJ_NETBOX_FLIP_FEATURE',
                            box.iproto.feature.call_ret_tuple_extension)
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    local tuple = conn:eval([[
        local format = box.tuple.format.new({
            {'a', 'unsigned'}, {'b', 'unsigned'},
        })
        return box.tuple.new({10, 20}, {format = format})
    ]], {}, {_thread_id = 1})
    t.assert_type(tuple, 'table')
    t.assert_equals(tuple, {10, 20})
    conn:close()
end

g.after_test('test_call_ret_tuple_extension_unset', function()
    box.error.injection.set('ERRINJ_NETBOX_FLIP_FEATURE', -1)
end)

g.test_os_exit_disabled = function(cg)
    t.assert_error_msg_contains(
        'Only main thread may call os.exit()',
        cg.server.eval, cg.server, [[os.exit()]], {}, {_thread_id = 1})
end

g.test_builtin_modules = function(cg)
    local function eval(expr, args)
        return cg.server:eval(expr, args or {}, {_thread_id = 1})
    end
    local function check_module(module)
        local type_ = eval([[
            local module = ...
            return type(require(module))]], {module})
        t.assert_equals(type_, 'table')
    end
    local function check_module_func(module, func)
        local type_ = eval([[
            local module, func = ...
            return type(require(module)[func])
        ]], {module, func})
        t.assert_equals(type_, 'function')
    end
    check_module('strict')
    check_module('debug')
    check_module_func('debug', 'sourcefile')
    check_module_func('debug', 'sourcedir')
    check_module('tarantool')
    check_module('log')
    check_module('fiber')
    check_module_func('fiber', 'cond')
    check_module_func('fiber', 'channel')
    check_module('buffer')
    check_module('fun')
    check_module('table')
    check_module_func('table', 'copy')
    check_module_func('table', 'deepcopy')
    check_module_func('table', 'equals')
    check_module('string')
    check_module_func('string', 'split')
    check_module_func('string', 'ljust')
    check_module_func('string', 'rjust')
    check_module_func('string', 'center')
    check_module_func('string', 'startswith')
    check_module_func('string', 'endswith')
    check_module_func('string', 'hex')
    check_module_func('string', 'fromhex')
    check_module_func('string', 'strip')
    check_module_func('string', 'lstrip')
    check_module_func('string', 'rstrip')
    check_module('errno')
    check_module('fio')
    check_module('socket')
    check_module('version')
    check_module('clock')
    check_module('iconv')
    check_module('crypto')
    check_module('utf8')
    check_module('digest')
    check_module('uri')
    check_module('uuid')
    check_module('decimal')
    check_module('varbinary')
    check_module('timezones')
    check_module('datetime')
    check_module('pickle')
    check_module('msgpack')
    check_module('msgpackffi')
    check_module('yaml')
    check_module('json')
    check_module('key_def')
    check_module('merger')
    check_module('http.client')
    check_module('checks')
    check_module('metrics')
    t.assert_covers(eval([[
        local e = box.error.new({type = 'MyError', name = 'FooBar'})
        return e:unpack()
    ]]), {type = 'MyError', name = 'FooBar'})
    t.assert_items_equals(eval([[
        local keys = {}
        for k in pairs(box.iproto) do
            table.insert(keys, k)
        end
        return keys
    ]]), {
        'GREETING_PROTOCOL_LEN_MAX',
        'GREETING_SALT_LEN_MAX',
        'GREETING_SIZE',
        'ballot_key',
        'decode_greeting',
        'decode_packet',
        'encode_greeting',
        'encode_packet',
        'export',
        'feature',
        'flag',
        'internal',
        'key',
        'metadata_key',
        'protocol_features',
        'protocol_version',
        'raft_key',
        'type',
        'unexport',
    })
    t.assert_items_equals(eval([[
        local keys = {}
        for k in pairs(box.iproto.internal) do
            table.insert(keys, k)
        end
        return keys
    ]]), {
        'register_func',
        'unregister_func',
    })
end

g.test_lua_alloc = function(cg)
    t.assert_error_covers({
        message = 'not enough memory',
    }, cg.server.eval, cg.server, [[
        require('internal.alloc').setlimit(32 * 1024 * 1024)
        string.rep('x', 16 * 1024 * 1024) -- fail
    ]], {}, {_thread_id = 3})
    local limit = cg.server:eval([[
        string.rep('x', 16 * 1024 * 1024) -- ok
        collectgarbage('collect')
        return require('internal.alloc').getlimit()
    ]], {}, {_thread_id = 4})
    t.assert_equals(limit, 2 * 1024 * 1024 * 1024)
    cg.server:eval([[
        require('internal.alloc').setlimit(...)
        string.rep('x', 16 * 1024 * 1024) -- ok
        collectgarbage('collect')
    ]], {limit}, {_thread_id = 3})
end

g.test_buffer = function(cg)
    t.assert_equals(cg.server:eval([[
        local ffi = require('ffi')
        local buffer = require('buffer')
        local ibuf = buffer.internal.cord_ibuf_take()
        local data = ibuf:alloc(5)
        ffi.copy(data, ffi.cast('const char *', 'abcdefghi'), ibuf:size())
        local str = ffi.string(ibuf.rpos, ibuf:size())
        return str
    ]], {}, {_thread_id = 1}), 'abcde')
end

g.test_fiber = function(cg)
    -- fiber.sleep
    t.assert_equals(cg.server:eval([[
        require('fiber').sleep(0.1)
        return ...
    ]], {'foobar'}, {_thread_id = 1}), 'foobar')

    -- fiber.slice
    local max_slice = cg.server:eval([[
        return require('fiber').self():info().max_slice
    ]], {}, {_thread_id = 1})
    t.assert_error_covers({
        message = 'fiber slice is exceeded',
    }, cg.server.eval, cg.server, [[
        local fiber = require('fiber')
        fiber.set_max_slice(0.001)
        for i = 1, 10 * 1000 * 1000 do
            fiber.check_slice()
        end
    ]], {}, {_thread_id = 1})
    t.assert_equals(cg.server:eval([[
        return require('fiber').self():info().max_slice
    ]], {}, {_thread_id = 2}), max_slice)
    cg.server:eval([[
        local max_slice = ...
        if max_slice == nil then
            max_slice = 100 * 365 * 86400 -- TIMEOUT_INFINITY
        end
        require('fiber').set_max_slice(max_slice)
    ]], {max_slice}, {_thread_id = 1})

    -- fiber.top
    t.assert_covers(cg.server:eval([[
        local fiber = require('fiber')
        fiber.top_enable()
        return fiber.top()
    ]], {}, {_thread_id = 1}), {cpu = {['1/sched'] = {time = 0}}})
    t.assert_error_covers({
        message = 'fiber.top() is disabled. ' ..
                  'Enable it with fiber.top_enable() first',
    }, cg.server.eval, cg.server, [[
        require('fiber').top()
    ]], {}, {_thread_id = 2})
    cg.server:eval([[
        require('fiber').top_disable()
    ]], {max_slice}, {_thread_id = 1})
end

g.test_log = function(cg)
    local function eval(expr, args)
        return cg.server:eval(expr, args or {}, {_thread_id = 1})
    end
    local function check_func(func, exists)
        t.assert_equals(eval([[return type(require('log')[...])]], {func}),
                        exists and 'function' or 'nil')
    end

    -- Check that logging functions are available.
    check_func('new', true)
    check_func('debug', true)
    check_func('verbose', true)
    check_func('info', true)
    check_func('warn', true)
    check_func('error', true)

    -- Check that configuration/management functions are unavailable.
    check_func('rotate', false)
    check_func('pid', false)
    check_func('level', false)
    check_func('log_format', false)
    check_func('cfg', false)
    check_func('box_api', false)

    -- Check that logging works and the thread name is logged.
    eval([[require('log').info('fuzzbuzz')]])
    t.assert_str_contains(cg.server:grep_log('.*fuzzbuzz.*'),
                          'app1/%d+/pool', true)

    -- Check that log levels are propagated.
    local old_level = cg.server:exec(function()
        local log = require('log')
        local old_level = log.cfg.level
        require('log').cfg({
            level = 'verbose',
            modules = {
                test1 = 'debug',
                test2 = 'info',
            },
        })
        return old_level
    end)

    eval([[
        local log = require('log')
        local log1 = require('log').new('test1')
        local log2 = require('log').new('test2')
        local log3 = require('log').new('test3')
        log.debug('foobar1')
        log.verbose('foobar2')
        log1.debug('foobar3')
        log2.verbose('foobar4')
        log2.info('foobar5')
        log3.debug('foobar6')
        log3.verbose('foobar7')
    ]])

    t.assert_not(cg.server:grep_log('foobar1'))
    t.assert(cg.server:grep_log('foobar2'))
    t.assert(cg.server:grep_log('foobar3'))
    t.assert_not(cg.server:grep_log('foobar4'))
    t.assert(cg.server:grep_log('foobar5'))
    t.assert_not(cg.server:grep_log('foobar6'))
    t.assert(cg.server:grep_log('foobar7'))

    cg.server:exec(function(old_level)
        require('log').cfg({
            level = old_level,
            modules = {},
        })
    end, {old_level})

    -- Check that log format is propagated.
    cg.server:exec(function()
        local log = require('log')
        t.assert_equals(log.cfg.format, 'plain')
        log.log_format('json')
    end)

    eval([[require('log').info('foobarbuzz')]])
    t.assert_str_contains(cg.server:grep_log('.*foobarbuzz.*'),
                          [["file": "eval"]])

    cg.server:exec(function()
        local log = require('log')
        log.log_format('plain')
    end)
end

g.test_fio = function(cg)
    cg.server:eval([[
        local fio = require('fio')
        fio.mkdir('test_fio')
        local fh = fio.open('test_fio/file', {'O_CREAT', 'O_WRONLY'})
        fh:write('foobar')
        fh:close()
        fh = fio.open('test_fio/file', {'O_RDONLY'})
        assert(fh:read() == 'foobar')
        fh:close()
        fio.unlink('test_fio/file')
        fio.rmdir('test_fio')
    ]], {}, {_thread_id = 1})
end

g.test_socket = function(cg)
    local addr = cg.server:eval([[
        local socket = require('socket')
        local server = socket.tcp_server('127.0.0.1', 0, {
            handler = function(s)
                s:write('hello')
                s:close()
            end,
        })
        rawset(_G, 'test_server', server)
        return server:name()
    ]], {}, {_thread_id = 1})
    local s = socket.tcp_connect(addr.host, addr.port)
    t.assert_is_not(s, nil)
    t.assert_equals(s:read(10, 0.1), 'hello')
    s:close()
    cg.server:eval([[
        local server = rawget(_G, 'test_server')
        rawset(_G, 'test_server', nil)
        server:close()
    ]], {}, {_thread_id = 1})
end

g.test_tuple = function(cg)
    local function eval(expr, args)
        return cg.server:eval(expr, args or {}, {_thread_id = 1})
    end
    -- Creating and updating a tuple.
    t.assert_equals(eval([[
        local tuple = box.tuple.new({1, 1, 1})
        return tuple:update({{'+', 2, 1}, {'+', 3, 2}})
    ]]), {1, 2, 3})
    -- Addressing tuple fields by name.
    t.assert_equals(eval([[
        local format = box.tuple.format.new({
            {'x', 'unsigned'}, {'y', 'string'},
        })
        local tuple = box.tuple.new({1, 'foo'}, {format = format})
        return tuple:update({
            {'=', 'x', tuple.x * 1000},
            {':', 'y', -1, 0, 'bar'},
        })
    ]]), {1000, 'foobar'})
    -- Validating a tuple against a format.
    t.assert_error_covers({
        type = 'ClientError',
        name = 'FIELD_TYPE',
        expected = 'unsigned',
        actual = 'integer',
    }, eval, [[
        local format = box.tuple.format.new({
            {'a', 'unsigned'}, {'b', 'string'},
        })
        return box.tuple.new({-1, 'foo'}, {format = format})
    ]])
    -- Check errors raised on an attempt to refer to a global schema object
    -- while creating a tuple format.
    for _, v in ipairs({
        {
            {{'x', 'string', collation = 'unicode'}},
            "format[1]: collation was not found by name 'unicode'",
        },
        {
            {{'x', 'string', default_func = 'test'}},
            "format[1]: field default function was not found by name 'test'",
        },
        {
            {{'x', 'string', constraint = 'test'}},
            "format[1]: constraint function was not found by name 'test'",
        },
        {
            {{'x', 'string', foreign_key = {space = 'test', field = 'y'}}},
            "format[1]: foreign key: space test was not found",
        },
    }) do
        local format, err = unpack(v)
        t.assert_error_covers({
            type = 'IllegalParams',
            message = err,
        }, eval, [[box.tuple.format.new(...)]], {format})
    end
end

g.test_key_def = function(cg)
    local function eval(expr, args)
        return cg.server:eval(expr, args or {}, {_thread_id = 1})
    end
    t.assert_equals(eval([[
        local key_def_lib = require('key_def')
        local key_def = key_def_lib.new({
            {fieldno = 1, type = 'string', collation = 'unicode_ci'},
            {fieldno = 3, type = 'unsigned'},
        })
        return key_def:compare(
            box.tuple.new({'FOO', 10, 20}),
            box.tuple.new({'foo', 10, 30})
        )
    ]]), -1)
    t.assert_equals(eval([[
        local merger_lib = require('merger')
        local key_def_lib = require('key_def')
        local key_def = key_def_lib.new({
            {fieldno = 1, type = 'unsigned'},
            {fieldno = 2, type = 'unsigned'},
        })
        local merger = merger_lib.new(key_def, {
            merger_lib.new_source_fromtable({
                {1, 10}, {1, 30}, {1, 50},
                {2, 10}, {2, 30}, {2, 50},
            }),
            merger_lib.new_source_fromtable({
                {1, 20}, {1, 40}, {2, 20}, {2, 40},
            }),
        })
        return merger:select()
    ]]), {
        {1, 10}, {1, 20}, {1, 30}, {1, 40}, {1, 50},
        {2, 10}, {2, 20}, {2, 30}, {2, 40}, {2, 50},
    })
end

g.test_net_box = function(cg)
    local connect_args = {cg.server.net_box_uri, cg.server.net_box_credentials}
    cg.server:eval([[
        local conn = require('net.box').connect(...)
        conn:eval("box.schema.space.create('test')")
        conn:eval("box.space.test:create_index('primary')")
        conn:reload_schema()
        conn.space.test:insert({1, 'a'})
        conn.space.test:insert({2, 'b'})
        conn.space.test:insert({3, 'c'})
        conn:close()
    ]], connect_args, {_thread_id = 1})
    t.assert_equals(cg.server:eval([[
        local conn = require('net.box').connect(...)
        local ret = conn.space.test:select({}, {iterator = 'le'})
        conn:close()
        return ret
    ]], connect_args, {_thread_id = 2}), {
        {3, 'c'}, {2, 'b'}, {1, 'a'},
    })
end

g.after_test('test_net_box', function(cg)
    cg.server:exec(function()
        if box.space.test ~= nil then
            box.space.test:drop()
        end
    end)
end)

g.test_net_box_self_unsupported = function(cg)
    cg.server:exec(function()
        local net_box_self = require('net.box').self
        t.assert_type(net_box_self, 'table')
        local err = {
            type = 'ClientError',
            name = 'UNSUPPORTED',
            message = 'application thread does not support net.box.self',
        }
        t.assert_equals(net_box_self.space, {})
        t.assert_error_covers(err, net_box_self.call, net_box_self)
        t.assert_error_covers(err, net_box_self.eval, net_box_self)
    end, {}, {_thread_id = 1})
end

g.test_net_replicaset = function()
    local config = cbuilder:new()
        :set_global_option('credentials.users.admin.password', 'secret')
        :set_global_option('credentials.users.storage.roles', {'super'})
        :set_global_option('credentials.users.storage.password', 'secret')
        :set_global_option('iproto.advertise.sharding.login', 'storage')
        :use_replicaset('storage')
        :set_replicaset_option('replication.failover', 'manual')
        :set_replicaset_option('leader', 'storage_a')
        :add_instance('storage_a', {})
        :add_instance('storage_b', {})
        :use_replicaset('router')
        :add_instance('router', {})
        :set_instance_option('router', 'threads.groups', {
            {name = 'test', size = 1},
        })
        :config()
    local cluster = cluster:new(config, {
        net_box_credentials = {user = 'admin', password = 'secret'},
    })
    cluster:start()
    local connect_cfg = cluster.router:exec(function()
        local net_replicaset = require('internal.net.replicaset')
        return net_replicaset.get_connect_cfg('storage')
    end)
    cluster.router:exec(function(connect_cfg)
        local net_replicaset = require('internal.net.replicaset')
        local err = 'config is available only in main thread'
        t.assert_error_msg_equals(err, net_replicaset.get_connect_cfg,
                                  'storage')
        t.assert_error_msg_equals(err, net_replicaset.connect,
                                  'storage')
        local conn = net_replicaset.connect(connect_cfg)
        local info = conn:call_leader('box.info')
        t.assert_covers(info, {ro = false, name = 'storage_a'})
        conn:close()
    end, {connect_cfg}, {_thread_id = 1})
end

g.test_luatest_exec = function(cg)
    cg.server:exec(function()
        t.assert(true)
    end, {}, {_thread_id = 1})
end

g.test_checks = function(cg)
    cg.server:exec(function()
        local checks = require('checks')
        local function test_func(arg1, arg2)
            checks('string', 'tuple')
            return {arg1, arg2}
        end
        t.assert_error_msg_contains(
            'bad argument #1', test_func, 10, 20)
        t.assert_error_msg_contains(
            'bad argument #2', test_func, 'foo', 20)
        t.assert_equals(test_func('foo', box.tuple.new({1, 2, 3})),
                        {'foo', box.tuple.new({1, 2, 3})})
    end, {}, {_thread_id = 1})
end

g.test_metrics = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        metrics.gauge('test_metric'):set(123, {test_label = 'foo'})
        t.assert_covers(metrics.collect(), {
            {
                metric_name = 'test_metric',
                label_pairs = {test_label = 'foo'},
                value = 123,
            },
        })
    end, {}, {_thread_id = 1})
end

g.test_trigger = function(cg)
    cg.server:exec(function()
        local trigger = require('trigger')
        t.assert_equals(trigger.info('test.event'), {})
        local data = {}
        local function f1(val) data.t1 = val end
        local function f2(val) data.t2 = val end
        trigger.set('test.event', 't1', f1)
        trigger.set('test.event', 't2', f2)
        t.assert_equals(trigger.info('test.event'), {
            ['test.event'] = {{'t2', f2}, {'t1', f1}},
        })
        trigger.call('test.event', 1)
        t.assert_equals(data, {t1 = 1, t2 = 1})
        trigger.del('test.event', 't2')
        t.assert_equals(trigger.info('test.event'), {
            ['test.event'] = {{'t1', f1}},
        })
        trigger.call('test.event', 2)
        t.assert_equals(data, {t1 = 2, t2 = 1})
        trigger.del('test.event', 't1')
        trigger.call('test.event', 3)
        t.assert_equals(data, {t1 = 2, t2 = 1})
        t.assert_equals(trigger.info('test.event'), {})
    end)
end

g.test_fiber_cond_exit = function()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'test.lua', [=[
        local threads = require('threads')
        box.cfg{app_threads = 1, log_level = 'warn'}
        threads.eval('app', [[
            local fiber = require('fiber')
            local cond = fiber.cond()
            fiber.create(cond.wait, cond)
        ]])
        os.exit(0)
    ]=])
    local res = justrun.tarantool(dir, {}, {'test.lua'},
                                  {stderr = true, nojson = true})
    t.assert_covers(res, {exit_code = 0, stderr = ''})
end

g.test_recovery_point_manager = function(cg)
    cg.server:exec(function()
        local rp = box.backup.recovery_point
        t.assert_type(rp.manager_create, 'function')
        -- config is unavailable in an application thread.
        t.assert_equals(pcall(require, 'config'), false)

        local created = {}
        local backend = {new = function()
            return setmetatable({}, {__index = {
                create_point = function(_, opts)
                    table.insert(created, opts.label)
                    return {label = opts.label}
                end,
            }})
        end}
        local m = rp.manager_create('thr', {
            backend = backend, backend_cfg = {}, create_interval = 0.01,
        })
        t.assert_is(rp.managers['thr'], m)
        -- No config -> no alerts namespace, but the manager still runs.
        t.assert_equals(m.alert_namespace, nil)

        -- The loop creates points.
        t.helpers.retrying({timeout = 10}, function()
            t.assert_ge(#created, 2)
        end)
        for _, label in ipairs(created) do
            local uuid = '%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-' ..
                         '%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x'
            t.assert_str_matches(label, uuid .. '%.thr%.' .. uuid)
        end

        m:drop()
        t.assert_equals(rp.managers['thr'], nil)
    end, {}, {_thread_id = 1})
end

g.test_concurrent_access_denial = function(cg)
    local conn = net.connect(cg.server.net_box_uri)
    local fibers = {}
    for _ = 1, 10 do
        local f = fiber.new(function()
            for _ = 1, 100 do
                t.assert_error_covers({
                    type = 'AccessDeniedError',
                    access_type = 'Execute',
                    object_type = 'function',
                    object_name = 'tonumber',
                    user = 'guest',
                }, conn.call, conn, 'tonumber', {'123'}, {
                    _thread_id = math.random(4),
                })
                t.assert_error_covers({
                    type = 'AccessDeniedError',
                    access_type = 'Execute',
                    object_type = 'universe',
                    object_name = '',
                    user = 'guest',
                }, conn.eval, conn, [[return 123]], {}, {
                    _thread_id = math.random(4),
                })
            end
        end)
        f:set_joinable(true)
        table.insert(fibers, f)
    end
    for _, f in ipairs(fibers) do
        t.assert_equals({f:join(10)}, {true})
    end
    conn:close()
end

g.before_test('test_net_box_conn_gc_at_exit', function(cg)
    cg.server2 = server:new({
        box_cfg = {app_threads = 1},
        net_box_credentials = {user = 'admin'},
    })
    cg.server2:start()
end)

g.test_net_box_conn_gc_at_exit = function(cg)
    cg.server2:exec(function(uri)
        local conn = require('net.box').connect(uri)
        t.assert(conn:ping())
        rawset(_G, 'test_conn', conn)
    end, {cg.server.net_box_uri}, {_thread_id = 1})
    cg.server2:stop()
end

g.after_test('test_net_box_conn_gc_at_exit', function(cg)
    cg.server2:drop()
    cg.server2 = nil
end)

g.test_utf8 = function(cg)
    cg.server:exec(function()
        local utf8 = require('utf8')
        t.assert_equals(utf8.upper('aBc'), 'ABC')
        t.assert_equals(utf8.lower('AbC'), 'abc')
        t.assert(utf8.islower('a'))
        t.assert_not(utf8.islower('A'))
        t.assert(utf8.isupper('A'))
        t.assert_not(utf8.isupper('a'))
        t.assert(utf8.isdigit('9'))
        t.assert_not(utf8.isdigit('b'))
        t.assert(utf8.isalpha('c'))
        t.assert_not(utf8.isalpha('0'))
        t.assert_equals(utf8.cmp('abC', 'abc'), 1)
        t.assert_equals(utf8.cmp('aBc', 'aBc'), 0)
        t.assert_equals(utf8.casecmp('ABC', 'abd'), -1)
        t.assert_equals(utf8.casecmp('aBc', 'AbC'), 0)
    end, {}, {_thread_id = 1})
end

g.after_test('test_box_session_user', function(cg)
    cg.server:exec(function()
        box.schema.user.drop('client', {if_exists = true})
    end)
    cg.server:exec(function()
        box.internal.lua_call_runtime_priv_reset()
        rawset(_G, 'background_user', nil)
        rawset(_G, 'set_background_user', nil)
    end, {}, {_thread_id = 1})
end)

g.test_box_session_user = function(cg)
    cg.server:exec(function()
        box.schema.user.create('client', {password = 'secret'})
    end)
    cg.server:exec(function()
        rawset(_G, 'set_background_user', function()
            local fiber = require('fiber')
            fiber.new(function()
                fiber.sleep(0.1)
                rawset(_G, 'background_user', box.session.user())
            end)
        end)
        box.internal.lua_call_runtime_priv_grant(
            'guest', 'set_background_user')
        box.internal.lua_call_runtime_priv_grant(
            'guest', 'box.session.user')
        box.internal.lua_call_runtime_priv_grant(
            'guest', 'box.session.effective_user')
        box.internal.lua_call_runtime_priv_grant(
            'client', 'box.session.user')
        box.internal.lua_call_runtime_priv_grant(
            'client', 'box.session.effective_user')
    end, {}, {_thread_id = 1})
    local conn = cg.server.net_box
    local conn1 = net.connect(cg.server.net_box_uri)
    local conn2 = net.connect(cg.server.net_box_uri,
                              {user = 'client', password = 'secret'})
    t.assert_equals(conn:call('box.session.user', {},
                    {_thread_id = 1}), 'admin')
    t.assert_equals(conn:call('box.session.effective_user', {},
                    {_thread_id = 1}), 'admin')
    t.assert_equals(conn1:call('box.session.user', {},
                    {_thread_id = 1}), 'guest')
    t.assert_equals(conn1:call('box.session.effective_user', {},
                    {_thread_id = 1}), 'guest')
    t.assert_equals(conn2:call('box.session.user', {},
                    {_thread_id = 1}), 'client')
    t.assert_equals(conn2:call('box.session.effective_user', {},
                    {_thread_id = 1}), 'client')
    conn1:call('set_background_user', {}, {_thread_id = 1})
    cg.server:exec(function()
        t.helpers.retrying({}, function()
            t.assert_equals(rawget(_G, 'background_user'), 'admin')
        end)
    end, {}, {_thread_id = 1})
    conn1:close()
    conn2:close()
end

g.before_test('test_fiber_new_in_gc', function(cg)
    cg.server2 = server:new({
        box_cfg = {app_threads = 1},
        net_box_credentials = {user = 'admin'},
    })
    cg.server2:start()
end)

g.test_fiber_new_in_gc = function(cg)
    cg.server2:exec(function()
        local ffi = require('ffi')
        local fiber = require('fiber')
        local log = require('log')
        rawset(_G, 'test_gc', ffi.gc(ffi.new('char[1]'), function()
            log.info('test_gc_start')
            fiber.new(log.info, 'test_gc_stop')
        end))
    end, {}, {_thread_id = 1})
    cg.server2:stop()
    t.assert(cg.server2:grep_log('test_gc_start'))
    t.assert_not(cg.server2:grep_log('test_gc_stop'))
end

g.after_test('test_fiber_new_in_gc', function(cg)
    cg.server2:drop()
    cg.server2 = nil
end)

g.test_thread_id_in_stream = function(cg)
    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    local stream = conn:new_stream()
    local futures = {}
    for i = 1, 4 do
        local f = stream:eval([[return require('threads').thread_id]], {},
                              {is_async = true, _thread_id = i})
        table.insert(futures, f)
    end
    for i = 1, 4 do
        local f = futures[i]
        t.assert_equals({f:wait_result(5)}, {{i}})
    end
    conn:close()
end
