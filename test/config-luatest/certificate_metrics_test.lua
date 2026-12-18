local digest = require('digest')
local fiber = require('fiber')
local fio = require('fio')
local t = require('luatest')
local checker_module = require('internal.ssl_certificate')
local server = require('luatest.server')
local yaml = require('yaml')
local g = t.group()
local cert_dir = fio.abspath(fio.pathjoin(debug.__dir__, '..', 'ssl_cert'))
local cert = fio.pathjoin(cert_dir, 'server.crt')
local cert2 = fio.pathjoin(cert_dir, 'server2.crt')
local ca = fio.pathjoin(cert_dir, 'ca.crt')

local function read(path)
    return require('internal.config.utils.file').universal_read(path, 'fixture')
end

local function write(path, data)
    local fh = assert(fio.open(path, {'O_WRONLY', 'O_CREAT', 'O_TRUNC'},
                              tonumber('600', 8)))
    assert(fh:write(data))
    assert(fh:close())
end

g.before_each(function(g)
    g.dir = fio.tempdir()
end)

g.after_each(function(g)
    if g.server ~= nil then
        g.server:stop()
    end
    checker_module.unregister_discovery('certificate-metrics-test')
    checker_module.unregister_discovery('certificate-metrics-other')
    fio.rmtree(g.dir)
end)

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
        local records = checker._discover()
        for _, path in ipairs({cert, cert2, ca}) do
            t.assert(records[path].components.iproto)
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
        records = checker._discover()
        t.assert_equals(records[require('fio').abspath('rejected.pem')],
                        nil)
        t.assert(records[cert2].components.iproto)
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
        t.assert(checker._discover()[cert2].components.iproto)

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

        t.assert(checker._discover()[cert2].components.iproto)
        t.assert_equals(checker._discover()[new_cert], nil)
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
        t.assert_equals(checker._discover(), {})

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
        t.assert_equals(checker._discover(), {})
    end, {cfg, cert, ca})
end
