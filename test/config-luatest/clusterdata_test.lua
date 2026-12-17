local fio = require('fio')
local t = require('luatest')
local treegen = require('luatest.treegen')
local clusterdata = require('internal.config.clusterdata')
local file_source = require('internal.config.source.file')
local helpers = require('test.config-luatest.helpers')

local g = t.group()
local context_env = 'CLUSTERDATA_TEST_VAR'

g.before_each(function(g)
    g.cwd = fio.cwd()
    g.title = os.getenv('TT_PROCESS_TITLE')
    g.context = os.getenv(context_env)
    os.setenv(context_env, nil)
end)

g.after_each(function(g)
    fio.chdir(g.cwd)
    os.setenv('TT_PROCESS_TITLE', g.title)
    os.setenv(context_env, g.context)
end)

local function new_config()
    return {
        log = {level = 'info'},
        process = {
            title = '{{ group_name }}/{{ replicaset_name }}/{{ instance_name }}',
        },
        groups = {
            g1 = {
                log = {level = 'verbose'},
                replicasets = {
                    r1 = {
                        log = {level = 'debug'},
                        instances = {i1 = {log = {level = 'warn'}}, i2 = {}},
                    },
                    r2 = {instances = {i3 = {}}},
                },
            },
            g2 = {replicasets = {r3 = {instances = {i4 = {}}}}},
        },
    }
end

local function with_peer_uri()
    local config = new_config()
    config.credentials = {users = {replicator = {password = 'secret'}}}
    config.iproto = {
        listen = {{uri = 'unix/:./{{ instance_name }}.iproto'}},
        advertise = {peer = {login = 'replicator'}},
    }
    return config
end

g.test_inspection = function()
    os.setenv('TT_PROCESS_TITLE', 'from env')
    local config = new_config()
    local data = clusterdata.new(config)
    t.assert_equals(data:instances(), {
        i1 = {instance_name = 'i1', replicaset_name = 'r1', group_name = 'g1'},
        i2 = {instance_name = 'i2', replicaset_name = 'r1', group_name = 'g1'},
        i3 = {instance_name = 'i3', replicaset_name = 'r2', group_name = 'g1'},
        i4 = {instance_name = 'i4', replicaset_name = 'r3', group_name = 'g2'},
    })
    for name, level in pairs({i1 = 'warn', i2 = 'debug', i3 = 'verbose',
                             i4 = 'info'}) do
        t.assert_equals(data:get('log.level', {instance = name}), level)
    end
    t.assert_equals(data:get('process.title', {instance = 'i3'}), 'g1/r2/i3')
    t.assert_equals(data:get('process.pid_file', {instance = 'i3'}),
                    'var/run/i3/tarantool.pid')
    t.assert_equals(data:get('process.title'), config.process.title)
    t.assert_equals(data:get('log.level'), 'info')
    t.assert_equals(data:get().groups, nil)
    t.assert_error_msg_equals('Unknown instance "unknown"', data.get, data,
                              'log.level', {instance = 'unknown'})
end

g.test_context = function()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'a/value.txt', 'from a\n')
    treegen.write_file(dir, 'r2/value.txt', 'from r2\n')
    os.setenv(context_env, 'from env')

    local config = new_config()
    config.config = {context = {
        scalar = 42,
        env = {from = 'env', env = context_env},
        file = {from = 'file', file = 'value.txt', rstrip = true},
    }}
    config.labels = {
        scalar = '{{ context.scalar }}',
        env = '{{ context.env }}',
        file = '{{ context.file }}',
    }
    local replicasets = config.groups.g1.replicasets
    replicasets.r1.process = {work_dir = fio.pathjoin(dir, 'a')}
    replicasets.r2.process = {work_dir = '{{ replicaset_name }}'}
    config.groups.g2.process = {work_dir = 'r2'}

    fio.chdir(dir)
    local data = clusterdata.new(config)
    t.assert_equals(data:get('labels'),
                    {scalar = '42', env = 'from env', file = '{{ context.file }}'})
    t.assert_equals(data:get('labels', {instance = 'i1'}),
                    {scalar = '42', env = 'from env', file = 'from a'})
    t.assert_equals(data:get('labels.file', {instance = 'i3'}), 'from r2')

    replicasets.r2.process.work_dir = '{{ context.file }}'
    t.assert_error_msg_contains('Cannot resolve config.context.file.file ' ..
        'relative to process.work_dir', clusterdata.new, config)
end

g.test_context_after_box_cfg = helpers.run_as_script(function()
    local fio = require('fio')
    local t = require('myluatest')
    local clusterdata = require('internal.config.clusterdata')

    local dir = fio.cwd()
    assert(fio.mkdir('own'))
    assert(fio.mkdir('other'))
    local fh = assert(io.open('other/value.txt', 'w'))
    fh:write('target value')
    fh:close()
    box.cfg({work_dir = 'own', log = 'tarantool.log'})

    local data = clusterdata.new({
        config = {context = {file = {from = 'file', file = 'value.txt'}}},
        labels = {file = '{{ context.file }}'},
        process = {work_dir = fio.pathjoin(dir, 'other')},
        groups = {g = {replicasets = {r = {instances = {i = {}}}}}},
    })
    t.assert_equals(data:get('labels.file', {instance = 'i'}), 'target value')
    t.assert_equals(fio.cwd(), fio.pathjoin(dir, 'own'))
    os.exit(0)
end)

g.test_eager_validation = function()
    local config = new_config()
    local r3 = config.groups.g2.replicasets.r3
    r3.instances.i4.process = {title = '{{ unknown }}'}
    t.assert_error_msg_equals('instance "i4": [instance_config] ' ..
        'process.title: Unknown variable "unknown"', clusterdata.new, config)

    r3.instances.i4.process = nil
    r3.replication = {failover = 'manual'}
    r3.leader = 'i1'
    t.assert_error_msg_contains('instance "i1" is not found in this ' ..
        'replicaset', clusterdata.new, config)
end

g.test_invalid_topology = function()
    local config = new_config()
    local replicasets = config.groups.g2.replicasets
    replicasets.r3.instances.i1 = {}
    t.assert_error_msg_contains('found instances with the same name "i1"',
                                clusterdata.new, config)

    replicasets.r3.instances = {}
    t.assert_error_msg_contains('replicaset "r3" should include at least ' ..
        'one instance', clusterdata.new, config)
end

g.test_no_runtime_checks = helpers.run_as_script(function()
    local t = require('myluatest')
    local clusterdata = require('internal.config.clusterdata')
    local configdata = require('internal.config.configdata')
    local cluster_config = require('internal.config.cluster_config')
    local config = {groups = {g = {replicasets = {r = {instances = {
        i = {isolated = true},
    }}}}}}

    local iconfig = cluster_config:instantiate(config, 'i')
    t.assert_error_msg_contains('instance "i" has no local snapshot',
                                configdata.new, iconfig, config, 'i')
    t.assert_equals(clusterdata.new(config):get('isolated', {instance = 'i'}),
                    true)
end)

g.test_global_only_without_vshard = helpers.run_as_script(function()
    local t = require('myluatest')
    local loaders = require('internal.loaders')
    local clusterdata = require('internal.config.clusterdata')
    local calls = 0
    loaders.require_first = function()
        calls = calls + 1
        error('Unexpected module lookup')
    end

    local data = clusterdata.new({failover = {probe_interval = 7}})
    t.assert_equals(data:instances(), {})
    t.assert_equals(data:get('failover.probe_interval'), 7)
    t.assert_equals(data:get('failover.connect_timeout'), 1)
    t.assert_equals(calls, 0)
end)

g.test_sharding_validation = function()
    local config = with_peer_uri()
    local r3 = config.groups.g2.replicasets.r3
    r3.sharding = {roles = {'storage'}}
    local user = config.credentials.users.replicator
    user.roles = {'custom'}
    config.credentials.roles = {custom = {roles = {'custom'}}}
    t.assert_error_msg_contains('storage user "replicator" should have ' ..
        '"sharding" role', clusterdata.new, config)

    user.roles = {'sharding'}
    clusterdata.new(config)
    r3.sharding.roles = {'storage', 'rebalancer'}
    config.groups.g1.replicasets.r2.sharding = r3.sharding
    t.assert_error_msg_contains('The rebalancer role must be present in ' ..
        'no more than one replicaset', clusterdata.new, config)
end

g.test_uris = function()
    local config = with_peer_uri()
    config.iproto.ssl = {ssl_cert = 'client.crt', ssl_key = 'client.key'}
    local i2 = config.groups.g1.replicasets.r1.instances.i2
    i2.iproto = {advertise = {sharding = {
        uri = 'localhost:3303', login = 'guest', params = {transport = 'ssl'},
    }}}
    local data = clusterdata.new(config)

    t.assert_equals(data:instance_uri('peer', {instance = 'i1'}), {
        uri = 'unix/:./i1.iproto', login = 'replicator', password = 'secret',
    })
    -- Only the configured endpoint parameters, not client certificates.
    t.assert_equals(data:instance_uri('sharding', {instance = 'i2'}), {
        uri = 'localhost:3303', login = 'guest', params = {transport = 'ssl'},
    })
end

g.test_copies = function()
    local config = with_peer_uri()
    local data = clusterdata.new(config)
    local opts = {instance = 'i1'}
    local other = clusterdata.new(config)

    config.credentials.users.replicator.password = 'changed'
    data:get('credentials').users.replicator.password = 'changed'
    data:get('credentials', opts).users.replicator.password = 'changed'
    data:instance_uri('peer', opts).uri = 'changed'
    data:instances().i1.replicaset_name = 'changed'
    t.assert_equals(data:get('credentials.users.replicator.password'), 'secret')
    t.assert_equals(data:instance_uri('peer', opts), {
        uri = 'unix/:./i1.iproto', login = 'replicator', password = 'secret',
    })
    t.assert_equals(data:instances(), other:instances())
end

g.test_file = function()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'config.yaml', [[
        include: ['conf.d/*.yaml']
        log: {level: warn}
        conditional:
          - if: tarantool_version >= 3.0.0
            failover: {probe_interval: 8}
    ]])
    treegen.write_file(dir, 'conf.d/log.yaml', 'log: {level: error}')
    assert(fio.mkdir(fio.pathjoin(dir, 'cwd')))
    fio.chdir(fio.pathjoin(dir, 'cwd'))

    local data = clusterdata.new(file_source.read('../config.yaml'))
    t.assert_equals(data:get('log.level'), 'error')
    t.assert_equals(data:get('failover.probe_interval'), 8)

    treegen.write_file(dir, 'conf.d/log.yaml', '{')
    t.assert_error_msg_contains(('Unable to parse config file %q as YAML'):
        format(fio.pathjoin(dir, 'conf.d/log.yaml')), file_source.read,
        '../config.yaml')
end
