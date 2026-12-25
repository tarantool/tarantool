local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl_stmt', t.helpers.matrix{
    outcome = {'commit', 'prepare_error', 'wal_error'},
})

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_statement_groups = function(cg)
    cg.server:exec(function(outcome)
        local fiber = require('fiber')
        local s1 = box.schema.space.create('first', {engine = 'vinyl'})
        local s2 = box.schema.space.create('second', {engine = 'vinyl'})
        local other = box.schema.space.create('other')
        s1:create_index('pk')
        s2:create_index('pk')
        other:create_index('pk')
        for i = 1, 30 do
            s1:insert{i, {i * 10, i * 10 + 1}}
            s2:insert{i, 'payload', {i * 10, i * 10 + 1}}
        end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builds = {}
        for i, s in ipairs({s1, s2}) do
            local build = fiber.new(function()
                s:create_index('sk', {
                    unique = false,
                    parts = {{i + 1, 'unsigned', path = '[*]'}},
                })
            end)
            build:set_joinable(true)
            table.insert(builds, build)
            t.helpers.retrying({}, function()
                local cursor = box.space._index_local:get{s.id, 1}
                t.assert(cursor)
                t.assert_ge(cursor[3][1], 2)
            end)
        end
        box.begin()
        for i = 1, 20 do
            s1:replace{1, {100 + i, 100 + i, 200 + i}}
            -- Empty Vinyl statements share the preceding group's savepoint.
            -- Statements of another engine may be interspersed among them.
            for j = 1, 3 do
                s1:delete{1000 + j}
                other:replace{i * 10 + j}
            end
            s2:replace{1, 'changed', {300 + i, 400 + i}}
            s2:delete{1000}
        end
        local svp = box.savepoint()
        s1:replace{2, {900, 901, 902}}
        s2:replace{2, 'rolled back', {900, 901}}
        box.rollback_to_savepoint(svp)
        if outcome == 'prepare_error' then
            -- Fail after one source's DELETE/INSERT and the next source's
            -- multikey DELETE have been added to their statement groups.
            box.error.injection.set('ERRINJ_VY_STMT_ALLOC_COUNTDOWN', 3)
        elseif outcome == 'wal_error' then
            box.error.injection.set('ERRINJ_WAL_WRITE', true)
        end
        if outcome == 'commit' then
            box.commit()
        else
            t.assert_error(box.commit)
        end
        box.error.injection.set('ERRINJ_VY_STMT_ALLOC_COUNTDOWN', -1)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local retry = {}
        for i, build in ipairs(builds) do
            local ok, err = build:join(10)
            if not ok then
                t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
                table.insert(retry, i)
            end
        end
        -- Publishing one DDL may invalidate the other DDL's old read view.
        -- Both hidden indexes were maintained during the transaction above.
        for _, i in ipairs(retry) do
            local s = ({s1, s2})[i]
            s:create_index('sk', {
                unique = false,
                parts = {{i + 1, 'unsigned', path = '[*]'}},
            })
        end
        if outcome == 'commit' then
            t.assert_equals(s1:get{1}, {1, {120, 120, 220}})
            t.assert_equals(s2:get{1}, {1, 'changed', {320, 420}})
        else
            t.assert_equals(s1:get{1}, {1, {10, 11}})
            t.assert_equals(s2:get{1}, {1, 'payload', {10, 11}})
            t.assert_equals(other:select{}, {})
        end
        for i, s in ipairs({s1, s2}) do
            t.assert_equals(s.index.sk:count(), s:count() * 2)
            for _, tuple in s:pairs() do
                local keys = tuple[i + 1]
                for _, key in ipairs(keys) do
                    local found = false
                    for _, indexed in s.index.sk:pairs{key} do
                        found = found or indexed[1] == tuple[1]
                    end
                    t.assert(found)
                end
            end
            t.assert_equals(s.index.sk:select{900}, {})
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        end
    end, {cg.params.outcome})
end
