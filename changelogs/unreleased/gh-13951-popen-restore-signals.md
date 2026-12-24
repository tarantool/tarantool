## bugfix/lua/popen

* With `restore_signals = true` (the default), `popen.new()` keeps signals
  ignored at Tarantool startup ignored in the command, restores the default
  behavior for other signals, and unblocks signals. For example, writing to
  a pipe with no readers can now terminate the command with `SIGPIPE` unless
  Tarantool inherited `SIGPIPE` as ignored (gh-13951).
