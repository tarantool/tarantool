## bugfix/config

* Fixed a bug when a user password changed in the `credentials` section
  was not applied on configuration reload if `security.auth_type` is
  `pap-sha256`. The old password kept working (gh-13863).
