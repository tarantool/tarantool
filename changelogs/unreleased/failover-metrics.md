## feature/lua

* Added the built-in `failover` metrics group. Without an Enterprise
  coordinator source, it collects no observations. Normal database metrics
  keep their default (`all`). The group includes coordinator uptime, selected
  by `failover.tnt_info_uptime` and exported as `tnt_info_uptime`. Database
  instances ignore `failover` and `failover.*` entries in `metrics.include` and
  `metrics.exclude`. An include list containing only these entries falls back
  to the default `[all]`; an explicit `include: []` stays empty. On database
  instances, `config:is_metric_enabled()` returns `false` for coordinator-only
  groups and selectors.
