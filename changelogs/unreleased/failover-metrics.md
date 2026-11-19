## feature/lua

* Added the built-in `failover` metrics group. Without an Enterprise
  coordinator source, it collects no observations. Normal database metrics
  defaults remain unchanged (`all`). The group includes coordinator uptime,
  selected by `failover.tnt_info_uptime` and exported as `tnt_info_uptime`.
