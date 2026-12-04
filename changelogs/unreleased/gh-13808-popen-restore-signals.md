## bugfix/lua/popen

* If a reader closes an output pipe early, for example after reading the first
  few lines, a command launched with `popen.new()` and `restore_signals = true`
  now terminates on the next write by default (gh-13808).
