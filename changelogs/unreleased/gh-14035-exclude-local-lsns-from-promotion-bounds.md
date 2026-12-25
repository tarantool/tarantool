## bugfix/replication

* Fixed false split-brain detection during promotion or demotion when the
  synchronous queue ends with local transactions. Their LSNs no longer affect
  the queue owner's global LSN range (gh-14035).
