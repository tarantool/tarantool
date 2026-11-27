## bugfix/core

* Fixed a bug where `box.cfg{listen = '3301'}` could fail if an active Unix
  socket named `3301` existed in the working directory, even when the TCP port
  was free. If the Unix socket is stale, Tarantool now deletes it.
