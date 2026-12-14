## bugfix/sql

* Changed rules for anonymous bound variables. Now the first anonymous variable
  corresponds to the first value from the array of input parameters,
  the second to the second value,
  the n-th to the n-th value, and so on (gh-13939).
