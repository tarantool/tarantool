local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_each(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_check_tracer = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f1()
            require('fiber').sleep(0.1)
        end

        local function f2()
            require("tracer").call_span("span_2", f1)
            return 1
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)
        tracer.call_span("span_1", f1)

        local res = tracer.call_span("span_3", f2)
        t.assert_equals(res, 1)

        tracer.set_trace_probability(0)
        res = tracer.call_span("span_4", f2)
        t.assert_equals(res, 1)

        tracer.set_trace_probability(1)

        -- Check that on_span_end(nil) drops the callback.
        tracer.on_span_end(nil)
        tracer.call_span("span_5", f1)

        t.assert_equals(#storage_span, 3)
        t.assert_equals(storage_span[1].name, "span_1")
        t.assert_equals(storage_span[2].name, "span_2")
        t.assert_equals(storage_span[2].parent_id,
                        storage_span[3].id)
        t.assert_equals(storage_span[3].name, "span_3")
    end)
end

g.test_check_set_get_probability = function(cg)
    cg.server:exec(function()
        local tracer = require('tracer')

        local p = 0.6
        tracer.set_trace_probability(p)
        t.assert_equals(tracer.get_trace_probability(), p)
    end)
end

g.test_function_with_error = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f_err()
            error("some error", 0)
        end

        local function f_err2()
            box.error(box.error.ILLEGAL_PARAMS, 'test')
        end

        local tracer = require('tracer')
        tracer.on_span_end(record_span)

        tracer.set_trace_probability(1)
        local exp_err_message = {
            message = "some error",
            type = "ClientError",
        }
        t.assert_error_covers(exp_err_message, tracer.call_span, "span_1",
                              f_err)

        local exp_err_message2 = {
            message = "test",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err_message2, tracer.call_span, 'span_2',
                              f_err2)


        tracer.set_trace_probability(0)
        t.assert_error_covers(exp_err_message, tracer.call_span, "span_3",
                              f_err)

        t.assert_error_covers(exp_err_message2, tracer.call_span, 'span_4',
                              f_err2)

        t.assert_equals(#storage_span, 2)
        t.assert_equals(storage_span[1].name, "span_1")
        t.assert_equals(storage_span[2].name, "span_2")
    end)
end

g.test_error_while_recording_span = function(cg)
    cg.server:exec(function()
        local function record_span(span)
            error("some error "..span.name, 0)
        end

        local function f1()
            require('fiber').sleep(0.1)
        end

        local tracer = require('tracer')
        tracer.on_span_end(record_span)

        tracer.set_trace_probability(1)
        tracer.call_span("span", f1)
    end)
    local exp_err = "tracer: error while recording span: some error"
    t.assert(cg.server:grep_log(exp_err))
end

--
-- Verify that multiple arguments can be returned.
--
g.test_function_with_many_arguments = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f1(...)
            return select('#', ...), ...
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        local res1, res2, res3, res4 = tracer.call_span("span_1", f1, 1, nil, 2)
        t.assert_equals(res1, 3)
        t.assert_equals(res2, 1)
        t.assert_equals(res3, nil)
        t.assert_equals(res4, 2)

        tracer.set_trace_probability(0)
        res1, res2, res3, res4 = tracer.call_span("span_2", f1, 1, nil, 2)
        t.assert_equals(res1, 3)
        t.assert_equals(res2, 1)
        t.assert_equals(res3, nil)
        t.assert_equals(res4, 2)

        t.assert_equals(#storage_span, 1)
        t.assert_equals(storage_span[1].name, "span_1")
    end)
end

--
-- Check that decision to record spans is made ONLY in the root span.
--
g.test_decision_made_only_in_root_span = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f1()
            require('fiber').sleep(0.1)
        end

        local function f2()
            local tracer = require('tracer')
            tracer.set_trace_probability(1)
            tracer.call_span("span_f1", f1)
        end

        local function f3()
            local fiber = require('fiber')
            local fib = fiber.new(f2)
            fiber.set_joinable(fib, true)
            fiber.join(fib)
        end

        local tracer = require('tracer')
        tracer.on_span_end(record_span)

        tracer.call_span("span_f3", f3)

        local function f4()
            local tracer = require('tracer')
            tracer.on_span_end(record_span)
            tracer.call_span("span_f4", f1)
        end

        local function f5()
            local fiber = require('fiber')
            local fib = fiber.new(f4)
            fiber.set_joinable(fib, true)
            fiber.join(fib)
        end

        tracer.set_trace_probability(1)
        tracer.on_span_end(nil)

        tracer.call_span("span_f5", f5)

        t.assert_equals(#storage_span, 0)
    end)
end

--
-- Check error messages about wrong arguments in main function of tracer.
--
g.test_wrong_arguments = function(cg)
    cg.server:exec(function()
        local tracer = require('tracer')

        local exp_err = {
            message = "probability should be a number",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.set_trace_probability, "abs")

        exp_err = {
            message = "probability must be between 0 and 1",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.set_trace_probability, -10)
        t.assert_error_covers(exp_err, tracer.set_trace_probability, 1.5)
        t.assert_error_covers(exp_err, tracer.set_trace_probability, 0/0)

        exp_err = {
            message = "func should be a function",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.on_span_end, "asd")
        t.assert_error_covers(exp_err, tracer.call_span, "span", "asd")

        exp_err = {
            message = "name should be a string",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.call_span, 0, "asd")

        exp_err = {
            message = "storage_spans should be a table",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.convert_otlp, 0, 0)

        exp_err = {
            message = "opts should be a table",
            type = "IllegalParams",
        }
        t.assert_error_covers(exp_err, tracer.convert_otlp, {}, 0)
    end)
end

--
-- Verifying that the concurrent execution of different fibers does not
-- result in incorrect `parent_id` and `trace_id` values.
--
g.test_check_tracer_with_fibers_parallel = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f1()
            require('fiber').sleep(0.1)
        end

        local fiber = require('fiber')

        local function s1()
            require("tracer").call_span("span_fiber_1", f1)
        end

        local function s2()
            require("tracer").call_span("span_fiber_2", f1)
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        local fiber1 = fiber.new(s1)
        local fiber2 = fiber.new(s2)
        fiber.set_joinable(fiber1, true)
        fiber.set_joinable(fiber2, true)
        fiber.join(fiber1)
        fiber.join(fiber2)
        t.assert_equals(#storage_span, 2)
        t.assert_equals(storage_span[1].parent_id, 0)
        t.assert_equals(storage_span[2].parent_id, 0)
        t.assert_not_equals(storage_span[1].trace_id_root_span_id,
                            storage_span[2].trace_id_root_span_id)
        t.assert_not_equals(storage_span[1].trace_id_root_fiber_id,
                            storage_span[2].trace_id_root_fiber_id)
    end)
end

--
-- Verify that `parent_id` and `trace_id` field are not lost
-- when there are multiple nested fiber calls.
--
g.test_check_tracer_with_fibers_successive = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f0()
            require('fiber').sleep(0.1)
        end

        local function f1()
            require("tracer").call_span("span_fiber_3", f0)
        end

        local function f2()
            local fiber = require('fiber')
            local fib = fiber.new(f1)
            fiber.set_joinable(fib, true)
            fiber.join(fib)
        end

        local function f3()
            local fiber = require('fiber')
            local fib = fiber.new(f2)
            fiber.set_joinable(fib, true)
            fiber.join(fib)
        end

        local function s()
            local fiber = require('fiber')
            local fib = fiber.new(f3)
            fiber.set_joinable(fib, true)
            fiber.join(fib)
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        tracer.call_span("span_fiber_4", s)

        t.assert_equals(#storage_span, 2)
        t.assert_equals(storage_span[1].parent_id, storage_span[2].id)
        t.assert_equals(storage_span[1].trace_id_root_span_id,
                        storage_span[2].trace_id_root_span_id)
        t.assert_equals(storage_span[1].trace_id_root_fiber_id,
                        storage_span[2].trace_id_root_fiber_id)
    end)
end

--
-- Verify that the `trace_id` field is present in the spans.
--
g.test_check_trace_id = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f0()
            require('fiber').sleep(0.1)
        end

        local function f1()
            require("tracer").call_span("span_0", f0)
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        tracer.call_span("span_1", f1)

        t.assert_equals(#storage_span, 2)
        t.assert_equals(storage_span[1].trace_id_root_span_id,
                        storage_span[2].trace_id_root_span_id)
        t.assert_equals(storage_span[1].trace_id_root_fiber_id,
                        storage_span[2].trace_id_root_fiber_id)
    end)
end

g.test_check_convert_otlp = function(cg)
    cg.server:exec(function()
        local tracer = require('tracer')

        local storage_span = {
            {
                id = 1,
                name = "span_1",
                parent_id = 0,
                trace_id_root_span_id = 1,
                trace_id_root_fiber_id = 104,
                start_time = 1,
                end_time = 5,
            },
            {
                id = 2,
                name = "span_2",
                parent_id = 1,
                trace_id_root_span_id = 1,
                trace_id_root_fiber_id = 104,
                start_time = 2,
                end_time = 4,
            },
        }

        local opts = {
            service_name = "my.service",
            scope_name = "my.library",
            scope_version = "1.0.0",
        }

        local otlp_json = '{"resourceSpans":[{"resource":{"attributes":'..
                          '[{"key":"service.name","value":{"stringValue":'..
                          '"my.service"}}]},"scopeSpans":[{"scope":'..
                          '{"attributes":[],"name":"my.library",'..
                          '"version":"1.0.0"},"spans":[{"kind":2,'..
                          '"endTimeUnixNano":"00000000005",'..
                          '"spanId":"0000000000000001",'..
                          '"traceId":"00000000000000010000000000000068",'..
                          '"attributes":[],"startTimeUnixNano":"00000000001",'..
                          '"name":"span_1","parentSpanId":""},'..
                          '{"kind":2,"endTimeUnixNano":"00000000004",'..
                          '"spanId":"0000000000000002",'..
                          '"traceId":"00000000000000010000000000000068",'..
                          '"attributes":[],"startTimeUnixNano":"00000000002",'..
                          '"name":"span_2","parentSpanId":"0000000000000001"'..
                          '}]}]}]}'
        local res = tracer.convert_otlp(storage_span, opts)
        t.assert_equals(res, otlp_json)
    end)
end

--
-- Verify that `parent_id` is not lost in iproto calls.
--
g.test_check_tracer_with_iproto = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        box.schema.user.create('test_user', {password = 'test'})
        box.schema.user.grant('test_user', 'read, write, execute', 'universe')
        box.schema.user.grant('test_user', 'create', 'space')

        local function f2()
            box.schema.func.create('f1', {
                if_not_exists = true,
                body = [[
                    function()
                        local tracer = require('tracer')
                        tracer.call_span("span_f0", function() return 0 end)
                    end
                ]]
            })
            box.schema.func.create('f1', {if_not_exists = true})
            local net_box = require('net.box')
            local cn = net_box.connect(box.cfg.listen,
                                       {user = 'test_user', password = 'test'})
            cn:call('f1', {})
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        tracer.call_span("span_f2", f2)

        local function f3()
            local net_box = require('net.box')
            local cn = net_box.connect(box.cfg.listen,
                                       {user = 'test_user',
                                        password = 'test'})
            local eval_str = 'require("tracer").call_span("span_f00", '..
                             'function() return 0 end)'
            cn:eval(eval_str, {})
        end
        tracer.call_span("span_f3", f3)

        tracer.set_trace_probability(0)
        tracer.call_span("span_2", f2)
        tracer.call_span("span_3", f3)

        t.assert_equals(#storage_span, 6)
        t.assert_equals(storage_span[1].name, "span_f0")
        t.assert_equals(storage_span[2].name, "f1")
        t.assert_equals(storage_span[3].name, "span_f2")
        t.assert_equals(storage_span[2].parent_id, storage_span[3].id)
        t.assert_equals(storage_span[2].trace_id_root_span_id,
                        storage_span[3].trace_id_root_span_id)
        t.assert_equals(storage_span[2].trace_id_root_fiber_id,
                        storage_span[3].trace_id_root_fiber_id)
        t.assert_equals(storage_span[4].name, "span_f00")

        local name_span = 'eval: require("tracer").call_span("spa...'
        t.assert_equals(storage_span[5].name, name_span)
        t.assert_equals(storage_span[6].name, "span_f3")
        t.assert_equals(storage_span[5].parent_id, storage_span[6].id)
        t.assert_equals(storage_span[5].trace_id_root_span_id,
                        storage_span[6].trace_id_root_span_id)
        t.assert_equals(storage_span[5].trace_id_root_fiber_id,
                        storage_span[6].trace_id_root_fiber_id)
    end)
end

--
-- Verify that `call` and `eval` trigger the automatic creation of a span
-- with a name corresponding to the function name.
--
g.test_automatic_creation_of_spans = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f_call()
            box.schema.func.create('f0', {
                if_not_exists = true,
                body = [[
                    function()
                        require('fiber').sleep(0.1)
                    end
                ]]
            })
            local net_box = require('net.box')
            local cn = net_box.connect(box.cfg.listen,
                                       {user = 'test_user', password = 'test'})
            cn:call('f0', {})
        end

        local function f_eval(eval_str)
            local net_box = require('net.box')
            local cn = net_box.connect(box.cfg.listen,
                                       {user = 'test_user', password = 'test'})
            cn:eval(eval_str, {})
        end

        box.schema.user.create('test_user', {password = 'test'})
        box.schema.user.grant('test_user', 'read, write, execute', 'universe')
        box.schema.user.grant('test_user', 'create', 'space')

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        tracer.call_span("span_call", f_call)

        local eval_str = "local function f0() require('fiber').sleep(0.1) end"
        tracer.call_span("span_eval", f_eval, eval_str)

        eval_str = "    return(1 + 1)"
        tracer.call_span("span_eval", f_eval, eval_str)

        eval_str = [[local res = 1 + 1
                     return res]]
        tracer.call_span("span_eval", f_eval, eval_str)

        t.assert_equals(#storage_span, 8)
        t.assert_equals(storage_span[1].name, "f0")

        local name_span = "eval: local function f0() require('fib..."
        t.assert_equals(storage_span[3].name, name_span)

        name_span = "eval: return(1 + 1)"
        t.assert_equals(storage_span[5].name, name_span)

        name_span = "eval: local res = 1 + 1..."
        t.assert_equals(storage_span[7].name, name_span)
    end)
end

--
-- Check function get_current_span in module tracer.
--
g.test_automatic_creation_of_spans = function(cg)
    cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        -- Make sure that `nil` is returned when the span is absent.
        local span = tracer.get_current_span()
        t.assert_equals(span, nil)

        -- Make sure that `get_current_span` returns the correct span.
        local function f0()
            return require('tracer').get_current_span()
        end

        local function f01()
            local tracer = require('tracer')
            local span = tracer.call_span("span_0", f0)
            return span, tracer.get_current_span()
        end

        local span_0, span_01 = tracer.call_span("span_01", f01)

        t.assert_equals(#storage_span, 2)
        t.assert_equals(storage_span[1], span_0)
        t.assert_equals(storage_span[2], span_01)

        storage_span = {}

        -- Make sure that `get_current_span` returns the correct span
        -- when there are multiple concurrent traces.
        local function f1()
            require('fiber').sleep(0.1)
            return require('tracer').call_span("span_1", f0)
        end

        local function f2()
            require('fiber').sleep(0.1)
            return require('tracer').call_span("span_2", f0)
        end

        local fiber = require('fiber')

        local fiber1 = fiber.new(f1)
        local fiber2 = fiber.new(f2)
        fiber.set_joinable(fiber1, true)
        fiber.set_joinable(fiber2, true)
        local _, span_1 = fiber.join(fiber1)
        local _, span_2 = fiber.join(fiber2)

        t.assert_equals(#storage_span, 2)
        if storage_span[1].name == "span_1" then
            t.assert_equals(storage_span[1], span_1)
        else
            t.assert_equals(storage_span[2], span_2)
        end
    end)
end

local g_app = t.group("app_thread")

g_app.before_all(function(cg)
    cg.server = server:new({
        box_cfg = {app_threads = 1},
        net_box_credentials = {user = 'admin'},
    })
    cg.server:start()
end)

g_app.after_all(function(cg)
    cg.server:drop()
end)

g_app.test_works_in_an_application_thread = function(cg)
    local storage_span = cg.server:exec(function()
        local storage_span = {}

        local function record_span(span)
            table.insert(storage_span, span)
        end

        local function f0()
            require('fiber').sleep(0.1)
        end

        local tracer = require('tracer')
        tracer.set_trace_probability(1)
        tracer.on_span_end(record_span)

        tracer.call_span("span", f0)
        return storage_span
    end, {}, {_thread_id = 1})
    t.assert_equals(#storage_span, 1)
    t.assert_equals(storage_span[1].name, "span")
end

local g_app2 = t.group("app_thread2")

g_app2.before_all(function(cg)
    cg.server = server:new({
        box_cfg = {app_threads = 2},
        net_box_credentials = {user = 'admin'},
    })
    cg.server:start()
end)

g_app2.after_all(function(cg)
    cg.server:drop()
end)

g_app2.test_trace_probability_shared_between_threads = function(cg)
    local p = 0.5

    cg.server:exec(function(p)
        local tracer = require('tracer')
        tracer.set_trace_probability(p)
    end, {p}, {_thread_id = 1})

    local actual = cg.server:exec(function()
        local tracer = require('tracer')
        return tracer.get_trace_probability()
    end, {}, {_thread_id = 2})

    t.assert_equals(actual, p)

    actual = cg.server:exec(function()
        local tracer = require('tracer')
        return tracer.get_trace_probability()
    end, {})

    t.assert_equals(actual, p)

    p = 0.6
    cg.server:exec(function(p)
        local tracer = require('tracer')
        tracer.set_trace_probability(p)
    end, {p})

    local actual = cg.server:exec(function()
        local tracer = require('tracer')
        return tracer.get_trace_probability()
    end, {}, {_thread_id = 1})

    t.assert_equals(actual, p)

    local actual = cg.server:exec(function()
        local tracer = require('tracer')
        return tracer.get_trace_probability()
    end, {}, {_thread_id = 2})

    t.assert_equals(actual, p)
end
