## bugfix/build

* Updated the bundled nghttp2 to 1.71.0, which fixes CVE-2024-28182:
  the unbounded CPU usage when a server floods the client with tiny
  HTTP/2 CONTINUATION frames (gh-12321).
