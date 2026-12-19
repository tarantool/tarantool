## bugfix/core

* Fixed a signed integer overflow in datetime construction from a map for
  dates outside the supported range -5879610-06-22..5879611-07-11. Such
  dates are now rejected (gh-13578).
