## bugfix/lua/popen

* On macOS, job runners can now use `popen.new()` with `setsid = true` to
  give a command its own session and track it and its subprocesses separately
  from the Tarantool session (gh-13808).
