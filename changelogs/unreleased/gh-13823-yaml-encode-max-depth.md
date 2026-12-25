## bugfix/lua

* Fixed a crash in `yaml.encode()` on a deeply nested table. The YAML encoder
  now respects the `encode_max_depth` and `encode_deep_as_nil` options, like
  the JSON and MessagePack encoders (gh-13823).
