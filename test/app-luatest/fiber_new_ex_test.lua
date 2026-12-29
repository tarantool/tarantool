local ffi = require('ffi')
local fiber = require('fiber')
local t = require('luatest')

local g = t.group()

-- fiber.new_ex with bad and good args.
--
-- The top level args are tested here: opts.* are in separate test cases.
g.test_argument_validation = function()
    -- Expected error messages.
    local exp = {
        BAD_ARGS = 'fiber.new_ex(opts, function, ...): bad arguments'
    }

    local func = function() end

    -- Too few arguments.
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex)
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex, {})

    -- Bad argument types.
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex, '', func)
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex, {}, '')

    -- box.NULL is bad for opts or func.
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex, box.NULL, func)
    t.assert_error_msg_equals(exp.BAD_ARGS, fiber.new_ex, {}, box.NULL)

    -- Good argument types.
    fiber.new_ex(nil, func)
    fiber.new_ex({}, func)

    -- Function arguments are accepted.
    fiber.new_ex({}, func, 1, 2, 3)
end

-- fiber.new_ex({stack_size = <...>}, func) with bad and good stack sizes.
g.test_stack_size_validation = function()
    -- Expected error messages.
    local prefix = 'fiber.new_ex(opts, function, ...): opts.stack_size'
    local exp = {
        BAD_TYPE = function(got_type)
            local fmt = '%s: expected a numeric type (number, ' ..
                        'cdata<int64_t> or cdata<uint64_t>), got %s'
            return fmt:format(prefix, got_type)
        end,
        BAD_CTYPE = function()
            local fmt = '%s: expected a numeric type (number, ' ..
                        'cdata<int64_t> or cdata<uint64_t>), got a value ' ..
                        'of an unexpected cdata ctype'
            return fmt:format(prefix)
        end,
        TOO_SMALL = function()
            local fmt = '%s: stack size is too small'
            return fmt:format(prefix)
        end,
        TOO_LARGE = function(got_value)
            local fmt = '%s: expected a number less than or equal to ' ..
                        '2^64 - 1, got %s'
            return fmt:format(prefix, got_value)
        end,
        NON_FINITE = function()
            local fmt = '%s: expected a finite number, got NaN or infinity'
            return fmt:format(prefix)
        end,
        NEGATIVE = function(got_value)
            local fmt = '%s: expected a non-negative number, got %s'
            return fmt:format(prefix, got_value)
        end,
        NON_INTEGRAL = function(got_value)
            local fmt = '%s: expected an integral number, got ' ..
                        'a number with non-zero fractional part: %s'
            return fmt:format(prefix, got_value)
        end,
    }

    local func = function() end

    local function assert_error(exp_err, opts, func)
        t.assert_error_msg_equals(exp_err, fiber.new_ex, opts, func)
    end

    -- Bad type/ctype.
    assert_error(exp.BAD_TYPE('string'), {stack_size = '1'}, func)
    assert_error(exp.BAD_TYPE('table'), {stack_size = {1}}, func)
    assert_error(exp.BAD_CTYPE(), {stack_size = box.NULL}, func)
    assert_error(exp.BAD_CTYPE(), {stack_size = ffi.new('int', 1)}, func)

    -- Number and cdata numbers are accepted.
    fiber.new_ex({stack_size = 1024 * 1024}, func)
    fiber.new_ex({stack_size = 1024ULL * 1024}, func)
    fiber.new_ex({stack_size = 1024LL * 1024}, func)

    -- Non-finite values.
    assert_error(exp.NON_FINITE(), {stack_size = 0/0}, func)
    assert_error(exp.NON_FINITE(), {stack_size = 1/0}, func)
    assert_error(exp.NON_FINITE(), {stack_size = -1/0}, func)

    -- Too low sizes (zero included).
    assert_error(exp.TOO_SMALL(), {stack_size = 1024}, func)
    assert_error(exp.TOO_SMALL(), {stack_size = 0}, func)
    assert_error(exp.TOO_SMALL(), {stack_size = 0ULL}, func)
    assert_error(exp.TOO_SMALL(), {stack_size = 0LL}, func)

    -- Too large.
    assert_error(exp.TOO_LARGE(2^64), {stack_size = 2^64}, func)

    -- Negative numbers.
    assert_error(exp.NEGATIVE(-1), {stack_size = -1}, func)
    assert_error(exp.NEGATIVE(-1), {stack_size = -1LL}, func)

    -- Numbers with a non-zero fractional part.
    assert_error(exp.NON_INTEGRAL(1.5), {stack_size = 1.5}, func)
end

-- Smoke test fiber.new_ex() without the options: it is the same as
-- fiber.new().
g.test_basic = function()
    local id = function(...) return ... end

    -- Function arguments are accepted and passed to the function.
    local function check(opts)
        local f = fiber.new_ex(opts, id, 1, 2, 3)
        f:set_joinable(true)
        local res = {f:join()}
        t.assert_equals(res, {true, 1, 2, 3})
    end

    -- Verify with opts = nil, {}, {stack_size = <...>}.
    check(nil)
    check({})
    check({stack_size = 1024 * 1024})
end

-- Another simple test: yield in the fiber with a custom stack size.
g.test_yield = function()
    local sum = function(a, b)
        fiber.yield()
        return a + b
    end

    local f = fiber.new_ex({stack_size = 1024 * 1024}, sum, 1, 2)
    f:set_joinable(true)
    local res = {f:join()}
    t.assert_equals(res, {true, 3})
end

-- Verify that the increased stack size actually helps with a known deep
-- host stack nesting scenario.
g.test_stack_size = function()
    -- A test case from PUC-Rio Lua 5.1 tests that triggers a deep host stack
    -- nesting, so default 512 KiB fiber stack is not enough.
    --
    -- Source: https://www.lua.org/tests/lua5.1-tests.tar.gz (file
    -- lua5.1-tests/pm.lua, lines 204-210).
    --
    -- See also https://github.com/tarantool/tarantool/issues/5782.
    local function deep_nest_of_gsubs()
        local function rev(s)
            return string.gsub(s, "(.)(.+)", function(c, s1)
                return rev(s1) .. c
            end)
        end

        local x = string.rep('012345', 10)
        assert(rev(rev(x)) == x)
    end

    local f = fiber.new_ex({stack_size = 1024 * 1024}, deep_nest_of_gsubs)
    f:set_joinable(true)
    t.assert_equals(f:join(), true)
end
