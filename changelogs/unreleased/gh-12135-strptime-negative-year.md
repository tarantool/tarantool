## bugfix/datetime

* Fixed `datetime.parse()` mishandling the year `-1` for the `%g`/`%y` and
  `%G`/`%Y` format specifiers. Without an explicit century the year was
  ignored and the default (1970) was used, and the year was treated as 0
  within the given century. Now `-1` is parsed like other negative
  values: as 99 within a century for two-digit formats (1999 when the
  century is not given) and as -1 for four-digit formats.
* Fixed `datetime.parse()` ignoring the century `-1` for `%G`/`%Y` values
  from -100 to -199. For example, `-150` was parsed as 1950 instead of -150
  (gh-12135).
