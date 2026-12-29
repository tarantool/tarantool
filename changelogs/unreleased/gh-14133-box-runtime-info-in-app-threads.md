## feature/core

* Exposed `box.runtime.info()` to application threads. In an application thread
  it only reports `lua` and `tuple` memory usage; `used` and `maxalloc` are
  still available only in the main thread (gh-14133).
