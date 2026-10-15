## bugfix/replication

* Fixed an assertion failure in debug builds when a replica was removed from
  `_cluster` while its `IPROTO_SUBSCRIBE` request was waiting for WAL
  (gh-13666).
