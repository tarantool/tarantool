## bugfix/datetime

* Fixed `datetime.parse()` failing to parse a timezone name for `%Z` when
  it is followed by other text, e.g. `'05:30 MSK 2020'` with the format
  `'%H:%M %Z %Y'` (gh-14254).
* Fixed `datetime.parse()` failing to parse a timezone name for `%Z` when
  it is followed by an ignorable suffix, e.g. `'2024-02-29 UTCx'` with
  the format `'%Y-%m-%d %Z'` (gh-13313).
