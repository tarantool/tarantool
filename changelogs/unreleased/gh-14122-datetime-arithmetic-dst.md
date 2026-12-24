## bugfix/datetime

* Fixed a bug when adding an interval to a datetime object, or subtracting
  one from it, near a daylight saving time transition could result in a wrong
  timestamp and timezone offset (gh-14122).
