## feature/replication

* Introduced the `box.ctl.truncate_journal({leader_uuid = ...})` function. It
  drops the transactions that the given leader doesn't have, so the instance can
  follow the leader after a split-brain. The leader's vclock can be passed as
  `{vclock = ...}` instead of the uuid. The function moves the newer snapshots
  and xlogs to a `.split-brain-backup-*` directory, and the instance exits.
  After a restart it recovers from the remaining files and gets the rest from
  the leader. If that's not possible, or if no options are given, all the data
  files are moved and the instance joins the leader as a new one.
