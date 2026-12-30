## bugfix/vinyl

* Fixed a hang in `box.snapshot()` when a Vinyl index had a `run_size_ratio`
  close to 1 and contained small runs (gh-14197).
