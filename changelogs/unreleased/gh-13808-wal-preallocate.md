## bugfix/core

* On macOS, when disk space is low, Tarantool can now remove obsolete WAL
  files to free space and retry the write (gh-13808).
