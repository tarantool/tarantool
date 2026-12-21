## bugfix/lua

* Fixed a crash when decoding a tuple from a msgpack object returned by
  `take()` or `take_array()` of an iterator over a raw `net.box` reply with
  tuple formats (gh-13906).
