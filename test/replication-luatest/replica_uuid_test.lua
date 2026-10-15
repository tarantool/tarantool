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

-- gh-13667: Check UUID uniqueness by value on update.
g.test_uuid_update_checks_decoded_uuid = function(cg)
    cg.server:exec(function()
        local cluster = box.space._cluster
        local first = {2, 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'first'}
        local second = {3, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'second'}
        cluster:insert(first)
        cluster:insert(second)
        t.assert_error_msg_contains(
            'UUID update when the new UUID is already registered',
            cluster.update, cluster, 2, {{'=', 2, second[2]:upper()}})
        t.assert_equals(cluster:get{2}, first)
        t.assert_equals(cluster:get{3}, second)
        t.assert_equals(box.info.replication[2].uuid, first[2])
        t.assert_equals(box.info.replication[3].uuid, second[2])
    end)
end
