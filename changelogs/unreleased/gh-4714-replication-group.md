## bugfix/replication

* Fixed changing `replication` and `replication_anon` together: registration now
  uses the new upstreams without first connecting to them anonymously (gh-4714).
