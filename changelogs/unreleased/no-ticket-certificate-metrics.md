## feature/monitoring

* Added cached local certificate inventory and the shared `ssl` metrics group.
  Metrics include per-certificate expiration metadata, file-check health,
  and checker health.

* Connection pools monitor files from actual connection attempts, including
  failed attempts, until the entries expire or are replaced.
