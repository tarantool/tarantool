## bugfix/log

* Fixed log escaping to avoid writing of null byte beyond the internal log
  buffer ([ghs-179](https://github.com/tarantool/security/issues/179)).
