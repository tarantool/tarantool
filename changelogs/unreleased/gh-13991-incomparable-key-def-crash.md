## bugfix/lua

* Fixed a crash in `key_def:compare_keys()` and `merger.new()` with a key
  definition that has a part of the `any`, `array` or `map` type. They now
  raise the "Unsupported field type" error like `key_def:compare()`
  (gh-13991).
