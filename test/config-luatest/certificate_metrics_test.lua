local aboard = require('internal.config.utils.aboard')
local clock = require('clock')
local digest = require('digest')
local fiber = require('fiber')
local fio = require('fio')
local t = require('luatest')
local checker_module = require('internal.ssl_certificate')
local server = require('luatest.server')
local yaml = require('yaml')
local metrics = require('metrics')
local ssl = require('metrics.tarantool.ssl')

-- metrics.cfg is a callable table; EmmyLua infers its __index signature.
local configure_metrics = metrics.cfg
---@cast configure_metrics fun(opts: table)

local g = t.group()
local cert_dir = fio.abspath(fio.pathjoin(debug.__dir__, '..', 'ssl_cert'))
local cert = fio.pathjoin(cert_dir, 'server.crt')
local cert2 = fio.pathjoin(cert_dir, 'server2.crt')
local ca = fio.pathjoin(cert_dir, 'ca.crt')
local expiration_metric = 'tnt_ssl_certificate_time_to_expire_seconds'
local checkers = {}

local function read(path)
    return require('internal.config.utils.file').universal_read(path, 'fixture')
end

local function write(path, data)
    local fh = assert(fio.open(path, {'O_WRONLY', 'O_CREAT', 'O_TRUNC'},
                              tonumber('600', 8)))
    assert(fh:write(data))
    assert(fh:close())
end

local function new_checker()
    local state = {paths = {}}
    local function maybe_fail()
        if state.internal_failure then
            error('injected internal failure')
        end
    end
    state.board = aboard.new({log_f = maybe_fail, on_drop = maybe_fail})
    local checker = checker_module.new({
        discover = function(_, records, add)
            if state.discovery_failure then
                error('injected discovery failure')
            end
            for _, path in ipairs(state.paths) do
                add(records, path, 'test')
            end
        end,
        new_alerts = function() return state.board:new_namespace('ssl') end,
        log_errors = false,
    })
    checker.apply({})
    table.insert(checkers, checker)
    return checker, state
end

local function collect(name)
    local result = {}
    for _, observation in ipairs(metrics.collect({invoke_callbacks = true})) do
        if name == nil or observation.metric_name == name then
            table.insert(result, observation)
        end
    end
    return result
end

g.before_each(function(g)
    g.dir = fio.tempdir()
    metrics.clear()
    ssl.set_source(nil)
end)

g.after_each(function(g)
    checker_module.set_process_checker(nil)
    if g.server ~= nil then
        g.server:stop()
    end
    for _, checker in ipairs(checkers) do
        checker.stop()
    end
    checkers = {}
    checker_module.unregister_discovery('certificate-metrics-test')
    checker_module.unregister_discovery('certificate-metrics-other')
    ssl.set_source(nil)
    metrics.clear()
    fio.rmtree(g.dir)
end)

g.test_registration_uses_current_process_checker = function()
    local certificates = require('certificates')
    local selected = new_checker()
    checker_module.set_process_checker(selected)

    certificates.register('certificate-metrics-test', function()
        return {cert}
    end)
    t.assert(selected._discover()[cert].components['certificate-metrics-test'])
    t.assert_equals(checker_module._discover()[cert], nil)
    t.assert(certificates.unregister('certificate-metrics-test'))
    t.assert_equals(selected._discover()[cert], nil)
end

g.test_registration_changes_wait_for_next_cycle = function(g)
    local checker = new_checker()
    local old_path = fio.pathjoin(g.dir, 'old.pem')
    local new_path = fio.pathjoin(g.dir, 'new.pem')
    local started = fiber.channel(1)
    local release = fiber.channel(1)
    local block = true
    local old_calls = 0
    local new_calls = 0
    local function blocking_source()
        if block then
            started:put(true)
            release:get()
        end
        return {cert}
    end
    local function old_source()
        old_calls = old_calls + 1
        return {old_path}
    end
    local function new_source()
        new_calls = new_calls + 1
        return {new_path}
    end
    checker.register('certificate-metrics-test', blocking_source)
    checker.register('certificate-metrics-other', old_source)
    -- Hold the first scheduled check in discovery while replacing a source.
    t.assert(started:get(5))
    checker.register('certificate-metrics-other', new_source)
    block = false
    release:put(true)
    t.helpers.retrying({}, function()
        t.assert(checker.snapshot().files[new_path])
        t.assert_equals(checker.snapshot().files[old_path], nil)
    end)
    t.assert_equals(old_calls, 1)
    t.assert_equals(new_calls, 1)
end

g.test_internal_registration_changes_wait_for_next_cycle = function(g)
    local old_path = fio.pathjoin(g.dir, 'old.pem')
    local new_path = fio.pathjoin(g.dir, 'new.pem')
    local started = fiber.channel(1)
    local release = fiber.channel(1)
    local block = true
    checker_module.register_discovery('certificate-metrics-test', function()
        if block then
            started:put(true)
            release:get()
        end
    end)
    checker_module.register_discovery('certificate-metrics-other',
        function(_, records, add)
            add(records, old_path, 'old')
        end)
    local checking = fiber.new(checker_module._discover)
    checking:set_joinable(true)
    t.assert(started:get(5))
    checker_module.unregister_discovery('certificate-metrics-other')
    checker_module.register_discovery('certificate-metrics-other',
        function(_, records, add)
            add(records, new_path, 'new')
        end)
    block = false
    release:put(true)
    local ok, records = checking:join()
    t.assert(ok, tostring(records))
    t.assert(records[old_path].components.old)
    t.assert_equals(records[new_path], nil)
    records = checker_module._discover()
    t.assert(records[new_path].components.new)
    t.assert_equals(records[old_path], nil)
end

g.test_callback_can_register_itself = function()
    local checker = new_checker()
    local calls = 0
    local function callback()
        calls = calls + 1
        checker.register('self', callback)
        return {cert}
    end
    checker.register('self', callback)
    t.helpers.retrying({}, function()
        t.assert_equals(calls, 1)
        t.assert(checker.snapshot().files[cert])
    end)
    fiber.sleep(0.05)
    t.assert_equals(calls, 1)
    t.assert(checker.snapshot().files[cert])
    checker.register('self', callback)
    t.helpers.retrying({}, function()
        t.assert_equals(calls, 2)
    end)
    fiber.sleep(0.05)
    t.assert_equals(calls, 2)
end

g.test_registration_chain_publishes_each_check = function()
    local checker = new_checker()
    ssl.set_source(checker.snapshot, 'i-001')
    configure_metrics({include = {'ssl'}})
    local started = fiber.channel(1)
    local release = fiber.channel(1)
    local function source_c()
        started:put(true)
        release:get()
        return {cert2}
    end
    local function source_b()
        checker.register('c', source_c)
        return {ca}
    end
    checker.register('a', function()
        checker.register('b', source_b)
        return {cert}
    end)
    t.assert(started:get(5))
    t.assert(checker.snapshot().files[cert])
    t.assert(checker.snapshot().files[ca])
    t.assert_equals(checker.snapshot().files[cert2], nil)
    t.assert_equals(#collect(expiration_metric), 2)
    release:put(true)
    t.helpers.retrying({}, function()
        t.assert(checker.snapshot().files[cert2])
        t.assert_equals(#collect(expiration_metric), 3)
    end)
end

g.test_changing_callback_is_retried_without_spinning = function()
    local checker = new_checker()
    local calls = 0
    checker.register('changing', function()
        calls = calls + 1
        checker.register('changing', function()
            calls = calls + 1
            return {cert}
        end)
        return {}
    end)
    t.helpers.retrying({}, function()
        t.assert_equals(calls, 1)
    end)
    t.assert_equals(checker.snapshot().files[cert], nil)
    t.helpers.retrying({timeout = 5}, function()
        t.assert_equals(calls, 2)
        t.assert(checker.snapshot().files[cert])
    end)
end

g.test_bundle_metadata = function(g)
    local path = fio.pathjoin(g.dir, 'identity.pem')
    write(path, read(cert) .. '\n' .. read(ca) .. read(cert2))
    local inventory = assert(checker_module._read_inventory(path))
    t.assert_equals(#inventory, 3)
    t.assert_equals(inventory[1].cert_cn_subject, 'tarantool.io')
    t.assert_equals(inventory[1].cert_cn_issuer, '')
    t.assert_equals(inventory[2].cert_cn_subject, '')
    t.assert_equals(inventory[2].cert_cn_issuer, '')
    t.assert_equals(inventory[1].valid_until, '2121-12-04T11:58:50Z')
    t.assert_equals(inventory[1].serial_number_cert,
                    '15C6967D24F9A65CF580582F0BC698B2D48E414F')
    for _, info in ipairs(inventory) do
        t.assert(info.serial_number_cert:match('^[0-9A-F]+$'))
        t.assert_not(info.serial_number_cert:match('^0.'))
        t.assert_gt(#info.serial_number_cert, 13)
    end
end

g.test_serial_numbers = function(g)
    local pem = read(cert)
    local encoded = pem:match('%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-%s+' ..
                              '(.-)%s+%-%-%-%-%-END CERTIFICATE%-%-%-%-%-')
    local der = digest.base64_decode(encoded)
    -- The fixture has two long-form sequence lengths followed by a 20-byte
    -- serial. Inventory does not verify signatures or certificate trust.
    t.assert_equals(der:sub(9, 10), string.char(2, 20))
    local function length_at(offset)
        return der:byte(offset) * 256 + der:byte(offset + 1) - 19
    end
    local function length_bytes(value)
        return string.char(math.floor(value / 256), value % 256)
    end
    local path = fio.pathjoin(g.dir, 'serial.pem')
    local samples = {
        {0, '0'}, {1, '1'}, {15, 'F'}, {255, '-1'}, {241, '-F'}, {128, '-80'},
    }
    for _, sample in ipairs(samples) do
        local changed = der:sub(1, 2) .. length_bytes(length_at(3)) ..
            der:sub(5, 6) .. length_bytes(length_at(7)) ..
            string.char(2, 1, sample[1]) .. der:sub(31)
        write(path, '-----BEGIN CERTIFICATE-----\n' ..
              digest.base64_encode(changed) .. '\n-----END CERTIFICATE-----\n')
        local inventory = assert(checker_module._read_inventory(path))
        t.assert_equals(inventory[1].serial_number_cert, sample[2])
    end
end

g.test_expiration_is_not_a_file_failure = function()
    local checker, state = new_checker()
    state.paths = {cert}
    local inventory = assert(checker_module._read_inventory(cert))
    local expiration = inventory[1].expiration
    for _, now in ipairs({expiration - 1, expiration, expiration + 1}) do
        checker._check(now)
        t.assert(checker.snapshot().success)
        t.assert(checker.snapshot().files[cert].success)
        t.assert_not(state.board:is_empty())
    end
end

g.test_group_schema = function()
    local config = require('internal.config.instance_config')
    for _, filter in ipairs({'include', 'exclude'}) do
        config:validate({metrics = {[filter] = {'ssl'}}})
        local variants = config:jsonschema().properties.metrics.properties
            [filter].items.anyOf[1].enum
        t.assert_items_include(variants, {'ssl'})
    end
end

g.test_relative_paths_keep_configured_symlink_name = function(g)
    local target = fio.pathjoin(g.dir, 'target.pem')
    write(target, read(cert))
    assert(fio.symlink(target, fio.pathjoin(g.dir, 'current.pem')))
    local checker, state = new_checker()
    local cwd = fio.cwd()
    assert(fio.chdir(g.dir))
    local expected = fio.pathjoin(fio.cwd(), 'current.pem')
    state.paths = {'./current.pem', 'current.pem'}
    local ok, err = pcall(checker._check)
    assert(fio.chdir(cwd))
    t.assert(ok, tostring(err))
    local path, file = next(checker.snapshot().files)
    t.assert_equals(path, expected)
    t.assert(file.success)
    t.assert_equals(next(checker.snapshot().files, path), nil)
end

g.test_invalid_application_list_is_not_partial_success = function()
    local checker = new_checker()
    checker.register('certificate-metrics-test', function()
        return {cert, ''}
    end)
    t.assert_not(checker._check_noexcept())
    t.assert_equals(checker.snapshot().files, {})
    checker.register('certificate-metrics-test', function()
        return 'not a path list'
    end)
    t.assert_not(checker._check_noexcept())
    t.assert_equals(checker.snapshot().files, {})
end

g.test_reject_entire_invalid_bundle = function(g)
    local path = fio.pathjoin(g.dir, 'bad.pem')
    local pem = read(cert)
    for _, data in ipairs({
        '', 'PKCS12', pem .. pem,
        pem .. read(ca):gsub('CERTIFICATE', 'CERTIFICATE-'),
        pem .. read(ca):gsub('CERTIFICATE', '-CERTIFICATE'),
        pem .. read(ca):gsub('CERTIFICATE', 'CERTIFICATE\t'),
        pem .. read(ca):gsub(' CERTIFICATE', '\tCERTIFICATE'),
        pem .. read(ca):gsub(' CERTIFICATE', 'CERTIFICATE'),
        pem .. '-----BEGIN CERTIFICATE-----\nbroken\n' ..
            '-----END CERTIFICATE-----\n',
        pem .. '-----BEGIN CERTIFICATE-----\ntruncated',
    }) do
        write(path, data)
        local inventory, err = checker_module._read_inventory(path)
        t.assert_equals(inventory, nil)
        t.assert_equals(type(err), 'string')
        if data == pem .. pem then
            t.assert_str_contains(err, 'Duplicate certificate')
        end
    end
    t.assert_equals(checker_module._read_inventory(g.dir), nil)
    t.assert_equals(checker_module._read_inventory(path .. '.missing'), nil)
end

g.test_pem_text_and_keys = function(g)
    local path = fio.pathjoin(g.dir, 'mixed.pem')
    local pem = read(cert)
    local key = read(fio.pathjoin(cert_dir, 'server.key'))
    local expected = assert(checker_module._read_inventory(cert))
    local ca_info = assert(checker_module._read_inventory(ca))
    local decorated = 'Bag Attributes\n    friendlyName: identity\n' ..
        'subject=CN = tarantool.io\n' .. pem ..
        '\n# next certificate\n' .. read(ca) .. 'End of bundle\n'
    write(path, decorated)
    t.assert_equals(assert(checker_module._read_inventory(path)),
                    {expected[1], ca_info[1]})
    write(path, pem .. '\n' .. key)
    t.assert_equals(assert(checker_module._read_inventory(path)), expected)
    write(path, pem .. key .. pem)
    local inventory, err = checker_module._read_inventory(path)
    t.assert_equals(inventory, nil)
    t.assert_str_contains(err, 'Duplicate certificate')
end

g.test_reject_invalid_certificate_in_mixed_pem = function(g)
    local path = fio.pathjoin(g.dir, 'mixed-bad.pem')
    local pem = read(cert)
    local key = read(fio.pathjoin(cert_dir, 'server.key'))
    local encoded = pem:match('%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-%s+' ..
                              '(.-)%s+%-%-%-%-%-END CERTIFICATE%-%-%-%-%-')
    local der = digest.base64_decode(encoded)
    local label = 'TRUSTED CERTIFICATE'
    local trusted = ('-----BEGIN %s-----\n%s\n-----END %s-----\n'):format(
        label, digest.base64_encode(der .. string.char(48, 0)), label)
    write(path, trusted)
    t.assert_equals(assert(checker_module._read_inventory(path)),
                    assert(checker_module._read_inventory(cert)))
    local extra_der = '-----BEGIN CERTIFICATE-----\n' ..
        digest.base64_encode(der .. '\0') .. '\n-----END CERTIFICATE-----\n'
    for _, data in ipairs({
        key .. pem .. '-----BEGIN CERTIFICATE-----\ntruncated',
        pem .. key .. extra_der,
    }) do
        write(path, data)
        local inventory, err = checker_module._read_inventory(path)
        t.assert_equals(inventory, nil)
        t.assert_equals(type(err), 'string')
    end
end

g.test_rotation_failure_recovery_and_removal = function(g)
    local checker, state = new_checker()
    local path = fio.pathjoin(g.dir, 'current.pem')
    write(path, read(cert) .. read(ca))
    state.paths = {path, path}
    local before = clock.time()
    checker._check()
    t.assert_ge(checker.snapshot().last_check, before)
    t.assert_le(checker.snapshot().last_check, clock.time())
    ssl.set_source(checker.snapshot, 'i-001')
    configure_metrics({include = {'ssl'}, labels = {application = 'bank'}})
    t.assert_equals(#collect(expiration_metric), 2)
    t.assert_equals(#collect('tnt_ssl_certificate_check_success'), 1)
    local old_snapshot = checker.snapshot()
    local old_serial = collect(expiration_metric)[1]
        .label_pairs.serial_number_cert

    write(path, read(cert2))
    checker._check()
    t.assert_equals(#old_snapshot.files[path].certificates, 2)
    local observations = collect(expiration_metric)
    t.assert_equals(#observations, 1)
    t.assert_not_equals(observations[1].label_pairs.serial_number_cert,
                        old_serial)
    t.assert_equals(observations[1].label_pairs.cert_consumer, 'i-001')
    t.assert_equals(observations[1].label_pairs.application, 'bank')
    t.assert_equals(observations[1].label_pairs.instance, nil)

    write(path, 'invalid')
    checker._check()
    t.assert_equals(collect(expiration_metric), {})
    local health = collect('tnt_ssl_certificate_check_success')[1]
    t.assert_equals(health.value, 0)
    t.assert_equals(health.label_pairs, {
        application = 'bank', cert_consumer = 'i-001',
        cert_file = 'current.pem', cert_location = g.dir,
    })
    t.assert_equals(collect('tnt_ssl_certificate_checker_success')[1].value, 0)
    t.assert_not(state.board:is_empty())
    write(path, read(cert))
    checker._check()
    t.assert_equals(#collect(expiration_metric), 1)
    t.assert_equals(collect('tnt_ssl_certificate_checker_success')[1].value, 1)
    state.paths = {}
    checker._check()
    t.assert_equals(#collect(), 2)
    t.assert(state.board:is_empty())
end

g.test_applications_and_discovery_isolation = function()
    local checker, state = new_checker()
    state.paths = {cert}
    local fail = false
    local function callback()
        if fail then error('application failed') end
        return {cert, ca}
    end
    checker.register('certificate-metrics-test', function() return {} end)
    checker.register('certificate-metrics-test', callback)
    checker._check()
    t.assert_equals(#checker.snapshot().files[ca].certificates, 1)
    fail = true
    t.assert_not(checker._check_noexcept())
    t.assert_equals(checker.snapshot().files[ca], nil)
    t.assert_not_equals(checker.snapshot().files[cert], nil)
    t.assert(checker.unregister('certificate-metrics-test'))
    t.assert_not(checker.unregister('certificate-metrics-test'))
    t.assert(checker._check_noexcept())
    t.assert(state.board:is_empty())
    state.paths = {}
    state.discovery_failure = true
    t.assert_not(checker._check_noexcept())
    t.assert_equals(checker.snapshot().files, {})
    t.assert_gt(checker.snapshot().last_check, 0)
end

g.test_caught_internal_failure_clears_inventory = function(g)
    local checker, state = new_checker()
    local path = fio.pathjoin(g.dir, 'missing.pem')
    state.paths = {cert, path}
    checker._check()
    t.assert_not_equals(checker.snapshot().files[cert], nil)
    state.paths = {cert}
    state.internal_failure = true
    t.assert_not(checker._check_noexcept())
    t.assert_equals(checker.snapshot().files, {})
    t.assert_not(checker.snapshot().success)
    state.internal_failure = false
    t.assert(checker._check_noexcept())
    t.assert(checker.snapshot().success)
end

g.test_symlink_paths_and_same_certificate_in_different_files = function(g)
    local path = fio.pathjoin(g.dir, 'target.pem')
    local link = fio.pathjoin(g.dir, 'configured.pem')
    write(path, read(cert))
    assert(fio.symlink(path, link))
    local checker, state = new_checker()
    state.paths = {path, link}
    checker._check()
    ssl.set_source(checker.snapshot, 'coordinator-uuid')
    configure_metrics({include = {'ssl'}})
    local observations = collect(expiration_metric)
    t.assert_equals(#observations, 2)
    local names = {}
    for _, observation in ipairs(observations) do
        names[observation.label_pairs.cert_file] = true
        t.assert_equals(observation.label_pairs.cert_location, g.dir)
    end
    t.assert_equals(names, {['target.pem'] = true, ['configured.pem'] = true})
    assert(fio.unlink(path))
    checker._check()
    t.assert_equals(collect(expiration_metric), {})
    t.assert_equals(#collect('tnt_ssl_certificate_check_success'), 2)
end

g.test_atomic_publication_and_cached_non_yielding_collection = function()
    local checker, state = new_checker()
    state.paths = {cert}
    checker._check()
    local old = checker.snapshot()
    ssl.set_source(checker.snapshot, 'i-001')
    configure_metrics({include = {'ssl'}})
    local started = fiber.channel(1)
    local release = fiber.channel(1)
    checker.register('certificate-metrics-test', function()
        started:put(true)
        release:get()
        return {ca}
    end)
    started:get()
    local open = fio.open
    fio.open = function() error('scrape attempted file IO') end
    local csw = fiber.self():csw()
    local ok, result = pcall(collect, expiration_metric)
    local after = fiber.self():csw()
    fio.open = open
    release:put(true)
    t.assert(ok, tostring(result))
    t.assert_equals(after, csw)
    t.assert_equals(#result, 1)
    t.helpers.retrying({}, function()
        t.assert_not_equals(checker.snapshot(), old)
    end)
    t.assert_equals(#collect(expiration_metric), 2)
end

g.test_endpoint_overrides_and_ca_files = function()
    local records = {}
    local add = checker_module.add_uri_files
    local endpoint = 'localhost:3301?transport=ssl&ssl_ca_file=' .. ca ..
        '&ssl_cert_file=' .. cert
    add(records, {uri = endpoint, params = {ssl_cert_file = cert2}}, 'listener')
    t.assert_equals(records[cert], nil)
    t.assert(records[cert2].components.listener)
    t.assert(records[ca].components.listener)
    records = {}
    add(records, 'https://localhost:2379?ssl_cert_file=' .. cert, 'https')
    t.assert_equals(records, {})
    t.assert_error(add, records, {}, 'invalid')
end

g.test_parent_after_symlink = function(g)
    local target = fio.pathjoin(g.dir, 'actual', 'child')
    assert(fio.mktree(target))
    assert(fio.symlink(target, fio.pathjoin(g.dir, 'current')))
    write(fio.pathjoin(g.dir, 'actual', 'server.pem'), read(cert))
    local path = fio.pathjoin(g.dir, 'current', '..', 'server.pem')
    local records = {}
    checker_module.add_uri_files(records, {uri = 'localhost:3301', params = {
        transport = 'ssl', ssl_cert_file = path,
    }}, 'listener')
    local recorded = next(records)
    t.assert_equals(recorded, path)
    t.assert_equals(read(recorded), read(cert))
end

local function config_with_admin_socket()
    return {
        credentials = {users = {guest = {roles = {'super'}}}},
        iproto = {listen = {{uri = 'unix/:./admin.sock'}}},
        groups = {g = {replicasets = {r = {instances = {['i-001'] = {}}}}}},
    }
end

local function start(g, cfg)
    write(fio.pathjoin(g.dir, 'config.yaml'), yaml.encode(cfg))
    g.server = server:new({
        alias = 'i-001',
        chdir = g.dir,
        config_file = 'config.yaml',
        net_box_uri = 'unix/:' .. fio.pathjoin(g.dir, 'admin.sock'),
    })
    g.server:start()
end

g.test_listener_inventory_and_failed_reload = function(g)
    local cfg = config_with_admin_socket()
    cfg.iproto.ssl = {ssl_cert = cert, ca_file = ca}
    cfg.iproto.listen[2] = {uri = 'unix/:./tls.sock', params = {
        transport = 'ssl', ssl_cert_file = cert2,
        ssl_key_file = fio.pathjoin(cert_dir, 'server2.key'),
    }}
    start(g, cfg)
    g.server:exec(function(cert, cert2, ca, cfg)
        local checker = require('internal.ssl_certificate')
        local config = require('config')
        local uri = require('uri')
        local effective = assert(uri.parse(box.cfg.listen[2]))
        t.assert_equals(effective.params.ssl_cert_file, {cert2})
        t.assert_equals(effective.params.ssl_ca_file, {ca})
        for _, path in ipairs({cert, cert2, ca}) do
            t.assert(checker.snapshot().files[path].success)
        end

        checker.register_discovery('extension', function(module, files, add)
            assert(module == config)
            add(files, module:get('iproto.ssl.ssl_cert'), 'extension')
        end)
        t.assert(checker._discover()[cert].components.extension)
        checker.unregister_discovery('extension')
        t.assert_equals(checker._discover()[cert].components, {iproto = true})

        cfg.iproto.listen[2].params.ssl_cert_file = 'rejected.pem'
        local treegen = require('luatest.treegen')
        treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
        t.assert_error(config.reload, config)
        checker._check()
        t.assert_equals(checker.snapshot().files[require('fio').abspath(
            'rejected.pem')], nil)
        t.assert(checker.snapshot().files[cert2])
    end, {cert, cert2, ca, cfg})
end

g.test_failed_reload_after_certificate_capture = function(g)
    local cfg = config_with_admin_socket()
    local new_cert = fio.pathjoin(g.dir, 'new-cert.pem')
    write(new_cert, read(cert2))
    cfg.iproto.listen[2] = {uri = 'unix/:./tls.sock', params = {
        transport = 'ssl', ssl_cert_file = cert2,
        ssl_key_file = fio.pathjoin(cert_dir, 'server2.key'),
    }}
    start(g, cfg)
    g.server:exec(function(cfg, cert2, new_cert)
        local checker = require('internal.ssl_certificate')
        local config = require('config')
        t.assert(checker.snapshot().files[cert2].success)

        cfg.iproto.listen[2].params.ssl_cert_file = new_cert
        local treegen = require('luatest.treegen')
        treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
        local message = 'injected failure after certificate capture'
        table.insert(config._appliers, {apply = function()
            error(message, 0)
        end})
        local ok, err = pcall(config.reload, config)
        table.remove(config._appliers)
        t.assert_not(ok)
        t.assert_str_contains(tostring(err), message)
        local effective = assert(require('uri').parse(box.cfg.listen[2]))
        t.assert_equals(effective.params.ssl_cert_file, {new_cert})

        checker._check()
        t.assert(checker.snapshot().files[cert2].success)
        t.assert_equals(checker.snapshot().files[new_cert], nil)
    end, {cfg, cert2, new_cert})
end

g.test_deferred_replication_inventory = function(g)
    local cfg = config_with_admin_socket()
    start(g, cfg)
    g.server:exec(function(cfg, cert, ca)
        local config = require('config')
        local checker = require('internal.ssl_certificate')
        local apply = require('internal.config.applier.box_cfg').apply
        for i = 1, 100 do
            if debug.getupvalue(apply, i) == 'reconnect_delay' then
                debug.setupvalue(apply, i, function() return 60 end)
                break
            end
        end
        local old = box.cfg.replication
        cfg.iproto.advertise = {peer = {uri = 'unix/:./new.sock'}}
        cfg.replication = {peers = {'unix/:./new.sock?transport=ssl&' ..
            'ssl_cert_file=' .. cert .. '&ssl_ca_file=' .. ca}}
        local treegen = require('luatest.treegen')
        local function reload()
            treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
            config:reload()
        end
        reload()
        t.assert_equals(box.cfg.replication, old)
        local records = checker._discover()
        t.assert(records[cert].components.replication)
        t.assert(records[ca].components.replication)
        cfg.replication = nil
        reload()
        t.assert_equals(checker.snapshot().files, {})

        local function peer(name, path)
            return {iproto = {advertise = {peer = {
                uri = 'unix/:./' .. name .. '.sock', params = {
                    transport = 'ssl', ssl_cert_file = path,
                },
            }}}}
        end
        local instances = cfg.groups.g.replicasets.r.instances
        instances.replica = peer('replica', cert)
        instances.anonymous = peer('anonymous', 'anonymous.pem')
        instances.anonymous.replication = {anon = true}
        instances.isolated = peer('isolated', 'isolated.pem')
        instances.isolated.isolated = true
        reload()
        t.assert_equals(box.cfg.replication, old)
        t.assert_equals(checker._discover(), {
            [cert] = {components = {replication = true}},
        })
    end, {cfg, cert, ca})
end

g.test_sharding_inventory_follows_applied_roles = function(g)
    local cfg = config_with_admin_socket()
    cfg.sharding = {roles = {'router'}}
    cfg.groups.g.replicasets.storage = {
        sharding = {roles = {'storage'}},
        instances = {storage = {iproto = {advertise = {sharding = {
            uri = 'unix/:./storage.sock', params = {transport = 'ssl',
                ssl_cert_file = cert, ssl_ca_file = ca},
        }}}}},
    }
    write(fio.pathjoin(g.dir, 'vshard.lua'), [[
        return {consts = {VERSION = '99.0.0'}, router = {
            cfg = function(cfg)
                rawset(_G, 'applied_sharding', cfg.sharding)
            end,
            info = function() return {bucket = {unknown = 0}} end,
        }}
    ]])
    start(g, cfg)
    g.server:exec(function(cfg, cert, ca)
        local checker = require('internal.ssl_certificate')
        t.assert(next(rawget(_G, 'applied_sharding')))
        local records = checker._discover()
        t.assert_equals(records[cert].components, {sharding = true})
        t.assert_equals(records[ca].components, {sharding = true})
        cfg.sharding = nil
        local config = require('config')
        local treegen = require('luatest.treegen')
        treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
        config:reload()
        t.assert_equals(checker.snapshot().files, {})
    end, {cfg, cert, ca})
end

g.test_unused_peers_and_application_connpool = function(g)
    local cfg = config_with_admin_socket()
    local missing = fio.pathjoin(g.dir, 'unused.pem')
    cfg.groups.g.replicasets.other = {instances = {other = {iproto = {
        advertise = {peer = {uri = 'unix/:./missing.sock', params = {
            transport = 'ssl', ssl_cert_file = missing,
        }}},
    }}}}
    cfg.groups.g.replicasets.plain = {instances = {plain = {iproto = {
        advertise = {peer = {uri = 'unix/:./plain.sock', login = 'unused',
            params = {transport = 'plain', ssl_cert_file = missing}}},
    }}}}
    start(g, cfg)
    g.server:exec(function(cfg, path, cert)
        local config = require('config')
        local checker = require('internal.ssl_certificate')
        local connpool = require('experimental.connpool')
        local certificates = require('certificates')
        local netbox = require('net.box')
        local fio = require('fio')
        local treegen = require('luatest.treegen')
        for _, exclude in ipairs({{}, {'ssl'}}) do
            cfg.metrics = {exclude = exclude}
            treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
            config:reload()
            t.assert_equals(checker.snapshot().files, {})
            t.assert_equals(config:info().alerts, {})
        end

        -- Cover failure before net.box returns a connection. filter() uses
        -- finite lifetimes, while the public connect() pins successful entries.
        local connect = netbox.connect
        netbox.connect = function()
            box.error(box.error.ILLEGAL_PARAMS, 'test')
        end
        connpool.set_idle_timeout(0.5)
        local calls = 0
        certificates.register('app', function()
            calls = calls + 1
            connpool.filter({instances = {'other'}})
            return {cert}
        end)
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[path].success, false)
        end)
        fio.copyfile(cert, path)
        connpool.filter({instances = {'other'}})
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[path].success)
        end)
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[path], nil)
        end)
        t.assert_equals(calls, 1)
        netbox.connect = connect
        t.assert(certificates.unregister('app'))
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files, {})
        end)
    end, {cfg, missing, cert})
end

g.test_application_callback_can_reload_config = function(g)
    local cfg = config_with_admin_socket()
    cfg.iproto.ssl = {ca_file = ca}
    start(g, cfg)
    cfg.iproto.ssl.ca_file = cert2
    write(fio.pathjoin(g.dir, 'config.yaml'), yaml.encode(cfg))
    g.server:exec(function(ca, cert2)
        local checker = require('internal.ssl_certificate')
        local config = require('config')
        local calls = 0
        require('certificates').register('test', function()
            calls = calls + 1
            config:reload()
            return {}
        end)
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[cert2].success)
            t.assert_equals(checker.snapshot().files[ca], nil)
            t.assert_equals(config:info().status, 'ready')
        end)
        t.assert_equals(calls, 1)
    end, {ca, cert2})
end

g.test_application_file_refreshes_after_startup_and_reload = function(g)
    local cfg = config_with_admin_socket()
    cfg.app = {file = 'app.lua'}
    write(fio.pathjoin(g.dir, 'app.lua'), ([[
        require('certificates').register('https', function() return {%q} end)
    ]]):format(cert))
    start(g, cfg)
    g.server:exec(function(cert, cert2)
        local checker = require('internal.ssl_certificate')
        local config = require('config')
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[cert])
        end)
        local treegen = require('luatest.treegen')
        treegen.write_file('.', 'app.lua', ([[
            require('certificates').register('https', function() return {%q} end)
        ]]):format(cert2))
        config:reload()
        config:reload()
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[cert2])
            t.assert_equals(checker.snapshot().files[cert], nil)
        end)
    end, {cert, cert2})
end

g.test_cached_connpool_connection_retries_with_new_paths = function(g)
    local cfg = config_with_admin_socket()
    cfg.connpool = {idle_timeout = 5}
    local peer = {uri = 'unix/:./peer.sock', params = {
        transport = 'ssl', ssl_cert_file = cert,
    }}
    cfg.groups.g.replicasets.other = {instances = {other = {iproto = {
        advertise = {peer = peer},
    }}}}
    start(g, cfg)
    g.server:exec(function(cfg, cert, cert2)
        local config = require('config')
        local checker = require('internal.ssl_certificate')
        local connpool = require('experimental.connpool')
        local netbox = require('net.box')
        local closed = require('fiber').channel(1)
        local attempts = 0
        local disconnected
        local conn = {
            state = 'active', opts = {},
            watch = function(_, key, cb) cb(key, {is_ro = false}) end,
            on_disconnect = function(_, cb) disconnected = cb end,
            close = function() closed:put(true) end,
        }
        netbox.connect = function()
            attempts = attempts + 1
            if attempts == 1 then
                return conn
            end
            box.error(box.error.ILLEGAL_PARAMS, 'early reconnect failure')
        end
        local opts = {instances = {'other'}}
        t.assert_equals(connpool.filter(opts), {'other'})
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[cert].success)
        end)
        local peer = cfg.groups.g.replicasets.other.instances.other.iproto
            .advertise.peer
        peer.params.ssl_cert_file = cert2
        local treegen = require('luatest.treegen')
        treegen.write_file('.', 'config.yaml', require('yaml').encode(cfg))
        config:reload()
        t.assert_equals(connpool.filter(opts), {'other'})
        t.assert_equals(attempts, 1)
        t.assert_equals(checker.snapshot().files[cert2], nil)
        conn.state = 'error'
        disconnected(conn)
        t.helpers.retrying({timeout = 5}, function()
            t.assert(checker.snapshot().files[cert2].success)
            t.assert_equals(checker.snapshot().files[cert], nil)
        end)
        t.assert_equals(attempts, 2)
        t.assert(closed:get(3))
        t.assert(checker.snapshot().files[cert2])
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files, {})
        end)

        -- Eviction must drop the paths even if close() does not call
        -- on_disconnect and the caller still holds the connection.
        connpool.set_idle_timeout(0)
        attempts = 0
        conn.state = 'active'
        t.assert_equals(connpool.filter(opts), {'other'})
        t.assert(checker._discover()[cert2].components.connpool)
        t.assert(closed:get(3))
        t.assert_equals(checker._discover()[cert2], nil)
    end, {cfg, cert, cert2})
end

-- Shutdown can cancel the checker during a background check.
g.test_cancel_during_background_check = function()
    local checker = new_checker()
    local started = fiber.channel(1)
    checker.register_discovery('connpool', function()
        started:put(fiber.self())
        fiber.cond():wait()
    end)
    checker.refresh_pool(nil, {[cert] = true})
    local worker = started:get(5)
    t.assert(worker)
    worker:cancel()
    t.helpers.retrying({timeout = 1}, function()
        t.assert_equals(worker:status(), 'dead')
    end)
end

g.test_connpool_failed_handshake = function(g)
    local cfg = config_with_admin_socket()
    cfg.iproto.listen[2] = {uri = 'unix/:./tls.sock', params = {
        transport = 'ssl', ssl_cert_file = cert,
        ssl_key_file = fio.pathjoin(cert_dir, 'server.key'),
    }}
    start(g, cfg)
    g.server:exec(function(ca, untrusted)
        local checker = require('internal.ssl_certificate')
        local connpool = require('experimental.connpool')
        local params = {transport = 'ssl', ssl_ca_file = ca}
        require('config').instance_uri = function(_self, _uri_type, _opts)
            return {uri = 'unix/:./tls.sock', params = params}
        end
        connpool.set_idle_timeout(0.5)
        local conn = connpool.connect('other', {fetch_schema = false})
        params.ssl_ca_file = untrusted
        t.assert_error_msg_contains('SSL', connpool.connect, 'other',
                                    {fetch_schema = true})
        t.assert(conn:ping())
        local records = checker._discover()
        t.assert(records[ca].components.connpool)
        t.assert(records[untrusted].components.connpool)
        t.helpers.retrying({}, function()
            t.assert_equals(checker._discover()[untrusted], nil)
        end)
        t.assert(checker._discover()[ca].components.connpool)
        conn:close()
        t.helpers.retrying({}, function()
            t.assert_equals(checker._discover()[ca], nil)
        end)

        -- Drop the only reference to the original connection.
        params.ssl_ca_file = ca
        connpool.connect('other', {fetch_schema = false})
        params.ssl_ca_file = untrusted
        t.assert_error_msg_contains('SSL', connpool.connect, 'other',
                                    {fetch_schema = true})
        t.helpers.retrying({}, function()
            collectgarbage('collect')
            t.assert_equals(checker._discover()[ca], nil)
        end)
    end, {ca, cert2})
end

g.test_connpool_live_connection_and_overlapping_attempts = function(g)
    local cfg = config_with_admin_socket()
    start(g, cfg)
    g.server:exec(function(cert, cert2, ca)
        local fiber = require('fiber')
        local config = require('config')
        local checker = require('internal.ssl_certificate')
        local connpool = require('experimental.connpool')
        local netbox = require('net.box')
        local uri = {uri = 'unix/:./peer.sock', params = {
            transport = 'ssl', ssl_cert_file = cert,
        }}
        config.instance_uri = function(_self, _uri_type, _opts) return uri end
        local entered = fiber.channel(1)
        local proceed = fiber.channel(1)
        local result = fiber.channel(1)
        local function new_conn()
            return {
                state = 'active', opts = {fetch_schema = false},
                watch = function(_, key, cb) cb(key, {is_ro = false}) end,
                on_disconnect = function() end,
                close = function() end,
            }
        end
        local calls = 0
        netbox.connect = function()
            calls = calls + 1
            if calls == 1 then
                return new_conn()
            elseif calls == 2 then
                entered:put(true)
                proceed:get()
                return new_conn()
            end
            box.error(box.error.ILLEGAL_PARAMS, 'injected failure')
        end
        connpool.set_idle_timeout(2)
        connpool.connect('other', {fetch_schema = false,
                                  wait_connected = false})
        uri = {uri = 'unix/:./peer.sock', params = {
            transport = 'ssl', ssl_cert_file = cert2,
        }}
        fiber.new(function()
            local ok = pcall(connpool.connect, 'other',
                             {wait_connected = false})
            result:put(ok)
        end)
        t.assert(entered:get(2))
        uri = {uri = 'unix/:./peer.sock', params = {
            transport = 'ssl', ssl_cert_file = ca,
        }}
        t.assert_not(pcall(connpool.connect, 'other', {wait_connected = false}))
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[cert])
            t.assert(checker.snapshot().files[ca])
        end)
        proceed:put(true)
        t.assert(result:get(2))
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[cert], nil)
            t.assert(checker.snapshot().files[cert2])
            t.assert(checker.snapshot().files[ca])
        end)
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[ca], nil)
            t.assert(checker.snapshot().files[cert2])
        end)

        -- A plain URI clears the failed attempt, not the live connection.
        t.assert_not(pcall(connpool.connect, 'other', {wait_connected = false}))
        t.helpers.retrying({}, function()
            t.assert(checker.snapshot().files[ca])
        end)
        uri = {uri = 'unix/:./plain.sock', params = {}}
        local add_uri_files = checker.add_uri_files
        local parse_calls = 0
        checker.add_uri_files = function(...)
            parse_calls = parse_calls + 1
            return add_uri_files(...)
        end
        t.assert_not(pcall(connpool.connect, 'other', {wait_connected = false}))
        t.assert_equals(parse_calls, 0)
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[ca], nil)
            t.assert(checker.snapshot().files[cert2])
        end)
        uri = {uri = 'unix/:./plain.sock?transport=plain'}
        t.assert_not(pcall(connpool.connect, 'other', {wait_connected = false}))
        t.assert_equals(parse_calls, 1)
        checker.add_uri_files = add_uri_files
        uri = {uri = 'unix/:./plain.sock'}
        netbox.connect = function() return new_conn() end
        connpool.connect('other', {wait_connected = false})
        t.helpers.retrying({}, function()
            t.assert_equals(checker.snapshot().files[cert2], nil)
        end)
    end, {cert, cert2, ca})
end
