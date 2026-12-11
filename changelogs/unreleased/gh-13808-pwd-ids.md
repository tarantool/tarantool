## bugfix/lua

* Applications that compare user and group IDs from `pwd` with the system
  `id` command now get matching values for accounts such as `nobody` on macOS,
  whose IDs previously appeared as negative numbers. Numeric lookups for
  these IDs now also work. Numeric lookups return `nil` unless the input is
  an integer from 0 through 4294967295 (gh-13808).
