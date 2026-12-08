local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    t.skip_if(jit.os ~= 'Linux', 'The test reads /proc/self/fdinfo')
    cg.server = server:new({box_cfg = {wal_mode = 'fsync'}})
    cg.server:start()
end)

g.after_all(function(cg)
    if cg.server ~= nil then
        cg.server:drop()
    end
end)

-- Checks that WAL files are opened with O_DSYNC rather than O_SYNC
-- in the `fsync` WAL mode, because only data integrity is needed.
g.test_wal_fsync_open_flags = function(cg)
    cg.server:exec(function()
        local fio = require('fio')

        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:insert({1})

        local flags
        for _, fd in ipairs(fio.listdir('/proc/self/fd')) do
            local path = fio.readlink('/proc/self/fd/' .. fd)
            if path ~= nil and path:endswith('.xlog') then
                local f = io.open('/proc/self/fdinfo/' .. fd)
                local info = f:read('*a')
                f:close()
                flags = tonumber(info:match('flags:%s*(%d+)'), 8)
                break
            end
        end
        t.assert_not_equals(flags, nil, 'WAL file is not opened')

        -- Values of O_DSYNC and O_SYNC on Linux. O_SYNC includes the
        -- O_DSYNC bit, so check the extra O_SYNC bit as well.
        local O_DSYNC = tonumber('010000', 8)
        local O_SYNC = tonumber('04010000', 8)
        t.assert_equals(bit.band(flags, O_DSYNC), O_DSYNC)
        t.assert_equals(bit.band(flags, O_SYNC), O_DSYNC)
    end)
end
