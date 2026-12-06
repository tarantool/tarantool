-- Checks and calculations over a cluster configuration as a
-- whole: the group/replicaset/instance hierarchy, configurations
-- of particular instances, consistency of a replicaset.
--
-- Everything here is deduced from the configuration. Checks that
-- need a local snapshot or a loaded database are in configdata.
--
-- The module also provides an object that holds a verified
-- cluster configuration without choosing an instance the current
-- process is. Intended to be used as an immutable object.

local fun = require('fun')
local fio = require('fio')
local urilib = require('uri')
local instance_config = require('internal.config.instance_config')
local cluster_config = require('internal.config.cluster_config')

-- {{{ General-purpose utils

-- {'a', 'b', 'c'} => {a = true, b = true, c = true}
local function array2set(t)
    local res = {}
    for _, v in ipairs(t) do
        res[v] = true
    end
    return res
end

-- }}} General-purpose utils

-- Omit opts for startup and reload. For inspection, set detached to skip
-- defaults that depend on the installed vshard version, cwd to resolve
-- relative workdirs, and global when there is no selected instance.
local function prepare_iconfig(iconfig, names, opts)
    local iconfig_def = instance_config:apply_default(iconfig, opts)
    local vars = {
        instance_name = names.instance_name,
        replicaset_name = names.replicaset_name,
        group_name = names.group_name,
    }
    iconfig = instance_config:normalize(
        instance_config:apply_vars(iconfig, vars, opts, opts and opts.global))
    iconfig_def = instance_config:normalize(
        instance_config:apply_vars(iconfig_def, vars, opts))
    return iconfig, iconfig_def
end

local function build_iconfig(def, opts)
    local iconfig = cluster_config:instantiate(def.cconfig, def.instance_name)
    if def.collected then
        -- Preserve the coordinator's runtime defaults and substitutions.
        local vars = {instance_name = def.instance_name}
        def.iconfig = iconfig
        def.iconfig_def = instance_config:apply_vars(
            instance_config:apply_default(iconfig), vars)
        return
    end
    def.iconfig, def.iconfig_def = prepare_iconfig(iconfig, def, opts)
    if opts ~= nil and opts.detached then
        instance_config:validate(def.iconfig)
        instance_config:instance_uri(def.iconfig_def, 'peer')
    end
end

-- Instance object metatable.
--
-- Implements lazy configuration evaluation.
--
-- NB: Once the fields are assigned in the table, the __index
-- metamethod is not called for them.
local instance_def_mt = {
    __index = function(self, field)
        if field == 'iconfig' then
            build_iconfig(self)
            return self.iconfig
        elseif field == 'iconfig_def' then
            build_iconfig(self)
            return self.iconfig_def
        end
    end,
}

-- Create an instance definition object that provides access to
-- instance properties and configuration.
local function build_instances(cconfig, collected)
    assert(type(cconfig) == 'table')

    local res = {}

    for group_name, group in pairs(cconfig.groups or {}) do
        for replicaset_name, replicaset in pairs(group.replicasets or {}) do
            for instance_name, _ in pairs(replicaset.instances or {}) do
                assert(collected or res[instance_name] == nil)

                res[instance_name] = setmetatable({
                    cconfig = cconfig,
                    instance_name = instance_name,
                    replicaset_name = replicaset_name,
                    group_name = group_name,
                    replicaset = replicaset,
                    collected = collected,
                    -- Instance configuration is evaluated lazily,
                    -- on access to these fields.
                    iconfig = nil,
                    iconfig_def = nil,
                }, instance_def_mt)
            end
        end
    end

    return res
end

-- Filter out peers (instances of our replicaset) from all the
-- instances of the cluster.
local function build_peers(instances, replicaset_name)
    assert(type(instances) == 'table')
    assert(type(replicaset_name) == 'string')

    local res = {}

    for instance_name, def in pairs(instances) do
        assert(res[instance_name] == nil)
        if def.replicaset_name == replicaset_name then
            res[instance_name] = def
        end
    end

    return res
end

-- A couple of replication.failover specific checks.
local function validate_failover(found, peers, failover, leader)
    if failover ~= 'manual' then
        -- Verify that no leader is set in the "off", "election"
        -- or "supervised" failover mode.
        if leader ~= nil then
            error(('"leader" = %q option is set for replicaset %q of group ' ..
                '%q, but this option cannot be used together with ' ..
                'replication.failover = %q'):format(leader,
                found.replicaset_name, found.group_name, failover), 0)
        end
    end

    if failover ~= 'off' then
        -- Verify that peers in the given replicaset have no direct
        -- database.mode option set if the replicaset is configured
        -- with the "manual", "election" or "supervised" failover
        -- mode.
        --
        -- This check doesn't verify the whole cluster config, only
        -- the given replicaset.
        for peer_name, peer in pairs(peers) do
            local mode = instance_config:get(peer.iconfig, 'database.mode')
            if mode ~= nil then
                error(('database.mode = %q is set for instance %q of ' ..
                    'replicaset %q of group %q, but this option cannot be ' ..
                    'used together with replication.failover = %q'):format(mode,
                    peer_name, found.replicaset_name, found.group_name,
                    failover), 0)
            end
        end
    end

    if failover == 'manual' then
        -- Verify that the 'leader' option is set to a name of an
        -- existing instance from the given replicaset (or unset).
        if leader ~= nil and peers[leader] == nil then
            error(('"leader" = %q option is set for replicaset %q of group ' ..
                '%q, but instance %q is not found in this replicaset'):format(
                leader, found.replicaset_name, found.group_name, leader), 0)
        end
    end

    -- Verify that 'election_mode' is unset or null if
    -- 'failover: supervised'.
    --
    -- The actual box.cfg.election_mode value is deduced from
    -- failover.replicasets.<replicaset_name>.synchro_mode (and
    -- replication.anon).
    --
    -- Also, it is allowed to explicitly set the deduced value.
    if failover == 'supervised' then
        for peer_name, peer in pairs(peers) do
            local election_mode = instance_config:get(peer.iconfig_def,
                'replication.election_mode')
            local is_anon = instance_config:get(peer.iconfig_def,
                'replication.anon')

            -- This option is allowed only in the global scope,
            -- so it can't vary across peers of the same
            -- replicaset, but it is taken on each loop iteration
            -- for simplicity.
            local mode_path = {'failover', 'replicasets', found.replicaset_name,
                'synchro_mode'}
            local synchro_mode = instance_config:get(peer.iconfig_def,
                mode_path)

            -- The election_mode value is deduced automatically,
            -- but if a user set the same value explicitly, it is
            -- OK.
            local expected = 'off'
            if synchro_mode and not is_anon then
                expected = 'manual'
            end

            if election_mode ~= nil and election_mode ~= expected then
                error(('replication.election_mode = %q is set for instance ' ..
                    '%q of replicaset %q of group %q, but this option is ' ..
                    'to be deduced from ' ..
                    'failover.replicasets.%s.synchro_mode when ' ..
                    'replication.failover = "supervised"; the suggestion is ' ..
                    'to leave the replication.election_mode option ' ..
                    'unset'):format(election_mode, peer_name,
                    found.replicaset_name, found.group_name,
                    found.replicaset_name), 0)
            end
        end
    end

    -- Verify that 'election_mode' is 'off' if 'failover: off' or
    -- 'failover: manual'.
    --
    -- The alternative would be silent ignoring the election
    -- mode if failover mode is not 'election'.
    --
    -- For a while, a simple and straightforward approach is
    -- chosen: let the user create an explicit consistent
    -- configuration manually.
    --
    -- We can relax it in a future, though. For example, if two
    -- conflicting options are set in different scopes, we can
    -- ignore one from the outer scope.
    if failover ~= 'election' and failover ~= 'supervised' then
        for peer_name, peer in pairs(peers) do
            local election_mode = instance_config:get(peer.iconfig_def,
                'replication.election_mode')
            if election_mode ~= nil and election_mode ~= 'off' then
                error(('replication.election_mode = %q is set for instance ' ..
                    '%q of replicaset %q of group %q, but this option is ' ..
                    'only applicable if replication.failover = "election"; ' ..
                    'the replicaset is configured with replication.failover ' ..
                    '= %q; if this particular instance requires its own ' ..
                    'election mode, for example, if it is an anonymous ' ..
                    'replica, consider configuring the election mode ' ..
                    'specifically for this particular instance'):format(
                    election_mode, peer_name, found.replicaset_name,
                    found.group_name, failover), 0)
            end
        end
    end
end

local function validate_failover_members(instances, replicaset_name, replicaset,
                                         defer_templates)
    local function verify_instance_in_replicaset(instance_name)
        if defer_templates and instance_name:find('{{.-}}') then
            return
        end
        if instances[instance_name] == nil then
            error(('instance %s from replicaset %s specified in the '..
                   'failover.replicasets section doesn\'t exist')
                  :format(instance_name, replicaset_name), 0)
        end

        local instance_replicaset = instances[instance_name].replicaset_name
        if instance_replicaset ~= replicaset_name then
            error(('instance %s from replicaset %s is specified in ' ..
                   'the wrong replicaset %s in the failover.replicasets ' ..
                   'configuration section')
                  :format(instance_name, instance_replicaset,
                          replicaset_name), 0)
        end
    end

    for instance_name in pairs(replicaset.priority or {}) do
        verify_instance_in_replicaset(instance_name)
    end
    for _, instance_name in ipairs(replicaset.learners or {}) do
        verify_instance_in_replicaset(instance_name)
    end
end

local function validate_failover_config(instances, failover_config,
                                       defer_templates)
    if failover_config == nil or failover_config.replicasets == nil then
        return
    end

    local replicasets = {}
    for _, def in pairs(instances) do
        replicasets[def.replicaset_name] = true
    end

    for replicaset_name, replicaset in pairs(failover_config.replicasets) do
        if replicasets[replicaset_name] == nil then
            error(('replicaset %s specified in the failover configuration '..
                   'doesn\'t exist'):format(replicaset_name), 0)
        end

        validate_failover_members(instances, replicaset_name, replicaset,
                                  defer_templates)
    end
end

-- Verify replication.anon = true prerequisites.
--
-- First, it verifies that the given replicaset contains at least
-- one non-anonymous replica.
--
-- The key idea of the rest of the checks is that an anonymous
-- replica must be in the read-only mode.
--
-- Different failover modes control read-only/read-write mode in
-- different ways, so we need specific checks for each of them in
-- regard of an anonymous replica.
--
-- These checks don't verify the whole cluster config, only the
-- given replicaset.
local function validate_anon(found, peers, failover, leader)
    -- failover: <any>
    --
    -- A replicaset can't consist of only anonymous replicas.
    assert(next(peers) ~= nil)
    local found_non_anon = false
    for _, peer in pairs(peers) do
        local is_anon =
            instance_config:get(peer.iconfig_def, 'replication.anon')
        if not is_anon then
            found_non_anon = true
            break
        end
    end
    if not found_non_anon then
        error(('All the instances of replicaset %q of group %q are ' ..
            'configured as anonymous replicas; it effectively means that ' ..
            'the whole replicaset is read-only; moreover, it means that ' ..
            'default replication.peers construction logic will create ' ..
            'empty upstream list and each instance is de-facto isolated: ' ..
            'neither is connected to any other; this configuration is ' ..
            'forbidden, because it looks like there is no meaningful ' ..
            'use case'):format(found.replicaset_name, found.group_name), 0)
    end

    -- failover: off
    --
    -- An anonymous replica shouldn't be set to RW.
    if failover == 'off' then
        for peer_name, peer in pairs(peers) do
            local is_anon =
                instance_config:get(peer.iconfig_def, 'replication.anon')
            local mode =
                instance_config:get(peer.iconfig_def, 'database.mode')
            if is_anon and mode == 'rw' then
                error(('database.mode = "rw" is set for instance %q of ' ..
                    'replicaset %q of group %q, but this option cannot be ' ..
                    'used together with replication.anon = true'):format(
                    peer_name, found.replicaset_name, found.group_name), 0)
            end
        end
    end

    -- failover: manual
    --
    -- An anonymous replica can't be a leader.
    if failover == 'manual' and leader ~= nil then
        assert(peers[leader] ~= nil)
        local iconfig_def = peers[leader].iconfig_def
        local is_anon = instance_config:get(iconfig_def, 'replication.anon')
        if is_anon then
            error(('replication.anon = true is set for instance %q of ' ..
                'replicaset %q of group %q that is configured as a ' ..
                'leader; a leader can not be an anonymous replica'):format(
                leader, found.replicaset_name, found.group_name), 0)
        end
    end

    -- failover: election
    --
    -- An anonymous replica can be in `election_mode: off`, but
    -- not any other.
    --
    -- Let's look on illustrative examples below. The following
    -- one works.
    --
    -- replicasets:
    --   r-001:
    --     replication:
    --       failover: election
    --     instances:
    --       i-001: {}       # candidate
    --       i-002: {}       # candidate
    --       i-003: {}       # candidate
    --       i-004:          # off --------+
    --         replication:  #             +--> OK
    --           anon: true  # anonymous --+
    --
    -- All the non-anonymous instances have effective default
    -- 'replication.election_mode: candidate', while anonymous
    -- replicas default to 'off'.
    --
    -- However, the following example doesn't work.
    --
    -- replicasets:
    --   r-001:
    --     replication:
    --       failover: election
    --       election_mode: candidate # !!
    --     instances:
    --       i-001: {}       # candidate
    --       i-002: {}       # candidate
    --       i-003: {}       # candidate
    --       i-004:          # candidate --+
    --         replication:  #             +--> error
    --           anon: true  # anonymous --+
    --
    -- The default 'off' is not applied, because the explicit
    -- 'candidate' value is set in the replicaset scope. It can be
    -- fixed like so:
    --
    -- <...>
    --       i-004:
    --         replication:
    --           anon: true
    --           election_mode: off # !!
    if failover == 'election' then
        for peer_name, peer in pairs(peers) do
            local is_anon = instance_config:get(peer.iconfig_def,
                'replication.anon')
            local election_mode = instance_config:get(peer.iconfig_def,
                'replication.election_mode')
            if is_anon and election_mode ~= nil and election_mode ~= 'off' then
                error(('replication.election_mode = %q is set for instance ' ..
                    '%q of replicaset %q of group %q, but this option ' ..
                    'cannot be used together with replication.anon = true; ' ..
                    'consider setting replication.election_mode = "off" ' ..
                    'explicitly for this instance'):format(
                    election_mode, peer_name, found.replicaset_name,
                    found.group_name), 0)
            end
        end
    end
end

local function validate_misplacing(cconfig)
    for group_name, group_cfg in pairs(cconfig.groups) do
        if group_cfg.replicasets == nil or
                next(group_cfg.replicasets) == nil then
            error(('group %q should include at ' ..
                   'least one replicaset.'):format(group_name), 0)
        end

        for replicaset_name, replicaset_cfg in pairs(group_cfg.replicasets) do
            if replicaset_cfg.instances == nil or
                    next(replicaset_cfg.instances) == nil then
                error(('replicaset %q should include at ' ..
                       'least one instance.'):format(replicaset_name), 0)
            end
        end
    end
end

-- Perform checks related to the multi-master setup.
local function validate_multi_master(iconfig_def, peers)
    -- Several instances can be configured as RW simultaneously in
    -- the replication.failover = off mode. Nothing to verify
    -- otherwise.
    local failover = instance_config:get(iconfig_def, 'replication.failover')
    if failover ~= 'off' then
        return
    end

    -- Count RW instances.
    local rw_count = 0
    for _, peer in pairs(peers) do
        local mode = instance_config:get(peer.iconfig_def, 'database.mode')
        if mode == 'rw' then
            rw_count = rw_count + 1
        end
    end

    -- Zero or one RW instance -- nothing to verify.
    if rw_count < 2 then
        return
    end

    -- Verify that the autoexpelling is disabled.
    if instance_config:get(iconfig_def, 'replication.autoexpel.enabled') then
        error('replication.autoexpel.enabled = true doesn\'t support the ' ..
            'multi-master configuration', 0)
    end
end

local function validate_replicaset_names_are_unique(cconfig)
    local replicaset2group = {}

    for group_name, group in pairs(cconfig.groups) do
        for replicaset_name, _ in pairs(group.replicasets) do
            local dup_group_name = replicaset2group[replicaset_name]

            -- Currently, it's not possible to handle
            -- groups, replicasets, instances with the same
            -- names in the same subgroup. E.g. such cluster
            -- config are considered ok (gh-10917):
            -- * g-001
            --   * r-001
            --   * r-001 (duplicate)

            -- Duplicating replicaset name is found within
            -- distinct groups.
            if dup_group_name ~= nil then
                assert(group_name ~= dup_group_name)

                error(('found replicasets with the same name %q in the ' ..
                       'groups %q and %q.')
                      :format(replicaset_name, dup_group_name, group_name), 0)
            end

            replicaset2group[replicaset_name] = group_name
        end
    end
end

local function validate_instance_names_are_unique(cconfig)
    local instance2group = {}
    local instance2replicaset = {}

    for group_name, group in pairs(cconfig.groups) do
        for replicaset_name, replicaset in pairs(group.replicasets) do
            for instance_name, _ in pairs(replicaset.instances) do
                local dup_group_name = instance2group[instance_name]
                local dup_replicaset_name =
                    instance2replicaset[instance_name]

                -- Currently, it's not possible to handle
                -- groups, replicasets, instances with the same
                -- names in the same subgroup. E.g. such cluster
                -- config are considered ok (gh-10917):
                -- * g-001
                --   * r-001
                --     * i-001
                --     * i-001 (duplicate)

                -- Duplicating instance name is found within
                -- distinct replicasets.
                if group_name == dup_group_name then
                    assert(replicaset_name ~= dup_replicaset_name)

                    error(('found instances with the same name %q in ' ..
                           'the replicasets %q and %q in the group %q.')
                          :format(instance_name, dup_replicaset_name,
                                  replicaset_name, group_name), 0)
                end

                -- Duplicating instance name is found within
                -- distinct groups.
                if dup_group_name ~= nil then
                    assert(group_name ~= dup_group_name)
                    assert(replicaset_name ~= dup_replicaset_name)

                    error(('found instances with the same name %q in ' ..
                           'the replicaset %q in the group %q and in the ' ..
                           'replicaset %q in the group %q.')
                           :format(instance_name, dup_replicaset_name,
                                   dup_group_name, replicaset_name,
                                   group_name), 0)
                end

                assert(dup_replicaset_name == nil)

                instance2group[instance_name] = group_name
                instance2replicaset[instance_name] = replicaset_name
            end
        end
    end
end

-- Verify the group/replicaset/instance hierarchy.
local function validate_topology(cconfig)
    -- No topology information provided.
    if cconfig.groups == nil then
        return
    end

    validate_misplacing(cconfig)

    validate_replicaset_names_are_unique(cconfig)
    validate_instance_names_are_unique(cconfig)
end

-- Verify a replicaset from the point of view of the given
-- instance of this replicaset.
--
-- The instance is described by its name, its configuration with
-- applied defaults and its location in the cluster configuration:
-- a table with the group_name, replicaset_name and replicaset
-- fields, see cluster_config:find_instance().
--
-- Returns replicaset properties that are deduced along the way.
local function validate_replicaset(instance_name, iconfig_def, found, peers,
                                   instances)
    -- Make the order of the peers predictable and the same on all
    -- instances in the replicaset.
    local peer_names = fun.iter(peers):totable()
    table.sort(peer_names)

    -- The replication.failover option is forbidden for the
    -- instance scope of the cluster config, so it is common for
    -- the whole replicaset. We can extract it from the
    -- configuration of the given instance.
    --
    -- There is a nuance: the option still can be set using an
    -- environment variable. We can't detect incorrect usage in
    -- this case (say, different failover modes for different
    -- instances in the same replicaset), because we have no
    -- access to environment of other instances.
    local failover = instance_config:get(iconfig_def, 'replication.failover')
    local leader = found.replicaset.leader
    validate_failover(found, peers, failover, leader)

    -- Runtime config can have an environment override, so check its
    -- effective failover section rather than the file's.
    if instances ~= nil then
        local failover_config = instance_config:get(iconfig_def, 'failover')
        validate_failover_config(instances, failover_config)
    end

    local bootstrap_strategy = instance_config:get(iconfig_def,
        'replication.bootstrap_strategy')
    local bootstrap_leader = found.replicaset.bootstrap_leader
    if bootstrap_strategy ~= 'config' then
        if bootstrap_leader ~= nil then
            error(('The "bootstrap_leader" option cannot be set for '..
                   'replicaset %q because "bootstrap_strategy" for instance '..
                   '%q is not "config"'):format(found.replicaset_name,
                                                instance_name), 0)
        end
    elseif bootstrap_leader == nil then
        error(('The "bootstrap_leader" option cannot be empty for replicaset '..
               '%q because "bootstrap_strategy" for instance %q is '..
               '"config"'):format(found.replicaset_name, instance_name), 0)
    else
        if peers[bootstrap_leader] == nil then
            error(('"bootstrap_leader" = %q option is set for replicaset %q '..
                   'of group %q, but instance %q is not found in this '..
                   'replicaset'):format(bootstrap_leader, found.replicaset_name,
                                        found.group_name, bootstrap_leader), 0)
        end
    end

    -- Verify that there is at least one non-anonymous replica in
    -- the given replicaset.
    --
    -- Verify that `replication.anon: true` (if any) doesn't
    -- conflict with any other option (say, database.mode,
    -- <replicaset>.leader or replication.election_mode).
    validate_anon(found, peers, failover, leader)

    -- Verify "replication.failover" = "supervised" strategy
    -- prerequisites.
    local bootstrap_leader_name
    if failover == 'supervised' then
        -- In the 'auto' bootstrap strategy an instance goes to RW
        -- on its own to bootstrap the replicaset.
        --
        -- In the 'supervised' and 'native' strategies an instance
        -- waits for the coordinator's command to start
        -- bootstrapping ('guest' use should have a permission to
        -- call the 'failover.execute' function).
        --
        -- Other strategies were not verified with the supervised
        -- failover, so report an explicit error about them.
        local supported = {
            auto = true,
            supervised = true,
            native = true,
        }
        if not supported[bootstrap_strategy] then
            error(('"bootstrap_strategy" = %q is set for replicaset %q, but ' ..
                'it is not supported with "replication.failover" = ' ..
                '"supervised"'):format(bootstrap_strategy,
                found.replicaset_name), 0)
        end
        assert(bootstrap_leader == nil)

        local failover_replicaset = instance_config:get(iconfig_def,
            {'failover', 'replicasets', found.replicaset_name}) or {}

        local failover_learners = array2set(failover_replicaset.learners or {})
        local failover_priorities = failover_replicaset.priority or {}

        -- Choose the first non-anonymous non-learner instance
        -- with the highest priority specified in the failover
        -- configuration section.
        local max_priority = -math.huge
        for _, peer_name in ipairs(peer_names) do
            assert(peers[peer_name] ~= nil)
            local peer_config = peers[peer_name].iconfig_def
            local is_anon = instance_config:get(peer_config, 'replication.anon')
            local is_learner = failover_learners[peer_name]
            local priority = failover_priorities[peer_name] or 0

            if not is_anon and not is_learner and priority > max_priority then
                bootstrap_leader_name = peer_name
                max_priority = priority
            end
        end
    end

    return {
        peer_names = peer_names,
        failover = failover,
        leader = leader,
        bootstrap_leader = bootstrap_leader,
        bootstrap_leader_name = bootstrap_leader_name,
    }
end

-- Generate a part of a vshard configuration that relates to
-- a particular instance.
--
-- opts:
--     use_default: boolean
--     instance: string
local function instance_sharding(self, opts)
    local roles = self:get('sharding.roles', opts)
    if roles == nil or #roles == 0 then
        return nil
    end
    assert(type(roles) == 'table')
    local is_storage = false
    for _, role in pairs(roles) do
        is_storage = is_storage or role == 'storage'
    end
    if not is_storage then
        return nil
    end
    local zone = self:get('sharding.zone', opts)
    local uri = self:_instance_uri('sharding', opts,
                                   {log_prefix = "sharding configuration: "})
    if uri == nil then
        local err = 'No suitable URI provided for instance %q'
        error(err:format(opts.instance), 0)
    end
    --
    -- Currently, vshard does not accept URI without a username. So if we got a
    -- URI without a username, use "guest" as the username without a password.
    --
    local u, err = urilib.parse(uri)
    -- NB: The URI is validated, so the parsing can't fail.
    assert(u ~= nil, err)
    if u.login == nil then
        u.login = 'guest'
        uri = urilib.format(u, true)
    end
    local uuid = self:get('database.instance_uuid', opts)

    local user = self:get({'credentials', 'users', u.login}, opts)
    --
    -- If the user is not described in the credentials, this may mean that the
    -- user already exists and may have all the necessary privileges. If not, an
    -- error will be thrown later.
    --
    if user ~= nil then
        -- Check that the vshard storage user has the credential sharding role.
        local seen = {}
        local function check_sharding_role(roles)
            if roles == nil or next(roles) == nil then
                return false
            end
            for _, role_name in pairs(roles) do
                if role_name == 'sharding' or role_name == 'super' then
                    return true
                end
            end
            for _, role_name in pairs(roles) do
                if not seen[role_name] then
                    seen[role_name] = true
                    local path = {'credentials', 'roles', role_name, 'roles'}
                    if check_sharding_role(self:get(path, opts)) then
                        return true
                    end
                end
            end
            return false
        end

        if not check_sharding_role(user.roles) then
            local err = "storage user %q should have %q role"
            error(err:format(u.login, 'sharding'), 0)
        end
    end

    return {
        uri = uri,
        uuid = uuid,
        zone = zone,
    }
end

local function sharding(self, cconfig, iconfig_def)
    local sharding = {}
    local rebalancers = {}
    for _, group in pairs(cconfig.groups or {}) do
        for replicaset_name, value in pairs(group.replicasets) do
            local lock
            local weight
            -- For replicaset-level options, we need to get them from the any
            -- instance of the replicaset.
            local is_rs_options_set = false
            local replicaset_uuid
            local replicaset_cfg = {}
            local is_rebalancer = nil
            for instance_name, _ in pairs(value.instances) do
                local opts = {
                    instance = instance_name,
                    use_default = true,
                }
                if not is_rs_options_set then
                    is_rs_options_set = true
                    lock = self:get('sharding.lock', opts)
                    weight = self:get('sharding.weight', opts)
                end
                if is_rebalancer == nil then
                    local roles = self:get('sharding.roles', opts)
                    if roles ~= nil then -- nil or box.NULL
                        for _, role in pairs(roles) do
                            is_rebalancer = is_rebalancer or
                                role == 'rebalancer'
                        end
                    end
                    if is_rebalancer then
                        table.insert(rebalancers, replicaset_name)
                    end
                end
                local isharding = instance_sharding(self, opts)
                if isharding ~= nil then
                    if replicaset_uuid == nil then
                        replicaset_uuid = self:get('database.replicaset_uuid',
                            opts)
                    end
                    replicaset_cfg[instance_name] = isharding
                end
            end
            if next(replicaset_cfg) ~= nil then
                sharding[replicaset_name] = {
                    rebalancer = is_rebalancer or nil,
                    replicas = replicaset_cfg,
                    uuid = replicaset_uuid,
                    master = 'auto',
                    lock = lock,
                    weight = weight,
                }
            end
        end
    end
    if #rebalancers > 1 then
        local err = "The rebalancer role must be present in no more than " ..
                    "one replicaset. Replicasets with the role: %s"
        error(err:format(table.concat(rebalancers, ", ")), 0)
    end
    local cfg = {
        sharding = sharding,
        box_cfg_mode = 'manual',
        --
        -- We set this option to "manual" to be able to manage privileges using
        -- the credentials config section and to be able to create the necessary
        -- vshard functions in case all instances in a replicaset are running in
        -- read-only mode (which is possible, for example, in case of
        -- replication.failover == election).
        --
        schema_management_mode = 'manual_access',
        identification_mode = 'name_as_key',
    }

    local vshard_global_options = {
        'shard_index',
        'bucket_count',
        'rebalancer_disbalance_threshold',
        'rebalancer_max_receiving',
        'rebalancer_max_sending',
        'rebalancer_mode',
        'sync_timeout',
        'connection_outdate_delay',
        'failover_ping_timeout',
        'discovery_mode',
        'sched_ref_quota',
        'sched_move_quota',
        'rebalancer_bucket_send_timeout',
    }
    for _, v in pairs(vshard_global_options) do
        cfg[v] = instance_config:get(iconfig_def, 'sharding.'..v)
    end
    return cfg
end

-- {{{ Cluster configuration object

local methods = {}
local mt = {
    __index = methods,
}

local function find_instance_def(self, instance_name)
    local def = self._instances[instance_name]
    if def == nil then
        error(('Unknown instance %q'):format(instance_name), 0)
    end
    return def
end

function methods.check_instance(self, instance_name)
    find_instance_def(self, instance_name)
end

-- List all the instances of the cluster.
--
-- The format is the same as in config:instances().
function methods.instances(self)
    local res = {}
    for instance_name, def in pairs(self._instances) do
        res[instance_name] = {
            instance_name = instance_name,
            replicaset_name = def.replicaset_name,
            group_name = def.group_name,
        }
    end
    return res
end

-- Acquire a value from the configuration of the given instance.
-- Defaults are applied, variables are substituted.
--
-- If the instance is not given, the value is taken from the
-- global scope of the cluster configuration. Variables that need
-- an instance name or working directory are left as is.
--
-- The result is a copy: its modification doesn't affect the
-- object.
--
-- opts:
--     instance: string
--     use_default: boolean (defaults to true)
function methods.get(self, path, opts)
    local use_default = opts == nil or opts.use_default ~= false
    local data = use_default and self._iconfig_def or self._iconfig
    if opts ~= nil and opts.instance ~= nil then
        local def = find_instance_def(self, opts.instance)
        data = use_default and def.iconfig_def or def.iconfig
    end
    return table.deepcopy(instance_config:get(data, path))
end

-- Calculate a URI to connect to the given instance.
--
-- Unlike configdata:_instance_uri(), SSL parameters of a
-- connecting side are not added: there is no instance to take
-- them from.
--
-- The result is a copy: its modification doesn't affect the
-- object.
--
-- opts:
--     instance: string (mandatory)
--     login: string
--     password: string
--     params: table
function methods._instance_uri(self, uri_type, opts)
    assert(uri_type == 'peer' or uri_type == 'sharding')
    assert(type(opts) == 'table' and opts.instance ~= nil)
    local def = find_instance_def(self, opts.instance)
    return table.deepcopy(instance_config:instance_uri(def.iconfig_def,
        uri_type, {
            login = opts.login,
            password = opts.password,
            params = opts.params,
        }))
end

methods.instance_uri = methods._instance_uri

-- Run the function and supplement its error by the instance name.
local function call_for_instance(instance_name, f, ...)
    local ok, err = pcall(f, ...)
    if not ok then
        error(('instance %q: %s'):format(instance_name, tostring(err)), 0)
    end
end

local function validate_file_replicaset(def, peers)
    validate_replicaset(def.instance_name, def.iconfig_def, def, peers)
    validate_multi_master(def.iconfig_def, peers)
end

-- Verify the given cluster configuration and create an object to
-- access it.
--
-- The configuration is verified from the point of view of each
-- of the instances, so a successful result means that the
-- configuration is suitable for all of them.
--
local function new(cconfig, profile)
    local cwd = fio.cwd()
    cconfig = table.deepcopy(cconfig)
    cluster_config:validate(cconfig)
    cconfig = cluster_config:apply_conditional(cconfig)
    validate_topology(cconfig)

    local opts = {detached = true, cwd = cwd,
                  context_cache = {env = {}, file = {}}}
    local instances = build_instances(cconfig)

    -- Report errors in a predictable order.
    local instance_names = fun.iter(instances):totable()
    table.sort(instance_names)

    -- Calculate all the instance configurations before the
    -- checks. Otherwise an incorrect configuration of an instance
    -- would be reported as a problem of its peer.
    for _, instance_name in ipairs(instance_names) do
        call_for_instance(instance_name, build_iconfig,
                          instances[instance_name], opts)
    end

    local replicaset_peers = {}
    local replicaset_first = {}
    for _, instance_name in ipairs(instance_names) do
        local def = instances[instance_name]
        local peers = replicaset_peers[def.replicaset_name]
        if peers == nil then
            peers = {}
            replicaset_peers[def.replicaset_name] = peers
            table.insert(replicaset_first, def)
        end
        peers[instance_name] = def
    end
    -- For a file (unlike runtime config), the options these checks use
    -- from the selected instance cannot differ within the replicaset.
    for _, def in ipairs(replicaset_first) do
        local failover = instance_config:get(def.iconfig_def,
                                            'replication.failover')
        if profile ~= 'failover' or failover == 'supervised' then
            call_for_instance(def.instance_name, validate_file_replicaset, def,
                              replicaset_peers[def.replicaset_name])
        end
    end

    -- NB: :instantiate() without an instance name returns the
    -- global scope options.
    local globals = cluster_config:instantiate(cconfig)
    opts.global = true
    local iconfig, iconfig_def = prepare_iconfig(globals, {}, opts)
    validate_failover_config(instances, iconfig_def.failover, true)

    -- An instance only uses the section for its own replicaset. Resolving
    -- another replicaset's templates in this view can produce invalid names.
    for _, instance_name in ipairs(instance_names) do
        local def = instances[instance_name]
        local path = {'failover', 'replicasets', def.replicaset_name}
        local replicaset = instance_config:get(def.iconfig_def, path)
        if replicaset ~= nil then
            call_for_instance(instance_name, validate_failover_members,
                              instances, def.replicaset_name, replicaset)
        end
    end

    local self = setmetatable({
        _iconfig = iconfig,
        _iconfig_def = iconfig_def,
        _instances = instances,
    }, mt)
    sharding(self, cconfig, iconfig_def)
    return self
end

-- A remote collection already validates each source. Do not impose the
-- detached YAML validation rules on the merged coordinator configuration.
local function new_collected(cconfig)
    local iconfig = cluster_config:instantiate(cconfig)
    return setmetatable({
        _iconfig = iconfig,
        _iconfig_def = instance_config:apply_default(iconfig),
        _instances = build_instances(cconfig, true),
    }, mt)
end

-- }}} Cluster configuration object

return {
    new = new,
    new_collected = new_collected,
    sharding = sharding,
    prepare_iconfig = prepare_iconfig,
    build_instances = build_instances,
    build_peers = build_peers,
    validate_topology = validate_topology,
    validate_replicaset = validate_replicaset,
    validate_multi_master = validate_multi_master,
}
