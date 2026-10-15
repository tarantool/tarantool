local server = require('luatest.server')
local t = require('luatest')

local g = t.group(nil, t.helpers.matrix({
    memtx_use_mvcc_engine = {false, true},
}))

g.before_each(function(cg)
    cg.server = server:new({box_cfg = {
        instance_uuid = 'cccccccc-cccc-cccc-cccc-cccccccccccc',
        memtx_use_mvcc_engine = cg.params.memtx_use_mvcc_engine,
    }})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

-- gh-13846: Reject an existing UUID even if its letter case differs.
g.test_insert_checks_decoded_uuid = function(cg)
    cg.server:exec(function()
        local cluster = box.space._cluster
        local uuid = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        cluster:insert{2, uuid}
        t.assert_error_msg_contains(
            'registration with an already registered UUID',
            cluster.insert, cluster, {3, uuid:upper()})
        t.assert_equals(cluster:get{3}, nil)
        t.assert_equals(box.info.replication[2].uuid, uuid)
        t.assert_equals(box.info.replication[3], nil)
    end)
end

g.test_uuid_lookup_ignores_case = function(cg)
    cg.server:exec(function()
        local id = box.info.id
        local uuid = box.info.uuid
        box.space._cluster:update(id, {{'=', 2, uuid:upper()}})
        t.assert_equals(box.info.id, id)
        t.assert_equals(box.info.uuid, uuid)
        box.cfg{instance_name = 'master'}
        t.assert_equals(box.info.id, id)
        t.assert_equals(box.info.name, 'master')
        t.assert_equals(box.space._cluster:count(), 1)
        t.assert_equals(
            box.space._cluster:get{id}, {id, uuid:upper(), 'master'})
    end)
end
