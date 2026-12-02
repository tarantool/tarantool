## bugfix/vinyl

* Improved performance of short `select` requests and `get` requests through
  secondary indexes when a Vinyl range contains many disk runs, especially
  when requests are served from the tuple cache (gh-13901).
