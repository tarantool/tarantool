## bugfix/lua/popen

* With `restore_signals = true` (the default), commands started by `popen.new()`
  now use the default behavior for signals ignored by the parent process,
  including `SIGPIPE`. For example, writing to a pipe with no readers now
  terminates the command unless it changes how it handles `SIGPIPE` (gh-13951).
