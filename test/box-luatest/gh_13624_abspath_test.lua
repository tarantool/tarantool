local t = require('luatest')
local treegen = require('luatest.treegen')
local justrun = require('luatest.justrun')

local g = t.group()

local function run_script(script, opts)
    local dir = treegen.prepare_directory({})
    treegen.write_file(dir, 'main.lua', script)
    local run_opts = {stderr = true}
    for k, v in pairs(opts or {}) do
        run_opts[k] = v
    end
    return justrun.tarantool(dir, {}, {'main.lua'}, run_opts)
end

g.test_setsearchroot_in_removed_cwd = function()
    local res = run_script([[
        local fio = require('fio')
        local json = require('json')

        local cwd = fio.cwd()
        local removed = fio.pathjoin(cwd, 'removed')
        assert(fio.mkdir(removed))
        assert(fio.chdir(removed))
        assert(fio.rmdir(removed))

        local ok, err = pcall(package.setsearchroot, 'sub')
        local root, root_err = package.searchroot()
        print(json.encode({
            set_ok = ok,
            set_error = tostring(err),
            root_is_nil = root == nil,
            root_error = tostring(root_err),
        }))
        os.exit()
    ]], {setsearchroot = false})

    t.assert_equals(res.exit_code, 0, res.stderr)
    local out = res.stdout[1]
    t.assert_equals(out.set_ok, false)
    t.assert_str_matches(out.set_error,
                         'failed to resolve search root path: ' ..
                         'No such file or directory')
    t.assert_equals(out.root_is_nil, true)
    t.assert_str_matches(out.root_error, 'getcwd: No such file or directory')
end

g.test_long_setsearchroot = function()
    local res = run_script([[
        local fio = require('fio')
        local json = require('json')

        local long_name = ('a'):rep(5000)
        package.setsearchroot(long_name)
        local root = package.searchroot()
        print(json.encode({
            len_is_correct = #root == #fio.cwd() + 1 + #long_name,
            suffix_is_correct = root:sub(-#long_name) == long_name,
        }))
        os.exit()
    ]])

    t.assert_equals(res.exit_code, 0, res.stderr)
    t.assert_equals(res.stdout[1], {
        len_is_correct = true,
        suffix_is_correct = true,
    })
end

local function removed_cwd_box_cfg_script(cfg)
    return ([[
        local fio = require('fio')

        local cwd = fio.cwd()
        local data = fio.pathjoin(cwd, 'data')
        local removed = fio.pathjoin(cwd, 'removed')
        assert(fio.mkdir(data))
        assert(fio.mkdir(removed))
        assert(fio.chdir(removed))
        assert(fio.rmdir(removed))

        box.cfg({
            %s,
            memtx_dir = data,
            wal_dir = data,
            vinyl_dir = data,
        })
        os.exit()
    ]]):format(cfg)
end

g.test_pid_file_in_removed_cwd = function()
    local script = removed_cwd_box_cfg_script("pid_file = 'x.pid'")
    local res = run_script(script, {
        nojson = true,
        setsearchroot = false,
    })

    t.assert_not_equals(res.exit_code, 0)
    t.assert_str_matches(res.stderr,
                         'failed to resolve pid file path: ' ..
                         'No such file or directory')
end

g.test_log_file_in_removed_cwd = function()
    local script = removed_cwd_box_cfg_script("log = 'x.log'")
    local res = run_script(script, {
        nojson = true,
        setsearchroot = false,
    })

    t.assert_not_equals(res.exit_code, 0)
    t.assert_str_contains(res.stderr,
                          'failed to resolve log file path: x.log: ' ..
                          'No such file or directory')
end
