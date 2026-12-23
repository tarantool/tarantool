## feature/core

* Exposed `box.stat()` and `box.stat.reset()` to application threads. In an
  application thread they report and reset only `CALL`, `EVAL`, and `ERROR`
  statistics of this thread (gh-14131).
