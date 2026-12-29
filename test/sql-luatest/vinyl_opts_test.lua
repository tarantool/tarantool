local server = require('luatest.server')
local t = require('luatest')

local g = t.group("vinyl_opts")

g.before_all(function(cg)
    cg.server = server:new({
        alias = 'master',
        box_cfg = {
            vinyl_bloom_fpr = 0.1,
            vinyl_page_size = 32 * 1024,
            vinyl_range_size = 512 * 1024 * 1024,
            vinyl_run_size_ratio = 5,
            vinyl_run_count_per_level = 3,
        },
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_vinyl_opts = function(cg)
    cg.server:exec(function()
        box.execute([[SET SESSION "sql_default_engine" = 'vinyl']])
        box.execute('CREATE TABLE v1 (id INT PRIMARY KEY, b INT);')
        local exp_opts = {
            page_size = 32768,
            run_count_per_level = 3,
            run_size_ratio = 5,
            bloom_fpr = 0.1,
            range_size = 536870912,
        }
        t.assert_equals(box.space.v1.index[0].options, exp_opts)

        box.execute('CREATE INDEX i1 ON v1(b);')
        t.assert_equals(box.space.v1.index[1].options, exp_opts)

        box.space.v1:drop()
    end)
end
