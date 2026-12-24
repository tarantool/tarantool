## bugfix/core

* Fixed `csv_escape_field()` ignoring `buf_size` and `field_len`, which could overflow the destination buffer, read past the field, and truncate fields containing embedded NUL bytes.
