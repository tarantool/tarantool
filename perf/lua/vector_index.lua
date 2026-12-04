-- Measure inserts and nearest-neighbor search with a memtx VECTOR index.
local benchmark = require('benchmark')
local clock = require('clock')
local embedding = require('experimental.embedding')
local fiber = require('fiber')
local fio = require('fio')

local bench = benchmark.new(benchmark.argparse(arg))
local dimension = 32
local row_count = bench.dry_run and 256 or 4096
local query_count = bench.dry_run and 1 or 512
local k = 10

local function random_vector()
    local v = {}
    for i = 1, dimension do
        -- These coordinates are exactly representable as float32.
        v[i] = math.random(0, 65535)
    end
    return v
end

local dir = fio.tempdir()
box.cfg{work_dir = dir, log_level = 'error', wal_mode = 'none'}
local s = box.schema.space.create('points')
s:create_index('pk')
local idx = s:create_index('vec', {
    type = 'experimental.vector', parts = {{2, 'embedding'}}, unique = false,
    dimension = dimension, distance = 'euclid', ef_search = 128,
})

math.randomseed(42)
local vectors, rows = {}, {}
for id = 1, row_count do
    vectors[id] = random_vector()
    rows[id] = {id, embedding.new(vectors[id])}
end
local queries = {}
for i = 1, query_count do
    queries[i] = embedding.new(random_vector())
end

local wall, cpu = clock.monotonic(), clock.proc()
for id, row in ipairs(rows) do
    s:insert(row)
    if id % 64 == 0 then
        fiber.yield() -- Commits do not yield with WAL disabled.
    end
end
bench:add_result('vector_insert', {
    items = row_count, real_time = clock.monotonic() - wall,
    cpu_time = clock.proc() - cpu,
})

local opts = {limit = k}
wall, cpu = clock.monotonic(), clock.proc()
for i = 1, query_count do
    idx:vector_search(queries[i], opts)
    if i % 64 == 0 then
        fiber.yield()
    end
end
local search = bench:add_result('vector_search', {
    items = query_count, real_time = clock.monotonic() - wall,
    cpu_time = clock.proc() - cpu,
})

-- Compare a sample with the exact top k. Break ties by primary key.
local function exact_neighbors(query)
    local ids, distances = {}, {}
    for id, vector in ipairs(vectors) do
        local d = 0
        for j = 1, dimension do
            local delta = vector[j] - query[j]
            d = d + delta * delta
        end
        ids[id], distances[id] = id, d
    end
    table.sort(ids, function(a, b)
        if distances[a] == distances[b] then
            return a < b
        end
        return distances[a] < distances[b]
    end)
    local expected = {}
    for i = 1, k do
        expected[ids[i]] = true
    end
    return expected
end

local hits = 0
local sample_size = math.min(32, query_count)
for i = 1, sample_size do
    local expected = exact_neighbors(embedding.totable(queries[i]))
    for _, tuple in ipairs(idx:vector_search(queries[i], opts)) do
        local id = tuple[1]
        if expected[id] then
            hits = hits + 1
            expected[id] = nil
        end
    end
end
search.recall_at_10 = hits / (sample_size * k)
fio.rmtree(dir)
assert(search.recall_at_10 >= 0.90,
       ('Recall@10 below 90%%: %.1f%%'):format(100 * search.recall_at_10))
if bench.output_format == 'console' then
    io.stderr:write(('Recall@10: %.1f%%\n'):format(100 * search.recall_at_10))
end
bench:dump_results()
os.exit(0)
