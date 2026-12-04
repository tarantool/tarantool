#!/usr/bin/env tarantool

local replication = os.getenv("MASTER")
if arg[1] == 'disable_replication' then
    replication = nil
elseif arg[1] == 'fail_rejoin' then
    box.ctl.on_recovery_state(function(state)
        if state == 'snapshot_recovered' then
            os.exit(1)
        end
    end)
end

box.cfg({
    replication         = replication,
    vinyl_memory        = 1024 * 1024,
    wal_cleanup_delay   = 0,
})

require('console').listen(os.getenv('ADMIN'))
