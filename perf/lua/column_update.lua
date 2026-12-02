--
-- The test measures run time of updates of space columns.
--
-- Output format (console):
-- <test-case> <rows-per-second>
--

local clock = require('clock')
local csv = require('csv')
local fiber = require('fiber')
local fio = require('fio')
local log = require('log')
local benchmark = require('benchmark')

local USAGE = [[
   engine <string, 'memtx'>          - space engine to use for the test
   wal_mode <string, 'write'>        - write-ahead log mode to use for the test
   column_count <number, 1000>       - number of columns in the test space
   row_count <number, 1000000>       - number of inserted rows (1000 in
                                       a dry run)
   secondary_indexes <number, 0>     - amount of secondary indexes
   secondary_key_fields <string, "1"> - comma-separated key fields, reused
                                       cyclically across secondary indexes
                                       and filled even without indexes
   update_fields <string, "2">       - comma-separated list of update fields
   update_count <number, 1000>       - amount of updates to perform
   minimum_run_time <number, 5>      - minimal time to run distinct perf test
                                       in seconds
]]

local params = benchmark.argparse(arg, {
    {'engine', 'string'},
    {'wal_mode', 'string'},
    {'column_count', 'number'},
    {'row_count', 'number'},
    {'secondary_indexes', 'number'},
    {'secondary_key_fields', 'string'},
    {'update_fields', 'string'},
    {'update_count', 'number'},
    {'minimum_run_time', 'number'},
}, USAGE)

local bench = benchmark.new(params)

local DEFAULT_ENGINE = 'memtx'
local DEFAULT_WAL_MODE = 'write'
local DEFAULT_COLUMN_COUNT = 1000
local DEFAULT_ROW_COUNT = bench.dry_run and 1000 or 1000 * 1000
local DEFAULT_SECONDARY_INDEXES = 0
local DEFAULT_UPDATE_FIELDS = '2'
local DEFAULT_UPDATE_COUNT = 1000

params.engine = params.engine or DEFAULT_ENGINE
params.wal_mode = params.wal_mode or DEFAULT_WAL_MODE
params.column_count = params.column_count or DEFAULT_COLUMN_COUNT
params.row_count = params.row_count or DEFAULT_ROW_COUNT
params.secondary_indexes = params.secondary_indexes or DEFAULT_SECONDARY_INDEXES
params.secondary_key_fields = params.secondary_key_fields or '1'
params.update_fields = params.update_fields or DEFAULT_UPDATE_FIELDS
params.update_count = params.update_count or DEFAULT_UPDATE_COUNT
params.minimum_run_time = params.minimum_run_time or 5

assert(params.secondary_indexes >= 0)
params.secondary_key_fields = csv.load(params.secondary_key_fields)[1]
assert(#params.secondary_key_fields > 0)
for i, fieldno in ipairs(params.secondary_key_fields) do
    fieldno = tonumber(fieldno)
    assert(fieldno >= 1 and fieldno <= params.column_count)
    params.secondary_key_fields[i] = fieldno
end
params.update_fields = csv.load(params.update_fields)[1]

local test_dir = fio.tempdir()

box.cfg({
    log = 'tarantool.log',
    work_dir = test_dir,
    wal_mode = params.wal_mode,
    memtx_memory = 4 * 1024 * 1024 * 1024,
    checkpoint_count = 1,
})

box.once('init', function()
    log.info('Creating the test space...')
    local format = {}
    for i = 1, params.column_count do
        table.insert(format, {'field_' .. i, 'uint64', is_nullable = true})
    end
    format[1].is_nullable = false
    local s = box.schema.space.create('test', {
        engine = params.engine,
        field_count = #format,
        format = format,
    })
    s:create_index('pk')
    for i = 1, params.secondary_indexes do
        local key_fields = params.secondary_key_fields
        local fieldno = key_fields[(i - 1) % #key_fields + 1]
        s:create_index('sk' .. i, {parts = {{fieldno}}, covers = {2}})
    end
    fiber.set_max_slice(9000)
    box.begin()
    for i = 1, params.row_count do
        if i % 1000 == 0 then
            box.commit()
            box.begin()
        end
        local tuple = {i}
        for _ = 2, params.column_count do
            table.insert(tuple, box.NULL)
        end
        for _, fieldno in ipairs(params.secondary_key_fields) do
            tuple[fieldno] = i
        end
        box.space.test:insert(tuple)
    end
    box.commit()
end)

local function update_test(row_count, update_count, update_fields)
    local ops = {}
    for _, fieldno in ipairs(update_fields) do
       table.insert(ops, {'=', tonumber(fieldno), 42})
    end
    box.begin()
    for i = 1, update_count do
        if i % 1000 == 0 then
            box.commit()
            box.begin()
        end
        box.space.test:update(i % row_count + 1, ops)
    end
    box.commit()
end

local TESTS = {
    {
        name = 'update',
        func = function()
            update_test(params.row_count, params.update_count,
                        params.update_fields)
        end,
    },
}

local function run_test(test)
    local func = test.func
    func() -- warmup

    local real_time_start = clock.time()
    local cpu_time_start = clock.proc()
    local delta_real
    local count = 0
    repeat
        func()
        delta_real = clock.time() - real_time_start
        count = count + 1
    until bench.dry_run or delta_real > params.minimum_run_time
    local delta_cpu = clock.proc() - cpu_time_start
    bench:add_result(test.name, {
        real_time = delta_real,
        cpu_time = delta_cpu,
        items = params.update_count * count,
    })
end

fiber.set_max_slice(9000)

for _, test in ipairs(TESTS) do
    log.info('Running test %s...', test.name)
    run_test(test)
end

bench:dump_results()
os.exit(0)
