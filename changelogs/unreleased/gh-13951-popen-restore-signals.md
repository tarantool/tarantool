## bugfix/lua/popen

* With `restore_signals = true` (the default), `popen.new()` preserves signals
  ignored at Tarantool startup except for `SIGCHLD`. It restores the default
  action for all other signals and unblocks signals. Writing to a pipe with
  no readers can now terminate the command with `SIGPIPE` unless Tarantool
  inherited `SIGPIPE` as ignored (gh-13951).
