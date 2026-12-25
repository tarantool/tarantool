local server = require('luatest.server')
local t = require('luatest')

local g = t.group("view_delayed_wal", {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({alias = 'master'})
    cg.server:start()
    cg.server:exec(function(engine)
        local sql = [[SET SESSION "sql_default_engine" = '%s']]
        box.execute(sql:format(engine))
    end, {cg.params.engine})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_view_delayed_wal = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection

        -- View reference counters are incremented before firing
        -- on_commit triggers (i.e. before being written into WAL), so
        -- it is impossible to drop a space referenced by a created, but
        -- *still* not yet committed view.
        box.execute('CREATE TABLE t1(id INT PRIMARY KEY)')
        local function create_view()
            box.execute('CREATE VIEW v1 AS SELECT * FROM t1')
        end
        local function drop_index_t1()
            box.space._index:delete{box.space.t1.id, 0}
        end
        local function drop_space_t1()
            box.space._space:delete{box.space.t1.id}
        end
        t.assert_equals(errinj.set('ERRINJ_WAL_DELAY', true), 'ok')

        fiber.create(create_view)
        fiber.create(drop_index_t1)
        fiber.create(drop_space_t1)
        t.assert_equals(errinj.set('ERRINJ_WAL_DELAY', false), 'ok')
        fiber.sleep(0.1)
        t.assert_not_equals(box.space.t1, nil)
        t.assert_not_equals(box.space.v1, nil)

        --
        -- In the same way, we have to drop all referenced spaces before
        -- dropping view, since view reference counter of space to be
        -- dropped is checked before firing on_commit trigger.
        --
        box.execute('CREATE TABLE t2 (id INT PRIMARY KEY)')
        box.execute('CREATE VIEW view2 AS SELECT * FROM t2')

        local function drop_view()
            box.space._space:delete{box.space.view2.id}
        end
        local function drop_index_t2()
            box.space._index:delete{box.space.t2.id, 0}
        end
        local function drop_space_t2()
            box.space._space:delete{box.space.t2.id}
        end

        t.assert_equals(errinj.set('ERRINJ_WAL_DELAY', true), 'ok')
        fiber.create(drop_index_t2)
        fiber.create(drop_space_t2)
        fiber.create(drop_view)
        t.assert_equals(errinj.set('ERRINJ_WAL_DELAY', false), 'ok')
        fiber.sleep(0.1)
        t.assert_equals(box.space._space:get{box.space.t2.id}['name'], 't2')
        t.assert_equals(box.space.view2, nil)
    end)
end
