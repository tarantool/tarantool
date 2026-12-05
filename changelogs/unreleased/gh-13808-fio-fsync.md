## bugfix/core

* On macOS, `fh:fsync()` and `fh:fdatasync()` work again on character devices
  such as `/dev/null` and pseudoterminals (gh-13808).
