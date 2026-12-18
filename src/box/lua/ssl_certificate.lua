local checks = require('checks')
local clock = require('clock')
local datetime = require('datetime')
local digest = require('digest')
local fiber = require('fiber')
local fio = require('fio')
local log = require('log')
local ssl = require('internal.ssl')
local uri = require('uri')

local CHECK_INTERVAL = 12 * 60 * 60
local EXPIRY_WARNING_PERIOD = 30 * 24 * 60 * 60
-- Include one polling interval to guarantee that the alert is present no
-- later than EXPIRY_WARNING_PERIOD before the certificate expires.
local ALERT_THRESHOLD = CHECK_INTERVAL + EXPIRY_WARNING_PERIOD

local function scalar(value)
    if type(value) == 'table' then
        value = value[1]
    end
    if type(value) ~= 'string' or value == '' then
        return nil
    end
    return value
end

local function add_component(records, path, component)
    local record = records[path]
    if record == nil then
        record = {components = {}}
        records[path] = record
    end
    record.components[component] = true
end

local function add(records, path, component)
    path = scalar(path)
    if path == nil then
        return
    end
    -- fio.abspath() collapses link/.. even if link is a symlink.
    if not path:find('/../', 1, true) then
        path = fio.abspath(path)
    elseif not path:startswith('/') then
        path = fio.pathjoin(fio.cwd(), path)
    end
    add_component(records, path, component)
end

local function alert_key(path)
    return 'certificate_' .. digest.sha256_hex(path):sub(1, 16)
end

local function add_uri_files(records, endpoint, component)
    local parsed, err = uri.parse(endpoint)
    if parsed == nil then
        error(err, 0)
    end
    local params = parsed.params
    if params ~= nil and scalar(params.transport) == 'ssl' then
        add(records, params.ssl_cert_file, component)
        add(records, params.ssl_ca_file, component)
    end
end

local function read_inventory(path)
    checks('string')
    local fh, err = fio.open(path, {'O_RDONLY'})
    if fh == nil then
        return nil, tostring(err)
    end
    local chunks = {}
    while true do
        local chunk
        chunk, err = fh:read(4096)
        if chunk == nil or chunk == '' then
            break
        end
        table.insert(chunks, chunk)
    end
    local ok, close_err = fh:close()
    if err ~= nil then
        return nil, tostring(err)
    end
    if not ok then
        return nil, tostring(close_err)
    end
    local data = table.concat(chunks)
    local result, parse_err = ssl.parse(data)
    if result == nil then
        return nil, tostring(parse_err)
    end
    for _, cert in ipairs(result) do
        local date = datetime.new({timestamp = cert.expiration, tzoffset = 0})
        cert.valid_until = date:format()
    end
    return result
end

local function merge_records(records, contribution)
    for path, record in pairs(contribution) do
        for component in pairs(record.components) do
            add_component(records, path, component)
        end
    end
end

local function discover_source(name, callback, context, records, failures)
    -- A source must not publish even a partial contribution when it fails.
    local contribution = {}
    local ok, err = pcall(callback, context, contribution, add)
    if not ok then
        failures[name] = tostring(err)
        return
    end
    merge_records(records, contribution)
end

local function discover_application(source, records, add_certificate)
    local paths = source.callback()
    assert(type(paths) == 'table', 'Certificate source must return a list')
    local count = 0
    for index, path in pairs(paths) do
        assert(type(index) == 'number' and index >= 1 and
               index % 1 == 0 and index <= #paths and
               type(path) == 'string' and path ~= '',
               'Certificate source must return non-empty paths')
        count = count + 1
        add_certificate(records, path, source.name)
    end
    assert(count == #paths, 'Certificate source must return a dense list')
end

local function sorted_components(components)
    local result = {}
    for component in pairs(components) do
        table.insert(result, component)
    end
    table.sort(result)
    return result
end

-- Each consumer owns its alert namespace and checker fiber.
local function new(opts)
    checks({
        discover = '?function',
        new_alerts = 'function',
        on_change = '?function',
        log_errors = '?boolean',
        fiber_name = '?string',
        attach_metrics = '?boolean',
        async_reload = '?boolean',
    })
    local config
    local alerts
    local checker_fiber
    local alert_keys = {}
    local snapshot
    local sources = {builtin = opts.discover}
    local applications = {}
    local static_records, static_failures = {}, {}
    local wakeup = fiber.cond()
    local full_check_at = math.huge
    local pool_paths = {}
    local checking_fiber
    local stopped = false
    local CHECKER_ALERT_KEY = 'checker_failure'

    -- Retain paths for the applied configuration while appliers prepare
    -- a new one. Rejected configurations are collected with their paths.
    local captured = setmetatable({}, {__mode = 'k'})

    local function capture(configdata, name, callback)
        local state = captured[configdata]
        if state == nil then
            state = {records = {}, failures = {}}
            captured[configdata] = state
        end
        discover_source(name, callback, configdata, state.records,
                        state.failures)
    end

    local function discover_static()
        local records, failures = {}, {}
        -- An application callback may reload the configuration. Read
        -- the applied paths and run extensions after it returns.
        for name, source in pairs(table.copy(applications)) do
            discover_source('application:' .. name, discover_application,
                            source, records, failures)
        end
        local state = config and captured[config._configdata_applied]
        if state ~= nil then
            merge_records(records, state.records)
            for name, err in pairs(state.failures) do
                failures[name] = err
            end
        end
        -- Discovery callbacks may yield and change registrations.
        for name, callback in pairs(table.copy(sources)) do
            if name ~= 'connpool' then
                discover_source(name, callback, config, records, failures)
            end
        end
        return records, failures
    end

    local function with_pool(static, static_errors)
        local records = {}
        local failures = table.copy(static_errors)
        merge_records(records, static)
        if sources.connpool ~= nil then
            discover_source('connpool', sources.connpool, config, records,
                            failures)
        end
        return records, failures
    end

    local function discover()
        return with_pool(discover_static())
    end

    local function register_discovery(name, callback)
        checks('string', 'function')
        assert(sources[name] == nil,
               ('SSL certificate discovery %q is already registered')
                   :format(name))
        sources[name] = callback
    end

    local function unregister_discovery(name)
        checks('string')
        local exists = sources[name] ~= nil
        sources[name] = nil
        return exists
    end

    local function request_full_check()
        -- A callback can change registrations on every pass. Retry such
        -- changes without letting the checker spin or block other requests.
        local delay = checking_fiber == fiber.self() and 1 or 0
        full_check_at = math.min(full_check_at, clock.monotonic() + delay)
        wakeup:signal()
    end

    local function register(name, callback)
        checks('string', 'function')
        assert(name ~= '', 'Certificate source name must not be empty')
        local old = applications[name]
        if checking_fiber == fiber.self() and old ~= nil and
           old.callback == callback then
            return
        end
        applications[name] = {name = name, callback = callback}
        request_full_check()
    end

    local function unregister(name)
        checks('string')
        assert(name ~= '', 'Certificate source name must not be empty')
        if applications[name] == nil then
            return false
        end
        applications[name] = nil
        request_full_check()
        return true
    end

    local function refresh_pool(old_paths, new_paths)
        if old_paths == nil and new_paths == nil then
            return
        end
        if old_paths ~= nil then
            for path in pairs(old_paths) do
                pool_paths[path] = true
            end
        end
        if new_paths ~= nil then
            for path in pairs(new_paths) do
                pool_paths[path] = true
            end
        end
        wakeup:signal()
    end

    local function update_alert(path, record, expiration, err, now)
        local key = alert_key(path)
        local components = sorted_components(record.components)
        local usage = (' (components: %s)')
            :format(table.concat(components, ', '))
        if err ~= nil then
            return key, alerts:set(key, {
                message = ('Unable to check SSL certificate %q: %s%s')
                    :format(path, err, usage),
                path = path,
                components = components,
            })
        end
        if expiration - now > ALERT_THRESHOLD then
            return nil, false
        end
        local expired = expiration <= now
        local message = ('SSL certificate %q %s at %s%s'):format(
            path, expired and 'expired' or 'expires',
            datetime.new({timestamp = expiration, tzoffset = 0}):format(),
            usage)
        return key, alerts:set(key, {
            message = message,
            path = path,
            expiration_timestamp = expiration,
            components = components,
        })
    end

    local check_lock = fiber.channel(1)

    local function check_impl(now, pool_only)
        local dirty_paths = pool_paths
        pool_paths = {}
        if not pool_only then
            full_check_at = math.huge
            static_records, static_failures = discover_static()
        end
        local records, failures = with_pool(static_records, static_failures)
        now = now or clock.time()
        local next_snapshot = {files = {}, success = next(failures) == nil}
        local next_alert_keys = {}
        local alerts_changed = false
        for name, err in pairs(failures) do
            local key = 'discovery_' .. digest.sha256_hex(name)
            next_alert_keys[key] = true
            alerts_changed = alerts:set(key, {
                message = ('Unable to discover SSL certificates from %q: %s')
                    :format(name, err),
            }) or alerts_changed
        end
        for path, record in pairs(records) do
            local file = snapshot and snapshot.files[path]
            if not pool_only or file == nil or dirty_paths[path] then
                local certificates, err = read_inventory(path)
                file = {
                    certificates = certificates or {},
                    success = certificates ~= nil,
                    last_check = clock.time(),
                    error = err,
                }
                for _, cert in ipairs(file.certificates) do
                    file.expiration = math.min(file.expiration or math.huge,
                                               cert.expiration)
                end
            end
            next_snapshot.files[path] = file
            if not file.success then
                next_snapshot.success = false
            end
            local key, changed = update_alert(path, record, file.expiration,
                                              file.error, now)
            alerts_changed = alerts_changed or changed
            if key ~= nil then
                next_alert_keys[key] = true
            end
        end
        for key in pairs(alert_keys) do
            if not next_alert_keys[key] then
                alerts_changed = alerts:unset(key) or alerts_changed
            end
        end
        alert_keys = next_alert_keys
        if alerts_changed and opts.on_change ~= nil then
            opts.on_change(config)
        end
        next_snapshot.last_check = clock.time()
        if not stopped then
            snapshot = next_snapshot
        end
        return next_snapshot.success
    end

    local function check(now, pool_only)
        checks('?number', '?boolean')
        check_lock:put(true)
        checking_fiber = fiber.self()
        local ok, result = pcall(check_impl, now, pool_only)
        checking_fiber = nil
        check_lock:get()
        if not ok then
            if not stopped then
                snapshot = {files = {}, success = false,
                            last_check = clock.time()}
            end
            error(result, 0)
        end
        return result
    end

    local function set_status_noexcept()
        if opts.on_change ~= nil then
            pcall(opts.on_change, config)
        end
    end

    local function check_noexcept(now, pool_only)
        local ok, err = pcall(check, now, pool_only)
        fiber.testcancel()
        if stopped then
            return false
        end
        if ok then
            local unset_ok, changed = pcall(alerts.unset, alerts,
                                           CHECKER_ALERT_KEY)
            if unset_ok and changed then
                set_status_noexcept()
            end
            return err
        end
        if opts.log_errors ~= false then
            log.error('Failed to check SSL certificate expiration: %s', err)
        end
        local message = ('Unable to run SSL certificate checker: %s')
            :format(err)
        local set_ok, changed = pcall(alerts.set, alerts, CHECKER_ALERT_KEY, {
            message = message,
        })
        if set_ok and changed then
            set_status_noexcept()
        end
        return false
    end

    local function checker_loop()
        fiber.name(opts.fiber_name or 'ssl_certificate.checker')
        local deadline = clock.monotonic() + CHECK_INTERVAL
        while not stopped do
            local now = clock.monotonic()
            if now >= deadline then
                deadline = now + CHECK_INTERVAL
                check_noexcept()
            elseif now >= full_check_at then
                check_noexcept()
            elseif next(pool_paths) ~= nil then
                check_noexcept(nil, true)
            else
                wakeup:wait(math.min(deadline, full_check_at) - now)
            end
        end
    end

    local function start_checker()
        if checker_fiber == nil or checker_fiber:status() == 'dead' then
            checker_fiber = fiber.new(checker_loop)
        end
    end

    local function get_snapshot() return snapshot end

    local function apply(config_module)
        checks('table')
        config = config_module
        -- A reload from an application callback is already covered by
        -- the current check. Taking check_lock again would deadlock.
        if checking_fiber == fiber.self() then
            return
        end
        if alerts == nil then
            alerts = opts.new_alerts(config)
        end
        if opts.async_reload and checker_fiber ~= nil then
            request_full_check()
        else
            check_noexcept()
        end
        if opts.attach_metrics then
            local ssl_metrics = require('metrics.tarantool.ssl')
            ssl_metrics.set_source(get_snapshot, config._instance_name)
        end
        start_checker()
    end

    return {
        apply = apply,
        capture = capture,
        register_discovery = register_discovery,
        unregister_discovery = unregister_discovery,
        register = register,
        unregister = unregister,
        refresh_pool = refresh_pool,
        stop = function()
            stopped = true
            snapshot = nil
            if checker_fiber ~= nil and checker_fiber:status() ~= 'dead' then
                checker_fiber:cancel()
            end
        end,
        _check = check,
        _check_noexcept = check_noexcept,
        _discover = discover,
        _read_inventory = read_inventory,
        snapshot = get_snapshot,
        _constants = {
            check_interval = CHECK_INTERVAL,
            expiry_warning_period = EXPIRY_WARNING_PERIOD,
            alert_threshold = ALERT_THRESHOLD,
        },
    }
end

local checker = new({
    attach_metrics = true,
    fiber_name = 'ssl_certificate.config',
    new_alerts = function(config)
        return config:new_alerts_namespace('ssl_certificate')
    end,
    on_change = function(config)
        if config._status == 'startup_in_progress' or
           config._status == 'reload_in_progress' then
            return
        end
        config:_set_status_based_on_alerts()
    end,
})

checker.register_discovery('iproto', function(config, records, add_certificate)
    if config ~= nil then
        add_certificate(records, config:get('iproto.ssl.ssl_cert'), 'iproto')
        add_certificate(records, config:get('iproto.ssl.ca_file'), 'iproto')
    end
end)

local process_checker = checker
checker.get_process_checker = function() return process_checker end
checker.set_process_checker = function(selected)
    process_checker = selected or checker
end

checker.new = new
checker.add_uri_files = add_uri_files
checker.merge_records = merge_records

return checker
