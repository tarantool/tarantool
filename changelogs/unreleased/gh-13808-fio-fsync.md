## bugfix/core

* On macOS, `fh:fsync()` and `fh:fdatasync()` work again on character devices
  such as `/dev/null` and pseudoterminals. Both methods now retry a full
  synchronization interrupted by a signal (gh-13808).
