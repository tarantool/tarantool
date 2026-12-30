local server = require('luatest.server')
local t = require('luatest')

local g = t.group("boolean", {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
    cg.server:exec(function(engine)
        box.execute([[SET SESSION "sql_seq_scan" = true;]])
        local sql = [[SET SESSION "sql_default_engine" = '%s']]
        box.execute(sql:format(engine))
        box.schema.func.create('return_type', {
            language = 'Lua',
            is_deterministic = true,
            body = 'function(x) return type(x) end',
            returns = 'string',
            param_list = {'any'},
            exports = {'LUA', 'SQL'},
        })
        box.schema.func.create('is_boolean', {
            language = 'Lua',
            is_deterministic = true,
            body = "function(x) return type(x) == 'boolean' end",
            returns = 'boolean',
            param_list = {'any'},
            exports = {'LUA', 'SQL'},
        })

        local function execute(...)
            local res, err = box.execute(...)
            if err ~= nil then
                box.error(err)
            end
            return res
        end
        local function assert_type_mismatch(sql, actual, expected)
            local exp_err = {
                name = "SQL_TYPE_MISMATCH",
                actual = actual,
                expected = expected,
            }
            t.assert_error_covers(exp_err, execute, sql)
        end
        rawset(_G, 'execute', execute)
        rawset(_G, 'assert_type_mismatch', assert_type_mismatch)
    end, {cg.params.engine})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

--
-- gh-4697: Make sure that boolean precedes any number within
-- scalar. Result with order by indexed (using index) and
-- non-indexed (using no index) must be the same.
--
g.test_4697_scalar_bool_sort_cmp = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        local sql = "CREATE TABLE test (s1 INTEGER PRIMARY KEY, s2 SCALAR " ..
                    "UNIQUE, s3 SCALAR);"
        box.execute(sql)
        box.execute([[INSERT INTO test VALUES (0, 1, 1);]])
        box.execute([[INSERT INTO test VALUES (1, 1.1, 1.1);]])
        box.execute([[INSERT INTO test VALUES (2, True, True);]])
        box.execute([[INSERT INTO test VALUES (3, NULL, NULL);]])

        local rows = {
            {nil, 'NULL'},
            {true, 'scalar'},
            {1, 'scalar'},
            {1.1, 'scalar'},
        }
        sql = "SELECT s2, TYPEOF(s2) FROM SEQSCAN test ORDER BY s2;"
        t.assert_equals(execute(sql).rows, rows)

        sql = "SELECT s3, TYPEOF(s3) FROM SEQSCAN test ORDER BY s3;"
        t.assert_equals(execute(sql).rows, rows)
    end)
end

--
-- Check boolean as WHERE argument and
-- DEFAULT values for boolean.
--
g.test_where_clause_and_default = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[CREATE TABLE t (a BOOLEAN PRIMARY KEY);]])
        box.execute([[INSERT INTO t VALUES (true), (false);]])

        t.assert_equals(execute([[SELECT a FROM t WHERE a;]]).rows, {{true}})

        local res = execute([[SELECT a FROM t WHERE a != true;]])
        t.assert_equals(res.rows, {{false}})

        local sql = "CREATE TABLE t1 (i INT PRIMARY KEY, a BOOLEAN " ..
                    "DEFAULT true);"
        box.execute(sql)
        box.execute([[INSERT INTO t1(i) VALUES (1);]])

        t.assert_equals(execute([[SELECT * FROM t1;]]).rows, {{1, true}})

        box.execute([[DROP TABLE t1;]])
    end)
end

--
-- Check UNKNOWN value for boolean.
-- Make sure that SCALAR can handle boolean values.
-- Make sure that BOOLEAN is not implicitly converted to INTEGER while inserted
-- to PRIMARY KEY field.
--
g.test_unknown_and_scalar = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        box.execute([[CREATE TABLE t0 (i INT PRIMARY KEY, a BOOLEAN);]])
        box.execute([[INSERT INTO t0 VALUES (1, false);]])
        box.execute([[INSERT INTO t0 VALUES (2, true);]])
        box.execute([[INSERT INTO t0 VALUES (3, NULL);]])
        box.execute([[INSERT INTO t0 VALUES (4, UNKNOWN);]])

        local sql = [[SELECT * FROM t0;]]
        local res = execute(sql)
        local rows = {{1, false}, {2, true}, {3, box.NULL},
                      {4, box.NULL}}
        t.assert_equals(res.rows, rows)

        sql = "CREATE TABLE t1 (id INT PRIMARY KEY AUTOINCREMENT, s SCALAR);"
        box.execute(sql)
        box.execute([[INSERT INTO t1 SELECT * FROM t0;]])

        res = execute([[SELECT s FROM t1 WHERE s = true;]])
        t.assert_equals(res.rows, {{true}})

        box.execute([[INSERT INTO t1(s) VALUES ('abc'), (12.5);]])

        res = execute([[SELECT s FROM t1 WHERE s = true;]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT s FROM t1 WHERE s < true;]])
        t.assert_equals(res.rows, {{false}})

        sql = "SELECT s FROM t1 WHERE s IN (true, 1, 'abcd');"
        t.assert_equals(execute(sql).rows, {{true}})

        sql = [[INSERT INTO t1 VALUES (true, 12345);]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        box.execute([[DROP TABLE t1;]])
    end)
end

--
-- Check that we can create index on field of type BOOLEAN.
-- Check boolean as LIMIT and OFFSET arguments.
-- Check involvement in index search.
-- Check that ephemeral tables are used with BOOLEAN.
--
g.test_index_limit_offset_and_ephemeral = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[CREATE INDEX i0 ON t0(a);]])

        local exp_err = "Failed to execute SQL statement: Only positive " ..
                        "integers are allowed in the LIMIT clause"
        local _, err = box.execute([[SELECT * FROM t LIMIT true;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT * FROM t LIMIT false;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Failed to execute SQL statement: Only positive integers " ..
                  "are allowed in the OFFSET clause"
        _, err = box.execute([[SELECT * FROM t LIMIT 1 OFFSET true;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT * FROM t LIMIT 1 OFFSET false;]])
        t.assert_equals(tostring(err), exp_err)

        local sql = [[EXPLAIN QUERY PLAN SELECT a FROM t0 WHERE a = true;]]
        local rows = {
            {
                0,
                0,
                0,
                'SEARCH TABLE t0 USING COVERING INDEX i0 (a=?) (~10 rows)',
            },
        }
        t.assert_equals(execute(sql).rows, rows)

        local result = box.execute('EXPLAIN SELECT * FROM (VALUES(true)), t;')
        local found = 0
        for _, v in ipairs(result.rows) do
            if v[2] == 'OpenTEphemeral' then
                found = found + 1
            end
        end
        t.assert_gt(found, 0)
    end)
end

--
-- Check BOOLEAN as argument of user-defined function.
-- Check BOOLEAN as argument of scalar function.
-- gh-4462: LENGTH did not take BOOLEAN arguments.
-- Check BOOLEAN as argument of aggregate function.
--
g.test_functions = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        local sql = [[SELECT return_type(a) FROM t;]]
        t.assert_equals(execute(sql).rows, {{'boolean'}, {'boolean'}})

        local res = execute([[SELECT return_type('false');]])
        t.assert_equals(res.rows, {{'string'}})

        res = execute([[SELECT is_boolean(a) FROM t LIMIT 1;]])
        t.assert_equals(res.rows, {{true}})

        t.assert_equals(execute([[SELECT is_boolean('true');]]).rows, {{false}})

        local exp_err = "Failed to execute SQL statement: wrong arguments " ..
                        "for function ABS()"
        local _, err = box.execute([[SELECT ABS(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function LOWER()"
        _, err = box.execute([[SELECT LOWER(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function UPPER()"
        _, err = box.execute([[SELECT UPPER(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        sql = [[SELECT QUOTE(a) FROM t0;]]
        res = execute(sql)
        t.assert_equals(res.rows, {{'FALSE'}, {'TRUE'}, {'NULL'}, {'NULL'}})

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function LENGTH()"
        _, err = box.execute([[SELECT LENGTH(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        sql = [[SELECT TYPEOF(a) FROM t0;]]
        res = execute(sql)
        local rows = {{'boolean'}, {'boolean'}, {'NULL'}, {'NULL'}}
        t.assert_equals(res.rows, rows)

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function AVG()"
        _, err = box.execute([[SELECT AVG(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        t.assert_equals(execute([[SELECT MIN(a) FROM t0;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT MAX(a) FROM t0;]]).rows, {{true}})

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function SUM()"
        _, err = box.execute([[SELECT SUM(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        t.assert_equals(execute([[SELECT COUNT(a) FROM t0;]]).rows, {{2}})

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function TOTAL()"
        _, err = box.execute([[SELECT TOTAL(a) FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Failed to execute SQL statement: wrong arguments for " ..
                  "function GROUP_CONCAT()"
        _, err = box.execute([[SELECT GROUP_CONCAT(a, ' +++ ') FROM t0;]])
        t.assert_equals(tostring(err), exp_err)
        box.execute([[DROP TABLE t0;]])
    end)
end

--
-- Check BOOLEAN as binding parameter.
--
g.test_binding = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local sql = 'SELECT ?, ?, return_type($1), TYPEOF($2);'
        local res = execute(sql, {true, false})
        t.assert_equals(res.rows, {{true, false, 'boolean', 'boolean'}})

        local parameters = {}
        parameters[1] = {}
        parameters[1]['@value2'] = true
        parameters[2] = {}
        parameters[2][':value1'] = false

        sql = 'SELECT :value1, @value2;'
        t.assert_equals(execute(sql, parameters).rows, {{false, true}})
    end)
end

--
-- Check interactions with CHECK, FOREIGN KEY and UNIQUE constraints.
--
g.test_constraints = function(cg)
    cg.server:exec(function()
        local sql = "CREATE TABLE t0 (i INT PRIMARY KEY, a BOOLEAN, " ..
                    "CONSTRAINT ck CHECK(a != true));"
        box.execute(sql)
        box.execute([[INSERT INTO t0 VALUES (1, false);]])

        local exp_err = "Check constraint 'ck' failed for a tuple"
        local _, err = box.execute([[INSERT INTO t0 VALUES (2, true);]])
        t.assert_equals(tostring(err), exp_err)

        sql = "CREATE TABLE t1(a BOOLEAN PRIMARY KEY, b BOOLEAN REFERENCES " ..
              "t1(a));"
        box.execute(sql)

        exp_err = "Foreign key constraint 'fk_unnamed_t1_b_1' failed for " ..
                  "field '2 (b)': foreign tuple was not found"
        _, err = box.execute([[INSERT INTO t1 VALUES (false, true)]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[INSERT INTO t1 VALUES (true, false)]])
        t.assert_equals(tostring(err), exp_err)

        box.execute([[INSERT INTO t1 VALUES (true, NULL)]])
        box.execute([[INSERT INTO t1 VALUES (false, true)]])
        sql = "CREATE TABLE t2 (i INT PRIMARY KEY, a BOOLEAN, CONSTRAINT uq " ..
              "UNIQUE(a));"
        box.execute(sql)
        box.execute([[INSERT INTO t2 VALUES (1, true)]])
        box.execute([[INSERT INTO t2 VALUES (2, false)]])

        exp_err = 'Duplicate key exists in unique index "uq" in space "t2" ' ..
                  'with old tuple - [1, true] and new tuple - [3, true]'
        _, err = box.execute([[INSERT INTO t2 VALUES (3, true)]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = 'Duplicate key exists in unique index "uq" in space "t2" ' ..
                  'with old tuple - [2, false] and new tuple - [4, false]'
        _, err = box.execute([[INSERT INTO t2 VALUES (4, false)]])
        t.assert_equals(tostring(err), exp_err)
        box.execute([[DROP TABLE t0;]])
        box.execute([[DROP TABLE t1;]])
        box.execute([[DROP TABLE t2;]])
    end)
end

--
-- Check CAST from BOOLEAN to the other types.
-- gh-4462: ensure that text representation is uppercase.
-- Check CAST to BOOLEAN from the other types.
--
g.test_cast = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch
        local sql = [[SELECT cast(true AS INTEGER);]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT cast(false AS INTEGER);]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT cast(true AS NUMBER);]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT cast(false AS NUMBER);]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT cast(true AS TEXT), cast(false AS TEXT);]]
        t.assert_equals(execute(sql).rows, {{'TRUE', 'FALSE'}})

        sql = [[SELECT cast(true AS BOOLEAN), cast(false AS BOOLEAN);]]
        t.assert_equals(execute(sql).rows, {{true, false}})

        sql = [[SELECT cast(100 AS BOOLEAN);]]
        assert_type_mismatch(sql, "integer(100)", "boolean")

        sql = [[SELECT cast(1 AS BOOLEAN);]]
        assert_type_mismatch(sql, "integer(1)", "boolean")

        sql = [[SELECT cast(0 AS BOOLEAN);]]
        assert_type_mismatch(sql, "integer(0)", "boolean")

        sql = [[SELECT cast(0.123 AS BOOLEAN);]]
        assert_type_mismatch(sql, "decimal(0.123)", "boolean")

        sql = [[SELECT cast(0.0 AS BOOLEAN);]]
        assert_type_mismatch(sql, "decimal(0.0)", "boolean")

        sql = [[SELECT cast('true' AS BOOLEAN), cast('false' AS BOOLEAN);]]
        t.assert_equals(execute(sql).rows, {{true, false}})

        sql = [[SELECT cast('TRUE' AS BOOLEAN), cast('FALSE' AS BOOLEAN);]]
        t.assert_equals(execute(sql).rows, {{true, false}})
    end)
end

--
-- Check usage in trigger.
--
g.test_trigger = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[CREATE TABLE t0 (i4 INT PRIMARY KEY, a BOOLEAN);]])
        local sql = "CREATE TABLE t1 (i5 INT PRIMARY KEY AUTOINCREMENT, b " ..
                    "BOOLEAN);"
        box.execute(sql)
        sql = "CREATE TRIGGER r AFTER INSERT ON t0 FOR EACH ROW BEGIN " ..
              "INSERT INTO t1(b) VALUES(true); END;"
        box.execute(sql)
        box.execute([[INSERT INTO t0 VALUES (100, false);]])
        box.execute([[DROP TRIGGER r;]])

        t.assert_equals(execute([[SELECT * FROM t0;]]).rows, {{100, false}})

        t.assert_equals(execute([[SELECT * FROM t1;]]).rows, {{1, true}})
    end)
end

--
-- Check UNION, UNION ALL, INTERSECT, SUBSELECT, VIEW and DISTINCT.
--
g.test_union_subselect_view_distinct = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[INSERT INTO t1 VALUES (100, false);]])

        local sql = [[SELECT * FROM t0 UNION SELECT * FROM t1;]]
        t.assert_equals(execute(sql).rows, {{1, true}, {100, false}})

        sql = [[SELECT * FROM t0 UNION ALL SELECT * FROM t1;]]
        local res = execute(sql)
        t.assert_equals(res.rows, {{100, false}, {1, true}, {100, false}})

        sql = [[SELECT * FROM t0 INTERSECT SELECT * FROM t1;]]
        t.assert_equals(execute(sql).rows, {{100, false}})

        box.execute([[INSERT INTO t1(b) SELECT a FROM t0;]])

        sql = [[SELECT * FROM t1;]]
        res = execute(sql)
        t.assert_equals(res.rows, {{1, true}, {100, false}, {101, false}})

        sql = "SELECT * FROM (SELECT t0.i4, t1.i5, a, b FROM t0, t1 WHERE "..
              "a = false OR b = true);"
        local rows = {
            {100, 1, false, true},
            {100, 100, false, false},
            {100, 101, false, false},
        }
        t.assert_equals(execute(sql).rows, rows)

        box.execute([[CREATE VIEW v AS SELECT b FROM t1;]])

        res = execute([[SELECT * FROM v;]])
        t.assert_equals(res.rows, {{true}, {false}, {false}})

        res = execute([[SELECT DISTINCT * FROM v;]])
        t.assert_equals(res.rows, {{true}, {false}})
        box.execute([[DROP VIEW v;]])
    end)
end

--
-- Check CTE.
--
g.test_cte = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        local sql = "WITH temp(x, y) AS (VALUES (111, false) UNION ALL " ..
                    "VALUES (222, true)) INSERT INTO t0 SELECT * from temp;"
        box.execute(sql)

        sql = [[SELECT * FROM t0;]]
        local res = execute(sql)
        t.assert_equals(res.rows, {{100, false}, {111, false}, {222, true}})

        sql = "WITH RECURSIVE cnt(x, y) AS (VALUES(1, false) UNION ALL " ..
              "SELECT x+1, x % 2 == 1 FROM cnt WHERE x < 10) "..
              "SELECT x, y FROM cnt;"
        local rows = {
            {1, false},
            {2, true},
            {3, false},
            {4, true},
            {5, false},
            {6, true},
            {7, false},
            {8, true},
            {9, false},
            {10, true},
        }
        t.assert_equals(execute(sql).rows, rows)
    end)
end

--
-- Check JOINs.
--
g.test_joins = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        local sql = [[SELECT * FROM t0 JOIN t1 ON t0.a = t1.b;]]
        local rows = {
            {100, false, 100, false},
            {100, false, 101, false},
            {111, false, 100, false},
            {111, false, 101, false},
            {222, true, 1, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT * FROM t0 LEFT JOIN t1 ON t0.a = t1.b;]]
        rows = {
            {100, false, 100, false},
            {100, false, 101, false},
            {111, false, 100, false},
            {111, false, 101, false},
            {222, true, 1, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT * FROM t0 INNER JOIN t1 ON t0.a = t1.b;]]
        rows = {
            {100, false, 100, false},
            {100, false, 101, false},
            {111, false, 100, false},
            {111, false, 101, false},
            {222, true, 1, true},
        }
        t.assert_equals(execute(sql).rows, rows)
    end)
end

--
-- Check UPDATE, SWITCH-CASE, ORDER BY and GROUP BY.
--
g.test_update_case_order_group = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[UPDATE t0 SET a = NOT a;]])

        local sql = [[SELECT * FROM t0;]]
        local res = execute(sql)
        t.assert_equals(res.rows, {{100, true}, {111, true}, {222, false}})

        sql = "SELECT i4, CASE WHEN a == true AND i4 % 2 == 1 THEN false " ..
              "WHEN a == true and i4 % 2 == 0 THEN true WHEN a != true then " ..
              "false END AS a0 FROM t0;"
        res = execute(sql)
        t.assert_equals(res.rows, {{100, true}, {111, false}, {222, false}})

        sql = [[SELECT * FROM t0 UNION SELECT * FROM t1 ORDER BY a, i4;]]
        local rows = {
            {100, false},
            {101, false},
            {222, false},
            {1, true},
            {100, true},
            {111, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = "SELECT a, COUNT(*) FROM (SELECT * FROM t0 UNION SELECT * " ..
              "FROM t1) GROUP BY a;"
        t.assert_equals(execute(sql).rows, {{false, 3}, {true, 3}})
        box.execute([[DROP TABLE t0;]])
        box.execute([[DROP TABLE t1;]])
    end)
end

--
-- Check logical NOT, AND and OR operations.
--
g.test_logical_operations = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        box.execute([[CREATE TABLE t0 (a1 BOOLEAN PRIMARY KEY, a2 BOOLEAN);]])
        box.execute([[INSERT INTO t0 VALUES (true, false), (false, true);]])

        t.assert_equals(execute([[SELECT NOT true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT NOT false;]]).rows, {{true}})

        local res = execute([[SELECT a, NOT a FROM t;]])
        t.assert_equals(res.rows, {{false, true}, {true, false}})

        t.assert_equals(execute([[SELECT true AND true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true AND false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false AND true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false AND false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true OR true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true OR false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false OR true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false OR false;]]).rows, {{false}})

        local sql = [[SELECT a, true AND a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, false AND a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, true OR a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, false OR a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a AND true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a AND false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, a OR true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a OR false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a1, a AND a1 FROM t, t0;]]
        local rows = {
            {false, false, false},
            {false, true, false},
            {true, false, false},
            {true, true, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT a, a1, a OR a1 FROM t, t0;]]
        rows = {
            {false, false, false},
            {false, true, true},
            {true, false, true},
            {true, true, true},
        }
        t.assert_equals(execute(sql).rows, rows)
    end)
end

--
-- Check unary minus and arithmetic operations.
--
g.test_arithmetic_operations = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT -true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT -false;]]
        local expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT -a FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true + true;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT true + false;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false + true;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT false + false;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true - true;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT true - false;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false - true;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT false - false;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true * true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT true * false;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false * true;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT false * false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true / true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT true / false;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false / true;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT false / false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true % true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT true % false;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT false % true;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT false % false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a, true + a FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a, false + a FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, true - a FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a, false - a FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, true * a FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a, false * a FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, true / a FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a, false / a FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, true % a FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT a, false % a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a, a + true FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a + false FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a - true FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a - false FROM t;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a * true FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a * false FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a / true FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a / false FROM t;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a % true FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a, a % false FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a, a1, a + a1 FROM t, t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a1, a - a1 FROM t, t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a1, a * a1 FROM t, t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a1, a / a1 FROM t, t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a, a1, a % a1 FROM t, t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")
    end)
end

--
-- Check bitwise NOT, AND, OR and shift operations.
--
g.test_bitwise_operations = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT ~true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT ~false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true & true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT true & false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT false & true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false & false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true | true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT true | false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT false | true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false | false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true << true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT true << false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT false << true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false << false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true >> true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT true >> false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT false >> true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false >> false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, true & a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, false & a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, true | a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, false | a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, true << a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, false << a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, true >> a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, false >> a FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a & true FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a, a & false FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a | true FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a, a | false FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a << true FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a, a << false FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a >> true FROM t;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a, a >> false FROM t;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a1, a & a1 FROM t, t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a1, a | a1 FROM t, t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a1, a << a1 FROM t, t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a, a1, a >> a1 FROM t, t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")
    end)
end

--
-- Check concatenate.
--
g.test_concatenation = function(cg)
    cg.server:exec(function()
        local exp_err = "Inconsistent types: expected string or varbinary " ..
                        "got boolean(TRUE)"
        local _, err = box.execute([[SELECT true || true;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT true || false;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT false || true;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT false || false;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT a, true || a FROM t;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT a, false || a FROM t;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT a, a || true FROM t;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT a, a || false FROM t;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT a1, a1 || a1 FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT a2, a2 || a2 FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT a1, a2, a1 || a1 FROM t0;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT a1, a2, a2 || a2 FROM t0;]])
        t.assert_equals(tostring(err), exp_err)
    end)
end

--
-- Check comparison operations.
--
g.test_comparison_operations = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        t.assert_equals(execute([[SELECT true > true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true > false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false > true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false > false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true < true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true < false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false < true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false < false;]]).rows, {{false}})

        local sql = [[SELECT a, true > a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, false > a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, true < a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, false < a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a > true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, a > false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a < true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a < false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, a1, a > a1 FROM t, t0;]]
        local rows = {
            {false, false, false},
            {false, true, false},
            {true, false, true},
            {true, true, false},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT a, a1, a < a1 FROM t, t0;]]
        rows = {
            {false, false, false},
            {false, true, true},
            {true, false, false},
            {true, true, false},
        }
        t.assert_equals(execute(sql).rows, rows)

        t.assert_equals(execute([[SELECT true >= true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true >= false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false >= true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false >= false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true <= true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true <= false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false <= true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false <= false;]]).rows, {{true}})

        sql = [[SELECT a, true >= a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, false >= a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, true <= a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, false <= a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a >= true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a >= false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a <= true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a <= false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a1, a >= a1 FROM t, t0;]]
        rows = {
            {false, false, true},
            {false, true, false},
            {true, false, true},
            {true, true, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT a, a1, a <= a1 FROM t, t0;]]
        rows = {
            {false, false, true},
            {false, true, true},
            {true, false, false},
            {true, true, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        t.assert_equals(execute([[SELECT true == true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true == false;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false == true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false == false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT true != true;]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true != false;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false != true;]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false != false;]]).rows, {{false}})

        sql = [[SELECT a, true == a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, false == a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, true != a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, false != a FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a == true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a == false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a != true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a != false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a1, a == a1 FROM t, t0;]]
        rows = {
            {false, false, true},
            {false, true, false},
            {true, false, false},
            {true, true, true},
        }
        t.assert_equals(execute(sql).rows, rows)

        sql = [[SELECT a, a1, a != a1 FROM t, t0;]]
        rows = {
            {false, false, false},
            {false, true, true},
            {true, false, true},
            {true, true, false},
        }
        t.assert_equals(execute(sql).rows, rows)
    end)
end

--
-- Check IN and BETWEEN operations.
--
g.test_in_and_between = function(cg)
    cg.server:exec(function()
        local execute = _G.execute

        t.assert_equals(execute([[SELECT true IN (true);]]).rows, {{true}})

        t.assert_equals(execute([[SELECT false IN (true);]]).rows, {{false}})

        t.assert_equals(execute([[SELECT true IN (false);]]).rows, {{false}})

        t.assert_equals(execute([[SELECT false IN (false);]]).rows, {{true}})

        local res = execute([[SELECT true IN (true, false);]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT false IN (true, false);]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT true IN (SELECT a1 FROM t0);]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT false IN (SELECT a1 FROM t0);]])
        t.assert_equals(res.rows, {{true}})

        local sql = [[SELECT true IN (SELECT a1 FROM t0 LIMIT 1);]]
        t.assert_equals(execute(sql).rows, {{false}})

        sql = [[SELECT false IN (SELECT a1 FROM t0 LIMIT 1);]]
        t.assert_equals(execute(sql).rows, {{true}})

        sql = [[SELECT true IN (1, 1.2, 'true', false);]]
        t.assert_equals(execute(sql).rows, {{false}})

        sql = [[SELECT false IN (1, 1.2, 'true', false);]]
        t.assert_equals(execute(sql).rows, {{true}})

        sql = [[SELECT a, a IN (true) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a IN (false) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a IN (true, false) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a IN (SELECT a1 FROM t0 LIMIT 1) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a IN (SELECT a1 FROM t0) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})

        sql = [[SELECT a, a IN (1, 1.2, 'true', false) FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        res = execute([[SELECT true BETWEEN true AND true;]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT false BETWEEN true AND true;]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT true BETWEEN false AND false;]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT false BETWEEN false AND false;]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT true BETWEEN true AND false;]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT false BETWEEN true AND false;]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT true BETWEEN false AND true;]])
        t.assert_equals(res.rows, {{true}})

        res = execute([[SELECT false BETWEEN false AND true;]])
        t.assert_equals(res.rows, {{true}})

        sql = [[SELECT a, a BETWEEN true AND true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, true}})

        sql = [[SELECT a, a BETWEEN false AND false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, false}})

        sql = [[SELECT a, a BETWEEN true AND false FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT a, a BETWEEN false AND true FROM t;]]
        t.assert_equals(execute(sql).rows, {{false, true}, {true, true}})
        box.execute([[DROP TABLE t;]])
    end)
end

--
-- Check interaction of BOOLEAN and INTEGER: logical operations.
--
g.test_logical_operations_with_integer = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        box.execute([[CREATE TABLE t1 (b INT PRIMARY KEY);]])
        box.execute([[INSERT INTO t1 VALUES (123);]])

        local sql = [[SELECT true AND 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        t.assert_equals(execute([[SELECT false AND 2;]]).rows, {{false}})

        sql = [[SELECT true OR 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false OR 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT 2 AND true;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        t.assert_equals(execute([[SELECT 2 AND false;]]).rows, {{false}})

        sql = [[SELECT 2 OR true;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT 2 OR false;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, a1 AND 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, a1 OR 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, 2 AND a1 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, 2 OR a1 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, a2 AND 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, a2 OR 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, 2 AND a2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, 2 OR a2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT b, true AND b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        local res = execute([[SELECT b, false AND b FROM t1;]])
        t.assert_equals(res.rows, {{123, false}})

        sql = [[SELECT b, true OR b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false OR b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, b AND true FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        res = execute([[SELECT b, b AND false FROM t1;]])
        t.assert_equals(res.rows, {{123, false}})

        sql = [[SELECT b, b OR true FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, b OR false FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, a1 AND b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, a1 OR b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, b AND a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, b OR a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, a2 AND b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, a2 OR b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, b AND a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, b OR a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")
    end)
end

--
-- Check interaction of BOOLEAN and INTEGER: arithmetic operations.
--
g.test_arithmetic_operations_with_integer = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true + 2;]]
        local expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false + 2;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true - 2;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false - 2;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true * 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false * 2;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true / 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false / 2;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true % 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT false % 2;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT 2 + true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2 + false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2 - true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2 - false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2 * true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2 * false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2 / true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2 / false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2 % true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT 2 % false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, a1 + 2 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 - 2 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 * 2 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 / 2 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 % 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, 2 + a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2 - a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2 * a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2 / a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2 % a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a2, a2 + 2 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, a2 - 2 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, a2 * 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, a2 / 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, a2 % 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT a2, 2 + a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2 - a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2 * a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2 / a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2 % a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT b, true + b FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT b, false + b FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, true - b FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT b, false - b FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, true * b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, false * b FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, true / b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, false / b FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, true % b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT b, false % b FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT b, b + true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, b + false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, b - true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, b - false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, b * true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, b * false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, b / true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT b, b / false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT b, b % true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT b, b % false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, b, a1 + b FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, a1 - b FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, a1 * b FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, a1 / b FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, a1 % b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, b, b + a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, b - a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, b * a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, b / a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, b, b % a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a2, b, a2 + b FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, b, a2 - b FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, b, a2 * b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, a2 / b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, a2 % b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT a2, b, b + a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, b - a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, b * a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, b / a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, b, b % a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")
    end)
end

--
-- Check interaction of BOOLEAN and INTEGER: bitwise operations.
--
g.test_bitwise_operations_with_integer = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true & 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false & 2;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true | 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false | 2;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true << 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false << 2;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT true >> 2;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT false >> 2;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT 2 & true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT 2 & false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT 2 | true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT 2 | false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT 2 << true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT 2 << false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT 2 >> true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT 2 >> false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, a1 & 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, a1 | 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, a1 << 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, a1 >> 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, 2 & a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, 2 | a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, 2 << a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, 2 >> a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a2, a2 & 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, a2 | 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, a2 << 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, a2 >> 2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, 2 & a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, 2 | a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, 2 << a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, 2 >> a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, true & b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, false & b FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, true | b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, false | b FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, true << b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, false << b FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, true >> b FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, false >> b FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, b & true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, b & false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, b | true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, b | false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, b << true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, b << false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT b, b >> true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT b, b >> false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, a1 & b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, a1 | b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, a1 << b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, a1 >> b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, b & a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, b | a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, b << a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a1, b, b >> a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "unsigned")

        sql = [[SELECT a2, b, a2 & b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, a2 | b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, a2 << b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, a2 >> b FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, b & a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, b | a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, b << a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")

        sql = [[SELECT a2, b, b >> a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "unsigned")
    end)
end

--
-- Check interaction of BOOLEAN and INTEGER: comparison operations.
--
g.test_comparison_operations_with_integer = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true > 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false > 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT true < 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false < 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT 2 > true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 > false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2 < true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 < false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 > 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, a1 < 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, 2 > a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2 < a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 > 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, a2 < 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, 2 > a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2 < a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, true > b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false > b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, true < b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false < b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, b > true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b > false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT b, b < true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b < false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, a1 > b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, a1 < b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, b > a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, b < a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, b, a2 > b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, a2 < b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, b > a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, b, b < a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT true >= 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false >= 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT true <= 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false <= 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT 2 >= true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 >= false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2 <= true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 <= false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 >= 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, a1 <= 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, 2 >= a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2 <= a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 >= 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, a2 <= 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, 2 >= a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2 <= a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, true >= b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false >= b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, true <= b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false <= b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, b >= true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b >= false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT b, b <= true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b <= false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, a1 >= b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, a1 <= b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, b >= a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, b <= a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, b, a2 >= b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, a2 <= b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, b >= a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, b, b <= a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT true == 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false == 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT true != 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT false != 2;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT 2 == true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 == false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2 != true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2 != false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 == 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, a1 != 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a1, 2 == a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2 != a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 == 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, a2 != 2 FROM t0;]]
        assert_type_mismatch(sql, "integer(2)", "boolean")

        sql = [[SELECT a2, 2 == a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2 != a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, true == b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false == b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, true != b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, false != b FROM t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT b, b == true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b == false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT b, b != true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT b, b != false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, a1 == b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, a1 != b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a1, b, b == a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, b, b != a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, b, a2 == b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, a2 != b FROM t0, t1;]]
        assert_type_mismatch(sql, "integer(123)", "boolean")

        sql = [[SELECT a2, b, b == a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, b, b != a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")
    end)
end

--
-- Check interaction of BOOLEAN and INTEGER: IN and BETWEEN.
--
g.test_in_and_between_with_integer = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        local res = execute([[SELECT true IN (0, 1, 2, 3);]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT false IN (0, 1, 2, 3);]])
        t.assert_equals(res.rows, {{false}})

        local sql = [[SELECT true IN (SELECT b FROM t1);]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT false IN (SELECT b FROM t1);]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, a1 IN (0, 1, 2, 3) FROM t0;]]
        t.assert_equals(execute(sql).rows, {{false, false}, {true, false}})

        sql = [[SELECT true BETWEEN 0 and 10;]]
        assert_type_mismatch(sql, "integer(0)", "boolean")

        sql = [[SELECT false BETWEEN 0 and 10;]]
        assert_type_mismatch(sql, "integer(0)", "boolean")

        sql = [[SELECT a1, a1 BETWEEN 0 and 10 FROM t0;]]
        assert_type_mismatch(sql, "integer(0)", "boolean")

        sql = [[SELECT a2, a2 BETWEEN 0 and 10 FROM t0;]]
        assert_type_mismatch(sql, "integer(0)", "boolean")

        box.execute([[DROP TABLE t1;]])
    end)
end

--
-- Check interaction of BOOLEAN and DOUBLE: logical operations.
--
g.test_logical_operations_with_double = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        box.execute([[CREATE TABLE t1 (c DOUBLE PRIMARY KEY);]])
        box.execute([[INSERT INTO t1 VALUES (4.56);]])

        local sql = [[SELECT true AND 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        t.assert_equals(execute([[SELECT false AND 2.3;]]).rows, {{false}})

        sql = [[SELECT true OR 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false OR 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT 2.3 AND true;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        t.assert_equals(execute([[SELECT 2.3 AND false;]]).rows, {{false}})

        sql = [[SELECT 2.3 OR true;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT 2.3 OR false;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, a1 AND 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, a1 OR 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, 2.3 AND a1 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, 2.3 OR a1 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, a2 AND 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, a2 OR 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, 2.3 AND a2 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, 2.3 OR a2 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT c, true AND c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        local res = execute([[SELECT c, false AND c FROM t1;]])
        t.assert_equals(res.rows, {{4.56, false}})

        sql = [[SELECT c, true OR c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false OR c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, c AND true FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        res = execute([[SELECT c, c AND false FROM t1;]])
        t.assert_equals(res.rows, {{4.56, false}})

        sql = [[SELECT c, c OR true FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, c OR false FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, a1 AND c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, a1 OR c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, c AND a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, c OR a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, a2 AND c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, a2 OR c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, c AND a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, c OR a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")
    end)
end

--
-- Check interaction of BOOLEAN and DOUBLE: arithmetic operations.
--
g.test_arithmetic_operations_with_double = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true + 2.3;]]
        local expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false + 2.3;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true - 2.3;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT false - 2.3;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true * 2.3;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false * 2.3;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true / 2.3;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT false / 2.3;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT true % 2.3;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT false % 2.3;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT 2.3 + true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2.3 + false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2.3 - true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2.3 - false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2.3 * true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2.3 * false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2.3 / true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT 2.3 / false;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT 2.3 % true;]]
        assert_type_mismatch(sql, "decimal(2.3)", "integer")

        sql = [[SELECT 2.3 % false;]]
        assert_type_mismatch(sql, "decimal(2.3)", "integer")

        sql = [[SELECT a1, a1 + 2.3 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 - 2.3 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 * 2.3 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 / 2.3 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, a1 % 2.3 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, 2.3 + a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2.3 - a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2.3 * a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2.3 / a1 FROM t0;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, 2.3 % a1 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "integer")

        sql = [[SELECT a2, a2 + 2.3 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, a2 - 2.3 FROM t0;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, a2 * 2.3 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, a2 / 2.3 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, a2 % 2.3 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT a2, 2.3 + a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2.3 - a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2.3 * a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2.3 / a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, 2.3 % a2 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "integer")

        sql = [[SELECT c, true + c FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT c, false + c FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, true - c FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT c, false - c FROM t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, true * c FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, false * c FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, true / c FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, false / c FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, true % c FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT c, false % c FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT c, c + true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, c + false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, c - true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, c - false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, c * true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, c * false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, c / true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT c, c / false FROM t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT c, c % true FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "integer")

        sql = [[SELECT c, c % false FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "integer")

        sql = [[SELECT a1, c, a1 + c FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, a1 - c FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, a1 * c FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, a1 / c FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, a1 % c FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "integer")

        sql = [[SELECT a1, c, c + a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, c - a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, c * a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, c / a1 FROM t0, t1;]]
        expected = "integer, decimal or double"
        assert_type_mismatch(sql, "boolean(FALSE)", expected)

        sql = [[SELECT a1, c, c % a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "integer")

        sql = [[SELECT a2, c, a2 + c FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, c, a2 - c FROM t0, t1;]]
        expected = "integer, decimal, double, datetime or interval"
        assert_type_mismatch(sql, "boolean(TRUE)", expected)

        sql = [[SELECT a2, c, a2 * c FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, a2 / c FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, a2 % c FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer")

        sql = [[SELECT a2, c, c + a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, c - a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, c * a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, c / a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "integer, decimal or double")

        sql = [[SELECT a2, c, c % a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "integer")
    end)
end

--
-- Check interaction of BOOLEAN and DOUBLE: comparison operations.
--
g.test_comparison_operations_with_double = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true > 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false > 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT true < 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false < 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT 2.3 > true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 > false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2.3 < true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 < false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 > 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, a1 < 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, 2.3 > a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2.3 < a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 > 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, a2 < 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, 2.3 > a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2.3 < a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, true > c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false > c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, true < c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false < c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, c > true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c > false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT c, c < true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c < false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, a1 > c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, a1 < c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, c > a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, c < a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, c, a2 > c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, a2 < c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, c > a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, c, c < a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT true >= 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false >= 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT true <= 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false <= 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT 2.3 >= true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 >= false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2.3 <= true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 <= false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 >= 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, a1 <= 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, 2.3 >= a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2.3 <= a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 >= 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, a2 <= 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, 2.3 >= a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2.3 <= a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, true >= c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false >= c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, true <= c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false <= c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, c >= true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c >= false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT c, c <= true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c <= false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, a1 >= c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, a1 <= c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, c >= a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, c <= a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, c, a2 >= c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, a2 <= c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, c >= a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, c, c <= a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT true == 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false == 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT true != 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT false != 2.3;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT 2.3 == true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 == false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT 2.3 != true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT 2.3 != false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, a1 == 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, a1 != 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a1, 2.3 == a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, 2.3 != a1 FROM t0;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, a2 == 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, a2 != 2.3 FROM t0;]]
        assert_type_mismatch(sql, "decimal(2.3)", "boolean")

        sql = [[SELECT a2, 2.3 == a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, 2.3 != a2 FROM t0;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, true == c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false == c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, true != c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, false != c FROM t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT c, c == true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c == false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT c, c != true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT c, c != false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, a1 == c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, a1 != c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a1, c, c == a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a1, c, c != a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "number")

        sql = [[SELECT a2, c, a2 == c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, a2 != c FROM t0, t1;]]
        assert_type_mismatch(sql, "double(4.56)", "boolean")

        sql = [[SELECT a2, c, c == a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")

        sql = [[SELECT a2, c, c != a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "number")
    end)
end

--
-- Check interaction of BOOLEAN and DOUBLE: IN and BETWEEN.
--
g.test_in_and_between_with_double = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        local res = execute([[SELECT true IN (0.1, 1.2, 2.3, 3.4);]])
        t.assert_equals(res.rows, {{false}})

        res = execute([[SELECT false IN (0.1, 1.2, 2.3, 3.4);]])
        t.assert_equals(res.rows, {{false}})

        local sql = [[SELECT a1 IN (0.1, 1.2, 2.3, 3.4) FROM t0 LIMIT 1;]]
        t.assert_equals(execute(sql).rows, {{false}})

        sql = [[SELECT a2 IN (0.1, 1.2, 2.3, 3.4) FROM t0 LIMIT 1;]]
        t.assert_equals(execute(sql).rows, {{false}})

        sql = [[SELECT true IN (SELECT c FROM t1);]]
        assert_type_mismatch(sql, "boolean(TRUE)", "double")

        sql = [[SELECT false IN (SELECT c FROM t1);]]
        assert_type_mismatch(sql, "boolean(FALSE)", "double")

        sql = [[SELECT a1 IN (SELECT c FROM t1) FROM t0 LIMIT 1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "double")

        sql = [[SELECT a2 IN (SELECT c FROM t1) FROM t0 LIMIT 1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "double")

        sql = [[SELECT true BETWEEN 0.1 and 9.9;]]
        assert_type_mismatch(sql, "decimal(0.1)", "boolean")

        sql = [[SELECT false BETWEEN 0.1 and 9.9;]]
        assert_type_mismatch(sql, "decimal(0.1)", "boolean")

        sql = [[SELECT a1, a1 BETWEEN 0.1 and 9.9 FROM t0;]]
        assert_type_mismatch(sql, "decimal(0.1)", "boolean")

        sql = [[SELECT a2, a2 BETWEEN 0.1 and 9.9 FROM t0;]]
        assert_type_mismatch(sql, "decimal(0.1)", "boolean")

        box.execute([[DROP TABLE t1;]])
    end)
end

--
-- Check interaction of BOOLEAN and TEXT: logical operations.
--
g.test_logical_operations_with_text = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        box.execute([[CREATE TABLE t1 (d TEXT PRIMARY KEY);]])
        box.execute([[INSERT INTO t1 VALUES ('AsdF');]])

        local sql = [[SELECT true AND 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        t.assert_equals(execute([[SELECT false AND 'abc';]]).rows, {{false}})

        sql = [[SELECT true OR 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT false OR 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT 'abc' AND true;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        t.assert_equals(execute([[SELECT 'abc' AND false;]]).rows, {{false}})

        sql = [[SELECT 'abc' OR true;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT 'abc' OR false;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a1, a1 AND 'abc' FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a1, a1 OR 'abc' FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a1, 'abc' AND a1 FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a1, 'abc' OR a1 FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a2, a2 AND 'abc' FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a2, a2 OR 'abc' FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a2, 'abc' AND a2 FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT a2, 'abc' OR a2 FROM t0;]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT d, true AND d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        local res = execute([[SELECT d, false AND d FROM t1;]])
        t.assert_equals(res.rows, {{'AsdF', false}})

        sql = [[SELECT d, true OR d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, false OR d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, d AND true FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        res = execute([[SELECT d, d AND false FROM t1;]])
        t.assert_equals(res.rows, {{'AsdF', false}})

        sql = [[SELECT d, d OR true FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, d OR false FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, a1 AND d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, a1 OR d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, d AND a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, d OR a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, a2 AND d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, a2 OR d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, d AND a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, d OR a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")
    end)
end

--
-- Check interaction of BOOLEAN and TEXT: comparison operations.
--
g.test_comparison_operations_with_text = function(cg)
    cg.server:exec(function()
        local assert_type_mismatch = _G.assert_type_mismatch

        local sql = [[SELECT true > 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT false > 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT true < 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT false < 'abc';]]
        assert_type_mismatch(sql, "string('abc')", "boolean")

        sql = [[SELECT 'abc' > true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")

        sql = [[SELECT 'abc' > false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT 'abc' < true;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")

        sql = [[SELECT 'abc' < false;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT d, true > d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, false > d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, true < d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, false < d FROM t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT d, d > true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")

        sql = [[SELECT d, d > false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT d, d < true FROM t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")

        sql = [[SELECT d, d < false FROM t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT a1, d, a1 > d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, a1 < d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a1, d, d > a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT a1, d, d < a1 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(FALSE)", "string")

        sql = [[SELECT a2, d, a2 > d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, a2 < d FROM t0, t1;]]
        assert_type_mismatch(sql, "string('AsdF')", "boolean")

        sql = [[SELECT a2, d, d > a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")

        sql = [[SELECT a2, d, d < a2 FROM t0, t1;]]
        assert_type_mismatch(sql, "boolean(TRUE)", "string")
    end)
end

--
-- Check interaction of BOOLEAN and TEXT: concatenation.
--
g.test_concatenation_with_text = function(cg)
    cg.server:exec(function()
        local exp_err = "Inconsistent types: expected string or varbinary " ..
                        "got boolean(TRUE)"
        local _, err = box.execute([[SELECT true || 'abc';]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT false || 'abc';]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT 'abc' || false;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT 'abc' || true;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT d, true || d FROM t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT d, false || d FROM t1;]])
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT d, d || false FROM t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT d, d || true FROM t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT d, a1 || d FROM t0, t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT d, a2 || d FROM t0, t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(FALSE)"
        _, err = box.execute([[SELECT d, d || a1 FROM t0, t1;]])
        t.assert_equals(tostring(err), exp_err)

        exp_err = "Inconsistent types: expected string or varbinary got " ..
                  "boolean(TRUE)"
        _, err = box.execute([[SELECT d, d || a2 FROM t0, t1;]])
        t.assert_equals(tostring(err), exp_err)
    end)
end

--
-- Check special types of strings: 'TRUE', 'true', 'FALSE', 'false'.
--
g.test_boolean_like_text = function(cg)
    cg.server:exec(function()
        local execute = _G.execute
        local assert_type_mismatch = _G.assert_type_mismatch

        local values = {'TRUE', 'true', 'FALSE', 'false'}
        box.execute([[INSERT INTO t1 VALUES ('TRUE'), ('true'), ('FALSE'), ]] ..
                    [[('false');]])
        for _, v in ipairs(values) do
            local sql = ([[SELECT true AND '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            local res = execute(([[SELECT false AND '%s';]]):format(v))
            t.assert_equals(res.rows, {{false}})

            sql = ([[SELECT true OR '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT false OR '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT '%s' AND true;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            res = execute(([[SELECT '%s' AND false;]]):format(v))
            t.assert_equals(res.rows, {{false}})

            sql = ([[SELECT '%s' OR true;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT '%s' OR false;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a1, a1 AND '%s' FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a1, a1 OR '%s' FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a1, '%s' AND a1 FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a1, '%s' OR a1 FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a2, a2 AND '%s' FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a2, a2 OR '%s' FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a2, '%s' AND a2 FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT a2, '%s' OR a2 FROM t0;]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, true AND d FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, false AND d FROM t1 WHERE d = '%s';]]):format(v)
            t.assert_equals(execute(sql).rows, {{v, false}})

            sql = ([[SELECT d, true OR d FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, false OR d FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, d AND true FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, d AND false FROM t1 WHERE d = '%s';]]):format(v)
            t.assert_equals(execute(sql).rows, {{v, false}})

            sql = ([[SELECT d, d OR true FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ([[SELECT d, d OR false FROM t1 WHERE d = '%s';]]):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a1, d, a1 AND d FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a1, d, a1 OR d FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a1, d, d AND a1 FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a1, d, d OR a1 FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a2, d, a2 AND d FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a2, d, a2 OR d FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a2, d, d AND a2 FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")

            sql = ("SELECT a2, d, d OR a2 FROM t0, t1 WHERE d = " ..
                   "'%s';"):format(v)
            assert_type_mismatch(sql, ("string('%s')"):format(v), "boolean")
        end
        box.execute([[DROP TABLE t0;]])
        box.execute([[DROP TABLE t1;]])
    end)
end
