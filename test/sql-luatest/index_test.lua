local server = require('luatest.server')
local t = require('luatest')

local g = t.group("index", {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
    cg.server:exec(function(engine)
        box.execute([[SET SESSION "sql_seq_scan" = true;]])
        local sql = [[SET SESSION "sql_default_engine" = '%s']]
        box.execute(sql:format(engine))
    end, {cg.params.engine})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_insert_unique = function(cg)
    cg.server:exec(function()
        -- Create space.
        box.execute([[CREATE TABLE zoobar (c1 INT, c2 INT PRIMARY KEY,
                                           c3 TEXT, c4 INT);]])
        box.execute("CREATE UNIQUE INDEX zoobar2 ON zoobar(c1, c4);")

        -- Seed entry.
        box.execute("INSERT INTO zoobar VALUES (111, 222, 'c3', 444);")

        -- PK must be unique.
        local sql = "INSERT INTO zoobar VALUES (112, 222, 'c3', 444);"
        local _, err = box.execute(sql)
        local exp_err = 'Duplicate key exists in unique index ' ..
                        '"pk_unnamed_zoobar_1" in space "zoobar" ' ..
                        'with old tuple - [111, 222, "c3", 444] and ' ..
                        'new tuple - [112, 222, "c3", 444]'
        t.assert_equals(err.message, exp_err)

        -- Unique index must be respected.
        _, err = box.execute("INSERT INTO zoobar VALUES (111, 223, 'c3', 444);")
        exp_err = 'Duplicate key exists in unique index "zoobar2" in space ' ..
                  '"zoobar" with old tuple - [111, 222, "c3", 444] and new ' ..
                  'tuple - [111, 223, "c3", 444]'
        t.assert_equals(err.message, exp_err)

        -- Cleanup.
        box.execute("DROP INDEX zoobar2 ON zoobar;")
        box.execute("DROP TABLE zoobar;")
    end)
end

g.test_drop_index = function(cg)
    cg.server:exec(function()
        -- Create space.
        box.execute([[CREATE TABLE zzoobar (c1 NUMBER, c2 INT PRIMARY KEY,
                                            c3 TEXT, c4 NUMBER);]])

        box.execute("CREATE UNIQUE INDEX zoobar2 ON zzoobar(c1, c4);")
        box.execute("CREATE INDEX zoobar3 ON zzoobar(c3);")

        -- Dummy entry.
        box.execute("INSERT INTO zzoobar VALUES (111, 222, 'c3', 444);")

        box.execute("DROP INDEX zoobar2 ON zzoobar;")
        box.execute("DROP INDEX zoobar3 On zzoobar;")

        -- zoobar2 is dropped - should be OK.
        local sql = "INSERT INTO zzoobar VALUES (111, 223, 'c3', 444);"
        local res = box.execute(sql)
        t.assert_equals(res, {row_count = 1})

        -- zoobar2 was dropped. Re-creation should  be OK.
        res = box.execute("CREATE INDEX zoobar2 ON zzoobar(c3);")
        t.assert_equals(res, {row_count = 1})

        -- Cleanup.
        box.execute("DROP INDEX zoobar2 ON zzoobar;")
        box.execute("DROP TABLE zzoobar;")
    end)
end

g.test_message_func_indexes = function(cg)
    cg.server:exec(function()
        -- Creating tables.
        box.execute("CREATE TABLE t1(id INTEGER PRIMARY KEY, a INTEGER);")
        box.execute([[CREATE TABLE t2(object INTEGER PRIMARY KEY, price INTEGER,
                                      count INTEGER);]])

        -- Expressions that're supposed to create functional indexes
        -- should return certain message.
        local _, err = box.execute("CREATE INDEX i1 ON t1(a + 1);")
        local exp_err = "Expressions are prohibited in an index definition"
        t.assert_equals(err.message, exp_err)
        local res = box.execute("CREATE INDEX i2 ON t1(a);")
        t.assert_equals(res, {row_count = 1})
        _, err = box.execute("CREATE INDEX i3 ON t2(price + 100);")
        t.assert_equals(err.message, exp_err)
        res = box.execute("CREATE INDEX i4 ON t2(price);")
        t.assert_equals(res, {row_count = 1})
        _, err = box.execute("CREATE INDEX i5 ON t2(count + 1);")
        t.assert_equals(err.message, exp_err)
        _, err = box.execute("CREATE INDEX i6 ON t2(count * price);")
        t.assert_equals(err.message, exp_err)

        -- Cleaning up.
        box.execute("DROP TABLE t1;")
        box.execute("DROP TABLE t2;")
    end)
end

-- Check that original sql ON CONFLICT clause is really
-- disabled.
g.test_on_conflict = function(cg)
    cg.server:exec(function()
        local exp_err = "keyword 'ON' is reserved. "..
                        "Please use double quotes if 'ON' is an identifier."
        local sql = "CREATE TABLE t (id INTEGER PRIMARY KEY, "..
                    "v INTEGER UNIQUE ON CONFLICT ABORT);"
        local _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE q (id INTEGER PRIMARY KEY, "..
              "v INTEGER UNIQUE ON CONFLICT FAIL);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE p (id INTEGER PRIMARY KEY, "..
              "v INTEGER UNIQUE ON CONFLICT IGNORE);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE g (id INTEGER PRIMARY KEY, "..
              "v INTEGER UNIQUE ON CONFLICT REPLACE);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE e (id INTEGER PRIMARY KEY ON "..
              "CONFLICT REPLACE, v INTEGER);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE t1(a INT PRIMARY KEY ON CONFLICT REPLACE);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        sql = "CREATE TABLE t2(a INT PRIMARY KEY ON CONFLICT IGNORE);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)

        -- CHECK constraint is illegal with REPLACE option.
        sql = "CREATE TABLE t (id INTEGER PRIMARY KEY, "..
              "a INTEGER CHECK (a > 5) ON CONFLICT REPLACE);"
        _, err = box.execute(sql)
        t.assert_str_contains(err.message, exp_err)
    end)
end

g.test_vector_index = function(cg)
    t.skip_if(cg.params.engine ~= 'memtx', 'VECTOR is a memtx index')
    cg.server:exec(function()
        local s = box.schema.space.create('vectors', {format = {
            {name = 'id', type = 'unsigned'}, {name = 'v', type = 'any'},
        }})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
        -- VECTOR cannot provide ordered scans or membership tests.
        t.assert_equals(box.execute('SELECT id FROM vectors ORDER BY v').rows,
                        {})
        local sql = 'SELECT id FROM vectors WHERE id = 42 AND v IN ' ..
                    '(SELECT v FROM vectors)'
        t.assert_equals(box.execute(sql).rows, {})
        s:insert{1, require('experimental.embedding').new({1, 0})}
        t.assert_equals(box.execute('SELECT COUNT(*) FROM vectors').rows, {{1}})
        for _, seq_scan in ipairs({false, true}) do
            box.space._session_settings:update('sql_seq_scan',
                                               {{'=', 2, seq_scan}})
            sql = 'SELECT COUNT(*) FROM vectors INDEXED BY vec'
            local _, count_err = box.prepare(sql)
            sql = 'SELECT id FROM vectors INDEXED BY vec WHERE v IS NULL'
            local _, where_err = box.prepare(sql)
            box.space._session_settings:update('sql_seq_scan', {{'=', 2, true}})
            t.assert_equals(count_err.code, box.error.UNSUPPORTED)
            t.assert_equals(where_err.code, box.error.UNSUPPORTED)
        end
        local widths = {}
        for _, row in ipairs(box.execute('PRAGMA stats').rows) do
            if row[1] == 'vectors' and row[2] ~= box.NULL then
                t.assert_not_equals(row[2], 'vec')
                widths[row[2]] = row[3]
            end
        end
        t.assert_gt(widths.pk, 0)
        s:drop()
    end)
end
