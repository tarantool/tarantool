local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_own_keys', t.helpers.matrix{
    engine = {'memtx', 'vinyl'},
})

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        rawset(_G, 'index_build_own_keys', {})
        _G.index_build_own_keys.start = function()
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
            local f = fiber.new(function()
                s:create_index('sk', {parts = {{2, 'unsigned'}}})
            end)
            f:set_joinable(true)
            t.helpers.retrying({}, function()
                t.assert(box.space._index_local:get{s.id, 1})
            end)
            return f
        end
        _G.index_build_own_keys.finish = function(f)
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
            local ok, err = f:join(10)
            t.assert(ok, tostring(err))
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
            local rows = s.index.sk:select{}
            table.sort(rows, function(a, b) return a[1] < b[1] end)
            t.assert_equals(rows, s:select{})
        end
    end, {cg.params.engine})
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        box.rollback()
        box.space.test:drop()
        rawset(_G, 'index_build_own_keys', nil)
    end)
end)

g.test_repeated_key_and_savepoint = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_own_keys.start()
        box.begin()
        s:delete{1}
        s:insert{31, 10}
        for _ = 1, 128 do
            local svp = box.savepoint()
            s:replace{31, 700}
            s:insert{32, 10}
            s:delete{31}
            s:insert{33, 700}
            box.rollback_to_savepoint(svp)
            t.assert_error_covers({code = box.error.TUPLE_FOUND},
                                  s.insert, s, {32, 10})
            s:replace{31, 10}
        end
        s:insert{32, 700}
        box.commit()
        _G.index_build_own_keys.finish(f)
        t.assert_equals(s.index.sk:get{10}, {31, 10})
        t.assert_equals(s.index.sk:get{700}, {32, 700})
    end)
end

g.test_deleting_duplicate_source_owners = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        s:replace{20, 10}
        s:replace{21, 10}
        local f = _G.index_build_own_keys.start()
        box.begin()
        s:delete{20}
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.insert, s, {31, 10})
        local svp = box.savepoint()
        s:delete{21}
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.insert, s, {31, 10})
        s:delete{1}
        s:insert{31, 10}
        box.rollback_to_savepoint(svp)
        -- Removing an own INSERT restores the conditional deletes, including
        -- the owner that was deleted before the savepoint.
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.insert, s, {32, 10})
        s:delete{1}
        s:delete{21}
        s:insert{32, 10}
        box.commit()
        _G.index_build_own_keys.finish(f)
        t.assert_equals(s.index.sk:get{10}, {32, 10})
    end)
end

g.test_delete_checks_current_physical_owner = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        s:replace{20, 700}
        local f = _G.index_build_own_keys.start()
        box.begin()
        s:delete{20}
        local writer = fiber.new(function() s:replace{1, 700} end)
        writer:set_joinable(true)
        t.assert(writer:join())
        -- A DELETE does not claim key 700 or cache its physical owner. The
        -- writer can fill this key, and the next INSERT must see that owner.
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.insert, s, {31, 700})
        box.commit()
        _G.index_build_own_keys.finish(f)
        t.assert_equals(s.index.sk:get{700}, {1, 700})
    end)
end

g.test_many_distinct_keys_after_savepoint = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_own_keys.start()
        box.begin()
        for i = 1, 256 do s:insert{i + 100, i + 1000} end
        local svp = box.savepoint()
        for i = 1, 256 do s:replace{i + 100, i + 2000} end
        box.rollback_to_savepoint(svp)
        for i = 1, 256 do
            t.assert_error_covers({code = box.error.TUPLE_FOUND},
                                  s.insert, s, {i + 1000, i + 1000})
            s:insert{i + 1000, i + 2000}
        end
        box.commit()
        _G.index_build_own_keys.finish(f)
    end)
end
