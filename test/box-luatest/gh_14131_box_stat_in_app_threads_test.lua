local net = require('net.box')
local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({
        box_cfg = {app_threads = 2},
        net_box_credentials = {user = 'admin'},
    })
    cg.server:start()
    cg.server:exec(function()
        rawset(_G, 'test_func', function() end)
    end)
    for thread_id = 1, 2 do
        cg.server:exec(function()
            rawset(_G, 'test_func', function() end)
        end, {}, {_thread_id = thread_id})
    end
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_box_stat = function(cg)
    local function get_stat(thread_id)
        return cg.server:exec(function()
            local stat = box.stat()
            stat.ALL = {
                CALL = box.stat.CALL,
                EVAL = box.stat.EVAL,
                ERROR = box.stat.ERROR,
            }
            return stat
        end, {}, {_thread_id = thread_id})
    end

    t.assert_equals(cg.server:exec(function()
        return box.stat.SELECT
    end, {}, {_thread_id = 1}), nil)
    t.assert_equals(cg.server:exec(function()
        return box.stat.vinyl
    end, {}, {_thread_id = 1}), nil)

    local stat1 = get_stat(1)
    t.assert_equals(stat1.ALL.CALL, stat1.CALL)
    t.assert_equals(stat1.ALL.EVAL, stat1.EVAL)
    t.assert_equals(stat1.ALL.ERROR, stat1.ERROR)
    stat1.ALL = nil
    local keys = {}
    for k in pairs(stat1) do
        table.insert(keys, k)
    end
    t.assert_items_equals(keys, {'CALL', 'EVAL', 'ERROR'})

    local stat2 = get_stat(2)
    local stat0 = get_stat(0)
    t.assert_not_equals(stat0.SELECT, nil)

    local conn = net.connect(cg.server.net_box_uri,
                             cg.server.net_box_credentials)
    local opts = {_thread_id = 1}
    conn:call('test_func', {}, opts)
    conn:call('test_func', {}, opts)
    conn:call('test_func', {}, opts)
    conn:eval('return', {}, opts)
    conn:eval('return', {}, opts)
    t.assert_error(conn.call, conn, 'no_such_func', {}, opts)
    conn:close()

    local new_stat1 = get_stat(1)
    -- An extra EVAL is done by get_stat().
    t.assert_equals(new_stat1.CALL.total, stat1.CALL.total + 4)
    t.assert_equals(new_stat1.EVAL.total, stat1.EVAL.total + 3)
    t.assert_gt(new_stat1.ERROR.total, stat1.ERROR.total)

    local new_stat2 = get_stat(2)
    t.assert_equals(new_stat2.CALL.total, stat2.CALL.total)
    t.assert_equals(new_stat2.EVAL.total, stat2.EVAL.total + 1)
    t.assert_equals(new_stat2.ERROR.total, stat2.ERROR.total)

    local new_stat0 = get_stat(0)
    t.assert_equals(new_stat0.CALL.total, stat0.CALL.total)
    t.assert_equals(new_stat0.EVAL.total, stat0.EVAL.total + 1)
    t.assert_equals(new_stat0.ERROR.total, stat0.ERROR.total)

    t.helpers.retrying({}, function()
        t.assert_gt(get_stat(1).CALL.rps, 0)
    end)
end

g.test_box_stat_funcs = function(cg)
    cg.server:exec(function()
        for _, k in ipairs({'vinyl', 'memtx', 'net', 'sql', 'reset'}) do
            t.assert_is_not(box.stat[k], nil)
        end
    end)
    cg.server:exec(function()
        for _, k in ipairs({'vinyl', 'memtx', 'net', 'sql'}) do
            t.assert_is(box.stat[k], nil)
        end
        t.assert_type(box.stat.reset, 'function')
    end, {}, {_thread_id = 1})
end

g.test_error_is_counted_in_its_thread = function(cg)
    local function get_errors(thread_id)
        return cg.server:exec(function()
            return box.stat.ERROR.total
        end, {}, {_thread_id = thread_id})
    end
    local errors0 = get_errors(0)
    local errors2 = get_errors(2)
    local errors1 = get_errors(1)
    -- Raises AccessDeniedError in application thread 1.
    local conn = net.connect(cg.server.net_box_uri)
    t.assert_error_covers({type = 'AccessDeniedError'},
                          conn.call, conn, 'test_func', {}, {_thread_id = 1})
    conn:close()
    t.assert_equals(get_errors(1), errors1 + 1)
    t.assert_equals(get_errors(0), errors0)
    t.assert_equals(get_errors(2), errors2)
end

g.test_box_stat_reset = function(cg)
    local function get_stat(thread_id)
        return cg.server:exec(function()
            return box.stat()
        end, {}, {_thread_id = thread_id})
    end
    -- Make all counters non-zero in all threads.
    local conn = net.connect(cg.server.net_box_uri)
    for thread_id = 0, 2 do
        local opts = {_thread_id = thread_id}
        t.assert_error(conn.call, conn, 'test_func', {}, opts)
        cg.server:exec(function() end, {}, opts)
    end
    conn:close()
    local stat0 = get_stat(0)
    local stat2 = get_stat(2)
    for _, k in ipairs({'CALL', 'EVAL', 'ERROR'}) do
        t.assert_gt(get_stat(1)[k].total, 0)
        t.assert_gt(stat0[k].total, 0)
        t.assert_gt(stat2[k].total, 0)
    end

    local stat1 = cg.server:exec(function()
        box.stat.reset()
        return box.stat()
    end, {}, {_thread_id = 1})
    t.assert_equals(stat1, {
        CALL = {total = 0, rps = 0},
        EVAL = {total = 0, rps = 0},
        ERROR = {total = 0, rps = 0},
    })

    -- Other threads are not affected. An extra EVAL is done by get_stat().
    local new_stat0 = get_stat(0)
    t.assert_equals(new_stat0.CALL.total, stat0.CALL.total)
    t.assert_equals(new_stat0.EVAL.total, stat0.EVAL.total + 1)
    t.assert_equals(new_stat0.ERROR.total, stat0.ERROR.total)
    local new_stat2 = get_stat(2)
    t.assert_equals(new_stat2.CALL.total, stat2.CALL.total)
    t.assert_equals(new_stat2.EVAL.total, stat2.EVAL.total + 1)
    t.assert_equals(new_stat2.ERROR.total, stat2.ERROR.total)
end
