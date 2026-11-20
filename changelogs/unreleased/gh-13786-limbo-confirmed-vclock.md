## bugfix/replication

* Fixed a false split-brain error after demoting and promoting a leader
  when an instance had recovered from a snapshot or bootstrapped from
  another instance (gh-13786).
