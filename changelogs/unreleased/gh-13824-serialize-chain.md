## bugfix/lua

* Fixed a crash or a hang when a `__serialize` metamethod returns the object
  itself or starts an endless chain of objects. Now an error is raised if more
  than 128 `__serialize` functions are called to convert one value (gh-13824).
