## feature/replication

* Introduced the `box.ctl.truncate_journal(leader_uuid, {vclock = ...})`
  function. It drops the transactions that the given leader doesn't have, so
  the instance can follow the leader after a split-brain. Without a vclock it
  reads the vclock from the leader. The function moves the newer snapshots and
  xlogs to a `.split-brain-backup-*` directory, and the instance exits. After
  a restart it recovers from the remaining files and gets the rest from the
  leader. If that's not possible, all the data files are moved and the
  instance joins the leader as a new one.
