-- The global box table is available without require().
---@type 'ok' | nil
local snap = box.snapshot()
local _snap = snap

-- `box.txn_isolation` alias and `box.txn_options.txn_isolation`.
---@type box.txn_isolation
local level = 'read-committed'
box.begin({txn_isolation = level})

-- `box.on_commit()` callback receives an iterator.
box.begin()
box.on_commit(function(iterator)
    for request_number, old_tuple, new_tuple, space_id in iterator() do
        local _number = request_number
        local _old = old_tuple
        local _new = new_tuple
        local _space = space_id
    end
end)
box.commit()

-- Generic `box.once()` forwards argument types to the callback.
box.once('key', function(a, b)
    local _a = a
    local _b = b
end, 1, 'x')

-- System events and custom keys are accepted by `box.watch()`.
box.watch('box.status', function(key, value)
    local _key = key
    local _value = value
end)
box.watch('custom.key', function() end)

-- Public box members.
local _sequence = box.sequence.foo
local _func = box.func.foo
local _lib = box.lib.load('cfunc')
local _unprepare = box.unprepare(1)
local _txn_id = box.txn_id()
local _txn_isolation_level = box.txn_isolation_level.READ_COMMITTED
