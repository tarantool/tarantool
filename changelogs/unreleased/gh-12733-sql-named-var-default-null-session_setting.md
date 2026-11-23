## bugfix/sql

* Now an error is raised when a named bind variable has no value. The new
  `sql_named_var_default_null` session setting disables the error (gh-12733).
