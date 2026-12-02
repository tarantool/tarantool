## bugfix/core

* Fixed SSL idle replication connection flapping under certain conditions
  (e.g., heavy background workload) due to misuse of `SSL_get_error()`
  (gh-13885).
