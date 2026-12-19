## bugfix/lua

* Fixed an assertion failure in debug builds in `msgpack.encode()` when the
  `__serialize` method of userdata or cdata returned a value encoded as a
  MsgPack extension, such as UUID or decimal (gh-14067).
