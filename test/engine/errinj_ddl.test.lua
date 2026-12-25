test_run = require('test_run').new()
fiber = require('fiber')
engine = test_run:get_cfg('engine')
errinj = box.error.injection

--
-- Check that ALTER is abroted if a tuple inserted during space
-- format change does not conform to the new format.
--
format = {}
format[1] = {name = 'field1', type = 'unsigned'}
format[2] = {name = 'field2', type = 'string', is_nullable = true}
s = box.schema.space.create('test', {engine = engine, format = format})
_ = s:create_index('pk')

pad = string.rep('x', 16)
for i = 101, 200 do s:replace{i, pad} end

ch = fiber.channel(1)
ch1 = fiber.channel(1)
test_run:cmd("setopt delimiter ';'")
_ = fiber.create(function()
    ch1:get()
    for i = 1, 100 do
        s:replace{i, box.NULL}
    end
    errinj.set("ERRINJ_CHECK_FORMAT_DELAY", false)
    ch:put(true)
end);
test_run:cmd("setopt delimiter ''");

format[2].is_nullable = false
errinj.set("ERRINJ_CHECK_FORMAT_DELAY", true)
ch1:put(true)
s:format(format) -- must fail
ch:get()

s:count() -- 200
s:drop()

t = box.schema.space.create("space", {engine = engine})
_ = t:create_index("pk")
for i = 1,1000 do t:insert{i, i} end

-- Check concurrent changes against the new index after its first batch.
-- Both copied rows and rows ahead of the cursor must obey its constraints.
test_run:cmd("setopt delimiter ';'")

function start_build(space)
    errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
    local builder = fiber.new(function()
        space:create_index('sk', {parts = {2, 'unsigned'}})
    end)
    builder:set_joinable(true)
    assert(test_run:wait_cond(function()
        return box.space._index_local:get{space.id, 1} ~= nil
    end))
    box.ctl.wal_sync()
    return builder
end;

function finish_build(builder)
    errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
    local ok, err = builder:join()
    assert(ok, err)
end;

build = start_build(t);
ok, err = pcall(t.replace, t, {1, 2});
assert(not ok and err.code == box.error.TUPLE_FOUND);
finish_build(build);
t:get{1};
t.index.sk:get{1};
t.index.sk:drop();

build = start_build(t);
-- Key 999 is ahead of the cursor in both engines, key 1 is already copied.
assert(box.space._index_local:get{t.id, 1}[3][1] < 999);
ok, err = pcall(t.replace, t, {999, 1});
assert(not ok and err.code == box.error.TUPLE_FOUND);
finish_build(build);
t:get{999};
t.index.sk:get{999};
t.index.sk:drop();

build = start_build(t);
ok, err = pcall(t.replace, t, {1, 'asdf'});
assert(not ok and err.code == box.error.FIELD_TYPE);
finish_build(build);
t:get{1};
t.index.sk:get{1};
t.index.sk:drop();

build = start_build(t);
ok, err = pcall(t.replace, t, {999, 'asdf'});
assert(not ok and err.code == box.error.FIELD_TYPE);
finish_build(build);
t:get{999};
t.index.sk:get{999};
t.index.sk:drop();

test_run:cmd("setopt delimiter ''");

t:drop()

--
-- gh-2449: change 'unique' index property from true to false
-- is done without index rebuild.
--
s = box.schema.space.create('test', { engine = engine })
_ = s:create_index('primary')
_ = s:create_index('secondary', {unique = true, parts = {2, 'unsigned'}})
s:insert{1, 10}
errinj.set("ERRINJ_BUILD_INDEX", 1);
s.index.secondary:alter{unique = false} -- ok
s.index.secondary.unique
s.index.secondary:alter{unique = true} -- error
s.index.secondary.unique
errinj.set("ERRINJ_BUILD_INDEX", -1);
s:insert{2, 10}
s.index.secondary:select(10)
s:drop()

--
-- Concurrent inserts missing a newly indexed field must fail without
-- aborting the build, whether their keys are before or after its cursor.
--
s = box.schema.space.create('test', {engine = engine})
_ = s:create_index('pk')

pad = string.rep('x', 16)
for i = 101, 200 do s:replace{i, i, pad} end

build = start_build(s)
ok, err = pcall(s.replace, s, {1})
assert(not ok and err.code == box.error.FIELD_MISSING)
ok, err = pcall(s.replace, s, {201})
assert(not ok and err.code == box.error.FIELD_MISSING)
finish_build(build)
s:get{1}
s:get{201}
s:count() -- 100
s.index.sk:count() -- 100
s:drop()

--
-- A duplicate of a key not yet copied can still be inserted. The scan must
-- detect it later and abort the build while preserving the committed insert.
--
s = box.schema.space.create('test', {engine = engine})
_ = s:create_index('pk')

pad = string.rep('x', 16)
for i = 101, 200 do s:replace{i, i, pad} end

build = start_build(s)
assert(box.space._index_local:get{s.id, 1}[3][1] < 200)
s:replace{1, 200}
errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
ok, err = build:join()
assert(not ok and err.code == box.error.TUPLE_FOUND)
s:get{1}
s.index.sk == nil
box.space._index_local:get{s.id, 1} == nil
s:count() -- 101
s:drop()

--
-- Dropping and recreating a space while it is being written
-- to a checkpoint.
--
s = box.schema.space.create('test', {engine = engine})
_ = s:create_index('pk')
for i = 1, 5 do s:insert{i, i} end

errinj.set("ERRINJ_SNAP_WRITE_DELAY", true)
ch = fiber.channel(1)
_ = fiber.create(function() box.snapshot() ch:put(true) end)

s:drop()

s = box.schema.space.create('test', {engine = engine})
_ = s:create_index('pk')
for i = 1, 5 do s:insert{i, i * 10} end

errinj.set("ERRINJ_SNAP_WRITE_DELAY", false)
ch:get()

s:select()
s:drop()

--
-- Concurrent DDL.
--
s1 = box.schema.space.create('test1', {engine = engine})
_ = s1:create_index('pk')
for i = 1, 5 do s1:insert{i, i} end

s2 = box.schema.space.create('test2', {engine = engine})
_ = s2:create_index('pk')
for i = 1, 5 do s2:insert{i, i} end

errinj.set("ERRINJ_BUILD_INDEX_DELAY", true)
ch = fiber.channel(1)
_ = fiber.create(function() s1:create_index('sk', {parts = {2, 'unsigned'}}) ch:put(true) end)

-- Modification of the same space must fail while an index creation
-- is in progress.
s1:format{{'a', 'unsigned'}, {'b', 'unsigned'}}
s1:truncate()
_ = s1:create_index('tk', {parts = {3, 'unsigned'}})
s1:drop()

-- Modification of another space must work though.
s2:format{{'a', 'unsigned'}, {'b', 'unsigned'}}
s2:truncate()
_ = s2:create_index('sk', {parts = {2, 'unsigned'}})
s2:drop()
s2 = box.schema.space.create('test2', {engine = engine})
_ = s2:create_index('pk')
s2:drop()

errinj.set("ERRINJ_BUILD_INDEX_DELAY", false)
ch:get()

s1.index.pk:select()
s1.index.sk:select()
s1:drop()
