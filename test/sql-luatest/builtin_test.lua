local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

--
-- ghs-160: The built-in REPLACE function threw a segmentation fault if
-- the length of the first argument was less than the length of the second.
--
g.test_segfault_in_replace = function(cg)
    cg.server:exec(function()
        local res = box.execute([[SELECT REPLACE('', 'ab', 'xy');]])
        t.assert_equals(res.rows, {{''}})
        res = box.execute([[SELECT REPLACE('a', 'ab', 'xy');]])
        t.assert_equals(res.rows, {{'a'}})
    end)
end

--
-- ghs-161: The PRINTF built-in function could have an integer overflow.
--
g.test_integer_overflow_in_printf = function(cg)
    cg.server:exec(function()
        local exp = "Failed to execute SQL statement: string or blob too big"
        local sql = [[SELECT LENGTH(PRINTF('%2200000000s', 'a'));]]
        local _, err = box.execute(sql)
        t.assert_equals(err.message, exp)
    end)
end

--
-- gh-13682: SQL-standard SUBSTRING syntax.
--
g.test_substring_sql_standard_syntax = function(cg)
    cg.server:exec(function()
        local res = box.execute([[SELECT SUBSTRING('abcdef' FROM 2);]])
        t.assert_equals(res.rows, {{'bcdef'}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 2 FOR 3);]])
        t.assert_equals(res.rows, {{'bcd'}})
        res = box.execute([[SELECT substring('abcdef' FROM 2 FOR 2);]])
        t.assert_equals(res.rows, {{'bc'}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 1);]])
        t.assert_equals(res.rows, {{'abcdef'}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 6);]])
        t.assert_equals(res.rows, {{'f'}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 10);]])
        t.assert_equals(res.rows, {{''}})
        res = box.execute([[SELECT SUBSTRING('' FROM 1);]])
        t.assert_equals(res.rows, {{''}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 2 FOR 0);]])
        t.assert_equals(res.rows, {{''}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 4 FOR 10);]])
        t.assert_equals(res.rows, {{'def'}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 3 FOR 1);]])
        t.assert_equals(res.rows, {{'c'}})
        res = box.execute([[SELECT SUBSTRING(NULL FROM 2);]])
        t.assert_equals(res.rows, {{box.NULL}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM NULL);]])
        t.assert_equals(res.rows, {{box.NULL}})
        res = box.execute([[SELECT SUBSTRING('abcdef' FROM 2 FOR NULL);]])
        t.assert_equals(res.rows, {{box.NULL}})
        res = box.execute([[SELECT SUBSTRING('ሴ⍅㑖' FROM 2 FOR 1);]])
        t.assert_equals(res.rows, {{'⍅'}})
        res = box.execute([[SELECT SUBSTRING('ሴ⍅㑖' FROM 1);]])
        t.assert_equals(res.rows, {{'ሴ⍅㑖'}})
        res = box.execute([[SELECT SUBSTRING(DISTINCT 'abcdef' FROM 2 FOR 3),
                          SUBSTRING(ALL 'abcdef' FROM 2 FOR 3),SUBSTRING('abcdef' FROM 2 FOR 3);]])
        t.assert_equals(res.rows, {{'bcd', 'bcd', 'bcd'}})
        res = box.execute([[SELECT SUBSTRING('abcdef', 2, 3);]])
        t.assert_equals(res.rows, {{'bcd'}})
        res = box.execute([[SELECT "SUBSTRING"('abcdef', 2, 3);]])
        t.assert_equals(res.rows, {{'bcd'}})
    end)
end

--
-- gh-13682: SUBSTRING must not be a reserved keyword.
--
g.test_substring_as_table_name = function(cg)
    cg.server:exec(function()
        box.execute([[CREATE TABLE substring (id INTEGER PRIMARY KEY);]])
        box.execute([[INSERT INTO substring VALUES (1);]])
        local res = box.execute([[SELECT * FROM substring WHERE id = 1;]])
        t.assert_equals(res.rows, {{1}})
        box.execute([[DROP TABLE substring;]])
    end)
end
