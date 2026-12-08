## bugfix/replication

* Fixed a bug when an asynchronous transaction waiting for free space in the
  synchronous queue (`replication.synchro_queue_max_size` was reached) could
  survive a change of the queue owner. It led to an assertion failure in debug
  builds. In release builds the transaction could end up applied only on the old
  owner. Now such a transaction is rolled back (gh-13095).
