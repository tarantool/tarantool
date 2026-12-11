## bugfix/core

* Fixed a bug when an unknown IPROTO key that doesn't fit in a byte was
  truncated to a known key and overrode its value on decoding of some
  requests, for example, `SUBSCRIBE` and `RAFT_CONFIRM` (gh-13284).
