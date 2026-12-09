## bugfix/build

* Updated the bundled libcurl to 8.24.0. OpenSSL v4 is now supported, v3 or
  greater is required (gh-13360, gh-13292). `verify_host` now looks only at
  SAN, without falling back to CN.
