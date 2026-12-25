test_run = require('test_run').new()

test_run:cmd("create server test with script='vinyl/low_quota.lua'")
test_run:cmd("start server test with args='13421772'")
test_run:cmd('switch test')

fiber = require 'fiber'

math.randomseed(os.time())

s = box.schema.space.create('test', {engine = 'vinyl'})
_ = s:create_index('pk', {parts = {1, 'unsigned'}})

--
-- Trigger a dump through quota pressure while building a secondary index.
--

MAX_KEY = 1000000
MAX_VAL = 1000000
PADDING = string.rep('x', 100)

test_run:cmd("setopt delimiter ';'")

function gen_insert()
    local ok, err = pcall(s.insert, s, {
        math.random(MAX_KEY), math.random(MAX_VAL),
        math.random(MAX_VAL), math.random(MAX_VAL), PADDING,
    })
    if not ok and err.code ~= box.error.TUPLE_FOUND and
       err.code ~= box.error.TRANSACTION_CONFLICT then
        error(err)
    end
end;

function fill_L0_without_dump()
    local dump_watermark = box.cfg.vinyl_memory / 2
    while box.stat.vinyl().memory.level0 < dump_watermark do
        gen_insert()
    end
end;

fill_L0_without_dump();
assert(box.stat.vinyl().scheduler.dump_count == 0);

function insert_loop()
    while not stop do
        gen_insert()
    end
end;

function idx_build()
    _ = s:create_index('i1', {unique = false, parts = {2, 'unsigned', 3, 'unsigned'}})
end;

stop = false;

builder = fiber.new(idx_build);
builder:set_joinable(true);
loader = fiber.new(insert_loop);
loader:set_joinable(true);

-- Keep generating quota pressure for three seconds, then wait for both
-- fibers to finish before checking the index or dropping the space.
fiber.sleep(3);

stop = true;
assert(loader:join());
assert(builder:join());

test_run:cmd("setopt delimiter ''");
assert(box.stat.vinyl().scheduler.dump_count > 0)
assert(s.index.i1 ~= nil)
s:drop()

test_run:cmd('switch default')
test_run:cmd("stop server test")
test_run:cmd("cleanup server test")
