## bugfix/lua/popen

* On macOS, `popen.new()` with `setsid = true` now creates a new session using
  `setsid()`, as on other platforms. The old workaround, introduced for macOS
  versions before 12, used `setpgrp()` to create a process group and `ioctl()`
  to try to detach from the controlling terminal. It left the child in
  Tarantool's session (gh-13808).
