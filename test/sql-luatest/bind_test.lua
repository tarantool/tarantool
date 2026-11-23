local server = require('luatest.server')
local t = require('luatest')

local g = t.group("bind1")

g.before_all(function()
    g.server = server:new({alias = 'bind'})
    g.server:start()
end)

g.after_all(function()
    g.server:stop()
end)

g.test_bind_1 = function()
    g.server:exec(function()
        local sql = [[SELECT @1asd;]]
        local res = "At line 1 at or near position 8: " ..
                    "unrecognized token '@1asd'"
        local _, err = box.execute(sql, {{['@1asd'] = 123}})
        t.assert_equals(err.message, res)
    end)
end

g.test_bind_2 = function()
    local conn = g.server.net_box
    local sql = [[SELECT @1asd;]]
    local res = [[At line 1 at or near position 8: unrecognized token '@1asd']]
    local _, err = pcall(conn.execute, conn, sql, {{['@1asd'] = 123}})
    t.assert_equals(err.message, res)
end

g.test_bind_3 = function()
    g.server:exec(function()
        local sql = [[SELECT @1;]]
        local exp_err = "At line 1 at or near position 8: " ..
                        "unrecognized token '@1'"
        local _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT #1;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '#1'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT $a;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '$a'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT $F1;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '$F1'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT ?asd;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '?asd'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT :1;]]
        exp_err = "Syntax error at line 1 near '1'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT :1asd;]]
        exp_err = "At line 1 at or near position 9: unrecognized token '1asd'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT :"asd";]]
        exp_err = [[Wrong bind variable name ':"asd"']]
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT $;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '$'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT #;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '#'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT @;]]
        exp_err = "At line 1 at or near position 8: unrecognized token '@'"
        _, err = box.execute(sql)
        t.assert_equals(err.message, exp_err)

        sql = [[select : asd;]]
        exp_err = "Wrong bind variable name ': asd'"
        _, err = box.execute(sql, {{[': asd'] = '123'}})
        t.assert_equals(err.message, exp_err)

        sql = [[SELECT :a;]]
        local res = box.execute(sql, {{[':a'] = 'a'}})
        t.assert_equals(res.rows, {{'a'}})

        sql = [[SELECT @a;]]
        local res = box.execute(sql, {{['@a'] = 'a'}})
        t.assert_equals(res.rows, {{'a'}})

        sql = [[SELECT #a;]]
        res = box.execute(sql, {{['#a'] = 'a'}})
        t.assert_equals(res.rows, {{'a'}})

        sql = [[SELECT $1;]]
        res = box.execute(sql, {'a'})
        t.assert_equals(res.rows, {{'a'}})

        sql = [[SELECT ? asd;]]
        local exp = {
            metadata = {
                 {
                    name =  "asd",
                    type = "text",
                 },
            },
            rows = {{'a'}},
        }
        res = box.execute(sql, {'a'})
        t.assert_equals(res, exp)
    end)
end

-- Check work of numeric bind variables
g.test_12733_bind_variables = function()
    g.server:exec(function()
        box.execute([[SET SESSION "sql_named_var_default_null" = true;]])

        local sql = [[SELECT $3, $1, $2, $10;]]
        local res = box.execute(sql, {'a', 'b', 'c'})
        t.assert_equals(res.rows, {{'c', 'a', 'b', nil}})

        res = box.execute([[select :a, $1;]], {{[':a'] = 123}})
        t.assert_equals(res.rows, {{123, 123}})

        res = box.execute([[select $1, :a;]], {{[':a'] = 123}})
        t.assert_equals(res.rows, {{123, 123}})

        res = box.execute([[select :a, $1;]], {321, {[':a'] = 123}})
        t.assert_equals(res.rows, {{123, 321}})

        res = box.execute([[select $1, :a;]], {321, {[':a'] = 123}})
        t.assert_equals(res.rows, {{321, 123}})

        box.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        local parameters = {111, {['#a'] = 222}, {[':a'] = 333}}
        res = box.execute([[select #a, ?, :a;]], parameters)
        t.assert_equals(res.rows, {{222, 333, 333}})
        box.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        res = box.execute([[SELECT ?, ?;]], {1, 2})
        t.assert_equals(res.rows, {{1, 2}})

        box.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        res = box.execute([[SELECT $1, ?;]], {1, 2})
        t.assert_equals(res.rows, {{1, 2}})

        res = box.execute([[SELECT :a, $1, ?;]], {1, 2, {[':a'] = 3}})
        t.assert_equals(res.rows, {{3, 1, 2}})
        box.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        res = box.execute([[SELECT $1, $2;]], {1, {['$1'] = 2}})
        t.assert_equals(res.rows, {{1, 2}})


        box.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        res = box.execute([[SELECT :a, $2, ?;]], {1})
        t.assert_equals(res.rows, {{nil, nil, nil}})

        res = box.execute([[SELECT @a, ?, @a, ?;]], {{['@a'] = 1}, 2})
        t.assert_equals(res.rows, {{1, 2, 1, 2}})

        local s = box.prepare([[SELECT @a, ?, @a, ?;]])
        local exp = {
            {
                name = "@a",
                type = "ANY",
            },
            {
                name = "?",
                type = "ANY",
            },
        }
        t.assert_equals(s.params, exp)
        res = box.execute(s.stmt_id, {{['@a'] = 1}, 2})
        t.assert_equals(res.rows, {{1, 2, 1, 2}})

        local s = box.prepare([[SELECT $1, ?, :a, $5;]])
        local exp = {
            {
                name = "$1",
                type = "ANY",
            },
            {
                name = "?",
                type = "ANY",
            },
            {
                name = ":a",
                type = "ANY",
            },
            {
                name = "?",
                type = "ANY",
            },
            {
                name = "$5",
                type = "ANY",
            },
        }
        t.assert_equals(s.params, exp)
        res = box.execute(s.stmt_id, {1, 2})
        t.assert_equals(res.rows, {{1, 2, nil, nil}})
        box.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        -- The next asymmetry represents, in part, incorrect behavior.
        local s = box.prepare([[SELECT $1, :a;]])
        local exp = {
            {
                name = "$1",
                type = "ANY",
            },
            {
                name = ":a",
                type = "ANY",
            },
        }
        t.assert_equals(s.params, exp)
        res = box.execute(s.stmt_id, {{[':a'] = 1}})
        t.assert_equals(res.rows, {{1, 1}})

        local s = box.prepare([[SELECT :a, $1;]])
        local exp = {
            {
                name = ":a",
                type = "ANY",
            },
        }
        t.assert_equals(s.params, exp)
        res = box.execute(s.stmt_id, {{[':a'] = 1}})
        t.assert_equals(res.rows, {{1, 1}})

        box.execute([[CREATE TABLE t (id INT PRIMARY KEY, x INT);]])
        box.space.t:insert({1, 10})
        box.space.t:insert({2, 20})

        box.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        res = box.execute('SELECT id FROM SEQSCAN t WHERE x = ? AND id = :a',
                          {20, {[':a'] = 2}})
        t.assert_equals(res.rows, {{2}})

        parameters = {100, {[':b'] = 2}, 200}
        res = box.execute([[SELECT id + ?, :b, id + ? FROM SEQSCAN t;]],
                          parameters)
        t.assert_equals(res.rows, {{101, 2, 201}, {102, 2, 202}})
        box.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        box.execute([[DROP TABLE t;]])
        box.execute([[SET SESSION "sql_named_var_default_null" = false;]])
    end)
end

g.test_sql_named_var_default_null = function()
    g.server:exec(function()
        local exp_err = "No value for parameter ':a'"
        local _, err = box.execute([[SELECT :a;]], {1})
        t.assert_equals(tostring(err), exp_err)

        local res = box.execute([[SELECT :a;]], {{[':a'] = 1}})
        t.assert_equals(res.rows, {{1}})

        res = box.execute([[SELECT ?;]], {1})
        t.assert_equals(res.rows, {{1}})

        res = box.execute([[SELECT $1;]], {1})
        t.assert_equals(res.rows, {{1}})

        box.execute([[SET SESSION "sql_named_var_default_null" = true;]])

        res = box.execute([[SELECT :a;]], {1})
        t.assert_equals(res.rows, {{nil}})

        box.execute([[SET SESSION "sql_named_var_default_null" = false;]])
    end)
end

g.test_sql_mixed_anon_vars = function()
    g.server:exec(function()
        local exp_err = "Mixing anonymous variables with other types "..
                        "of variables is not permitted"
        local _, err = box.execute([[SELECT :a, ?;]], {{[':a'] = 1}, 2})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT $1, ?;]], {1, 2})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT ?, :a;]], {1, {[':a'] = 2}})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT ?, $2;]], {1, 2})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT :a, ?, $1, ?;]], {{[':a'] = 1}, 2})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute([[SELECT ? UNION ALL SELECT $2;]], {1, 2})

        box.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        t.assert_equals(tostring(err), exp_err)

        local res = box.execute([[SELECT :a, ?;]], {{[':a'] = 1}, 2})
        t.assert_equals(res.rows, {{1, 2}})

        res = box.execute([[SELECT $1, ?;]], {1, 2})
        t.assert_equals(res.rows, {{1, 2}})

        res = box.execute([[SELECT ?, :a;]], {1, {[':a'] = 2}})
        t.assert_equals(res.rows, {{1, 2}})

        res = box.execute([[SELECT ?, $2;]], {1, 2})
        t.assert_equals(res.rows, {{1, 2}})

        res = box.execute([[SELECT :a, ?, $1, ?;]], {{[':a'] = 1}, 2})
        t.assert_equals(res.rows, {{1, 2, 1, 2}})

        res = box.execute([[SELECT ? UNION ALL SELECT $2;]], {1, 2})
        t.assert_equals(res.rows, {{1}, {2}})

        box.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])
    end)
end

g = t.group("bind2", {{remote = true}, {remote = false}})

g.before_all(function(cg)
    cg.server = server:new({alias = 'master'})
    cg.server:start()
    cg.server:exec(function(remote)
        box.execute([[SET SESSION "sql_seq_scan" = true;]])
        local cn
        local netbox = require('net.box')
        local execute
        if remote then
            box.schema.user.create('test_user', {password = 'test'})
            box.schema.user.grant('test_user',
                                  'read, write, execute', 'universe')
            box.schema.user.grant('test_user', 'create', 'space')
            cn = netbox.connect(box.cfg.listen,
                                {user = 'test_user', password = 'test'})
            execute = function(...) return cn:execute(...) end
        else
            execute = function(...)
                local res, err = box.execute(...)
                if err ~= nil then
                    error(err)
                end
                return res
            end
        end
        rawset(_G, 'execute', execute)
        rawset(_G, 'cn', cn)
    end, {cg.params.remote})
end)

g.after_all(function(cg)
    cg.server:exec(function(remote)
        if remote then
            _G.cn:close()
            box.schema.user.drop('test_user')
        end;
    end, {cg.params.remote})
    cg.server:drop()
end)

-- gh-3401: box.execute parameter binding.
g.test_3401_box_execute_parameter_binding = function(cg)
    cg.server:exec(function()
        box.execute('CREATE TABLE test (id INT PRIMARY KEY, a NUMBER, b TEXT);')
        box.space.test:replace{1, 2, '3'}
        box.space.test:replace{7, 8.5, '9'}
        box.space.test:replace{10, 11, box.NULL}

        local parameters = {}
        parameters[1] = {}
        parameters[1][':value'] = 1
        local sql = 'SELECT * FROM test WHERE id = :value;'
        local res = _G.execute(sql, parameters)
        t.assert_equals(res.rows, {{1, 2, '3'}})

        res = _G.execute('SELECT ?, ?, ?;', {1, 2, 3})
        t.assert_equals(res.rows, {{1, 2, 3}})

        _G.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        parameters = {}
        parameters[1] = 10
        parameters[2] = {}
        parameters[2]['@value2'] = 12
        parameters[3] = {}
        parameters[3][':value1'] = 11
        res = _G.execute('SELECT ?, :value1, @value2', parameters)
        t.assert_equals(res.rows, {{10, 11, 12}})

        parameters = {}
        parameters[1] = {}
        parameters[1][':value3'] = 1
        parameters[2] = 2
        parameters[3] = {}
        parameters[3][':value1'] = 3
        parameters[4] = 4
        parameters[5] = 5
        parameters[6] = {}
        parameters[6]['@value2'] = 6
        sql = 'SELECT :value3, ?, :value1, ?, ?, @value2, ?, :value3;'
        res = _G.execute(sql, parameters)
        t.assert_equals(res.rows, {{1, 2, 3, 4, 5, 6, nil, 1}})
        _G.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        -- Try not-integer types.
        local msgpack = require('msgpack')
        sql = 'SELECT ?, ?, ?, ?, ?;'
        res = _G.execute(sql, {'abc', -123.456, msgpack.NULL, true, false})
        t.assert_equals(res.rows, {{'abc', -123.456, nil, true, false}})

        _G.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        -- Try to replace '?' in meta with something meaningful.
        res = _G.execute('SELECT ? AS kek, ? AS kek2;', {1, 2})
        t.assert_equals(res.rows, {{1, 2}})
        _G.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        -- Try to bind not existing name.
        parameters = {}
        parameters[1] = {}
        parameters[1]['name'] = 300

        local exp_err = {
            message = "Parameter 'name' was not found in the statement",
            name = "SQL_BIND_NOT_FOUND",
            parameter = "'name'",
        }
        sql = 'SELECT ? AS kek'
        t.assert_error_covers(exp_err, _G.execute, sql, parameters)

        -- Try too many parameters in a statement.
        exp_err = {
            message = "SQL bind parameter limit reached: 65000",
            name = "SQL_BIND_PARAMETER_MAX",
        }
        sql = 'SELECT '..
              string.rep('?, ', box.schema.SQL_BIND_PARAMETER_MAX)..'?;'
        t.assert_error_covers(exp_err, _G.execute, sql)

        -- Try too many parameter values.
        sql = 'SELECT ?;'
        parameters = {}
        for i = 1, box.schema.SQL_BIND_PARAMETER_MAX + 1 do
            parameters[i] = i
        end

        exp_err = {
            message = "SQL bind parameter limit reached: 65001",
            name = "SQL_BIND_PARAMETER_MAX",
        }
        t.assert_error_covers(exp_err, _G.execute, sql, parameters)

        --
        -- Errors during parameters binding.
        --
        -- Try value > INT64_MAX. sql can't bind it, since it has no
        -- suitable method in its bind API.
        res = _G.execute('SELECT ? AS big_uint;', {0xefffffffffffffff})
        t.assert_equals(res.rows, {{17293822569102704640}})
        -- Bind incorrect parameters.
        parameters = {}
        parameters[1] = {}
        parameters[1][100] = 200
        local ok = pcall(_G.execute, 'SELECT ?', parameters)
        t.assert_equals(ok, false)
        parameters = {}
        parameters[1] = {}
        parameters[1][':value'] = {kek = 300}
        res = _G.execute('SELECT :value;', parameters)
        t.assert_equals(res.rows, {{{kek = 300}}})

        box.execute('DROP TABLE test;')

        exp_err = "Failed to execute SQL statement: "..
                  "The number of parameters is too large"
        local _, err = box.execute('SELECT ?;', {1, 2})
        t.assert_equals(tostring(err), exp_err)

        _, err = box.execute('SELECT $2;', {1, 2, 3})
        t.assert_equals(tostring(err), exp_err)
    end)
end

-- gh-3810: bind values of integer in range up to 2^64 - 1.
g.test_3810_bind_values_of_integer_in_range_up = function(cg)
    cg.server:exec(function()
        local res = _G.execute('SELECT ? ', {18446744073709551615ULL})
        t.assert_equals(res.rows,  {{18446744073709551615ULL}})
    end)
end

-- gh-4206: make sure that VARBINARY values can be bound.
g.test_4206_bind_varbinary = function(cg)
    cg.server:exec(function()
        local varbinary = require('varbinary')
        local res = _G.execute("SELECT TYPEOF(?);", {varbinary.new('\x12\34')})
        t.assert_equals(res.rows, {{"varbinary"}})
    end)
end

-- gh-4566: bind variable to LIKE argument resulted to crash.
g.test_4566_bind_variable_LIKE_argument_resulted_to_crash = function(cg)
    cg.server:exec(function()
        box.execute("CREATE TABLE t (id INT PRIMARY KEY, a TEXT);")
        local res = box.execute("SELECT * FROM t WHERE a LIKE ?;", {'a%'})
        t.assert_equals(res.rows, {})

        box.execute("INSERT INTO t VALUES (1, 'aA'), (2, 'Ba'), (3, 'A');")
        res = box.execute("SELECT * FROM t WHERE a LIKE ?;", {'a%'})
        t.assert_equals(res.rows, {{1, 'aA'}})

        box.space.t:drop()
    end)
end

--
-- Make sure bind variables in a compound SELECT are numbered in the order
-- they appear in the query, regardless of the compound part they belong to.
--
g.test_bind_numbering_in_compound_select = function(cg)
    cg.server:exec(function()
        _G.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        local sql = [[SELECT ?, 1 UNION SELECT $2, 2 UNION SELECT ?, 3;]]
        local res = _G.execute(sql, {1, 2, 3})
        t.assert_equals(res.rows, {{1, 1}, {2, 2}, {3, 3}})
        _G.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])

        sql = [[SELECT ? UNION ALL SELECT ? UNION ALL SELECT ?;]]
        res = _G.execute(sql, {10, 20, 30})
        t.assert_equals(res.rows, {{10}, {20}, {30}})

        _G.execute([[SET SESSION "sql_mixed_anon_vars" = true;]])
        res = _G.execute([[VALUES (?, 1), ($2, 2), (?, 3);]], {1, 2, 3})
        t.assert_equals(res.rows, {{1, 1}, {2, 2}, {3, 3}})
        _G.execute([[SET SESSION "sql_mixed_anon_vars" = false;]])
    end)
end
