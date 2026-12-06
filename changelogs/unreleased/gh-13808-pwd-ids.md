## bugfix/lua

* Applications that compare user and group IDs from `pwd` with the system
  `id` command now get matching values for accounts like `nobody` on macOS,
  whose IDs previously appeared as negative numbers. Numeric lookups for
  these IDs now also work (gh-13808).
