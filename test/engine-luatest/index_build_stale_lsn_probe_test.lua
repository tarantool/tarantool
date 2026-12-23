local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_stale_lsn_probe', {
    {cache = 0},
    {cache = 1024 * 1024},
})

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {
        vinyl_cache = cg.params.cache,
        memtx_use_mvcc_engine = true,
    }})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_build_after_reader_resumes = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local log = require('log')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        s:insert{1, 10}
        s:insert{2, 20}

        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local source = fiber.new(function() s:replace{1, 100} end)
        source:set_joinable(true)
        t.helpers.retrying({}, function()
            local row = box.atomic({txn_isolation = 'read-committed'},
                                  function() return s:get{1} end)
            t.assert_equals(row, {1, 100})
        end)

        local captured = fiber.channel(1)
        local resume = fiber.channel(1)
        local reader = fiber.new(function()
            box.begin({txn_isolation = 'read-committed'})
            for _, row in s:pairs() do
                if row[1] == 1 then
                    captured:put(row:totable())
                    resume:get()
                end
            end
            box.commit()
        end)
        reader:set_joinable(true)
        t.assert_equals(captured:get(5), {1, 100})

        -- Commit removes the cached first row. Continuing the iterator
        -- caches the second row and restores its saved predecessor.
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert(source:join(5))
        resume:put(true)
        t.assert(reader:join(5))

        log.info('STALE_LSN_PROBE starting build, cache=%d',
                 box.cfg.vinyl_cache)
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        log.info('STALE_LSN_PROBE build finished')
        t.assert_equals(s.index.sk:select{}, {{2, 20}, {1, 100}})
    end)
end
