local compat = require('compat')
local log = require('internal.config.utils.log')

local function apply(config, stage)
    local configdata = config._configdata
    local compat_options = compat._options()
    local is_startup = type(box.cfg) == 'function'

    local options = configdata:filter(function(w)
        if #w.path ~= 2 or w.path[1] ~= 'compat' then
            return false
        end
        local option_stage = 'stage_1'
        -- Recovery and bootstrap must use the selected compat from
        -- the outset, so stage selection only affects reloads.
        if not is_startup and w.schema.apply_stage ~= nil then
            local get_stage = w.schema.apply_stage
            assert(type(get_stage) == 'function')
            option_stage = get_stage(w.data)
            assert(option_stage == 'stage_1' or option_stage == 'stage_2')
        end
        return option_stage == stage
    end, {use_default = true})

    options:each(function(w)
        local k, v = w.path[2], w.data
        local effective_value = compat[k]:is_new() and 'new' or 'old'
        local is_changed = effective_value ~= v
        if is_changed then
            local def = compat_options[k].default == v and '(default)' or
                '(NOT default)'
            log.info(('Set compat option %q to %q %s'):format(k, v, def))
            compat[k] = v
        end
    end)
end

return {
    stage_1 = {
        name = 'compat.stage_1',
        apply = function(config)
            apply(config, 'stage_1')
        end,
    },
    stage_2 = {
        name = 'compat.stage_2',
        apply = function(config)
            apply(config, 'stage_2')
        end,
    },
}
