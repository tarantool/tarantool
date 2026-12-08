## bugfix/replication

* Fixed `box.info.synchro.queue.len` staying greater than the actual number of
  transactions in the synchronous queue. It could happen when a snapshot or a
  replica join was started while some transactions were waiting for free space
  in the queue (`replication.synchro_queue_max_size` was reached) (gh-11180).
