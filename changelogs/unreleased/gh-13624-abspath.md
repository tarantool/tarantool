## bugfix/core

* Fixed incorrect absolute path construction when the current working
  directory could not be resolved or the resulting path was longer than
  `PATH_MAX`. `package.setsearchroot()`, `box.cfg` `pid_file`, and file
  logging now fail with a proper error instead of using a bogus path, while
  long paths are constructed dynamically instead of corrupting memory
  (gh-13624).
