local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_each(function(cg)
    cg.server = server:new({box_cfg = {
        election_mode = 'manual',
    }})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_promote_with_local_tail = function(cg)
    cg.server:exec(function()
        require('compat').replication_synchro_timeout = 'new'
        box.ctl.promote()
        local sync = box.schema.space.create('sync', {is_sync = true})
        sync:create_index('pk')
        local loc = box.schema.space.create('loc', {is_local = true})
        loc:create_index('pk')

        -- Neither transaction can finish: the first needs a second ACK,
        -- and the local transaction must wait for the first.
        box.cfg{replication_synchro_quorum = 2}
        local local_lsn = box.info.vclock[0] or 0
        box.begin()
        sync:insert{1}
        box.commit{wait = 'submit'}
        box.begin()
        loc:insert{2}
        box.commit{wait = 'submit'}

        -- The local write follows the synchronous write in WAL. Wait for
        -- its completion so both limbo entries have their LSNs assigned.
        t.helpers.retrying({}, function()
            t.assert_gt(box.info.vclock[0] or 0, local_lsn)
        end)
        t.assert_equals(box.info.synchro.queue.len, 2)
        t.assert_gt(box.info.vclock[box.info.id], box.info.vclock[0])

        -- Manual demotion leaves the queue owned by this instance, but
        -- stops it from confirming transactions when quorum is lowered.
        box.ctl.demote()
        t.assert_equals(box.info.election.state, 'follower')
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
        t.assert_equals(box.info.synchro.queue.len, 2)
        box.cfg{replication_synchro_quorum = 1}

        -- PROMOTE must use the global LSN range. Taking the local tail's
        -- smaller LSN as the upper bound falsely reports split-brain.
        box.ctl.promote()

        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(sync:select{}, {{1}})
        t.assert_equals(loc:select{}, {{2}})
    end)
end
