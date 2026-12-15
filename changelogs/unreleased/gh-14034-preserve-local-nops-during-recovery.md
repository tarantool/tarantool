## bugfix/replication

* Fixed recovery of local transactions containing NOP rows while synchronous
  transactions are waiting for confirmation. A local NOP no longer acknowledges
  a global LSN (gh-14034).
