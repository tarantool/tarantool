## bugfix/core

* Applications can now set fractional read and write timeouts on a socket with
  `socket:setsockopt()` and read them back with `socket:getsockopt()` (gh-13808).
