local fio = require('fio')
local json = require('json')
local popen = require('popen')
local t = require('luatest')
local replica_set = require('luatest.replica_set')
local server = require('luatest.server')

local EXIT_MSG = 'exiting to drop the rest'

local function prepare(cg)
    cg.replica_set = replica_set:new({})
    cg.box_cfg = {
        replication = {
            server.build_listen_uri('old', cg.replica_set.id),
            server.build_listen_uri('new', cg.replica_set.id),
        },
        replication_timeout = 0.1,
        replication_connect_timeout = 5,
        replication_synchro_quorum = 1,
        replication_synchro_timeout = 1000,
        election_timeout = 1000,
        election_fencing_mode = 'off',
        election_mode = 'voter',
    }
    for _, name in ipairs({'old', 'new'}) do
        cg[name] = cg.replica_set:build_and_add_server({
            alias = name,
            box_cfg = table.copy(cg.box_cfg),
        })
    end
    cg.old.box_cfg.election_mode = 'manual'
    cg.replica_set:start()
end

-- Both instances commit a transaction unknown to the other. The old one
-- takes a snapshot before its transaction, and with opts.snapshot one
-- more after it.
local function diverge(cg, engine, snapshot)
    cg.old:exec(function(engine)
        box.ctl.promote()
        box.ctl.wait_rw()
        local s = box.schema.space.create('test', {
            is_sync = true,
            engine = engine,
        })
        s:create_index('pk')
        s:replace{1}
    end, {engine})
    cg.new:wait_for_vclock_of(cg.old)
    cg.old:exec(function() box.snapshot() end)
    cg.old:exec(function() box.cfg{replication = {}} end)
    cg.new:exec(function() box.cfg{replication = {}} end)
    cg.old:exec(function(snapshot)
        box.space.test:replace{2}
        if snapshot then
            box.snapshot()
        end
    end, {snapshot})
    cg.new:exec(function()
        box.cfg{election_mode = 'manual'}
        box.ctl.promote()
        box.ctl.wait_rw()
        box.space.test:replace{3}
    end)
end

local function reconnect(cg)
    for _, name in ipairs({'new', 'old'}) do
        cg[name]:exec(function(uris)
            -- Waiting for the diverged peer would make the instance an
            -- orphan. If it still connects in time, try again.
            box.cfg{replication_connect_timeout = 1e-9}
            t.helpers.retrying({}, function()
                box.cfg{replication = {}}
                box.cfg{replication = uris}
                t.assert_equals(box.info.status, 'running')
            end)
        end, {cg.box_cfg.replication})
    end
end

local function wait_split_brain(instance, upstream)
    instance:exec(function(id)
        t.helpers.retrying({timeout = 120}, function()
            local upstream = box.info.replication[id].upstream
            t.assert_equals(upstream.status, 'stopped')
            t.assert_str_contains(upstream.message, 'Split-Brain discovered')
        end)
    end, {upstream:get_instance_id()})
end

-- Make the old instance diverge and ask it to drop its transaction. The
-- vclock comes from the leader, or with opts.own_vclock from the
-- instance itself. With opts.leader_gc the leader no longer has the rows
-- after the snapshot of the old instance.
local function resolve(cg, engine, opts)
    opts = opts or {}
    diverge(cg, engine, opts.snapshot)
    cg.old:exec(function() box.cfg{election_mode = 'voter'} end)
    reconnect(cg)
    wait_split_brain(cg.old, cg.new)
    if opts.leader_gc then
        cg.new:exec(function(old_uuid)
            box.ctl.replica_gc(old_uuid)
            box.cfg{checkpoint_count = 1}
            box.snapshot()
            t.helpers.retrying({timeout = 120}, function()
                local gc = box.info.gc()
                t.assert_equals(gc.vclock,
                                gc.checkpoints[#gc.checkpoints].vclock)
            end)
        end, {cg.old:get_instance_uuid()})
    end
    local uuid = cg.new:get_instance_uuid()
    -- The instance exits before it responds.
    t.assert_error_covers({code = box.error.NO_CONNECTION},
                          cg.old.exec, cg.old, function(uuid, own_vclock)
        box.ctl.truncate_journal(own_vclock and
            {vclock = box.info.vclock} or {leader_uuid = uuid})
    end, {uuid, opts.own_vclock})
    -- The log goes through a pipe read by luatest, so its tail may get to
    -- the file after the exit.
    t.helpers.retrying({timeout = 120}, function()
        t.assert_not(cg.old.process:is_alive())
        t.assert(cg.old:grep_log(EXIT_MSG))
    end)
    cg.old.box_cfg.election_mode = 'voter'
end

local function backup(instance, ext, dir)
    return fio.glob(fio.pathjoin(instance.workdir, dir or '',
                                 '.split-brain-backup-*', '*' .. ext))
end

-- Both instances have the same data and replicate both ways.
local function check_repaired(cg)
    cg.old:wait_for_vclock_of(cg.new)
    t.assert_equals(cg.old:exec(function()
        return box.space.test:select()
    end), {{1}, {3}})
    t.helpers.retrying({timeout = 120}, function()
        cg.old:assert_follows_upstream(cg.new:get_instance_id())
    end)
    -- The upstream stopped by the split-brain doesn't restart by itself.
    cg.new:exec(function(uris)
        box.cfg{replication = {uris[2], uris[1]}}
    end, {cg.box_cfg.replication})
    t.helpers.retrying({timeout = 120}, function()
        cg.new:assert_follows_upstream(cg.old:get_instance_id())
    end)
    cg.new:exec(function() box.cfg{election_mode = 'voter'} end)
    cg.old:exec(function()
        box.cfg{election_mode = 'manual'}
        box.ctl.promote()
        box.ctl.wait_rw()
        box.space.test:replace{4}
    end)
    cg.new:wait_for_vclock_of(cg.old)
    t.assert_equals(cg.new:exec(function()
        return box.space.test:select()
    end), {{1}, {3}, {4}})
    cg.old:restart()
    t.assert_equals(cg.old:exec(function()
        return box.space.test:select()
    end), {{1}, {3}, {4}})
end

local g = t.group('truncate_journal')

g.test_errors = function(cg)
    cg.new:exec(function()
        local f = box.ctl.truncate_journal
        local one = 'only one of vclock or leader_uuid must be provided'
        t.assert_error_msg_equals(one, f, {vclock = {}, leader_uuid = 'x'})
        t.assert_error_msg_equals(
            "options parameter 'vclock' should be of type table",
            f, {vclock = 1})
        t.assert_error_msg_equals('invalid vclock', f, {vclock = {a = 1}})
    end)
end

-- The ballot can't be read: all the data is moved.
g.test_unreachable_leader = function(cg)
    diverge(cg, 'memtx')
    cg.old:exec(function() box.cfg{election_mode = 'voter'} end)
    reconnect(cg)
    wait_split_brain(cg.old, cg.new)
    local uuid = cg.new:get_instance_uuid()
    cg.new:stop()
    t.assert_error_covers({code = box.error.NO_CONNECTION},
                          cg.old.exec, cg.old, function(uuid)
        box.ctl.truncate_journal({leader_uuid = uuid})
    end, {uuid})
    t.helpers.retrying({timeout = 60}, function()
        t.assert_not(cg.old.process:is_alive())
        t.assert(cg.old:grep_log('continuing with rebootstrap'))
        t.assert(cg.old:grep_log('moved all the data'))
    end)
    t.assert_equals(fio.glob(fio.pathjoin(cg.old.workdir, '*.snap')), {})
    t.assert_not_equals(backup(cg.old, '.snap'), {})
end

-- Without a leader and a vclock all the data is moved.
g.test_no_options = function(cg)
    diverge(cg, 'memtx')
    cg.old:exec(function() box.cfg{election_mode = 'voter'} end)
    t.assert_error_covers({code = box.error.NO_CONNECTION},
                          cg.old.exec, cg.old, function()
        box.ctl.truncate_journal()
    end)
    t.helpers.retrying({timeout = 60}, function()
        t.assert_not(cg.old.process:is_alive())
        t.assert(cg.old:grep_log('moved all the data'))
    end)
    t.assert_equals(fio.glob(fio.pathjoin(cg.old.workdir, '*.snap')), {})
    cg.old.box_cfg.election_mode = 'voter'
    cg.old:start()
    cg.old.instance_id, cg.old.instance_uuid = nil, nil
    check_repaired(cg)
end

-- Local writes, xlog rotations and snapshots during the call neither keep
-- the transaction to drop nor leave a gap in the xlogs.
--
-- The test is flaky because of a known bug. A local write sent during the
-- last wal_sync() in the function may open a new xlog after the files are
-- chosen. The older xlogs are moved, that one stays, and the restart fails
-- with "Missing .xlog file between LSN ...".
g.test_concurrent_writes = function(cg)
    cg.old.box_cfg.wal_max_size = 10000
    -- Keep the snapshot taken before the transaction to drop.
    cg.old.box_cfg.checkpoint_count = 1000
    cg.old:restart()
    cg.old:exec(function()
        box.ctl.promote()
        box.ctl.wait_rw()
        box.schema.space.create('loc', {is_local = true}):create_index('pk')
        require('fiber').create(function()
            for i = 1, math.huge do
                box.space.loc:replace{i % 100, string.rep('x', 1000)}
                if i % 50 == 0 then
                    pcall(box.snapshot)
                end
                require('fiber').sleep(0.001)
            end
        end)
    end)
    resolve(cg, 'memtx')
    t.assert(cg.old:grep_log('moved the newer files'))
    cg.old:start()
    t.assert_equals(cg.old:exec(function()
        return box.space.test:get{2}
    end), nil)
    check_repaired(cg)
end

-- In the cut case only the newer files are moved and the uuid stays. In
-- the other cases all the data is moved and the instance joins as a new
-- one: vinyl can't go back to an older checkpoint, the only snapshot has
-- the transaction to drop, or the leader has all the LSNs of the instance
-- (as after it turns them into NOPs).
local pg = t.group('truncate_journal_data', {
    {case = 'cut'},
    {case = 'vinyl'},
    {case = 'no_snapshot'},
    {case = 'nothing_to_cut'},
    {case = 'leader_gc'},
})

for _, group in ipairs({g, pg}) do
    group.before_each(prepare)
    group.after_each(function(cg) cg.replica_set:drop() end)
end

pg.test_resolve = function(cg)
    local case = cg.params.case
    local uuid = cg.old:get_instance_uuid()
    if case == 'no_snapshot' then
        cg.old:exec(function() box.cfg{checkpoint_count = 1} end)
    end
    resolve(cg, case == 'vinyl' and 'vinyl' or 'memtx', {
        snapshot = case == 'no_snapshot',
        own_vclock = case == 'nothing_to_cut',
        leader_gc = case == 'leader_gc',
    })
    local is_cut = case == 'cut'
    t.assert(cg.old:grep_log(is_cut and 'moved the newer files' or
                             'moved all the data'))
    t.assert_not_equals(backup(cg.old, '.xlog'), {})
    if is_cut then
        -- The xlogs before the kept snapshot stay.
        local pattern = fio.pathjoin(cg.old.workdir, '*.xlog')
        t.assert_not_equals(fio.glob(pattern), {})
    end
    cg.old:start()
    -- A rebootstrap changes them, and luatest caches them.
    cg.old.instance_id, cg.old.instance_uuid = nil, nil
    if is_cut then
        t.assert_equals(cg.old:get_instance_uuid(), uuid)
        t.assert_not(cg.old:grep_log('bootstrapping replica from'))
    else
        t.assert_not_equals(cg.old:get_instance_uuid(), uuid)
        t.assert_not_equals(backup(cg.old, '.snap'), {})
    end
    check_repaired(cg)
end

g.test_separate_dirs = function(cg)
    for _, dir in ipairs({'memtx', 'wal', 'vinyl'}) do
        fio.mktree(fio.pathjoin(cg.old.workdir, dir))
    end
    cg.old:stop()
    for ext, dir in pairs({snap = 'memtx', xlog = 'wal', vylog = 'vinyl'}) do
        local pattern = fio.pathjoin(cg.old.workdir, '*.' .. ext)
        for _, path in ipairs(fio.glob(pattern)) do
            fio.rename(path, fio.pathjoin(cg.old.workdir, dir,
                                          fio.basename(path)))
        end
        cg.old.box_cfg[dir .. '_dir'] = dir
    end
    cg.old.box_cfg.memtx_use_sort_data = true
    cg.old:start()
    resolve(cg, 'memtx', {snapshot = true})
    t.assert(cg.old:grep_log('moved the newer files'))
    cg.old:start()
    check_repaired(cg)
    for ext, dir in pairs({snap = 'memtx', sortdata = 'memtx', xlog = 'wal'}) do
        t.assert_not_equals(backup(cg.old, '.' .. ext, dir), {})
    end
end

-- The instance exits with a non-zero code, so a service manager restarts
-- it. luatest doesn't give the exit code, so the instance runs in popen.
g.test_exit_code = function(cg)
    diverge(cg, 'memtx')
    cg.old:stop()
    local box_cfg = table.copy(cg.old.box_cfg)
    box_cfg.election_mode = 'voter'
    box_cfg.listen = cg.old.net_box_uri
    box_cfg.work_dir = cg.old.workdir
    box_cfg.log = fio.pathjoin(cg.old.workdir, 'popen.log')
    local code = ([[
        box.cfg(require('json').decode(%q))
        local fiber = require('fiber')
        local deadline = fiber.clock() + 60
        local upstream
        repeat
            -- Fail the exit code check instead of hanging.
            if fiber.clock() > deadline then
                os.exit(2)
            end
            fiber.sleep(0.1)
            upstream = box.info.replication[%d].upstream
        until upstream ~= nil and upstream.status == 'stopped' and
              upstream.message:startswith('Split-Brain discovered')
        box.ctl.truncate_journal({leader_uuid = %q})
    ]]):format(json.encode(box_cfg), cg.new:get_instance_id(),
               cg.new:get_instance_uuid())
    local ph = popen.new({arg[-1], '-e', code}, {
        stdout = popen.opts.DEVNULL,
        stderr = popen.opts.DEVNULL,
    })
    t.assert_equals(ph:wait().exit_code, 1)
    ph:close()
    local f = fio.open(box_cfg.log)
    local log = f:read()
    f:close()
    t.assert_str_contains(log, EXIT_MSG)
    cg.old.box_cfg.election_mode = 'voter'
    cg.old:start()
    t.assert_equals(cg.old:exec(function()
        return box.space.test:get{2}
    end), nil)
end

-- An anonymous replica gets the transaction to drop from the old leader
-- and hits the split-brain when it switches to the new one.
g.test_anonymous_replica = function(cg)
    local anon = cg.replica_set:build_and_add_server({
        alias = 'anon',
        box_cfg = {
            replication = {cg.box_cfg.replication[1]},
            replication_anon = true,
            read_only = true,
            replication_timeout = 0.1,
        },
    })
    anon:start()
    diverge(cg, 'memtx')
    anon:wait_for_vclock_of(cg.old)
    anon.box_cfg.replication = {cg.box_cfg.replication[2]}
    anon:exec(function(replication)
        box.cfg{replication = replication}
    end, {anon.box_cfg.replication})
    wait_split_brain(anon, cg.new)
    t.assert_error_covers({code = box.error.NO_CONNECTION},
                          anon.exec, anon, function(uuid)
        box.ctl.truncate_journal({leader_uuid = uuid})
    end, {cg.new:get_instance_uuid()})
    t.helpers.retrying({timeout = 120}, function()
        t.assert_not(anon.process:is_alive())
    end)
    anon:start()
    anon:wait_for_vclock_of(cg.new)
    t.assert_equals(anon:exec(function()
        return box.space.test:select()
    end), {{1}, {3}})
end
