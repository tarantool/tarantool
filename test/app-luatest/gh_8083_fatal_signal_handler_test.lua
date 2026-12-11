local fio = require('fio')
local t = require('luatest')

local g = t.group('gh-8083', {{errinj = 'ERRINJ_SIGILL_MAIN_THREAD'},
                              {errinj = 'ERRINJ_SIGILL_NONMAIN_THREAD'}})

g.before_each(function(cg)
    cg.tempdir = fio.tempdir()
end)

g.after_each(function(cg)
    fio.rmtree(cg.tempdir)
end)

-- Check that forked Tarantool creates a crash report on the illegal instruction
g.test_fatal_signal_handler = function(cg)
    local popen = require('popen')
    t.tarantool.skip_if_not_debug()

    local tarantool_exe = arg[-1]
    local tarantool_env = os.environ()
    tarantool_env[cg.params.errinj] = 'true'

    -- Use `cd' and `shell = true' due to lack of cwd option in popen (gh-5633),
    -- `feedback_enabled = false' to avoid forking for sending feedback.
    local fmt = 'cd %s && %s -e "box.cfg{feedback_enabled = false} os.exit()"'
    local cmd = string.format(fmt, cg.tempdir, tarantool_exe)
    local ph = popen.new({cmd}, {stderr = popen.opts.PIPE, env = tarantool_env,
                                 shell = true})
    t.assert(ph)
    -- One read returns a limited number of bytes, while the phrase is
    -- preceded by the whole log of the instance and by a part of the crash
    -- report. Read everything until EOF. No wait for the process exit before
    -- that: it would block forever if the output didn't fit into the pipe.
    local chunks = {}
    while true do
        local chunk, err = ph:read({stderr = true})
        t.assert_equals(err, nil)
        if chunk == '' then
            break
        end
        table.insert(chunks, chunk)
    end
    ph:wait()
    t.assert_str_contains(table.concat(chunks), "Please file a bug")
    ph:close()
end
