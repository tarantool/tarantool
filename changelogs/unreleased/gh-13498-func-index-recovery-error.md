## bugfix/memtx

* Fixed a bug that caused memtx to silently skip functional index keys
  during recovery if it failed to allocate them (gh-13498).
