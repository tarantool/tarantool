local fio = require('fio')
local popen = require('popen')
local t = require('luatest')
local emmylua = require('test.app-luatest.emmylua')

local g = t.group('emmylua')
local root = emmylua.source_root()
local TOOL = fio.pathjoin(root, 'tools/gen-emmylua-stubs.lua')

local function tarantool_binary()
    local build_dir = os.getenv('BUILDDIR')
    if build_dir ~= nil then
        local path = fio.pathjoin(build_dir, 'src', 'tarantool')
        if fio.path.exists(path) then
            return path
        end
    end
    return arg[-1]
end

local function read_all(ph)
    local res = ''
    while true do
        local chunk = ph:read()
        if chunk == nil or chunk == '' then
            return res
        end
        res = res .. chunk
    end
end

-- Generate the stub for a module source, so that some checks can run
-- against the stub that is installed for users, not only the source.
local function generate_stub(source, output, return_name)
    local ph = assert(popen.new({
        tarantool_binary(), TOOL,
        '--out', output,
        '--return', return_name,
        source,
    }, {
        stdout = popen.opts.PIPE,
        stderr = popen.opts.DEVNULL,
    }))
    local out = read_all(ph)
    local st = ph:wait()
    ph:close()
    t.assert_equals(st.exit_code, 0, out)
end

-- The test is parameterized by modules. To cover another annotated module,
-- add a spec and a fixture directory with module.lua and object.lua.
local modules = {
    {
        name = 'buffer',
        source = 'src/lua/buffer.lua',
        fixtures = 'test/app-luatest/emmylua/buffer',
        type_name = 'buffer',
        fields = {
            ibuf = 'Create a new buffer',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'buffer_object',
                fields = {
                    alloc = 'Allocate',
                    capacity = 'Return the capacity',
                    recycle = 'Clear the memory slots allocated',
                    reset = 'Clear the memory slots used',
                },
            },
        },
    },
    {
        name = 'strict',
        source = 'src/lua/strict.lua',
        fixtures = 'test/app-luatest/emmylua/strict',
        type_name = 'strict',
        fields = {
            on = 'Enable strict mode',
            off = 'Disable strict mode',
        },
        objects = {},
    },
    {
        name = 'iconv',
        source = 'src/lua/iconv.lua',
        fixtures = 'test/app-luatest/emmylua/iconv',
        type_name = 'iconv',
        fields = {
            new = 'Construct a new',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'iconv.converter',
                fields = {},
                forbidden_fields = {'__tostring'},
                description = 'converter object that converts a string',
            },
        },
    },
    {
        name = 'tap',
        source = 'src/lua/tap.lua',
        fixtures = 'test/app-luatest/emmylua/tap',
        type_name = 'tap',
        fields = {
            test = 'Initialize a test',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'taptest',
                forbidden_types = {'boolean'},
                fields = {
                    strict = 'Flag, true if comparisons',
                    test = 'Create a subtest',
                    plan = 'Indicate how many tests',
                    check = 'Checks the number of tests',
                    diag = 'Display a diagnostic message',
                    ok = 'This is a basic function',
                    fail = 'is equivalent to',
                    skip = 'is equivalent to',
                    is = 'Check whether the first argument equals',
                    ['isnt'] = 'This is the negation of',
                    is_deeply = 'Recursive version of',
                    like = 'Verify a string against a pattern',
                    unlike = 'This is the negation of',
                    isnil = 'Test whether a value is nil',
                    isnumber = 'Test whether a value is a number',
                    isstring = 'Test whether a value is a string',
                    istable = 'Test whether a value is a table',
                    isboolean = 'Test whether a value is a boolean',
                    isfunction = 'Test whether a value is a function',
                    isudata = 'Test whether a value is a userdata',
                    iscdata = 'Test whether a value is a cdata',
                },
            },
        },
    },
    {
        name = 'varbinary',
        source = 'src/lua/varbinary.lua',
        fixtures = 'test/app-luatest/emmylua/varbinary',
        type_name = 'varbinary',
        fields = {
            is = 'Check that the given object',
            new = 'Create a new',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'varbinary_object',
                fields = {},
                forbidden_fields = {'__tostring'},
                description = 'variable-length binary object',
            },
        },
    },
    {
        name = 'clock',
        source = 'src/lua/clock.lua',
        fixtures = 'test/app-luatest/emmylua/clock',
        type_name = 'clock',
        fields = {
            realtime = 'Get the wall clock time in seconds',
            time = 'Equivalent to `clock.realtime()`',
            realtime64 = 'Get the wall clock time in nanoseconds',
            time64 = 'Equivalent to `clock.realtime64()`',
            monotonic = 'Get the monotonic time in seconds',
            monotonic64 = 'Get the monotonic time in nanoseconds',
            proc = 'Get the processor time in seconds',
            proc64 = 'Get the processor time in nanoseconds',
            thread = 'Get the calling thread CPU time in seconds',
            thread64 = 'Get the calling thread CPU time in nanoseconds',
            bench = 'Measure the time a function takes',
        },
        objects = {},
    },
    {
        name = 'xlog',
        source = 'src/box/lua/xlog.lua',
        fixtures = 'test/app-luatest/emmylua/xlog',
        type_name = 'xlog',
        fields = {
            pairs = 'Open a file, and allow iterating',
            meta = 'Open an xlog file',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'xlog.meta',
                fields = {
                    filetype = 'The file type',
                    instance_uuid = 'The instance UUID',
                    prev_vclock = 'The previous vclock',
                },
            },
            {
                fixture = 'entry_header.lua',
                type_name = 'xlog.entry_header',
                fields = {
                    type = 'The request type',
                    lsn = 'The log sequence number',
                    replica_id = 'The identifier of the replica',
                    timestamp = 'The request timestamp',
                },
            },
        },
    },
    {
        name = 'decimal',
        source = 'src/lua/decimal_stub.lua',
        fixtures = 'test/app-luatest/emmylua/decimal',
        fields = {
            abs = 'Returns absolute value of a decimal number',
            exp = 'Returns e raised to the power of a decimal number',
            is_decimal = 'if the specified value is a decimal',
            ln = 'Returns natural logarithm of a decimal number',
            log10 = 'Returns base-10 logarithm of a decimal number',
            new = 'Returns the value of the input as a decimal number',
            precision = 'Returns the number of digits in a decimal number',
            rescale = 'Returns the number after possible rounding or padding',
            scale = 'Returns the number of post-decimal digits',
            sqrt = 'Returns the square root of a decimal number',
            trim = 'Returns a decimal number after possible removing',
            round = 'Rounds a decimal number to a specified number of',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'decimal',
                fields = {},
                forbidden_fields = {'__tostring'},
                description = 'A decimal number',
            },
        },
    },
    {
        name = 'pickle',
        source = 'src/lua/pickle_stub.lua',
        fixtures = 'test/app-luatest/emmylua/pickle',
        fields = {
            pack = 'Convert Lua variables to binary format',
            unpack = 'Convert Lua variables back from binary format',
        },
        objects = {},
    },
    {
        name = 'console',
        source = 'src/box/lua/console.lua',
        fixtures = 'test/app-luatest/emmylua/console',
        fields = {
            set_default_output = 'Set default output format',
            get_default_output = 'Get default output format',
            eos = 'end-of-output string',
            delimiter = 'Set a custom end-of-request marker',
            initial_env = 'initial console environment',
            set_initial_env = 'Set initial console environment',
            eval = 'Evaluate a line of Lua code',
            ac = 'Set the auto-completion flag',
            connect = 'Connect to the instance',
            listen = 'Listen for incoming requests',
        },
        objects = {},
    },
    {
        name = 'crypto',
        source = 'src/lua/crypto.lua',
        fixtures = 'test/app-luatest/emmylua/crypto',
        type_name = 'crypto_module',
        fields = {
            digest = 'Digest algorithms',
            hmac = 'HMAC algorithms',
            cipher = 'Cipher algorithms',
            cipher_algo = 'Cipher algorithm identifiers',
            cipher_mode = 'Cipher mode identifiers',
        },
        objects = {
            {
                fixture = 'digest.lua',
                type_name = 'crypto.digest',
                fields = {
                    init = 'Initialize the digest context',
                    update = 'Feed data',
                    result = 'Return the digest value',
                    free = 'Free the digest context',
                },
            },
            {
                fixture = 'hmac.lua',
                type_name = 'crypto.hmac',
                fields = {
                    init = 'Initialize the HMAC',
                    update = 'Feed data',
                    result = 'Return the HMAC value',
                    free = 'Free the HMAC context',
                },
            },
            {
                fixture = 'cipher.lua',
                type_name = 'crypto.cipher',
                fields = {
                    init = 'Initialize',
                    update = 'Process data',
                    result = 'Return final chunk',
                    free = 'Free the cipher context',
                },
            },
        },
    },
    {
        name = 'digest',
        source = 'src/lua/digest.lua',
        fixtures = 'test/app-luatest/emmylua/digest',
        fields = {
            md4 = 'digest made with MD4',
            sha256 = 'digest made with SHA-2',
            base64_encode = 'Encode a string to Base64',
            crc32 = '32-bit checksum',
            guava = 'consistent hash',
            murmur = 'MurmurHash',
            xxhash32 = 'xxHash32',
            xxhash64 = 'xxHash64',
        },
        diagnostics = {
            fixture = 'calls.lua',
            forbidden = {'call-non-callable'},
        },
        objects = {
            {
                fixture = 'crc32.lua',
                type_name = 'digest.crc32ctx',
                fields = {
                    update = 'Feed data',
                    result = 'Return the checksum',
                    clear = 'Reset the state',
                    copy = 'Copy the state',
                },
            },
            {
                fixture = 'murmur.lua',
                type_name = 'digest.murmurctx',
                fields = {
                    update = 'Feed data',
                    result = 'Return the hash',
                    clear = 'Reset the state',
                    copy = 'Copy the state',
                },
            },
            {
                fixture = 'xxhash32.lua',
                type_name = 'digest.xxhash32ctx',
                fields = {
                    update = 'Feed data',
                    result = 'Return the hash',
                    clear = 'Reset the state',
                    copy = 'Copy the state',
                },
            },
            {
                fixture = 'xxhash64.lua',
                type_name = 'digest.xxhash64ctx',
                fields = {
                    update = 'Feed data',
                    result = 'Return the hash',
                    clear = 'Reset the state',
                    copy = 'Copy the state',
                },
            },
        },
        signatures = {
            {fixture = 'sig_murmur.lua',
             expect = '(arg0: string): integer'},
            {fixture = 'sig_crc32.lua',
             expect = '(arg0: string): integer'},
            {fixture = 'sig_xxhash32.lua',
             expect = '(str: string, seed: integer?)'},
            {fixture = 'sig_xxhash64.lua',
             expect = '(str: string, seed: integer?)'},
        },
    },
    {
        name = 'json',
        source = 'third_party/lua-cjson/json_stub.lua',
        fixtures = 'test/app-luatest/emmylua/json',
        type_name = 'json',
        fields = {
            encode = 'Convert a Lua object to a JSON string',
            decode = 'Convert a JSON string to a Lua object',
            new = 'Create a new JSON serializer',
            cfg = 'Set values that affect',
            NULL = 'A value comparable to Lua',
            null = 'Lowercase alias of',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'json.serializer',
                fields = {
                    encode = 'Convert a Lua object to a JSON string',
                    decode = 'Convert a JSON string to a Lua object',
                    cfg = 'Set values that affect',
                    NULL = 'A value comparable to Lua',
                },
                forbidden_fields = {'null'},
            },
            {
                fixture = 'cfg_options.lua',
                type_name = 'json.cfg_options',
                fields = {
                    encode_max_depth = 'Max recursion depth for encoding',
                    encode_deep_as_nil = 'Crop tables with a nesting level',
                    encode_invalid_numbers = 'Enable encoding of NaN and Inf',
                    encode_number_precision = 'Precision of floating point',
                    encode_key_order = 'Order in which to encode given keys',
                    encode_load_metatables = 'Follow the',
                    encode_use_tostring = 'for unknown types',
                    encode_invalid_as_nil = 'Use null for non-recognized',
                    encode_sparse_convert = 'Handle excessively sparse arrays',
                    encode_sparse_ratio = 'permissible percentage of missing',
                    encode_sparse_safe = 'small Lua arrays are always encoded',
                    decode_invalid_numbers = 'Enable decoding of NaN and Inf',
                    decode_save_metatables = 'Set metatables for all arrays',
                    decode_max_depth = 'Max recursion depth for decoding',
                    decode_overflow = 'JSON integer overflow policy',
                },
            },
            {
                fixture = 'cfg_object.lua',
                type_name = 'json.cfg_object',
                fields = {
                    encode_max_depth = 'Max recursion depth for encoding',
                    decode_overflow = 'JSON integer overflow policy',
                },
                forbidden_fields = {'__call'},
            },
        },
    },
    {
        name = 'yaml',
        source = 'third_party/lua-yaml/yaml-stub.lua',
        fixtures = 'test/app-luatest/emmylua/yaml',
        type_name = 'yaml',
        fields = {
            encode = 'Convert a Lua object to a YAML string',
            decode = 'Convert a YAML string to a Lua object',
            new = 'Create a new YAML serializer',
            cfg = 'Set values affecting the behavior',
            NULL = 'A value comparable to Lua',
        },
        objects = {
            {
                fixture = 'cfg_options.lua',
                type_name = 'yaml.cfg_options',
                fields = {
                    encode_invalid_numbers = 'a flag saying whether to enable',
                    encode_number_precision = 'the precision of floating',
                    encode_key_order = 'Order in which to encode given keys',
                    encode_load_metatables = 'a flag saying whether the',
                    encode_use_tostring = 'a flag saying whether to use',
                    encode_invalid_as_nil = 'a flag saying whether to use NULL',
                    encode_sparse_convert = 'a flag saying whether to handle',
                    encode_sparse_ratio = '1/`encode_sparse_ratio`',
                    encode_sparse_safe = 'a limit ensuring that small Lua',
                    decode_invalid_numbers = 'a flag saying whether to enable',
                    decode_save_metatables = 'a flag saying whether to set',
                },
            },
            {
                fixture = 'cfg_object.lua',
                type_name = 'yaml.cfg_object',
                fields = {
                    encode_invalid_numbers = 'a flag saying whether to enable',
                },
            },
        },
    },
    {
        name = 'tarantool',
        source = 'src/lua/tarantool_stub.lua',
        fixtures = 'test/app-luatest/emmylua/tarantool',
        fields = {
            version = 'The Tarantool version',
            package = 'The package name',
            build = 'Build information',
            debug = 'Debug information',
            pid = 'Return the process ID',
            uptime = 'Return the server uptime',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'tarantool',
                fields = {
                    version = 'The Tarantool version',
                    package = 'The package name',
                    build = 'Build information',
                    debug = 'Debug information',
                    pid = 'Return the process ID',
                    uptime = 'Return the server uptime',
                },
            },
            {
                fixture = 'build.lua',
                type_name = 'tarantool.build',
                fields = {
                    target = 'The build target',
                    options = 'The CMake options',
                    compiler = 'The compiler used for the build',
                    mod_format = 'The module file extension',
                    flags = 'The compiler flags',
                    linking = "'static' or 'dynamic'",
                    tzdata_version = 'The bundled tzdata version',
                    asan = 'Whether the build has AddressSanitizer enabled',
                    test_build = 'Whether this is a test build',
                    mimalloc = "The mimalloc scope: 'cpp' or 'none'",
                },
            },
            {
                fixture = 'debug.lua',
                type_name = 'tarantool.debug',
                fields = {
                    getsources = 'Return the source',
                },
            },
        },
    },
    {
        name = 'socket',
        source = 'src/lua/socket.lua',
        fixtures = 'test/app-luatest/emmylua/socket',
        type_name = 'socket_module',
        fields = {
            tcp_connect = 'Connect a socket to a remote host',
            getaddrinfo = 'useful for finding information',
            tcp_server = 'makes Tarantool act as a server',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'socket_object',
                fields = {
                    send = 'Send data over a connected socket',
                    recv = 'Read `size` bytes',
                    close = 'Close (destroy) a socket',
                },
            },
            {
                fixture = 'call.lua',
                type_name = 'socket_object',
                fields = {
                    send = 'Send data over a connected socket',
                    close = 'Close (destroy) a socket',
                },
            },
            {
                fixture = 'narrowing.lua',
                type_name = 'socket_object',
                fields = {
                    send = 'Send data over a connected socket',
                    close = 'Close (destroy) a socket',
                },
                non_nullable = true,
            },
        },
    },
    {
        name = 'ulid',
        source = 'src/lua/ulid.lua',
        fixtures = 'test/app-luatest/emmylua/ulid',
        fields = {
            NULL = 'A nil ULID object',
            new = 'Create a new ULID object',
            fromstr = 'Create a ULID object from a 26-character string',
            frombin = 'Create a ULID object from a 16-byte binary string',
            bin = 'return its binary representation',
            str = 'return its string representation',
            is_ulid = 'Check if the given value is a ULID cdata object',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'ulid',
                fields = {
                    bin = 'Return the ULID as a 16-byte binary string',
                    str = 'Return the ULID as a 26-character string',
                    isnil = 'Check if the ULID is the nil ULID',
                },
            },
            {
                fixture = 'call.lua',
                type_name = 'ulid',
                fields = {
                    bin = 'Return the ULID as a 16-byte binary string',
                    str = 'Return the ULID as a 26-character string',
                    isnil = 'Check if the ULID is the nil ULID',
                },
            },
        },
    },
    {
        name = 'log',
        source = 'src/lua/log.lua',
        fixtures = 'test/app-luatest/emmylua/log',
        type_name = 'log',
        fields = {
            warn = 'Log a message with the warn level',
            info = 'Log a message with the info level',
            error = 'Log a message with the error level',
            verbose = 'Log a message with the verbose level',
            debug = 'Log a message with the debug level',
            new = 'Create a new logger',
            rotate = 'Rotate the log',
            pid = 'Return a PID of a logger',
            level = 'Set the log level',
            log_format = 'Set the log format',
            cfg = 'Configure logging options',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'log',
                fields = {
                    warn = 'Log a message with the warn level',
                    new = 'Create a new logger',
                    cfg = 'Configure logging options',
                },
            },
            {
                fixture = 'cfg.lua',
                type_name = 'log.cfg_options',
                fields = {
                    level = 'the level of detail',
                    format = 'the log format',
                    log = "where to send the log's output",
                },
            },
            {
                fixture = 'cfg_object.lua',
                type_name = 'log.cfg_object',
                fields = {
                    log = "where to send the log's output",
                    nonblock = 'Tarantool does not block',
                    level = 'the level of detail',
                    format = 'the log format',
                    modules = 'configure the specified log levels',
                },
            },
        },
        signatures = {
            {fixture = 'call.lua', expect = 'log.cfg_options'},
        },
    },
    {
        name = 'uuid',
        source = 'src/lua/uuid.lua',
        fixtures = 'test/app-luatest/emmylua/uuid',
        fields = {
            NULL = 'A nil UUID object',
            new = 'Create a UUID',
            fromstr = 'Create a UUID from a 36-byte hexadecimal string',
            frombin = 'Create a UUID from a 16-byte binary string',
            bin = 'Create a UUID and return its 16-byte binary form',
            str = 'Create a UUID and return its 36-byte hexadecimal form',
            is_uuid = 'Check if the specified value has the UUID type',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'uuid',
                fields = {
                    bin = 'Return the UUID as a 16-byte binary string',
                    str = 'Return the UUID as a 36-byte hexadecimal string',
                    isnil = 'Check if the UUID is an all-zero value',
                },
                forbidden_fields = {'__tostring'},
                description = 'A UUID object',
                non_nullable = true,
            },
            {
                fixture = 'call.lua',
                type_name = 'uuid',
                fields = {
                    bin = 'Return the UUID as a 16-byte binary string',
                    str = 'Return the UUID as a 36-byte hexadecimal string',
                    isnil = 'Check if the UUID is an all-zero value',
                },
                non_nullable = true,
            },
        },
        signatures = {
            {
                 fixture = 'sig_frombin.lua',
                 expect = 'frombin(bin: string, ' ..
                     'byte_order: uuid.byte_order?): uuid',
            },
            {
                 fixture = 'sig_bin.lua',
                 expect = 'bin(byte_order: uuid.byte_order?): string',
            },
            {
                 fixture = 'sig_fromstr.lua',
                 expect = 'fromstr(str: string): uuid?',
            },
        },
        stub_objects = {'object.lua', 'call.lua'},
    },
    {
        name = 'datetime',
        source = 'src/lua/datetime.lua',
        fixtures = 'test/app-luatest/emmylua/datetime',
        diagnostics = {
            fixture = 'types.lua',
            forbidden = {'param-type-mismatch', 'assign-type-mismatch'},
        },
        fields = {
            new = 'Create datetime given attribute values',
            now = 'Create datetime object representing current time',
            parse = 'Convert an input string with the date and time',
            parse_date = 'Parse partial ISO-8601 date string',
            is_datetime = 'Check whether the specified value is a `datetime`',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'datetime',
                fields = {
                    year = 'Year.',
                    month = 'Month number',
                    tzoffset = 'Time zone offset from UTC',
                },
            },
            {
                fixture = 'interval.lua',
                type_name = 'datetime.interval',
                fields = {
                    day = 'Day number.',
                    month = 'Month number.',
                    adjust = 'Defines how to round days',
                },
            },
            {
                fixture = 'totable.lua',
                type_name = 'datetime.totable',
                fields = {
                    year = 'Year.',
                    month = 'Month number.',
                    timestamp = 'Timestamp, in seconds.',
                },
            },
            {
                fixture = 'operator_sub_datetime.lua',
                type_name = 'datetime.interval',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_add_units.lua',
                type_name = 'datetime',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_interval_sub_units.lua',
                type_name = 'datetime.interval',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_interval_add_units.lua',
                type_name = 'datetime.interval',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_interval_add_datetime.lua',
                type_name = 'datetime',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_interval_add_interval.lua',
                type_name = 'datetime.interval',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_sub_units.lua',
                type_name = 'datetime',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
            {
                fixture = 'operator_sub_interval.lua',
                type_name = 'datetime',
                forbidden_types = {'number'},
                fields = {
                    nsec = 'Fractional part of the last',
                },
            },
        },
    },
    {
        name = 'config',
        source = 'src/box/lua/config/init.lua',
        fixtures = 'test/app-luatest/emmylua/config',
        type_name = 'config',
        fields = {
            get = 'Get a configuration applied',
            reload = "Reload the current instance's configuration",
            info = "Get the current instance's state",
            wait_status = 'Wait until the configuration status',
            is_storage = 'Check whether an instance has the storage',
            is_router = 'Check whether an instance has the router',
            has_role = 'Check whether an instance has the given role',
            is_metric_enabled = 'Check whether a metric is enabled',
            cluster_config = 'Get the cluster configuration',
            instances = 'List all instances of the cluster',
            instance_uri = 'Get a URI of the current or remote instance',
            jsonschema = 'Get the cluster configuration JSON schema',
            new_alerts_namespace = 'Create a new alerts namespace',
        },
        objects = {
            {
                fixture = 'get_opts.lua',
                type_name = 'config.get_opts',
                fields = {
                    instance = 'the name of a remote instance',
                    env = 'whether to use environment variables',
                },
            },
            {
                fixture = 'instance_uri_opts.lua',
                type_name = 'config.instance_uri_opts',
                fields = {
                    instance = 'the name of a remote instance',
                    login = 'a username used to connect',
                    password = "a user's password",
                    params = 'URI parameters',
                },
            },
            {
                fixture = 'info.lua',
                type_name = 'config.info',
                fields = {
                    status = 'the configuration status',
                    meta = 'additional configuration information',
                    alerts = 'warnings or errors',
                    hierarchy = 'the group, replica set and instance names',
                },
            },
            {
                fixture = 'alert.lua',
                type_name = 'config.alert',
                fields = {
                    type = 'the alert type',
                    message = 'the alert message',
                    timestamp = 'the time when the alert was raised',
                },
            },
            {
                fixture = 'instance.lua',
                type_name = 'config.instance',
                fields = {
                    instance_name = 'the instance name',
                    replicaset_name = 'the replica set name',
                    group_name = 'the group name',
                },
            },
            {
                fixture = 'instance_uri.lua',
                type_name = 'config.instance_uri',
                fields = {
                    uri = 'the instance URI',
                    login = 'a username used to connect',
                    password = "a user's password",
                    params = 'URI parameters',
                },
            },
        },
    },
    {
        name = 'swim',
        source = 'src/lua/swim.lua',
        fixtures = 'test/app-luatest/emmylua/swim',
        fields = {
            new = 'Create a new SWIM instance',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'swim.object',
                fields = {
                    delete = 'Delete a SWIM instance immediately',
                    size = 'Return the size of the member table',
                    self = 'Return the member object of this SWIM instance',
                },
            },
            {
                fixture = 'member.lua',
                type_name = 'swim.member',
                fields = {
                    status = 'Return the member status',
                    uri = 'Return the member URI',
                    incarnation = 'Return the member incarnation',
                },
            },
            {
                fixture = 'event.lua',
                type_name = 'swim.event',
                fields = {
                    is_new = 'Return true if the member is new',
                    is_drop = 'Return true if the member is dropped',
                    is_update = 'Return true if the member is updated',
                },
            },
            {
                fixture = 'incarnation.lua',
                type_name = 'swim.incarnation',
                fields = {
                    generation = 'the persistent part of the incarnation',
                    version = 'the volatile part of the incarnation',
                },
            },
            {
                fixture = 'cfg.lua',
                type_name = 'swim.cfg',
                fields = {
                    heartbeat_rate = 'rate of sending round messages',
                    gc_mode = 'dead member collection mode',
                },
            },
        },
    },
    {
        name = 'http',
        source = 'src/lua/httpc.lua',
        source_name = 'http/client',
        fixtures = 'test/app-luatest/emmylua/http',
        type_name = 'http.client',
        fields = {
            new = 'Create a new HTTP client instance',
        },
        objects = {
            {
                fixture = 'client.lua',
                type_name = 'http.client_object',
                fields = {
                    request = 'An HTTP client instance',
                    get = 'Make a `GET` request and receive a response',
                    post = 'Make a `POST` request and receive a response',
                    stat = 'Get a table with statistics for the HTTP client',
                },
            },
            {
                fixture = 'options.lua',
                type_name = 'http.client.options',
                fields = {
                    max_connections = 'The maximum number of entries',
                    max_total_connections =
                        'The maximum number of active connections',
                },
            },
            {
                fixture = 'io.lua',
                type_name = 'http.io',
                fields = {
                    headers = 'Response headers',
                    proto = 'HTTP major and minor',
                    cookies = 'Parsed response cookies',
                    status = 'A response status code',
                    reason = 'A response status text',
                },
            },
            {
                fixture = 'response.lua',
                type_name = 'http.response',
                fields = {
                    status = 'A response status code',
                    reason = 'A response status text',
                    headers = 'Response headers',
                    body = 'A response body',
                    url = 'The request URL',
                },
            },
        },
        diagnostics = {
            fixture = 'chunked.lua',
            forbidden = {'undefined-field'},
        },
    },
    {
        name = 'csv',
        source = 'src/lua/csv.lua',
        fixtures = 'test/app-luatest/emmylua/csv',
        fields = {
            iterate = 'Iterate through CSV records',
            load = 'Get CSV-formatted input',
            dump = 'Get table input and return a CSV-formatted string',
        },
        objects = {
            {
                fixture = 'options.lua',
                type_name = 'csv.options',
                fields = {
                    delimiter = 'single-byte character to designate ' ..
                        'end-of-field',
                    quote_char = 'single-byte character to designate ' ..
                        'encloser of string',
                    chunk_size = 'number of characters to read at once',
                    skip_head_lines = 'number of lines to skip at the start',
                },
            },
        },
    },
    {
        name = 'fio',
        source = 'src/lua/fio.lua',
        fixtures = 'test/app-luatest/emmylua/fio',
        type_name = 'fio',
        stub_module = true,
        fields = {
            open = 'Open a file.',
            basename = 'Given a full path name',
            listdir = 'List files in a directory.',
            pathjoin = 'Concatenate partial string',
            cwd = 'Get the name of the current working directory',
            stat = 'Get information about a file object',
            mkdir = 'Create a directory',
            glob = 'Get files whose names match',
            tempdir = 'Return the name of a directory',
            unlink = 'Deletes link or file',
            chmod = 'Manage rights to and ownership',
            truncate = 'Reduce the file size',
            sync = 'Ensure that changes are written to disk',
            path = 'Table of functions for checking paths',
            c = 'Table with constants',
        },
        objects = {
            {
                fixture = 'file.lua',
                type_name = 'fio.file',
                fields = {
                    close = 'Close the file',
                    pread = 'Perform random-access read',
                    pwrite = 'Perform random-access write',
                    read = 'Perform non-random-access read',
                    write = 'Perform non-random-access write',
                    truncate = 'Set the file size',
                    seek = 'Move the position',
                    stat = 'Get statistics about the open file',
                    fsync = 'Flush changes to disk',
                    fdatasync = 'Flush data to disk',
                },
            },
            {
                fixture = 'path.lua',
                type_name = 'fio.path',
                fields = {
                    exists = 'Check if the path exists',
                    is_dir = 'Check if the path is a directory',
                    is_file = 'Check if the path is a file',
                    is_link = 'Check if the path is a symbolic link',
                    lexists = 'Check if the path exists or is a broken link',
                },
            },
            {
                fixture = 'stat.lua',
                type_name = 'fio.stat',
                fields = {
                    inode = 'inode number',
                    rdev = 'device ID',
                    size = 'file size in bytes',
                    atime = 'last access time',
                    mode = 'file mode',
                    mtime = 'last modification time',
                    nlink = 'hard link count',
                    uid = 'owner user ID',
                    blksize = 'block size',
                    gid = 'owner group ID',
                    ctime = 'last status change time',
                    dev = 'device ID',
                    blocks = 'allocated block count',
                },
            },
            {
                fixture = 'constants.lua',
                type_name = 'fio.constants',
                fields = {
                    seek = 'Constants for the `whence`',
                    mode = 'Constants for file modes',
                    flag = 'Constants for the `fio.open()`',
                },
            },
        },
    },
    {
        name = 'errno',
        source = 'src/lua/errno.lua',
        fixtures = 'test/app-luatest/emmylua/errno',
        type_name = 'errno',
        fields = {
            strerror = 'Return a string, given an error number',
            EAGAIN = 'Resource temporarily unavailable',
            EBADF = 'Bad file descriptor',
            EINVAL = 'Invalid argument',
            ENOENT = 'No such file or directory',
            EXDEV = 'Improper link',
        },
        forbidden_field_docs = {
            EXDEV = {'Return an error number'},
        },
        description_must_contain = {'Linux/glibc'},
        description_forbidden = {'lua://fio'},
        diagnostics = {
            fixture = 'calls.lua',
            forbidden = {'call-non-callable'},
        },
        objects = {
            {
                fixture = 'call_noarg.lua',
                type_name = 'integer',
                fields = {},
            },
            {
                fixture = 'call_arg.lua',
                type_name = 'integer',
                fields = {},
            },
        },
        signatures = {
            {
                fixture = 'sig_strerror.lua',
                expect = 'errno: integer?',
            },
        },
    },
    {
        name = 'fiber',
        source = 'src/lua/fiber.lua',
        fixtures = 'test/app-luatest/emmylua/fiber',
        type_name = 'fiber',
        fields = {
            create = 'Create and start a fiber',
            new = 'Create a fiber but do not start it',
            sleep = 'sleep for the specified number of seconds',
            yield = 'Yield control to the scheduler',
            status = 'Return the status of the current fiber',
            info = 'Return information about all fibers',
            name = 'Get or set a name',
            top = 'Show all alive fibers',
            kill = 'Cancel a fiber',
            time = 'Get the current system time',
            clock = 'Get the monotonic time in seconds',
            channel = 'Create a channel',
            cond = 'Create a conditional variable',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'fiber_object',
                fields = {
                    id = "Get a fiber's ID",
                    name = 'Get or set a name',
                    status = "Get a fiber's status",
                    cancel = 'Send a cancellation request',
                    set_max_slice = 'Set max',
                    storage = 'Local storage within the fiber',
                    set_joinable = 'Make joinable',
                    join = 'Join a fiber',
                },
            },
            {
                fixture = 'channel.lua',
                type_name = 'fiber.channel',
                fields = {
                    put = 'Send a message',
                    get = 'Fetch and remove a message',
                    close = 'Close the channel',
                    is_empty = 'Check whether the channel is empty',
                    count = 'Find out how many messages',
                    is_full = 'Check if a channel is full',
                    is_closed = 'Check if a channel is closed',
                },
            },
            {
                fixture = 'cond.lua',
                type_name = 'fiber.cond',
                fields = {
                    wait = 'Wait for a signal',
                    signal = 'Wake up a single fiber',
                    broadcast = 'Wake up all fibers',
                },
            },
            {
                fixture = 'info.lua',
                type_name = 'fiber.info',
                fields = {
                    csw = 'Context switch count',
                    memory = 'memory occupied by the fiber',
                    time = 'duplicates the "time" entry',
                    name = 'name of the fiber',
                    fid = 'id of the fiber',
                    backtrace = "fiber's stack trace",
                },
            },
            {
                fixture = 'top.lua',
                type_name = 'fiber.top',
                fields = {
                    instant = 'the share of',
                    average = 'exponential moving average',
                    time = 'estimates how much CPU',
                },
            },
            {
                fixture = 'slice.lua',
                type_name = 'fiber.slice',
                fields = {
                    warn = 'A warning slice in seconds',
                    err = 'An error slice in seconds',
                },
            },
        },
    },
    {
        name = 'net_box',
        source = 'src/box/lua/net_box.lua',
        source_name = 'net/box',
        fixtures = 'test/app-luatest/emmylua/net_box',
        type_name = 'net.box',
        fields = {
            connect = 'Create a connection to a remote instance',
            new = 'Create a connection (compatibility alias)',
            from_fd = 'Create a connection from a file descriptor',
            timeout = 'a default connection timeout',
            self = 'the connection object for the local Tarantool server',
        },
        objects = {
            {
                fixture = 'conn.lua',
                type_name = 'net.box.conn',
                fields = {
                    host = 'the remote host',
                    port = 'the remote port',
                    state = 'the current connection state',
                    error = 'the error message',
                    protocol = 'the IPROTO protocol version',
                    schema_version = 'the remote schema version',
                    peer_uuid = "the peer's UUID",
                },
            },
            {
                fixture = 'space.lua',
                type_name = 'net.box.space',
                fields = {
                    id = 'the space id',
                    name = 'the space name',
                    engine = 'the storage engine of the space',
                    field_count = 'the number of fields in the space',
                    enabled = 'whether the space is enabled',
                    temporary = 'whether the space is temporary',
                    is_sync = 'whether the space is synchronous',
                    index = 'the space indexes',
                    connection = 'the connection the space belongs to',
                },
            },
            {
                fixture = 'index.lua',
                type_name = 'net.box.index',
                fields = {
                    space = 'the space the index belongs to',
                    id = 'the index id',
                    name = 'the index name',
                    type = 'the index type',
                    parts = 'the index parts',
                    unique = 'whether the index is unique',
                },
            },
            {
                fixture = 'stream.lua',
                type_name = 'net.box.stream',
                fields = {
                    space = 'the stream spaces',
                },
            },
            {
                fixture = 'watcher.lua',
                type_name = 'net.box.watcher',
                fields = {
                    unregister = 'unregister the watcher',
                },
            },
            {
                fixture = 'future.lua',
                type_name = 'net.box.future',
                fields = {
                    is_ready = 'is_ready',
                    result = 'result',
                    wait_result = 'wait_result',
                    discard = 'discard',
                    pairs = 'pairs',
                },
            },
            {
                fixture = 'self.lua',
                type_name = 'net.box.self',
                fields = {
                    ping = 'ping',
                    reload_schema = 'reload_schema',
                    close = 'close',
                    timeout = 'timeout',
                    wait_connected = 'wait_connected',
                    is_connected = 'is_connected',
                    call = 'call',
                    eval = 'eval',
                },
            },
            {
                fixture = 'connect_options.lua',
                type_name = 'net.box.connect_options',
                fields = {
                    user = 'a username used to connect',
                    password = "a user's password",
                    wait_connected = 'a connection timeout',
                    reconnect_after = 'a number of seconds to wait',
                    connect_timeout = 'a number of seconds to wait',
                    fetch_schema = 'whether to fetch schema changes',
                },
            },
            {
                fixture = 'request_options.lua',
                type_name = 'net.box.request_options',
                fields = {
                    is_async = 'whether the request is asynchronous',
                    iterator = 'iterator',
                    limit = 'limit',
                    offset = 'offset',
                    on_push = 'callback for each inbound message',
                },
            },
            {
                fixture = 'call_options.lua',
                type_name = 'net.box.call_options',
                fields = {
                    is_async = 'whether the request is asynchronous',
                    on_push = 'callback for each inbound message',
                },
            },
        },
        signatures = {{
            fixture = 'sig_select_async.lua',
            expect = 'net.box.future',
        }},
    },
    {
        name = 'experimental/connpool',
        source = 'src/box/lua/connpool.lua',
        fixtures = 'test/app-luatest/emmylua/connpool',
        fields = {
            connect = 'Create a connection',
            filter = 'Get names of instances',
            call = 'Execute the specified function',
            set_idle_timeout = 'Set the default time',
        },
        objects = {
            {
                fixture = 'connect_options.lua',
                type_name = 'experimental.connpool.connect_options',
                fields = {
                    connect_timeout = 'a connection timeout',
                    wait_connected = 'whether to block',
                    fetch_schema = 'whether to fetch schema',
                },
            },
            {
                fixture = 'filter_options.lua',
                type_name = 'experimental.connpool.filter_options',
                fields = {
                    groups = 'names of groups',
                    replicasets = 'names of replica sets',
                    instances = 'names of instances',
                    labels = 'labels an instance has',
                    roles = 'roles of an instance',
                    sharding_roles = 'sharding roles',
                    mode = 'a mode that allows filtering',
                    skip_connection_check = 'skip the connection check',
                },
            },
            {
                fixture = 'call_options.lua',
                type_name = 'experimental.connpool.call_options',
                fields = {
                    groups = 'names of groups',
                    replicasets = 'names of replica sets',
                    instances = 'names of instances',
                    labels = 'labels an instance has',
                    roles = 'roles of an instance',
                    sharding_roles = 'sharding roles',
                    prefer_local = 'whether to prefer a local instance',
                    mode = 'a mode that allows filtering',
                    timeout = 'a connection timeout',
                    buffer = 'a buffer used to read a returned value',
                    on_push = 'a push callback',
                    on_push_ctx = 'a push callback argument',
                    is_async = 'whether to wait for the result',
                },
            },
            {
                fixture = 'async_call_options.lua',
                type_name = 'connpool.async_call_options',
                fields = {
                    is_async = 'Return a future',
                },
            },
            {
                fixture = 'buffered_call_options.lua',
                type_name = 'connpool.buffered_call_options',
                fields = {
                    buffer = 'A buffer created by',
                    is_async = 'Omit this option',
                },
            },
            {
                fixture = 'call_async.lua',
                type_name = 'net.box.future',
                fields = {},
            },
            {
                fixture = 'call_buffered.lua',
                type_name = 'integer',
                fields = {},
            },
        },
        signatures = {
            {
                fixture = 'sig_call.lua',
                expect = 'experimental.connpool.call_options',
            },
            {
                fixture = 'sig_call_async.lua',
                expect = 'net.box.future',
            },
            {
                fixture = 'sig_call_buffered.lua',
                expect = 'integer',
            },
        },
    },
    {
        name = 'box',
        source = 'src/box/lua/box_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box',
        extra_sources = {'src/box/lua/error_stub.lua'},
        type_name = 'box',
        fields = {
            NULL = 'A placeholder for a nil value in tables',
            atomic = 'Execute a function, treating it as a transaction',
            backup = 'the `box.backup` submodule',
            begin = 'Begin the transaction',
            broadcast = 'Update a state and notify',
            cfg = 'the `box.cfg` submodule',
            commit = 'End the transaction and save all changes',
            ctl = 'the `box.ctl` submodule',
            error = 'the `box.error` submodule',
            execute = 'Make SQL statements callable from Lua functions',
            func = 'A table of all persistent functions',
            index = 'the `box.index` submodule',
            info = 'the `box.info` submodule',
            iproto = 'the `box.iproto` submodule',
            is_in_txn = 'State whether a transaction is in progress',
            lib = 'the `box.lib` submodule',
            on_commit = 'Define a trigger that will be activated by box.commit',
            on_rollback = 'Define a trigger that will be activated by',
            once = 'Execute a function, provided it has not been executed',
            prepare = 'Prepare an SQL statement',
            read_view = 'the `box.read_view` submodule',
            rollback = 'End the transaction and discard all changes',
            rollback_to_savepoint = 'Do not end the transaction',
            runtime = 'the `box.runtime` submodule',
            savepoint = 'Get a savepoint descriptor',
            schema = 'the `box.schema` submodule',
            sequence = 'A table of all sequences',
            session = 'the `box.session` submodule',
            slab = 'the `box.slab` submodule',
            snapshot = 'Take a snapshot',
            space = 'the `box.space` submodule',
            stat = 'the `box.stat` submodule',
            tuple = 'the `box.tuple` submodule',
            txn_id = 'Return the current transaction identifier',
            txn_isolation_level = 'transaction isolation levels',
            unprepare = 'Unprepare the prepared SQL statement',
            watch = 'Create a local watcher',
            watch_once = 'Get the current key value',
        },
        objects = {
            {
                fixture = 'txn_options.lua',
                type_name = 'box.txn_options',
                fields = {
                    is_sync = 'whether the transaction is synchronous',
                    timeout = 'a timeout in seconds',
                    txn_isolation = 'the transaction isolation level',
                    wait = 'whether to wait for the transaction to finish',
                },
            },
            {
                fixture = 'savepoint.lua',
                type_name = 'box.savepoint',
                fields = {
                    csavepoint = 'the internal savepoint descriptor',
                    txn_id = 'the transaction identifier',
                },
            },
            {
                fixture = 'sequence_namespace.lua',
                type_name = 'box.schema.sequence',
                fields = {
                    create = 'All functions related to sequences',
                },
            },
            {
                fixture = 'sequence_object.lua',
                type_name = 'box.sequence_object',
                fields = {
                    alter = 'change sequence options',
                    current = 'return the last retrieved value',
                    drop = 'drop the sequence',
                    next = 'generate and return the next value',
                    reset = 'reset the sequence state',
                    set = 'set the new previous value',
                },
            },
            {
                fixture = 'watcher.lua',
                type_name = 'box.watcher',
                fields = {
                    unregister = 'Unregister the watcher',
                },
            },
            {
                fixture = 'prepared_table.lua',
                type_name = 'box.prepared_table',
                fields = {
                    execute = 'execute the prepared statement',
                    metadata = 'result set metadata',
                    param_count = 'the number of parameters',
                    params = 'parameter descriptions',
                    stmt_id = 'an identifier generated by a hash',
                    unprepare = 'unprepare the statement',
                },
            },
        },
        diagnostics = {
            fixture = 'diagnostics.lua',
            forbidden = {
                'assign-type-mismatch',
                'call-non-callable',
                'missing-parameter',
                'param-type-mismatch',
                'return-type-mismatch',
                'syntax-error',
                'type-not-found',
                'undefined-field',
                'undefined-global',
            },
        },
        hovers = {
            {
                fixture = 'hovers.lua',
                marker = 'snapshot',
                expect = 'box.snapshot() -> Result: "ok"?',
            },
            {
                fixture = 'hovers.lua',
                marker = 'once',
                expect = 'fun(...: T ...) -> U ...',
            },
            {
                fixture = 'hovers.lua',
                marker = 'watch',
                expect = 'key: (box.system_event|string)',
            },
            {
                fixture = 'hovers.lua',
                marker = 'on_commit',
                expect = 'trigger: fun(iterator: any)',
            },
            {
                fixture = 'hovers.lua',
                marker = 'txn_isolation',
                expect = 'txn_isolation: box.txn_isolation?',
            },
        },
        signatures = {
            {
                fixture = 'sig_watch.lua',
                expect = 'key: (box.system_event|string)',
            },
            {
                fixture = 'sig_on_once.lua',
                expect = 'key: string',
            },
        },
    },
    {
        name = 'box_session',
        source = 'src/box/lua/session.lua',
        fixtures = 'test/app-luatest/emmylua/box_session',
        extra_sources = {'src/box/lua/error_stub.lua'},
        type_name = 'box.session',
        fields = {
            effective_user = 'Return the name of the effective user',
            euid = 'Return the effective user ID',
            exists = 'Check whether the session exists',
            fd = 'Return the file descriptor',
            id = 'Return the unique identifier',
            new = 'Create a new session',
            on_access_denied = "Define a trigger for reacting to user's",
            on_auth = 'Define a trigger for execution during',
            on_connect = 'Define a trigger for execution when a new session',
            on_disconnect = 'Define a trigger for execution after a client',
            peer = 'Return the host address and port',
            push = 'Generate an out-of-band message',
            storage = 'A Lua table that can hold arbitrary',
            su = "Change Tarantool's current user",
            sync = 'Return the value of the `sync`',
            type = 'Return the type of connection',
            uid = 'Return the user ID of the current user',
            user = 'Return the name of the current Tarantool user',
        },
        objects = {
            {
                fixture = 'trigger_options.lua',
                type_name = 'box.session.trigger_options',
                fields = {
                    name = 'the trigger name',
                },
            },
        },
        diagnostics = {
            fixture = 'diagnostics.lua',
            forbidden = {
                'assign-type-mismatch',
                'param-type-mismatch',
                'return-type-mismatch',
                'syntax-error',
                'type-not-found',
                'undefined-field',
                'undefined-global',
            },
        },
        hovers = {
            {
                fixture = 'hovers.lua',
                marker = 'push',
                expect = 'boolean?, box.error_object?',
            },
        },
    },
    {
        name = 'box_read_view',
        source = 'src/box/lua/read_view.lua',
        fixtures = 'test/app-luatest/emmylua/box_read_view',
        type_name = 'box.read_view',
        fields = {
            list = 'Return an array of all active database read views',
            open = 'Create a new read view',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'box.read_view_object',
                fields = {
                    close = 'Close a read view',
                    id = 'a unique numeric identifier',
                    info = 'Get information about a read view',
                    is_system = 'whether the read view is a system one',
                    name = 'the read view name',
                    signature = '`box.info.signature` value',
                    space = 'the database spaces included',
                    status = 'the read view status',
                    timestamp = '`fiber.clock()` value',
                    vclock = '`box.info.vclock` value',
                },
            },

            {
                fixture = 'options.lua',
                type_name = 'box.read_view.options',
                fields = {
                    id = 'the id of the read view to reuse',
                    name = 'a new read view name',
                },
            },
            {
                fixture = 'space.lua',
                type_name = 'box.read_view.space',
                fields = {
                    id = 'the space id',
                    index = 'the space indexes',
                    name = 'the space name',
                },
            },
            {
                fixture = 'index.lua',
                type_name = 'box.read_view.index',
                fields = {
                    id = 'the index id',
                    name = 'the index name',
                    space = 'the space the index belongs to',
                },
            },
            {
                fixture = 'info.lua',
                type_name = 'box.read_view.info',
                fields = {
                    id = 'a unique numeric identifier',
                    is_system = 'whether the read view is a system one',
                    name = 'the read view name',
                    status = 'the read view status',
                },
            },
            {
                fixture = 'select_options.lua',
                type_name = 'box.read_view.select_options',
                fields = {
                    after = 'a position to start from',
                    fetch_pos = 'whether to return the position',
                    iterator = 'an iterator type',
                    limit = 'the maximum number of tuples to return',
                    offset = 'how many tuples to skip',
                },
            },
            {
                fixture = 'info_result.lua',
                type_name = 'box.read_view.info',
                fields = {
                    id = 'a unique numeric identifier',
                    name = 'the read view name',
                },
            },
},
    },
    {
        name = 'box_backup',
        source = 'src/box/lua/backup.lua',
        fixtures = 'test/app-luatest/emmylua/box_backup',
        type_name = 'box.backup',
        fields = {
            info = 'Get backup information',
            recovery_point = 'Backup recovery points',
            start = 'Start a backup',
            stop = 'Stop a backup',
        },
        objects = {
            {
                fixture = 'info.lua',
                type_name = 'box.backup.info',
                fields = {
                    expires_at = 'the time when the backup expires',
                    files = 'the names of snapshot',
                    prev_vclock = 'the previous vclock',
                    recovery_points = 'the recovery points',
                    type = 'the backup type',
                    vclock = 'the vclock of the backup',
                },
            },
            {
                fixture = 'recovery_point.lua',
                type_name = 'box.backup.recovery_point',
                fields = {
                    create = 'Create a recovery point',
                },
            },
            {
                fixture = 'recovery_point_object.lua',
                type_name = 'box.backup.recovery_point_object',
                fields = {
                    label = 'the label of the recovery point',
                    lsn = 'the lsn of the recovery point',
                    replica_id = 'the id of the replica',
                    timestamp = 'the creation time',
                },
            },
        },
    },
    {
        name = 'box_ctl',
        source = 'src/box/lua/ctl_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_ctl',
        type_name = 'box.ctl',
        fields = {
            demote = 'Revoke the leader role',
            is_recovery_finished = 'Check if recovery has finished',
            make_bootstrap_leader = 'Make the instance a bootstrap leader',
            on_election = 'Create a trigger executed when the election state',
            on_recovery_state = 'Create a trigger executed on different stages',
            on_schema_init = 'Create a schema_init trigger',
            on_shutdown = 'Create a shutdown trigger',
            promote = 'Wait, then choose replication leader',
            set_on_shutdown_timeout = 'Set a timeout in seconds',
            wait_ro = 'Wait until `box.info.ro` is true',
            wait_rw = 'Wait until `box.info.ro` is false',
        },
        objects = {},
    },
    {
        name = 'box_error',
        source = 'src/box/lua/error_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_error',
        type_name = 'box.error',
        fields = {
            clear = 'Clear the errors',
            is = 'Verify whether the argument is an error cdata object',
            last = 'Get the last raised error',
            new = 'Create an error but do not raise it',
            set = 'Set the specified error',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'box.error_object',
                fields = {
                    code = 'the error code',
                    errno = 'a C standard error number',
                    leader_id = 'the replica set leader id',
                    leader_uuid = 'the replica set leader UUID',
                    message = 'the error message',
                    name = 'the error name',
                    prev = 'the previous error',
                    queue_owner_id = 'the synchronous queue owner id',
                    queue_owner_uuid = 'the synchronous queue owner UUID',
                    raise = 'Raise the current error',
                    reason = 'the `box.info.ro_reason` value',
                    set_prev = 'Set the previous error',
                    state = 'the election state',
                    term = 'the election term',
                    trace = 'the error trace',
                    type = 'the error type',
                    unpack = 'Get error details',
                },
            },
        },
    },
    {
        name = 'box_index',
        source = 'src/box/lua/index_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_index',
        type_name = 'box.index',
        fields = {
            ALL = 'the all iterator',
            BITS_ALL_NOT_SET = 'the bits-all-not-set iterator',
            BITS_ALL_SET = 'the bits-all-set iterator',
            BITS_ANY_SET = 'the bits-any-set iterator',
            EQ = 'the equality iterator',
            GE = 'the greater-than-or-equal iterator',
            GT = 'the greater-than iterator',
            LE = 'the less-than-or-equal iterator',
            LT = 'the less-than iterator',
            NEIGHBOR = 'the neighbor iterator',
            REQ = 'the reverse equality iterator',
            alter = 'Alter the index',
            bsize = 'Get the byte size',
            compact = 'Remove unused index space',
            count = 'Count tuples',
            delete = 'Delete a tuple',
            drop = 'Drop the index',
            get = 'Select a tuple',
            max = 'Find the maximum value',
            min = 'Find the minimum value',
            pairs = 'Create an iterator',
            parts = 'the index parts',
            random = 'Find a random value',
            rename = 'Rename the index',
            select = 'Select tuples',
            stat = 'Get statistics',
            tuple_pos = 'Get the tuple position',
            type = 'the index type',
            unique = 'whether the index is unique',
            update = 'Update a tuple',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'box.index_object',
                fields = {
                    alter = 'Alter the index',
                    bsize = 'Get the byte size',
                    compact = 'Remove unused index space',
                    count = 'Count tuples',
                    delete = 'Delete a tuple',
                    drop = 'Drop the index',
                    get = 'Select a tuple',
                    max = 'Find the maximum value',
                    min = 'Find the minimum value',
                    pairs = 'Create an iterator',
                    parts = 'the index parts',
                    random = 'Find a random value',
                    rename = 'Rename the index',
                    select = 'Select tuples',
                    stat = 'Get statistics',
                    tuple_pos = 'Get the tuple position',
                    type = 'the index type',
                    unique = 'whether the index is unique',
                    update = 'Update a tuple',
                },
            },
        },
        diagnostics = {
            fixture = 'diagnostics.lua',
            forbidden = {
                'syntax-error',
                'type-not-found',
                'undefined-field',
                'undefined-global',
            },
        },
    },
    {
        name = 'box_info',
        source = 'src/box/lua/info_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_info',
        type_name = 'box.info',
        fields = {
            cluster = 'cluster information',
            config = 'the instance configuration state',
            election = 'the leader election state',
            gc = 'garbage collector information',
            hostname = 'the hostname of the machine',
            id = 'the numeric identifier of the instance',
            listen = 'the address the instance is bound to',
            lsn = 'the latest WAL LSN',
            memory = 'memory usage information',
            name = 'the instance name',
            package = 'the package name',
            pid = 'the process ID',
            replicaset = 'information about the replica set',
            replication = 'replication statistics for all instances',
            replication_anon = 'anonymous replicas',
            ro = 'whether the instance is read-only',
            ro_reason = 'the reason why the instance is read-only',
            schema_version = 'the database schema version',
            signature = 'the sum of LSN values',
            sql = 'information about the SQL prepared statement cache',
            status = 'the current instance state',
            synchro = 'the synchronous replication state',
            uptime = 'seconds since the instance started',
            uuid = 'the instance UUID',
            vclock = 'the vclock values',
            version = 'the Tarantool version',
            vinyl = 'deprecated runtime statistics for vinyl',
        },
        objects = {
            {
                fixture = 'cluster.lua',
                type_name = 'box.info.cluster',
                fields = {
                    name = 'the cluster name',
                },
            },
            {
                fixture = 'election.lua',
                type_name = 'box.info.election',
                fields = {
                    leader = 'the leader node ID',
                    leader_idle = 'seconds since the last interaction',
                    leader_name = 'the leader name',
                    state = 'the election state',
                    term = 'the election term',
                    vote = 'the ID of the node',
                },
            },
            {
                fixture = 'replication.lua',
                type_name = 'box.info.replication',
                fields = {
                    downstream = 'downstream statistics',
                    id = 'the instance ID',
                    lsn = 'the latest WAL LSN',
                    name = 'the instance name',
                    upstream = 'upstream statistics',
                    uuid = 'the instance UUID',
                },
            },
            {
                fixture = 'synchro.lua',
                type_name = 'box.info.synchro',
                fields = {
                    queue = 'the synchronous queue state',
                    quorum = 'the synchronous replication quorum',
                },
            },

            {
                fixture = 'memory.lua',
                type_name = 'box.info.memory',
                fields = {
                    cache = 'memory used for caches',
                    data = 'memory used for data',
                    index = 'memory used for indexes',
                },
            },
            {
                fixture = 'gc.lua',
                type_name = 'box.info.gc',
                fields = {
                    consumers = 'garbage collector consumers',
                },
            },
            {
                fixture = 'config.lua',
                type_name = 'box.info.config',
                fields = {
                    alerts = 'configuration alerts',
                    hierarchy = 'the group, replicaset and instance names',
                    meta = 'the configuration metadata',
                    status = 'the configuration status',
                },
            },
            {
                fixture = 'replicaset.lua',
                type_name = 'box.info.replicaset',
                fields = {
                    name = 'the replica set name',
                    uuid = 'the replica set UUID',
                },
            },
            {
                fixture = 'replication_upstream.lua',
                type_name = 'box.info.replication.upstream',
                fields = {
                    idle = 'seconds since the last event was received',
                    lag = 'the replication lag',
                    peer = 'the upstream instance URI',
                    status = 'the replication status',
                },
            },
            {
                fixture = 'replication_downstream.lua',
                type_name = 'box.info.replication.downstream',
                fields = {
                    idle = 'seconds since the last event was sent',
                    lag = 'the replication lag',
                    status = 'the replication status',
                    vclock = 'the downstream vclock',
                },
            },
            {
                fixture = 'replication_anon.lua',
                type_name = 'box.info.replication_anon',
                fields = {
                    count = 'the number of anonymous replicas',
                },
            },
            {
                fixture = 'synchro_queue.lua',
                type_name = 'box.info.synchro.queue',
                fields = {
                    age = 'the queue age',
                    busy = 'whether the queue is busy',
                    confirm_lag = 'the confirmation lag',
                    len = 'the queue length',
                    owner = 'the queue owner ID',
                    term = 'the queue term',
                },
            },
},
    },
    {
        name = 'box_iproto',
        source = 'src/box/lua/iproto_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_iproto',
        type_name = 'box.iproto',
        fields = {
            ballot_key = 'keys from IPROTO_BALLOT',
            feature = 'protocol features and their codes',
            flag = 'flags from the IPROTO_FLAGS key',
            key = 'request keys',
            metadata_key = 'keys nested in the IPROTO_METADATA key',
            override = 'set a new IPROTO request handler callback',
            protocol_features = 'the set of supported IPROTO protocol features',
            protocol_version = 'the current IPROTO protocol version',
            raft_key = 'keys from IPROTO_RAFT_ requests',
            send = "send an IPROTO packet over the session's socket",
            type = 'request types',
        },
        objects = {},
    },
    {
        name = 'box_schema',
        source = 'src/box/lua/box_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_schema',
        type_name = 'box.schema',
        fields = {
            create_space = 'Create a space',
            downgrade = 'Downgrade a database',
            downgrade_issues = 'List downgrade issues',
            downgrade_versions = 'List available downgrade versions',
            func = 'the `box.schema.func` namespace',
            role = 'the `box.schema.role` namespace',
            sequence = 'the `box.schema.sequence` namespace',
            space = 'the `box.schema.space` namespace',
            upgrade = 'Upgrade a database',
            user = 'the `box.schema.user` namespace',
        },
        objects = {
            {
                fixture = 'space.lua',
                type_name = 'box.schema.space',
                fields = {
                    create = 'Create a space',
                },
            },
            {
                fixture = 'user.lua',
                type_name = 'box.schema.user',
                fields = {
                    create = 'Create a user',
                    disable = 'Revoke usage and session permissions',
                    drop = 'Drop a user',
                    enable = 'Grant usage and session permissions',
                    exists = 'Check if a user exists',
                    grant = 'Grant privileges',
                    info = 'Get user privileges',
                    passwd = 'Set a user password',
                    password = 'Get a password hash',
                    revoke = 'Revoke privileges',
                },
            },
            {
                fixture = 'role.lua',
                type_name = 'box.schema.role',
                fields = {
                    create = 'Create a role',
                    drop = 'Drop a role',
                    exists = 'Check if a role exists',
                    grant = 'Grant privileges',
                    info = 'Get role privileges',
                    revoke = 'Revoke privileges',
                },
            },
            {
                fixture = 'func.lua',
                type_name = 'box.schema.func',
                fields = {
                    create = 'Create a function tuple',
                    drop = 'Drop a function tuple',
                    exists = 'Check if a function tuple exists',
                    reload = 'Reload a C module',
                },
            },

            {
                fixture = 'sequence_create_options.lua',
                type_name = 'box.schema.sequence.create_options',
                fields = {
                    cache = 'the CACHE value',
                    cycle = 'the CYCLE value',
                    max = 'the MAXIMUM value',
                    min = 'the MINIMUM value',
                    start = 'the STARTS WITH value',
                    step = 'the INCREMENT BY value',
                },
            },
            },
    },
    {
        name = 'box_slab',
        source = 'src/box/lua/slab_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_slab',
        type_name = 'box.slab',
        fields = {
            info = 'Show an aggregated memory usage report',
            stats = 'Show a detailed memory usage report',
        },
        objects = {
            {
                fixture = 'info.lua',
                type_name = 'box.slab.info',
                fields = {
                    arena_size = 'memory allocated for tuples and indexes',
                    arena_used = 'memory used for tuples and indexes',
                    arena_used_ratio = 'arena_used / arena_size',
                    items_size = 'memory allocated only for tuples',
                    items_used = 'memory used only for tuples',
                    items_used_ratio = 'items_used / items_size',
                    quota_size = 'memory limit for the slab allocator',
                    quota_used = 'memory used by the slab allocator',
                    quota_used_ratio = 'quota_used / quota_size',
                },
            },
            {
                fixture = 'stats.lua',
                type_name = 'box.slab.stats',
                fields = {
                    item_count = 'the number of stored items',
                    item_size = 'the size of each data item',
                    mem_free = 'allocated but currently unused memory',
                    mem_used = 'memory used for tuples and indexes',
                    slab_count = 'the number of allocated slabs',
                    slab_size = 'the size of each allocated slab',
                },
            },
        },
    },
    {
        name = 'box_runtime',
        source = 'src/box/lua/slab_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_runtime',
        type_name = 'box.runtime',
        fields = {
            info = 'Show a memory usage report for the Lua runtime',
        },
        objects = {
            {
                fixture = 'info.lua',
                type_name = 'box.runtime.info',
                fields = {
                    lua = 'the size of the Lua heap',
                    maxalloc = 'the maximum size of the runtime memory',
                    used = 'the number of bytes used by the runtime memory',
                },
            },
        },
    },
    {
        name = 'box_space',
        source = 'src/box/lua/space_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_space',
        type_name = 'box.space',
        fields = {
            _ck_constraint = 'list of check constraints',
            _cluster = 'list of replica sets',
            _collation = 'list of collations',
            _func = 'list of function tuples',
            _index = 'list of indexes',
            _priv = 'list of privileges',
            _schema = 'list of schemas',
            _sequence = 'list of sequences',
            _sequence_data = 'sequence data',
            _session_settings = 'session settings',
            _space = 'list of spaces',
            _space_sequence = 'space-sequence links',
            _user = 'list of users',
            _vcollation = 'accessible collations',
            _vindex = 'list of accessible indexes',
            _vpriv = 'list of accessible privileges',
            _vspace = 'list of accessible spaces',
            _vspace_sequence = 'accessible space-sequence links',
            _vuser = 'list of accessible users',
            alter = 'Alter the space',
            auto_increment = 'Generate a key',
            before_replace = 'Create a before_replace trigger',
            bsize = 'Get the count of bytes',
            count = 'Count tuples',
            create_check_constraint = 'Create a check constraint',
            create_index = 'Create an index',
            delete = 'Delete a tuple',
            drop = 'Destroy the space',
            enabled = 'whether the space is enabled',
            field_count = 'the required number of fields',
            format = 'Declare the format',
            frommap = 'Convert a map',
            get = 'Select a tuple',
            id = 'the numeric identifier of the space',
            index = 'the space indexes',
            insert = 'Insert a tuple',
            len = 'Get the count of tuples',
            name = 'the space name',
            on_replace = 'Create a replace trigger',
            pairs = 'Prepare for iterating',
            put = 'Insert or replace a tuple',
            rename = 'Rename the space',
            replace = 'Insert or replace a tuple',
            run_triggers = 'Enable or disable triggers',
            select = 'Select tuples',
            stat = 'Get memory usage statistics',
            system_views = 'system views',
            truncate = 'Delete all tuples',
            update = 'Update a tuple',
            upgrade = 'Upgrade the space format and tuples',
            upsert = 'Upsert a tuple',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'box.space_object',
                fields = {
                    alter = 'Alter the space',
                    auto_increment = 'Generate a key',
                    before_replace = 'Create a before_replace trigger',
                    bsize = 'Get the count of bytes',
                    count = 'Count tuples',
                    create_check_constraint = 'Create a check constraint',
                    create_index = 'Create an index',
                    delete = 'Delete a tuple',
                    drop = 'Destroy the space',
                    enabled = 'whether the space is enabled',
                    field_count = 'the required number of fields',
                    format = 'Declare the format',
                    frommap = 'Convert a map',
                    get = 'Select a tuple',
                    id = 'the numeric identifier of the space',
                    index = 'the space indexes',
                    insert = 'Insert a tuple',
                    len = 'Get the count of tuples',
                    name = 'the space name',
                    on_replace = 'Create a replace trigger',
                    pairs = 'Prepare for iterating',
                    put = 'Insert or replace a tuple',
                    rename = 'Rename the space',
                    replace = 'Insert or replace a tuple',
                    run_triggers = 'Enable or disable triggers',
                    select = 'Select tuples',
                    stat = 'Get memory usage statistics',
                    truncate = 'Delete all tuples',
                    update = 'Update a tuple',
                    upgrade = 'Upgrade the space format and tuples',
                    upsert = 'Upsert a tuple',
                },
            },
        },
        diagnostics = {
            fixture = 'diagnostics.lua',
            forbidden = {
                'syntax-error',
                'type-not-found',
                'undefined-field',
                'undefined-global',
            },
        },
    },
    {
        name = 'box_stat',
        source = 'src/box/lua/stat_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_stat',
        type_name = 'box.stat',
        fields = {
            memtx = 'memtx storage engine activity',
            net = 'network activity',
            reset = 'Reset request, network and storage engine statistics',
            vinyl = 'vinyl storage engine activity',
        },
        objects = {
            {
                fixture = 'net.lua',
                type_name = 'box.stat.net',
                fields = {
                    thread = 'network statistics per thread',
                },
            },
            {
                fixture = 'memtx.lua',
                type_name = 'box.stat.memtx',
                fields = {
                    tx = 'statistics of the memtx transactional manager',
                },
            },
            {
                fixture = 'request.lua',
                type_name = 'box.stat.request',
                fields = {
                    rps = 'the average number of requests per second',
                    total = 'the total number of requests since startup',
                },
            },

            {
                fixture = 'net_thread.lua',
                type_name = 'box.stat.net.thread',
                fields = {},
            },
            {
                fixture = 'vinyl.lua',
                type_name = 'box.stat.vinyl',
                fields = {},
            },
},
    },
    {
        name = 'box_tuple',
        source = 'src/box/lua/tuple_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_tuple',
        type_name = 'box.tuple',
        fields = {
            bsize = 'Get the count of bytes',
            find = 'Find a field',
            findall = 'Find all matching fields',
            format = 'Get the tuple format',
            info = 'Get tuple memory usage',
            is = 'Check whether an object is a tuple',
            new = 'Create a tuple',
            next = 'Get the next field value',
            pairs = 'Prepare for iterating',
            tomap = 'Get fields along with key-value pairs',
            totable = 'Get fields as a table',
            transform = 'Remove and replace fields',
            unpack = 'Get tuple fields',
            update = 'Update a tuple',
            upsert = 'Update a tuple ignoring errors',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'box.tuple_object',
                fields = {
                    bsize = 'Get the count of bytes',
                    find = 'Find a field',
                    findall = 'Find all matching fields',
                    format = 'Get the tuple format',
                    info = 'Get tuple memory usage',
                    next = 'Get the next field value',
                    pairs = 'Prepare for iterating',
                    tomap = 'Get fields along with key-value pairs',
                    totable = 'Get fields as a table',
                    transform = 'Remove and replace fields',
                    unpack = 'Get tuple fields',
                    update = 'Update a tuple',
                    upsert = 'Update a tuple ignoring errors',
                },
            },
        },
        diagnostics = {
            fixture = 'diagnostics.lua',
            forbidden = {
                'syntax-error',
                'type-not-found',
                'undefined-field',
                'undefined-global',
            },
        },
    },
    {
        name = 'box_cfg',
        source = 'src/box/lua/cfg_stub.lua',
        fixtures = 'test/app-luatest/emmylua/box_cfg',
        type_name = 'box.cfg',
        fields = {
            bootstrap_leader = 'A bootstrap leader for a replica set',
            cluster_name = 'the name of a cluster',
            custom_proc_title = 'Add the given string to the server',
            instance_name = 'Specify the instance name',
            instance_uuid = 'For replication administration purposes',
            io_collect_interval = 'The instance will sleep for',
            listen = 'The read/write data port number',
            log_level = 'Specify the level of detail the log has',
            log_nonblock = 'If log_nonblock equals',
            memtx_memory = 'How much memory Tarantool allocates to store',
            pid_file = 'Store the process id in this file',
            read_only = 'Say box.cfg{read_only=true...}',
            replicaset_name = 'Specify the name of a replica set',
            replicaset_uuid = 'each replica set is identified',
            replication = 'If replication is not an empty string',
            replication_connect_quorum = 'Deprecated since 2.11.0',
            snap_io_rate_limit = 'Reduce the throttling effect',
            username = 'UNIX user name to switch to after start',
            vinyl_memory = 'The maximum number of in-memory bytes',
            wal_ext = 'Allows you to add auxiliary information',
            work_dir = 'A directory where database working files will be',
},
        objects = {},
    },
    {
        name = 'key_def',
        source = 'src/box/lua/key_def.lua',
        fixtures = 'test/app-luatest/emmylua/key_def',
        type_name = 'key_def',
        fields = {
            new = 'Create a new key_def',
        },
        objects = {
            {
                fixture = 'object.lua',
                type_name = 'key_def_object',
                fields = {
                    extract_key = 'Return a tuple containing only the fields',
                    compare = 'Compare the key fields',
                    totable = 'Return a table containing the fields',
                },
            },
            {
                fixture = 'part.lua',
                type_name = 'key_def.part',
                fields = {
                    fieldno = 'Required unless `field` is used',
                    type = 'The field type. Required',
                    scale = 'Required for `decimal32`',
                    collation = 'The collation name',
                    collation_id = 'The collation ID',
                },
            },
        },
    },
}

local function normalize(value)
    return (value:gsub('%s+', ' '))
end

local function hover_text(result)
    local contents = result and result.contents
    if type(contents) == 'table' then
        contents = contents.value
    end
    if type(contents) == 'string' then
        return contents
    end
    return ''
end

local function documentation_text(result)
    local documentation = result and result.documentation
    if type(documentation) == 'table' then
        documentation = documentation.value
    end
    if type(documentation) == 'string' then
        return documentation
    end
    return ''
end

local function has_any_label(items, fields)
    if type(items) ~= 'table' then
        return false
    end
    for _, item in ipairs(items) do
        if fields[item.label] ~= nil then
            return true
        end
    end
    return false
end

local function has_type_or_fields(value, type_name, fields)
    if type_name ~= nil and value:find(type_name, 1, true) ~= nil then
        return true
    end
    for field in pairs(fields) do
        if value:find(field, 1, true) ~= nil then
            return true
        end
    end
    return false
end

local function copy_fixtures(workspace, spec)
    local dir = fio.pathjoin(root, spec.fixtures)
    local names = assert(fio.listdir(dir))
    for _, name in ipairs(names) do
        local path = fio.pathjoin(dir, name)
        if fio.path.is_file(path) then
            emmylua.copy_file(path, fio.pathjoin(workspace, name))
        end
    end
    emmylua.copy_file(
        fio.pathjoin(root, 'test/app-luatest/emmylua/.emmyrc.json'),
        fio.pathjoin(workspace, '.emmyrc.json'))
end

local function copy_extra_sources(workspace, spec)
    for _, source in ipairs(spec.extra_sources or {}) do
        local target = fio.pathjoin(workspace, fio.basename(source))
        emmylua.copy_file(fio.pathjoin(root, source), target)
    end
end

local function open_fixture(client, workspace, name)
    local path = fio.pathjoin(workspace, name)
    local text = emmylua.read_file(path)
    client:did_open(path, text)
    return path, text
end

local function assert_fields(client, items, fields, context, forbidden_docs)
    local by_label = {}
    for _, item in ipairs(items) do
        if by_label[item.label] == nil then
            by_label[item.label] = item
        end
    end

    for field, phrase in pairs(fields) do
        local item = by_label[field]
        t.assert(item ~= nil,
            ('%s: completion has no %s'):format(context, field))
        local resolved = client:request('completionItem/resolve', item)
        local documentation = normalize(documentation_text(resolved))
        t.assert(documentation:lower():find(phrase:lower(), 1, true) ~= nil,
            ('%s: %s has no description'):format(context, field))
        if forbidden_docs ~= nil and forbidden_docs[field] ~= nil then
            for _, forbidden in ipairs(forbidden_docs[field]) do
                t.assert_not_str_contains(documentation, forbidden, false,
                    ('%s: %s description contains %q'):format(
                        context, field, forbidden))
            end
        end
    end
end

local function assert_diagnostics(client, spec, workspace)
    local path = open_fixture(client, workspace, spec.diagnostics.fixture)
    local uri = emmylua.file_uri(path)
    local diagnostics = client:wait_diagnostics(uri, 10)
    for _, diagnostic in ipairs(diagnostics) do
        local code = tostring(diagnostic.code or '')
        local message = normalize(diagnostic.message or '')
        for _, forbidden in ipairs(spec.diagnostics.forbidden) do
            t.assert(not code:find(forbidden, 1, true) and
                     not message:find(forbidden, 1, true),
                ('%s: unexpected %s diagnostic: %s'):format(
                    spec.name, forbidden, message))
        end
    end
end

local function assert_forbidden_fields(items, names, context)
    local labels = {}
    for _, item in ipairs(items) do
        labels[item.label] = true
    end

    for _, name in ipairs(names) do
        t.assert(labels[name] == nil,
            ('%s: completion has %s'):format(context, name))
    end
end

local function signature_labels(result)
    local labels = {}
    if type(result) == 'table' and type(result.signatures) == 'table' then
        for _, signature in ipairs(result.signatures) do
            if type(signature.label) == 'string' then
                table.insert(labels, signature.label)
            end
        end
    end
    return labels
end

local function assert_signature(client, signature, workspace, context)
    local path, text = open_fixture(client, workspace, signature.fixture)
    local result = client:request('textDocument/signatureHelp', {
        textDocument = {uri = emmylua.file_uri(path)},
        position = emmylua.marker_position(text, 'call'),
    }, 30)
    local labels = signature_labels(result)
    for _, label in ipairs(labels) do
        if label:find(signature.expect, 1, true) ~= nil then
            return
        end
    end
    t.assert(false, ('%s: call signature has no %s: %s'):format(
        context, signature.expect, table.concat(labels, ', ')))
end

local function assert_hover(client, hover, workspace, context)
    local path, text = open_fixture(client, workspace, hover.fixture)
    local result = client:request('textDocument/hover', {
        textDocument = {uri = emmylua.file_uri(path)},
        position = emmylua.marker_position(
            text, hover.marker, hover.delta or -1),
    }, 30)
    local value = normalize(hover_text(result))
    t.assert(value:find(hover.expect, 1, true) ~= nil,
        ('%s: hover %s has no %s: %s'):format(
            context, hover.marker, hover.expect, value))
end

local function check_object(client, workspace, object)
    local object_path, object_text =
        open_fixture(client, workspace, object.fixture)
    local object_uri = emmylua.file_uri(object_path)

    local object_hover = client:request_until(
        'textDocument/hover', {
            textDocument = {uri = object_uri},
            position = emmylua.marker_position(
                object_text, 'object', -1),
        }, function(result)
            local value = hover_text(result)
            if value == '' or value == 'any' then
                return false
            end
            return has_type_or_fields(
                value, object.type_name, object.fields)
        end, 30)
    local object_type = normalize(hover_text(object_hover))
    t.assert(has_type_or_fields(
        object_type, object.type_name, object.fields),
        ('%s: object type is not inferred: %s'):format(
            object.type_name, object_type))
    for _, forbidden in ipairs(object.forbidden_types or {}) do
        -- Only the inferred type in the header is checked, not the
        -- field list in the hover body.
        local header = object_type:match('^([^{]*)') or object_type
        t.assert(not header:find(forbidden, 1, true),
            ('%s: object type contains %s: %s'):format(
                object.type_name, forbidden, header))
    end
    if object.non_nullable then
        -- The hover appends the class fields in braces after the
        -- type. A nullable field there (for example
        -- `_errno: integer?`) does not make the variable nullable,
        -- so only the type itself is checked.
        local type_text = object_type:match('^(.-)%s*{') or
            object_type
        t.assert_not_str_contains(type_text, '?', false,
            ('%s: object type is nullable: %s'):format(
                object.type_name, object_type))
        t.assert_not_str_contains(type_text, '|nil', false,
            ('%s: object type is nullable: %s'):format(
                object.type_name, object_type))
        t.assert_not_str_contains(type_text, '| nil', false,
            ('%s: object type is nullable: %s'):format(
                object.type_name, object_type))
    end
    if object.description ~= nil then
        t.assert(
            object_type:find(object.description, 1, true) ~= nil,
            ('%s: hover has no description %q: %s'):format(
                object.type_name, object.description,
                object_type))
    end

    local object_items = nil
    if next(object.fields) ~= nil then
        object_items = client:request_until(
            'textDocument/completion', {
                textDocument = {uri = object_uri},
                position = emmylua.marker_position(
                    object_text, 'object_fields'),
            }, function(result)
                return has_any_label(result, object.fields)
            end, 30)
        assert_fields(client, object_items, object.fields,
            object.type_name)
    end
    if object.forbidden_fields ~= nil then
        if object_items == nil then
            -- The object may have no members of its own: the
            -- conversion hooks (such as `__tostring`) belong to
            -- the metatable and are not exposed as fields. The
            -- hover check above has already warmed up the
            -- analysis, so a single request is enough here.
            object_items = client:request(
                'textDocument/completion', {
                    textDocument = {uri = object_uri},
                    position = emmylua.marker_position(
                        object_text, 'object_fields'),
                }, 30)
            if type(object_items) ~= 'table' then
                object_items = {}
            end
        end
        assert_forbidden_fields(object_items,
            object.forbidden_fields, object.type_name)
    end
end

local function check_module(client, workspace, spec)
    local module_path, module_text =
        open_fixture(client, workspace, 'module.lua')
    local module_uri = emmylua.file_uri(module_path)

    local hover = client:request_until('textDocument/hover', {
        textDocument = {uri = module_uri},
        position = emmylua.marker_position(module_text, 'module', -1),
    }, function(result)
        local value = hover_text(result)
        if value == '' or value == 'any' then
            return false
        end
        return has_type_or_fields(value, spec.type_name, spec.fields)
    end, 30)
    local module_type = normalize(hover_text(hover))
    t.assert(module_type ~= 'any',
        ('%s: module has no inferred type'):format(spec.name))
    t.assert(has_type_or_fields(module_type, spec.type_name, spec.fields),
        ('%s: module type is not inferred: %s'):format(
            spec.name, module_type))
    for _, phrase in ipairs(spec.description_must_contain or {}) do
        t.assert_str_contains(module_type, phrase, false,
            ('%s: module description has no %q'):format(
                spec.name, phrase))
    end
    for _, phrase in ipairs(spec.description_forbidden or {}) do
        t.assert_not_str_contains(module_type, phrase, false,
            ('%s: module description contains %q'):format(
                spec.name, phrase))
    end

    local module_items = client:request_until(
        'textDocument/completion', {
            textDocument = {uri = module_uri},
            position = emmylua.marker_position(
                module_text, 'module_fields'),
        }, function(result)
            return has_any_label(result, spec.fields)
        end, 30)
    assert_fields(client, module_items, spec.fields, spec.name .. ' module',
        spec.forbidden_field_docs)
end

local function run_module_test(spec)
    local binary = os.getenv('EMMYLUA_LS')
    t.skip_if(binary == nil or binary == '',
        'EMMYLUA_LS is not set')

    local workspace = fio.tempdir()
    local resources = fio.pathjoin(workspace, 'resources')
    local client = nil
    local ok, err = xpcall(function()
        local source_name = spec.source_name or spec.name
        local source_path = fio.pathjoin(workspace, source_name .. '.lua')
        fio.mktree(fio.dirname(source_path))
        emmylua.copy_file(fio.pathjoin(root, spec.source), source_path)
        copy_fixtures(workspace, spec)
        copy_extra_sources(workspace, spec)

        client = emmylua.new_client({
            binary = binary,
            workspace = workspace,
            resources = resources,
        })
        client:initialize()

        if spec.diagnostics ~= nil then
            assert_diagnostics(client, spec, workspace)
        end

        for _, hover in ipairs(spec.hovers or {}) do
            assert_hover(client, hover, workspace, spec.name)
        end

        check_module(client, workspace, spec)

        for _, object in ipairs(spec.objects) do
            check_object(client, workspace, object)
        end

        for _, signature in ipairs(spec.signatures or {}) do
            assert_signature(client, signature, workspace, spec.name)
        end

        if spec.stub_module or spec.stub_objects ~= nil then
            -- Some checks run against the generated stub too, so that
            -- a regression in the stub export is caught as well.
            local stub_workspace = fio.tempdir()
            local stub_path = fio.pathjoin(stub_workspace,
                spec.name .. '.lua')
            generate_stub(fio.pathjoin(root, spec.source), stub_path,
                spec.return_name or spec.name)
            copy_fixtures(stub_workspace, spec)
            copy_extra_sources(stub_workspace, spec)
            local stub_client = emmylua.new_client({
                binary = binary,
                workspace = stub_workspace,
                resources = fio.pathjoin(stub_workspace, 'resources'),
            })
            local stub_ok, stub_err = xpcall(function()
                stub_client:initialize()
                if spec.stub_module then
                    check_module(stub_client, stub_workspace, spec)
                end
                for _, fixture in ipairs(spec.stub_objects or {}) do
                    for _, object in ipairs(spec.objects) do
                        if object.fixture == fixture then
                            check_object(stub_client, stub_workspace,
                                object)
                        end
                    end
                end
            end, debug.traceback)
            pcall(function()
                stub_client:close()
            end)
            pcall(fio.rmtree, stub_workspace)
            if not stub_ok then
                error(stub_err)
            end
        end
    end, debug.traceback)

    if client ~= nil then
        pcall(function()
            client:close()
        end)
    end
    pcall(fio.rmtree, workspace)
    if not ok then
        error(err)
    end
end

-- The generated clock stub is what IDEs actually consume, so check that
-- the clock.bench() example stays with bench() and does not swallow the
-- description of the next function.
g.test_clock_stub = function()
    local binary = os.getenv('EMMYLUA_LS')
    t.skip_if(binary == nil or binary == '',
        'EMMYLUA_LS is not set')

    local workspace = fio.tempdir()
    local resources = fio.pathjoin(workspace, 'resources')
    local client = nil
    local ok, err = xpcall(function()
        emmylua.generate_stub(
            fio.pathjoin(root, 'src/lua/clock.lua'),
            fio.pathjoin(workspace, 'clock.lua'), 'clock')
        emmylua.copy_file(
            fio.pathjoin(root, 'test/app-luatest/emmylua/.emmyrc.json'),
            fio.pathjoin(workspace, '.emmyrc.json'))
        emmylua.write_file(fio.pathjoin(workspace, 'hover.lua'), [==[
local clock = require('clock')
clock.bench--[[@lsp:bench]]
clock.realtime--[[@lsp:realtime]]
]==])
        client = emmylua.new_client({
            binary = binary,
            workspace = workspace,
            resources = resources,
        })
        client:initialize()

        local path, text = open_fixture(client, workspace, 'hover.lua')
        local uri = emmylua.file_uri(path)
        local function hover(marker)
            return client:request_until('textDocument/hover', {
                textDocument = {uri = uri},
                position = emmylua.marker_position(text, marker, -1),
            }, function(result)
                local value = hover_text(result)
                return value ~= '' and value ~= 'any'
            end, 30)
        end
        t.assert_str_contains(
            normalize(hover_text(hover('bench'))),
            'clock.bench(f, 10)', false,
            'clock.bench example is missing')
        t.assert_str_contains(
            normalize(hover_text(hover('realtime'))),
            'Get the wall clock time in seconds', false,
            'clock.realtime description is missing')
    end, debug.traceback)

    if client ~= nil then
        pcall(function()
            client:close()
        end)
    end
    pcall(fio.rmtree, workspace)
    if not ok then
        error(err)
    end
end

g.test_box_global_stub = function()
    local binary = os.getenv('EMMYLUA_LS')
    t.skip_if(binary == nil or binary == '',
        'EMMYLUA_LS is not set')

    local workspace = fio.tempdir()
    local resources = fio.pathjoin(workspace, 'resources')
    local client = nil
    local ok, err = xpcall(function()
        emmylua.generate_stub(
            fio.pathjoin(root, 'src/box/lua/box_stub.lua'),
            fio.pathjoin(workspace, 'box.lua'), 'box')
        local stub_text = emmylua.read_file(
            fio.pathjoin(workspace, 'box.lua'))
        t.assert(not stub_text:find('Enterprise Edition only', 1, true),
            'box stub still mentions Enterprise Edition only')
        emmylua.copy_file(
            fio.pathjoin(root, 'test/app-luatest/emmylua/.emmyrc.json'),
            fio.pathjoin(workspace, '.emmyrc.json'))
        emmylua.write_file(fio.pathjoin(workspace, 'hover.lua'), [==[
local snapshot = box.snapshot--[[@lsp:snapshot]]
box.watch('box.status', function(key, value)
    local _key = key
    local _value = value
end)
return snapshot
]==])
        client = emmylua.new_client({
            binary = binary,
            workspace = workspace,
            resources = resources,
        })
        client:initialize()

        local path, text = open_fixture(client, workspace, 'hover.lua')
        local uri = emmylua.file_uri(path)
        local diagnostics = client:wait_diagnostics(uri, 10)
        for _, diagnostic in ipairs(diagnostics) do
            local code = tostring(diagnostic.code or '')
            local message = normalize(diagnostic.message or '')
            t.assert(not code:find('undefined-global', 1, true) and
                     not code:find('undefined-field', 1, true) and
                     not message:find('undefined global', 1, true) and
                     not message:find('Undefined field', 1, true),
                'box stub: unexpected diagnostic: ' .. message)
        end

        local hover = client:request_until('textDocument/hover', {
            textDocument = {uri = uri},
            position = emmylua.marker_position(text, 'snapshot', -1),
        }, function(result)
            local value = hover_text(result)
            return value ~= '' and value ~= 'any'
        end, 30)
        t.assert_str_contains(
            normalize(hover_text(hover)),
            'box.snapshot() -> Result: "ok"?', false,
            'box.snapshot return type is missing in the stub')
    end, debug.traceback)

    if client ~= nil then
        pcall(function()
            client:close()
        end)
    end
    pcall(fio.rmtree, workspace)
    if not ok then
        error(err)
    end
end

for _, spec in ipairs(modules) do
    g['test_' .. spec.name] = function()
        run_module_test(spec)
    end
end
