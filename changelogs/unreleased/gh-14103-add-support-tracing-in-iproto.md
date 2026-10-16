## feature/box

* In the `tracer` module, the trace context is now preserved
  when using `net_box`, which allows for the continuation of span traces
  across network requests (gh-14103).
