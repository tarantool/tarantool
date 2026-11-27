## bugfix/lua

* Fixed setting and reading the `SO_RCVTIMEO` and `SO_SNDTIMEO` socket options
  on Linux and macOS. Applications can now set a timeout in seconds, including
  fractional values, and read it back (gh-13808).
