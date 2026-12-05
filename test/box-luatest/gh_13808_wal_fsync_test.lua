local fio = require('fio')
local justrun = require('luatest.justrun')
local t = require('luatest')
local treegen = require('luatest.treegen')

local opts = {nojson = true, stderr = true}
local g = t.group(nil, {
    {wal_mode = 'fsync', fail_write = false, sync_countdown = 1},
    {wal_mode = 'fsync', fail_write = true, sync_countdown = 1},
    {wal_mode = 'fsync', fail_write = true, sync_countdown = 0},
    {wal_mode = 'write', fail_write = false, sync_countdown = 0},
})

g.test_syncs_wal_batches = function(cg)
    t.skip_if(jit.os ~= 'OSX', 'macOS only')
    t.tarantool.skip_if_not_debug()

    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'main.lua', string.dump(function()
        local fiber = require('fiber')
        local log = require('log')
        local fail_write = arg[2] == 'true'
        box.cfg{wal_mode = arg[1], checkpoint_interval = 0}
        local s = box.schema.space.create('test')
        s:create_index('pk')

        local errinj = box.error.injection
        errinj.set('ERRINJ_WAL_FSYNC_COUNTDOWN', tonumber(arg[3]))
        if fail_write then
            errinj.set('ERRINJ_WAL_WRITE_PARTIAL', 512)
        end

        -- Both transactions reach WAL in one batch. Each is large enough to
        -- trigger its own xlog write before the final flush.
        local value = string.rep('a', 128 * 1024)
        local committed = fiber.channel(2)
        for i = 1, 2 do
            box.begin()
            s:insert({i, value})
            box.on_commit(function() committed:put(true) end)
            box.commit{wait = 'submit'}
        end
        if fail_write then
            -- Encoding the second row fails, leaving a written prefix.
            box.begin()
            s:insert({3, value})
            s:insert({4, value})
            local ok, err = pcall(box.commit)
            assert(not ok and err.code == box.error.WAL_IO, tostring(err))
            errinj.set('ERRINJ_WAL_WRITE_PARTIAL', -1)
        end
        assert(committed:get(5) and committed:get(5))
        log.info('first batch acknowledged')

        s:insert({5})
        log.info('second batch acknowledged')
        os.exit(0)
    end))

    local args = {
        'main.lua', cg.params.wal_mode, tostring(cg.params.fail_write),
        tostring(cg.params.sync_countdown),
    }
    local res = justrun.tarantool(dir, {}, args, opts)
    if cg.params.wal_mode == 'write' then
        t.assert_equals(res.exit_code, 0, res.stderr)
        t.assert_str_contains(res.stderr, 'second batch acknowledged')
        return
    end

    t.assert_equals(res.exit_code, 1, res.stderr)
    t.assert_str_contains(res.stderr, 'WAL: failed to sync file')
    local second_batch_written = cg.params.sync_countdown == 1
    if second_batch_written then
        t.assert_str_contains(res.stderr, 'first batch acknowledged')
    else
        t.assert_not_str_contains(res.stderr, 'first batch acknowledged')
    end
    t.assert_not_str_contains(res.stderr, 'second batch acknowledged')

    -- Recovery keeps all complete records in the active WAL, including
    -- those that were written but had not been acknowledged when we exited.
    treegen.write_file(dir, 'recover.lua', string.dump(function()
        box.cfg{wal_mode = 'fsync'}
        local s = box.space.test
        assert(s:get(1) and s:get(2))
        assert(s:get(3) == nil and s:get(4) == nil)
        assert((s:get(5) ~= nil) == (arg[1] == 'true'))
        s:insert({6})
        os.exit(0)
    end))
    args = {'recover.lua', tostring(second_batch_written)}
    res = justrun.tarantool(dir, {}, args, opts)
    t.assert_equals(res.exit_code, 0, res.stderr)
end

local g_open = t.group('gh-13808-wal-fsync-open')

g_open.before_each(function()
    t.skip_if(jit.os ~= 'OSX', 'macOS only')
    t.tarantool.skip_if_not_debug()
end)

g_open.test_sync_failure_on_create = function()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'main.lua', string.dump(function()
        box.cfg{wal_mode = 'fsync'}
        local lsn = box.info.lsn
        box.error.injection.set('ERRINJ_WAL_FSYNC_COUNTDOWN', 0)
        local ok, err = pcall(box.schema.space.create, 'test')
        assert(not ok and err.code == box.error.WAL_IO, tostring(err))
        assert(box.info.lsn == lsn and box.space.test == nil)
        assert(#require('fio').glob('*.xlog*') == 0)
        box.schema.space.create('test')
        os.exit(0)
    end))
    local res = justrun.tarantool(dir, {}, {'main.lua'}, opts)
    t.assert_equals(res.exit_code, 0, res.stderr)
    t.assert_str_contains(res.stderr, 'failed to sync file')
end

g_open.test_sync_after_reopen = function()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'init.lua', string.dump(function()
        box.cfg{wal_mode = 'fsync'}
        local s = box.schema.space.create('test')
        s:create_index('pk')
        print(('%020d.xlog'):format(box.info.signature))
        os.exit(0)
    end))
    local res = justrun.tarantool(dir, {}, {'init.lua'}, opts)
    t.assert_equals(res.exit_code, 0, res.stderr)

    -- A clean shutdown leaves an empty WAL for the next start to append to.
    local path = fio.pathjoin(dir, res.stdout)
    local size = assert(fio.stat(path)).size
    treegen.write_file(dir, 'reopen.lua', string.dump(function()
        local log = require('log')
        if arg[1] == 'open' then
            box.error.injection.set('ERRINJ_WAL_FSYNC_COUNTDOWN', 0)
        end
        box.cfg{wal_mode = 'fsync'}
        log.info('WAL opened')
        box.error.injection.set('ERRINJ_WAL_FSYNC_COUNTDOWN', 0)
        box.space.test:insert({1})
        log.info('insert acknowledged')
        os.exit(0)
    end))

    res = justrun.tarantool(dir, {}, {'reopen.lua', 'open'}, opts)
    t.assert_equals(res.exit_code, 1, res.stderr)
    t.assert_str_contains(res.stderr, 'failed to sync file')
    t.assert_not_str_contains(res.stderr, 'WAL opened')
    t.assert_equals(fio.stat(path).size, size)

    res = justrun.tarantool(dir, {}, {'reopen.lua', 'insert'}, opts)
    t.assert_equals(res.exit_code, 1, res.stderr)
    t.assert_str_contains(res.stderr, 'WAL opened')
    t.assert_str_contains(res.stderr, 'WAL: failed to sync file')
    t.assert_not_str_contains(res.stderr, 'insert acknowledged')
    t.assert_gt(fio.stat(path).size, size)
end
