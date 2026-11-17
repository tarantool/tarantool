local server = require('luatest.server')
local t = require('luatest')

local g = t.group("select", {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
    cg.server:exec(function(engine)
        local sql = [[SET SESSION "sql_default_engine" = '%s';]]
        box.execute(sql:format(engine))
        box.execute([[SET SESSION "sql_seq_scan" = true;]])
    end, {cg.params.engine})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

--
-- This test checks the correct handling of NULL values in SQL queries.
--
g.test_select_null = function(cg)
    cg.server:exec(function()
        -- Create space.
        local sql = [[CREATE TABLE t3
                      (id INT, a TEXT, b TEXT, PRIMARY KEY(id));]]
        box.execute(sql)

        -- Seed entries.
        box.execute([[INSERT INTO t3 VALUES (1, 'abc', NULL);]]);
        box.execute([[INSERT INTO t3 VALUES (2, NULL, 'xyz');]]);

        -- Select must return properly decoded `NULL`.
        local exp = {
            {1, 'abc', nil},
            {2, nil, 'xyz'},
        }
        local res = box.execute([[SELECT * FROM t3;]])
        t.assert_equals(res.rows, exp)

        -- Clean up.
        box.execute([[DROP TABLE t3;]])
    end)
end

g = t.group("dup")

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

--
-- No duplicate column error for a select
g.test_12337_throw_duplicate_from_select = function(cg)
    cg.server:exec(function()
        local sql = [[SELECT * FROM (SELECT 1 as a, 2 as a, 3 as c);]]
        local _, err = box.execute(sql)
        local exp_err = "ambiguous column name: a"
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT a FROM (SELECT 1 as a, 2 as a, 3 as c);]])
        t.assert_equals(tostring(err), exp_err)

        sql = [[SELECT c FROM (SELECT 1 as a, 2 as a, 3 as c);]]
        local res = box.execute(sql)
        t.assert_equals(res.rows, {{3}})

        _, err = box.execute([[SELECT a FROM (SELECT 1 as A, 2 as A, 3 as c);]])
        t.assert_equals(tostring(err), exp_err)

        res = box.execute([[SELECT * FROM (SELECT 1 as a, 2 as A, 3 as c);]])
        t.assert_equals(res.rows, {{1, 2, 3}})
    end)
end

--
-- Make sure that table-valued functions are no longer supported by the parser.
--
g.test_13133_no_table_value_functions = function(cg)
    cg.server:exec(function()
        local exp_err = "Syntax error at line 1 near '('"

        local _, err = box.execute([[SELECT * FROM t();]])
        t.assert_equals(err.message, exp_err)

        _, err = box.execute([[SELECT 1 IN t();]])
        t.assert_equals(err.message, exp_err)
        _, err = box.execute([[SELECT 1 NOT IN t();]])
        t.assert_equals(err.message, exp_err)
    end)
end

--
-- gh-13358: Make sure that comparing vectors different sizes using `CASE`
-- does not trigger an assertion.
--
g.test_13358_comparing_vectors_different_sizes_with_case = function(cg)
    cg.server:exec(function()
        local sql = "SELECT CASE (1, 2) WHEN (1, 2, 3) THEN 'a' ELSE 'b' END;"
        local _, err = box.execute(sql)
        local exp_err = "Unequal number of entries in row expression: "..
                        "left side has 2, but right side - 3"
        t.assert_equals(tostring(err), exp_err)

        sql = "SELECT CASE (1, 2) WHEN (2, 3) THEN 'a' "..
              "WHEN (1, 2, 3) THEN 'b' ELSE 'c' END;"
        local _, err = box.execute(sql)
        t.assert_equals(tostring(err), exp_err)

        box.execute([[CREATE TABLE t(id INT PRIMARY KEY, a INT, b INT);]])

        sql = "SELECT id, CASE (a, b) WHEN (1, 2, 3) THEN 'a' ELSE 'b' END "..
              "AS res FROM t;"
        _, err = box.execute(sql)
        t.assert_equals(tostring(err), exp_err)
        box.execute([[DROP TABLE t;]])

        exp_err = "Unequal number of entries in row expression: "..
                  "left side has 2, but right side - 1"
        sql = [[SELECT CASE (1, 2) WHEN 'a' THEN 'a' ELSE 'b' END;]]
        _, err = box.execute(sql)
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Unequal number of entries in row expression: "..
                  "left side has 2, but right side - 3"
        sql = "CREATE VIEW v AS SELECT CASE (1, 2) "..
              "WHEN (1, 2, 3) THEN 'a' ELSE 'b' END AS res;"
        _, err = box.execute(sql)
        t.assert_equals(tostring(err), exp_err)

        sql = "SELECT CASE (1, 2) WHEN (1, 2) THEN 'a' ELSE 'b' END"
        local res = box.execute(sql)
        t.assert_equals(res.rows, {{'a'}})

        sql = "SELECT CASE (1, 2) WHEN (1, 2) THEN 'a' WHEN (2, 3) THEN 'c' "..
              "ELSE 'b' END"
        res = box.execute(sql)
        t.assert_equals(res.rows, {{'a'}})
    end)
end

--
-- Make sure that metadata type with functions over subquery columns is correct.
--
g.test_13358_aggregate_over_subquery_metadata_type = function(cg)
    cg.server:exec(function()
        box.execute([[CREATE TABLE t (a INT PRIMARY KEY, b INT);]])
        box.execute([[INSERT INTO t VALUES (1, 1), (2, 1), (3, 2);]])
        box.execute([[SET SESSION "sql_seq_scan" = true;]])

        local exp = {
            {
                name = "COLUMN_1",
                type = "integer",
            },
        }
        local sql = "SELECT SUM(n) FROM "..
                    "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        local res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MIN(n) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MAX(n) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT AVG(n) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT ABS(n) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT ROUND(n) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT LEAST(n, 1) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT GREATEST(n, 1) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT NULLIF(n, 1) FROM "..
              "(SELECT b, COUNT(*) AS n FROM t GROUP BY b);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

                sql = "SELECT SUM(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MIN(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MAX(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT AVG(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT ABS(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT ROUND(b) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT LEAST(b, 1) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT GREATEST(b, 1) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT NULLIF(b, 1) FROM t;"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT SUM(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MIN(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT MAX(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT AVG(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

                sql = "SELECT ABS(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT ROUND(m) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT LEAST(m, 1) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT GREATEST(m, 1) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        sql = "SELECT NULLIF(m, 1) FROM "..
              "(SELECT n1, MIN(n) as m FROM "..
              "(SELECT b as n1, COUNT(*) AS n FROM t GROUP BY b) GROUP BY n1);"
        res = box.execute(sql)
        t.assert_equals(res.metadata, exp)

        box.execute([[DROP TABLE t;]])
    end)
end
