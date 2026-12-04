local t = require('luatest')
local server = require('luatest.server')

local g = t.group(nil, t.helpers.matrix{index = {'pk', 'sk'}})

g.before_all(function(cg)
    cg.server = server:new{box_cfg = {memtx_use_mvcc_engine = true}}
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

-- Index creation must not let a reader observe only part of an atomic update.
g.test_index_create_read_view = function(cg)
    cg.server:exec(function(index_name)
        local fiber = require('fiber')
        local left = box.schema.space.create('left')
        left:create_index('pk')
        left:insert{1, 'old'}
        local right = box.schema.space.create('right')
        right:create_index('pk')
        right:insert{1, 'old'}

        local ready = fiber.channel(1)
        local resume = fiber.channel(1)
        local reader = fiber.new(function()
            box.begin()
            t.assert_equals(left:get{1}, {1, 'old'})
            ready:put(true)
            resume:get()

            t.assert_equals(left:get{1}, {1, 'old'})
            local index = box.space.right.index[index_name]
            local key = index_name == 'pk' and {1} or {'new'}
            local conflict = {code = box.error.TRANSACTION_CONFLICT}
            t.assert_error_covers(conflict, index.get, index, key)
            t.assert_error_covers(conflict, box.commit)
        end)
        reader:set_joinable(true)

        ready:get()
        box.begin()
        left:replace{1, 'new'}
        right:replace{1, 'new'}
        box.commit()

        right:create_index('sk', {parts = {{2, 'string'}}})
        resume:put(true)
        t.assert(reader:join())
        t.assert_equals(left:get{1}, {1, 'new'})
        t.assert_equals(right:get{1}, {1, 'new'})
    end, {cg.params.index})
end
