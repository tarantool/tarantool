## feature/metrics

* Updated the metrics module to 1.9.0.

  Changes in 1.9.0:

  * Added the built-in `failover` group with coordinator activity, monitored
    instance status, and coordinator uptime metrics. The group supports
    individual `failover.coordinator_active`, `failover.instance_status`, and
    `failover.tnt_info_uptime` selectors ([gh-562][mgh-562]).

[mgh-562]: https://github.com/tarantool/metrics/pull/562
