## bugfix/datetime

* Fixed `datetime.parse()` keeping the timezone name from `%Z` when it is
  followed by `%z`, which produced an object with a name and an offset that
  contradict each other, e.g. `'05:30 MSK -0600'` with the format
  `'%H:%M %Z %z'` (gh-14254).
