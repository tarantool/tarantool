local t = require('luatest')
local server = require('luatest.server')
local g = t.group('gh_4714_replication_group')

local function wait_for_follow(replica, upstream)
    t.helpers.retrying({timeout = 120}, replica.assert_follows_upstream,
                       replica, upstream:get_instance_id())
end

g.before_all(function(cg)
    cg.master = server:new({alias = 'master'})
    cg.master:start()
    cg.other = server:new({alias = 'other', box_cfg = {
        replication = cg.master.net_box_uri,
    }})
    cg.other:start()
    cg.master:exec(function(uri)
        box.cfg{replication = uri}
    end, {cg.other.net_box_uri})
end)

g.after_all(function(cg)
    cg.other:drop()
    cg.master:drop()
end)

--
-- Registration is irreversible, so each test needs a fresh anonymous replica.
--
local function new_replica(cg)
    local replica = server:new({alias = 'replica', box_cfg = {
        replication = cg.master.net_box_uri,
        replication_anon = true,
        read_only = true,
        bootstrap_strategy = 'legacy',
        replication_connect_quorum = 1,
        replication_sync_timeout = 120,
    }})
    replica:start()
    return replica
end

local function drop_replica(cg, replica)
    local id = replica:get_instance_id()
    replica:drop()
    if id ~= 0 then
        cg.other:exec(function(id) box.space._cluster:delete{id} end, {id})
        cg.master:wait_for_vclock_of(cg.other)
    end
end

--
-- Changing both options must register on the new upstream without subscribing
-- there anonymously first. SUBSCRIBE leaves a downstream entry even after
-- disconnecting, whereas REGISTER creates a replica without a downstream.
--
g.test_register_on_new_upstream = function(cg)
    local replica = new_replica(cg)
    cg.master:exec(function() box.cfg{read_only = true} end)
    cg.other:exec(function(uuid)
        rawset(_G, 'check_registration', function(_, tuple)
            if tuple ~= nil and tuple[2] == uuid then
                local replica = box.info.replication_anon()[uuid]
                t.assert_equals(replica.downstream, nil)
            end
            return tuple
        end)
        box.space._cluster:before_replace(_G.check_registration)
    end, {replica:get_instance_uuid()})
    replica:exec(function(uri, old_id)
        box.cfg{
            replication = uri,
            replication_anon = false,
        }
        t.assert_not(box.cfg.replication_anon)
        t.assert_not_equals(box.info.id, 0)
        t.assert_equals(box.cfg.replication, {uri})
        t.assert_equals(box.info.replication[old_id].upstream, nil)
    end, {cg.other.net_box_uri, cg.master:get_instance_id()})
    wait_for_follow(replica, cg.other)
    cg.other:exec(function()
        box.space._cluster:before_replace(nil, _G.check_registration)
        _G.check_registration = nil
    end)
    cg.master:exec(function() box.cfg{read_only = false} end)
    drop_replica(cg, replica)
end

--
-- A failed registration may already have replaced the appliers. Restore both
-- the configured upstream list and the connections to those upstreams.
--
g.test_failed_registration = function(cg)
    local replica = new_replica(cg)
    cg.other:exec(function(uuid)
        rawset(_G, 'reject_registration', function(_, tuple)
            if tuple ~= nil and tuple[2] == uuid then
                error('Reject registration')
            end
            return tuple
        end)
        box.space._cluster:before_replace(_G.reject_registration)
    end, {replica:get_instance_uuid()})
    replica:exec(function(uri, new_id)
        local replication = box.cfg.replication
        t.assert_error_msg_contains('Reject registration', box.cfg, {
            replication = uri,
            replication_anon = false,
        })
        t.assert_equals(box.cfg.replication, replication)
        t.assert(box.cfg.replication_anon)
        t.assert_equals(box.info.id, 0)
        t.assert_equals(box.info.replication[new_id].upstream, nil)
    end, {cg.other.net_box_uri, cg.other:get_instance_id()})
    wait_for_follow(replica, cg.master)
    cg.other:exec(function()
        box.space._cluster:before_replace(nil, _G.reject_registration)
        _G.reject_registration = nil
    end)
    drop_replica(cg, replica)
end

--
-- Cancellation also prevents reconnecting to the old upstreams. The fallback
-- must disconnect without changing the replica's anonymous status.
--
g.test_cancel_registration = function(cg)
    local replica = new_replica(cg)
    cg.other:exec(function(uuid)
        local fiber = require('fiber')
        rawset(_G, 'registering', false)
        rawset(_G, 'release_registration', fiber.channel(1))
        rawset(_G, 'delay_registration', function(_, tuple)
            if tuple ~= nil and tuple[2] == uuid then
                _G.registering = true
                _G.release_registration:get()
                error('Reject registration')
            end
            return tuple
        end)
        box.space._cluster:before_replace(_G.delay_registration)
    end, {replica:get_instance_uuid()})
    replica:exec(function(uri)
        local fiber = require('fiber')
        local f = fiber.create(function()
            return pcall(box.cfg, {
                replication = uri,
                replication_anon = false,
            })
        end)
        f:set_joinable(true)
        rawset(_G, 'cfg_fiber', f)
    end, {cg.other.net_box_uri})
    cg.other:exec(function()
        t.helpers.retrying({timeout = 120}, function()
            t.assert(_G.registering)
        end)
    end)
    replica:exec(function()
        _G.cfg_fiber:cancel()
        local joined, ok, err = _G.cfg_fiber:join()
        _G.cfg_fiber = nil
        t.assert(joined)
        t.assert_not(ok)
        t.assert_equals(err.type, 'FiberIsCancelled')
        t.assert_equals(box.cfg.replication, {})
        t.assert(box.cfg.replication_anon)
        t.assert_equals(box.info.id, 0)
        for _, replica in pairs(box.info.replication) do
            t.assert_equals(replica.upstream, nil)
        end
    end)
    cg.other:exec(function()
        _G.release_registration:put(true)
        box.space._cluster:before_replace(nil, _G.delay_registration)
        _G.delay_registration = nil
        _G.release_registration = nil
        _G.registering = nil
    end)
    drop_replica(cg, replica)
end

--
-- An unsupported transition must not apply the new upstream list first.
--
g.test_reject_anonymous = function(cg)
    wait_for_follow(cg.other, cg.master)
    cg.other:exec(function(master_id)
        box.cfg{read_only = true}
        local replication = box.cfg.replication
        t.assert_error_msg_contains(
            'cannot be turned on after bootstrap has finished', box.cfg, {
                replication = {},
                replication_anon = true,
            })
        t.assert_equals(box.cfg.replication, replication)
        t.assert_not(box.cfg.replication_anon)
        t.assert_equals(box.info.replication[master_id].upstream.status,
                        'follow')
        box.cfg{read_only = false}
    end, {cg.master:get_instance_id()})
end

--
-- Validate upstream URIs before attempting irreversible registration.
--
g.test_invalid_replication = function(cg)
    local replica = new_replica(cg)
    wait_for_follow(replica, cg.master)
    replica:exec(function(master_id)
        local replication = box.cfg.replication
        t.assert_error_covers({code = box.error.CFG}, box.cfg, {
            replication = 'localhost:',
            replication_anon = false,
        })
        t.assert_equals(box.cfg.replication, replication)
        t.assert(box.cfg.replication_anon)
        t.assert_equals(box.info.id, 0)
        t.assert_equals(box.info.replication[master_id].upstream.status,
                        'follow')
    end, {cg.master:get_instance_id()})
    drop_replica(cg, replica)
end
