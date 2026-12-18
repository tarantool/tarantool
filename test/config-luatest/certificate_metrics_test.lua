local digest = require('digest')
local fio = require('fio')
local t = require('luatest')
local checker_module = require('internal.ssl_certificate')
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
    fio.rmtree(g.dir)
end)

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
