env = require('test_run')
test_run = env.new()
test_run:cmd("create server tx_man with script='box/tx_man.lua'")
test_run:cmd("start server tx_man")
test_run:cmd("switch tx_man")

s1 = box.schema.space.create('s1')
s2 = box.schema.space.create('s2')
_ = s1:create_index('pk')
_ = s2:create_index('pk')

-- Both builds must have more than one batch so they can be paused together.
for i = 0, 10 do s1:replace{i} end
for i = 0, 100 do s2:replace{i} end

errinj = box.error.injection
fiber = require('fiber')

-- Start two independent DDL transactions and pause their index builds.
_ = test_run:cmd("setopt delimiter ';'")
function create_sk_in_tx(space, name)
    box.begin()
    space:create_index(name)
    box.commit()
end;

errinj.set('ERRINJ_BUILD_INDEX_DELAY', true);
f1 = fiber.new(create_sk_in_tx, s1, 'sk1');
f1:set_joinable(true);
f2 = fiber.new(create_sk_in_tx, s2, 'sk2');
f2:set_joinable(true);
test_run:wait_cond(function()
    return box.space._index_local:get{s1.id, 1} ~= nil and
           box.space._index_local:get{s2.id, 1} ~= nil
end);
box.ctl.wal_sync();
assert(box.space._index_local:get{s1.id, 1}[3][1] == 9);
assert(box.space._index_local:get{s2.id, 1}[3][1] == 9);

-- Both original DDL transactions are active. Publishing either index
-- aborts the other DDL transaction even while it is detached from its fiber.
errinj.set('ERRINJ_BUILD_INDEX_DELAY', false);
ok1, err1 = f1:join();
ok2, err2 = f2:join();
assert(ok1 ~= ok2);
err = ok1 and err2 or err1;
assert(err.code == box.error.TRANSACTION_CONFLICT);
assert((s1.index.sk1 ~= nil) == ok1);
assert((s2.index.sk2 ~= nil) == ok2);
assert(box.space._index_local:get{s1.id, 1} == nil);
assert(box.space._index_local:get{s2.id, 1} == nil);

-- The aborted DDL must release its build state so a new transaction can
-- create the missing index. Both indexes must then contain every source row.
if not ok1 then s1:create_index('sk1') else s2:create_index('sk2') end;
assert(s1.index.pk:count() == 11 and s1.index.sk1:count() == 11);
assert(s2.index.pk:count() == 101 and s2.index.sk2:count() == 101);
for i = 0, 10 do
    assert(s1:get{i}[1] == i and s1.index.sk1:get{i}[1] == i)
end;
for i = 0, 100 do
    assert(s2:get{i}[1] == i and s2.index.sk2:get{i}[1] == i)
end;
_ = test_run:cmd("setopt delimiter ''");

box.space.s1:drop()
box.space.s2:drop()

test_run:cmd("switch default")
test_run:cmd("stop server tx_man")
test_run:cmd("cleanup server tx_man")
