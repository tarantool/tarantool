## bugfix/core

* Fixed `index:select()` in a read view returning an extra `nil` value when
  `fetch_pos` is omitted or set to `false` (gh-14068).
