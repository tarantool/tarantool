-- Accumulates configuration data of different kinds and provides
-- accessors.
--
-- Intended to be used as an immutable object.

local uuid = require('uuid')
local instance_config = require('internal.config.instance_config')
local cluster_config = require('internal.config.cluster_config')
local clusterdata = require('internal.config.clusterdata')
local snapshot = require('internal.config.utils.snapshot')

local function choose_iconfig(self, opts)
    if opts ~= nil and opts.instance ~= nil then
        local instances = self._instances
        local instance = instances[opts.instance]
        if instance == nil then
            error(('Unknown instance %q'):format(opts.instance), 0)
        end
        if opts ~= nil and opts.use_default then
            return instance.iconfig_def
        end
        return instance.iconfig
    end

    if opts ~= nil and opts.use_default then
        return self._iconfig_def
    else
        return self._iconfig
    end
end

local methods = {}

-- Acquire a value from the instance config.
--
-- opts:
--     use_default: boolean
--     instance: string
function methods.get(self, path, opts)
    local data = choose_iconfig(self, opts)
    return instance_config:get(data, path)
end

-- Filter data based on the instance schema annotations.
--
-- opts:
--     use_default: boolean
--     instance: string
function methods.filter(self, f, opts)
    local data = choose_iconfig(self, opts)
    return instance_config:filter(data, f)
end

function methods.masked_iconfig(self, opts)
    local data = table.deepcopy(choose_iconfig(self, opts))
    self:filter(function(w)
        return w.schema.computed.annotations.sensitive
    end, opts):each(function(w)
        instance_config:set(data, w.path, '<hidden>')
    end)
    return data
end

-- List of names of the instances in the same replicaset.
--
-- The names are useful to pass to other methods as opts.peer.
function methods.peers(self)
    return self._peer_names
end

-- Group, replicaset and instance names.
function methods.names(self)
    return {
        group_name = self._group_name,
        replicaset_name = self._replicaset_name,
        instance_name = self._instance_name,
        replicaset_uuid = self._replicaset_uuid,
        instance_uuid = self._instance_uuid,
    }
end

function methods._instance_uri(self, uri_type, opts, log_opts)
    assert(uri_type == 'peer' or uri_type == 'sharding')
    local instance_uri_opts = table.copy(log_opts or {})
    instance_uri_opts.self_iconfig = self._iconfig_def
    if opts ~= nil then
        instance_uri_opts.login = opts.login
        instance_uri_opts.password = opts.password
        instance_uri_opts.params = opts.params
    end
    return instance_config:instance_uri(choose_iconfig(self, opts), uri_type,
                                        instance_uri_opts)
end

function methods._enhance_uri_ssl_params(self, uri)
    return instance_config:enhance_uri_ssl_params(self._iconfig_def, uri)
end

function methods.sharding(self)
    return clusterdata.sharding(self, self._cconfig, self._iconfig_def)
end

-- Should be called only if the 'manual' failover method is
-- configured.
function methods.leader(self)
    assert(self._failover == 'manual')
    return self._leader
end

-- Should be called only if the 'manual' failover method is
-- configured.
function methods.is_leader(self)
    assert(self._failover == 'manual')
    return self._leader == self._instance_name
end

function methods.bootstrap_leader(self)
    return self._bootstrap_leader
end

-- Should be called only if the 'supervised' failover method is
-- configured.
function methods.bootstrap_leader_name(self)
    assert(self._failover == 'supervised')
    return self._bootstrap_leader_name
end

local function find_peer_name_by_uuid(peers, instance_uuid)
    for name, peer in pairs(peers) do
        local uuid = instance_config:get(peer.iconfig_def,
                                         'database.instance_uuid')
        if uuid == instance_uuid then
            return name
        end
    end
    return nil
end

function methods.peer_name_by_uuid(self, instance_uuid)
    return find_peer_name_by_uuid(self._peers, instance_uuid)
end

local function find_saved_names(iconfig)
    if type(box.cfg) == 'function' then
        local snap_path = snapshot.get_path(iconfig)
        -- Bootstrap is going to be done, no names are saved.
        if snap_path == nil then
            return nil
        end

        -- Read system spaces of snap file.
        return snapshot.get_names(snap_path)
    end

    -- Box.cfg was already done. No sense in snapshot
    -- reading, we can get all data from memory.
    local peers = {}
    for _, row in ipairs(box.space._cluster:select(nil, {limit = 32})) do
        if row[3] ~= nil then
            peers[row[3]] = row[2]
        end
    end

    return {
        replicaset_name = box.info.replicaset.name,
        replicaset_uuid = box.info.replicaset.uuid,
        instance_name = box.info.name,
        instance_uuid = box.info.uuid,
        peers = peers,
    }
end

-- Return a map, which shows, which instances doesn't have a name
-- set, info about the current replicaset name is also included in map.
function methods.missing_names(self)
    local missing_names = {
        -- Note, that replicaset_name cannot start with underscore (_peers
        -- name is forbidden), so we won't overwrite it with list of peers.
        _peers = {},
    }

    local saved_names = find_saved_names(self._iconfig_def)
    if saved_names == nil then
        -- All names will be set during replicaset bootstrap.
        return missing_names
    end

    -- Missing name of the current replicaset.
    if saved_names.replicaset_name == nil then
        missing_names[self._replicaset_name] = saved_names.replicaset_uuid
    end

    for name, peer in pairs(self._peers) do
        local iconfig = peer.iconfig_def
        -- We allow anonymous replica without instance_uuid. Anonymous replica
        -- cannot have name set, it's enough to validate replicaset_name/uuid.
        if instance_config:get(iconfig, 'replication.anon') then
            goto continue
        end

        -- cfg_uuid may be box.NULL if instance_uuid is not passed to config.
        local cfg_uuid = instance_config:get(iconfig, 'database.instance_uuid')
        if cfg_uuid == box.NULL then
            cfg_uuid = 'unknown'
        end

        if not saved_names.peers[name] then
            missing_names._peers[name] = cfg_uuid
        end

        ::continue::
    end

    return missing_names
end

-- Cluster configuration.
--
-- It is given as is after merging from all the configuration
-- sources. Default values are NOT applied. Variables are NOT
-- substituted.
--
-- Use :get() to receive an instance config for a particular
-- instance with applied defaults and substituted variables.
function methods.cconfig(self)
    return self._cconfig
end

local mt = {
    __index = methods,
}

-- Validate UUIDs and names passed to config against the data,
-- saved inside snapshot. Fail early if mismatch is found.
local function validate_names(saved_names, config_names, iconfig, opts)
    local skip_names = opts ~= nil and opts.skip_names or false
    -- Snapshot always has replicaset uuid and
    -- at least one peer in _cluster space.
    if saved_names.replicaset_uuid == nil then
        local snap_path = snapshot.get_path(iconfig)
        error(('Snapshot file %s has no "replicaset_uuid" key in _cluster ' ..
            'system space. The snapshot is likely corrupted.'):format(
            snap_path), 0)
    end
    if saved_names.instance_uuid == uuid.NULL then
        local snap_path = snapshot.get_path(iconfig)
        error(('Snapshot file %s has no "Instance" header with an instance ' ..
            'UUID. The snapshot is likely corrupted.'):format(
            snap_path), 0)
    end
    -- Config always has names set.
    assert(config_names.replicaset_name ~= nil)
    assert(config_names.instance_name ~= nil)

    if config_names.replicaset_uuid ~= nil and
       config_names.replicaset_uuid ~= saved_names.replicaset_uuid then
        error(string.format('Replicaset UUID mismatch. Snapshot: %s, ' ..
                            'config: %s.', saved_names.replicaset_uuid,
                            config_names.replicaset_uuid), 0)
    end

    if not skip_names then
        if saved_names.replicaset_name ~= nil and
           saved_names.replicaset_name ~= config_names.replicaset_name then
            error(string.format('Replicaset name mismatch. Snapshot: %s, ' ..
                                'config: %s.', saved_names.replicaset_name,
                                config_names.replicaset_name), 0)
        end
    end

    if config_names.instance_uuid ~= nil and
       config_names.instance_uuid ~= saved_names.instance_uuid then
        error(string.format('Instance UUID mismatch. Snapshot: %s, ' ..
                            'config: %s.', saved_names.instance_uuid,
                            config_names.instance_uuid), 0)
    end

    if not skip_names then
        if saved_names.instance_name ~= nil and
           saved_names.instance_name ~= config_names.instance_name then
            error(string.format('Instance name mismatch. Snapshot: %s, ' ..
                                'config: %s.', saved_names.instance_name,
                                config_names.instance_name), 0)
        end
    end

    -- Fail early, if current UUID is not set, but no name is found
    -- inside the snapshot file. Ignore this failure, if replica is
    -- configured as anonymous, anon replicas cannot have names.
    if not instance_config:get(iconfig, 'replication.anon') and
       not skip_names then
        if saved_names.instance_name == nil and
           config_names.instance_uuid == nil then
            error(string.format('Instance name for %s is not set in snapshot' ..
                                ' and UUID is missing in the config. Found ' ..
                                '%s in snapshot.', config_names.instance_name,
                                saved_names.instance_uuid), 0)
        end
        if saved_names.replicaset_name == nil and
           config_names.replicaset_uuid == nil then
            error(string.format('Replicaset name for %s is not set in ' ..
                                'snapshot and  UUID is missing in the ' ..
                                'config. Found %s in snapshot.',
                                config_names.replicaset_name,
                                saved_names.replicaset_uuid), 0)
        end
    end
end

-- Check startup conditions.
local function validate_startup(instance_name, iconfig_def)
    local is_startup = type(box.cfg) == 'function'
    if not is_startup then
        return
    end

    local no_snap = snapshot.get_path(iconfig_def) == nil
    local isolated = instance_config:get(iconfig_def, 'isolated')

    -- Forbid startup without a local snapshot in the isolated
    -- mode.
    if no_snap and isolated then
        error(('Startup failure.\nThe isolated mode is enabled and the ' ..
            'instance %q has no local snapshot. An attempt to bootstrap ' ..
            'the instance would lead to the split-brain situation.'):format(
            instance_name), 0)
    end

    -- TODO: There is a situation, which looks similar, but we
    -- don't report an error in the case. It is a startup without
    -- a local snapshot with replication.peers configured as an
    -- empty list if there are other instances in the replicaset.
    -- Are there cases, when it is OK? Maybe if the instance is
    -- assigned as a bootstrap leader? Now we pass it over, but
    -- maybe it worth to revisit it later and report an error in
    -- some definitely/likely erroreous cases.
end

local function new(iconfig, cconfig, instance_name)
    -- Find myself in a cluster config, determine peers in the same
    -- replicaset.
    local found = cluster_config:find_instance(cconfig, instance_name)
    assert(found ~= nil)

    clusterdata.validate_topology(cconfig)

    local iconfig_def
    iconfig, iconfig_def = clusterdata.prepare_iconfig(iconfig, {
        instance_name = instance_name,
        replicaset_name = found.replicaset_name,
        group_name = found.group_name,
    })

    local replicaset_uuid = instance_config:get(iconfig_def,
        'database.replicaset_uuid')
    local instance_uuid = instance_config:get(iconfig_def,
        'database.instance_uuid')

    -- Save instance configs for all instances of the cluster and
    -- save instance from our replicaset separately.
    local instances = clusterdata.build_instances(cconfig)
    local peers = clusterdata.build_peers(instances, found.replicaset_name)

    local replicaset = clusterdata.validate_replicaset(instance_name,
        iconfig_def, found, peers, instances)

    -- Names and UUIDs are always validated: during instance start
    -- and during config reload.
    local saved_names = find_saved_names(iconfig_def)
    if saved_names ~= nil then
        local skip_replication_names = instance_config:get(iconfig_def,
            'compat.skip_replication_names') == 'old'
        validate_names(saved_names, {
            replicaset_name = found.replicaset_name,
            instance_name = instance_name,
            -- UUIDs from config, generated one should not be used here.
            replicaset_uuid = replicaset_uuid,
            instance_uuid = instance_uuid,
        }, iconfig_def, {
            skip_names = skip_replication_names,
        })
    end

    -- A couple of checks that are only performed on startup.
    validate_startup(instance_name, iconfig_def)

    -- Checks that are related to the multi-master setup.
    -- Some functionality doesn't support it.
    clusterdata.validate_multi_master(iconfig_def, peers)

    return setmetatable({
        _iconfig = iconfig,
        _iconfig_def = iconfig_def,
        _cconfig = cconfig,
        _peer_names = replicaset.peer_names,
        _replicaset_uuid = replicaset_uuid,
        _instance_uuid = instance_uuid,
        _instances = instances,
        _peers = peers,
        _group_name = found.group_name,
        _replicaset_name = found.replicaset_name,
        _instance_name = instance_name,
        _failover = replicaset.failover,
        _leader = replicaset.leader,
        _bootstrap_leader = replicaset.bootstrap_leader,
        _bootstrap_leader_name = replicaset.bootstrap_leader_name,
    }, mt)
end

return {
    new = new,
}
