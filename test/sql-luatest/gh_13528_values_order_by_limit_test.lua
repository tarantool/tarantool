local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function()
    g.server = server:new({alias = 'values-order-by-limit'})
    g.server:start()
    g.server:exec(function()
        box.execute([[SET SESSION "sql_seq_scan" = true;]])
        box.execute([[CREATE TABLE t (a INT PRIMARY KEY, b STRING);]])
        box.execute([[INSERT INTO t VALUES (1, 'x'), (2, 'Y');]])
    end)
end)

g.after_all(function()
    g.server:stop()
end)

local function check(sql, rows)
    local res, err = box.execute(sql)
    t.assert_equals(err, nil, sql)
    t.assert_equals(res.rows, rows, sql)
end

-- Make sure ORDER BY, LIMIT and OFFSET can be used after VALUES.
g.test_values = function()
    g.server:exec(check, {'VALUES (3), (1), (2) ORDER BY 1;',
                          {{1}, {2}, {3}}})
    g.server:exec(check, {[[VALUES (3, 'c'), (1, 'a'), (2, 'b')
                            ORDER BY 1 DESC LIMIT 2;]],
                          {{3, 'c'}, {2, 'b'}}})
    g.server:exec(check, {'VALUES (3), (1), (2) LIMIT 1 OFFSET 1;', {{1}}})
    g.server:exec(check, {'VALUES (3), (1), (2) LIMIT 1, 2;', {{1}, {2}}})
    g.server:exec(check, {[[VALUES ('b'), ('A'), ('a')
                            ORDER BY 1 COLLATE "unicode_ci", 1;]],
                          {{'A'}, {'a'}, {'b'}}})
    g.server:exec(check, {'VALUES (5) ORDER BY 1 LIMIT 1;', {{5}}})
    g.server:exec(check, {'VALUES (5) LIMIT 0;', {}})
    g.server:exec(function()
        local _, err = box.execute([[VALUES (1), (2) ORDER BY 2;]])
        t.assert_equals(err.message, "Error at ORDER BY in place 1: " ..
                        "term out of range - should be between 1 and 1")
    end)
end

-- Make sure ORDER BY, LIMIT and OFFSET can be used after a compound SELECT
-- ending with VALUES.
g.test_compound = function()
    g.server:exec(check, {'SELECT 1 UNION VALUES (3), (2) ORDER BY 1 DESC;',
                          {{3}, {2}, {1}}})
    g.server:exec(check, {'SELECT 9 UNION ALL VALUES (3) ORDER BY 1 LIMIT 1;',
                          {{3}}})
    g.server:exec(check, {[[SELECT b FROM t UNION ALL VALUES ('a'), ('z')
                            ORDER BY 1 LIMIT 2 OFFSET 1;]],
                          {{'a'}, {'x'}}})
    g.server:exec(check, {[[VALUES (2), (1) UNION ALL SELECT 0
                            ORDER BY 1;]], {{0}, {1}, {2}}})
end

-- Make sure VALUES with ORDER BY and LIMIT works where a SELECT can be used.
g.test_subqueries = function()
    g.server:exec(check, {[[SELECT * FROM (VALUES (3), (1), (2)
                                           ORDER BY 1 LIMIT 2);]],
                          {{1}, {2}}})
    g.server:exec(check, {'SELECT (VALUES (3), (1), (2) ORDER BY 1 LIMIT 1);',
                          {{1}}})
    g.server:exec(check, {[[SELECT 2 IN (VALUES (3), (1), (2)
                                         ORDER BY 1 LIMIT 1);]], {{false}}})
    g.server:exec(check, {'SELECT EXISTS (VALUES (1), (2) LIMIT 1 OFFSET 2);',
                          {{false}}})
    g.server:exec(check, {[[WITH c AS (VALUES (2), (1) ORDER BY 1 LIMIT 1)
                            SELECT * FROM c;]], {{1}}})
    g.server:exec(check, {[[WITH c(x) AS (SELECT 1)
                            VALUES ((SELECT x FROM c)), (0) ORDER BY 1;]],
                          {{0}, {1}}})
    g.server:exec(function()
        box.execute([[CREATE VIEW v AS VALUES (3), (1), (2)
                      ORDER BY 1 LIMIT 2;]])
        local res, err = box.execute([[SELECT * FROM v;]])
        t.assert_equals(err, nil)
        t.assert_equals(res.rows, {{1}, {2}})
        box.execute([[DROP VIEW v;]])

        box.execute([[CREATE TABLE t2 (a INT PRIMARY KEY);]])
        local _
        _, err = box.execute([[INSERT INTO t2 VALUES (3), (1), (2)
                               ORDER BY 1 DESC LIMIT 2;]])
        t.assert_equals(err, nil)
        t.assert_equals(box.space.t2:select(), {{2}, {3}})
        box.execute([[DROP TABLE t2;]])
    end)
end

-- Make sure VALUES with many rows and ORDER BY does not use recursion.
g.test_many_rows = function()
    g.server:exec(function()
        local rows = {}
        for i = 1, 10000 do
            rows[i] = '(' .. i .. ')'
        end
        local sql = 'VALUES ' .. table.concat(rows, ', ') ..
                    ' ORDER BY 1 DESC LIMIT 2;'
        local res, err = box.execute(sql)
        t.assert_equals(err, nil)
        t.assert_equals(res.rows, {{10000}, {9999}})
    end)
end
