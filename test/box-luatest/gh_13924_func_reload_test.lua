local t = require('luatest')
local server = require('luatest.server')
local fio = require('fio')

local g = t.group()

local BUILDDIR = os.getenv('BUILDDIR') or '.'
local MODULE_PATH = fio.pathjoin(server.vardir, 'gh_13924_func_reload')
local MODULE_EXT = (jit.os == "OSX" and "dylib" or "so")
local MODULE_COUNT = 1000

g.before_all(function(cg)
    fio.mktree(MODULE_PATH)
    local src_path = fio.pathjoin(
            BUILDDIR, 'test', 'box', 'cfunc1.' .. MODULE_EXT)
    for i = 1, MODULE_COUNT do
        local dest_path = fio.pathjoin(
            MODULE_PATH, 'cfunc' .. i .. '.' .. MODULE_EXT)
        assert(fio.copyfile(src_path, dest_path))
    end
    package.setsearchroot(MODULE_PATH)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
    fio.rmtree(MODULE_PATH)
end)

g.test_func_reload = function(cg)
    cg.server:exec(function(count)
        for i = 1, count do
            local module_name = 'cfunc' .. i
            local func_name = module_name .. '.cfunc_nop'
            box.schema.func.create(
                func_name, {language = 'C', if_not_exists = true})
            box.schema.func.call(func_name)
            box.schema.func.reload(module_name)
            box.schema.func.call(func_name)
        end
    end, {MODULE_COUNT})
end
