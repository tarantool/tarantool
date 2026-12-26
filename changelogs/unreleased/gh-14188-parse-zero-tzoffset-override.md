## bugfix/datetime

* Fixed `datetime.parse()` overriding an explicit zero timezone offset
  (`+0000`, `-0000`, `+00:00`) defined in the parsed string with the
  `tzoffset` or `tz` arguments. The same override affected the Zulu `Z`
  suffix in `strptime`-like format parsing (`%z`), which is now kept as
  is too (gh-14188).
