# Tarantool SQL: Behaviour of bind variables

* **Status**: In progress
* **Start date**: 03-11-2026
* **Authors**: Nina Rodicova @NinaRodicova nrodicova@gmail.com
* **Issues**: [#12733](https://github.com/tarantool/tarantool/issues/12733)
* **Target release**: 3.8.3, 3.9.1, 3.10.0.

## Background and motivation
[{":name": <..value1..>}, ..., <..value2..>]

- Bound variables are used in queries of this type:
  box.execute([[sql-query]], array of input parameters)
  Variables used in an SQL query (`:name`, `@name2`, `#name3`, `$1`, `?`)
  will be referred to in this document as **bind variables**,
  and the variables containing values from the array of **input parameters**.
  The array of input parameters accepts the following map format:
  [{":name": <..value1..>}, ..., <..value2..>]

- The following map API is used for named input parameters
  ([{":name": <..value..>}, ...],
  while for numeric and anonymous input parameters,
  the API used is: [<..value..>, ...]).

### Bind variable types

- Named variables. Always begin with `:`, `@`, or `#`
  (Example: `:a`, `@a`, `#a` - The prefix is part of the key,
   so these are 3 different variables.)
- Numbered variables. Begin with `$`, followed by a natural number
  (Example: `$1`, `$2`, `$10`)
- Anonymous variables. Consist of a single `?`
  (Example: `?`)

## Summary

The [patch](https://github.com/tarantool/tarantool/commit/bb0dd494862c20880f3b52b61f218b936d906635)
changed the rules of bind variables: a named bind variable now takes its value
only from a map with its name in array of input parameters.
A query written for the old rules can get `NULL` for a named bind variable
without any error, so, for example, an `UPDATE` can overwrite a field
with `NULL`. To prevent this, an error is raised when a named variable
is not found in the array of input parameters.
The option `sql_named_var_default_null` disables the error.

The rule for anonymous bind variables changes too: the n-th `?` takes the n-th
value of the array of input parameters. Currently
(after [patch](https://github.com/tarantool/tarantool/commit/bb0dd494862c20880f3b52b61f218b936d906635))
for each anonymous bind variable, the bind variable preceding it
in the SQL query is identified; the corresponding value for that preceding
bind variable is then located within an array of input parameters,
and the value immediately following it in that array of input parameters
is mapped to the anonymous bind variable.
Since mixing `?` with named and numbered bind variables is confusing
under any rule, it is prohibited by default.
The option `sql_mixed_anon_vars` allows it.

This RFC describes a fix of the bug [#12733](https://github.com/tarantool/tarantool/issues/12733),
not a new feature, so the changes go to patch releases as well
(see the target release).

### Old behaviour of bound variables

- Each named bind variable was mapped to a value from an array of
  input parameters with a corresponding name; if the name was not found,
  the value is taken from an array of input parameters at the number
  equal to its slot in SQL-query.

- The slot for bind variables was calculated in the following way.
  An anonymous bind variable got slot equal to the largest slot
  among the variables considered so far, plus one.
  If variable `?` is considered first, it got slot 1.
  A named bind variable got an slot equal to the largest slot among
  the variables considered so far, plus one. If a named variable is
  the first one to be considered, it got an slot of 1. A subsequent occurrence
  of a named bind variable got an slot equal to the slot of
  its previous occurrence.
  Each numbered bind variable $N got slot N.
  The order in which variables are processed is determined by the parser.

The example demonstrates the behavior of named bind variables in cases
where the names are found among the input parameters.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, :a, :b, :a, :b;| {{[':a'] = 1}, {[':b'] = 2}}| [1, 1, 2, 1, 2]|
 --------------------------------------------------------------------------
The names `:a` and `:b` are found in the array of
input parameters, so the bind variable `:a` is assigned
the value `:a` - value 1, and `:b` is assigned the value 2.

The next two examples demonstrate the behavior of named bind variables in cases
where the names are not found among the input parameters.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, :a, :b;        | {1, 2}                      | [1, 1, 2]      |
 --------------------------------------------------------------------------
The names `:a`, `:b` are not found among the input parameters,
therefore the bind variables `:a`, `:b` are looked up by slot in the SQL query.
Bind variable `:a` is the first among the bind variables in the SQL query,
so its slot is 1. A repeated occurrence of bind variable `:a`
also gets slot 1.
The value at slot 1 in the array of input parameters is the number 1,
so bind variable `:a` is bound to value 1. The bind variable `:b` gets an slot
one greater than the maximum among the preceding bind variables, in this case 2.
The value at slot 2 in the array of input parameters is the number 2,
so bind variable `:b` is bound to value 2.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $3, :a;            | {1, 2, 3, 4}                | [3, 4]         |
 --------------------------------------------------------------------------
The name `:a` is not found among the input parameters, so it is looked up
by slot within the SQL query. In the SQL query, bind variable `$3`
is assigned slot 3; the bind variable `:a` is assigned an slot one greater
than the maximum slot of the preceding bind variables;
in this example, that is 3 + 1 = 4. The value at slot 4 in the array of
input parameters is the number 4, so bind variable `:a` is bound to 4.

- If slot N is still unbound and the Nth input parameter is unnamed,
  then the bind variable `$N` is assigned to slot N and
  to the input parameter at position N.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $3, :a;            | {1, 2, 3, 4}                | [3, 4]         |
| SELECT $1, $2, $3, $4;    | {1, 2, 3, 4}                | [1, 2, 3, 4]   |
 --------------------------------------------------------------------------
In these examples, the slots for the numbered bind variables `$N` are unbound,
and the corresponding input parameters are not named,
so each variable is assigned to the Nth input parameter.

- If slot N is still unbound and the Nth input parameter is named,
  then the bind variable `$N` is assigned to slot N and takes the value `NULL`.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $2, :a;            | {321, {[':a'] = 123}}       | [null, 123]    |
| SELECT :a, $2;            | {321, {[':a'] = 123}}       | [123, null]    |
 --------------------------------------------------------------------------
Bind variable `$2` is assigned to the slot 2. Slot 2 is unbound
at the processing stage bind variable `$2` and second input parameter is named,
so bind varibale `$2` takes `NULL` value.

- If slot N was bound by another bind variable, then bind variable `$N`
  is assigned to this slot N and to the input parameter
  associated with slot N.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, $1;            | {123, {[':a'] = 1}}         | [1, 1]         |
 --------------------------------------------------------------------------
In this query bind variable `:a` has an slot equal to 1, because it is
the first bind variable in the query. The name `:a` is found in
the input parameters, so this bind variable is assigned the value 1
(second input paraneter).
Bind variable `$1` is bound to slot 1.
Slot 1 is bound to the bind variable `:a`,
so bind variable `$2` is assigned to slot 1 and takes the value 1.

- An anonymous bind variable got slot equal to the largest slot among
  the variables considered so far, plus one. If an anonymous bind variable
  is the first one in an SQL query, it is got the slot 1.
  An anonymous bind variable took the value of the array of input parameters
  at its slot.

The next examples demonstrate the behavior of numbered bind variables
in old behaviour.

The next example demonstrates the behavior of anonymous bind variables in cases
where the `?` is first bind variable in SQL query.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT ?, ?;              | {1, 43}                     | [1, 43]        |
 --------------------------------------------------------------------------
The first bind variable `?` is the first in the SQL query,
so it got an slot of 1.
The value at slot 1 in the array of input parameters is the number 1,
so first bind variable `?` is bound to value 1.
The second bind variable `?` got an slot equal to the largest
slot used before it plus one, in this case 1 + 1 = 2.
The value at slot 2 in the array of input parameters is the number 43,
so second bind variable `?` is bound to value 43.

The next examples demonstrate the behavior of anonymous bind variables in cases
where the `?` follows named bind variable.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, ?;             | {{[':a'] = 1}, 43}          | [1, 43]        |
 --------------------------------------------------------------------------
The bind variable `:a` is the first one in the SQL query,
so it got an slot of 1.
Bind variable `?` got an slot equal to the largest
slot used before it plus one, in this case 1 + 1 = 2.
The value at slot 2 in the array of input parameters is the number 43,
so bind variable `?` is bound to value 43.

 -----------------------------------------------------------------------------
| Query                     | Input parameters               | Result         |
|---------------------------|--------------------------------|----------------|
| SELECT :a, :b, :a, ?;     | {{[':a'] = 1}, {[':b'] = 2}, 3}| [1, 2, 1, 3]   |
 -----------------------------------------------------------------------------
The bind variable `:a`  got an slot 1, `:b` got an slot 2.
Bind variable `?` got an slot equal to the largest
slot used before it plus one, in this case 2 + 1 = 3.
The value at slot 3 in the array of input parameters is the number 3,
so bind variable `?` is bound to value 3.

The previous rules were not intuitive. There were also bugs in the code:

For example:

 ------------------------------------------------------------------------------
| Query               | Input parameters                     | Result          |
|---------------------|--------------------------------------|-----------------|
| SELECT #a, ?, :a;   | {111, {['#a'] = 222}, {[':a'] = 333}}| [222, null, 333]|
 ------------------------------------------------------------------------------
According to these rules, the bind variable `?` should be assigned slot 2 and
bound to the value 222. However, due to a bug in the code,
it is bound to the value `NULL`.

### Current behaviour of bind variables

After the [patch](https://github.com/tarantool/tarantool/commit/bb0dd494862c20880f3b52b61f218b936d906635)
the following rules apply:

- Each named bind variable was mapped to a value from an array
  of input parameters with a corresponding name.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, :a, :b;        | {{[':b'] = 2}, {[':a'] = 1}}| [1, 1, 2]      |
 --------------------------------------------------------------------------
The names `:a` and `:b` are found in the array of input parameters,
so the bind variable `:a` is assigned the value `:a` - value 1,
and `:b` is assigned the value 2.


- If a named bind variable from the query is not found in the array of
  input parameters, with a corresponding name, it takes the value `NULL`.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a;                | {1}                         | [null]         |
 --------------------------------------------------------------------------
The name `:a` is not found in array of input parameters,
so bind variable `:a` takes the value `NULL`.

- Each numbered bind variable ($N) corresponds to a value from the array
  of input parameters at position N.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $1, $3, $2;        | {4, 5, 6}                   | [4, 6, 5]      |
 --------------------------------------------------------------------------
The bind variable `$1` takes value from input parameters at position 1,
it is value 4.
The bind variable `$3` takes value from input parameters at position 3,
it is value 6.
The bind variable `$2` takes value from input parameters at position 2,
it is value 5.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, $1;            | {{[':a'] = 1}}              | [1, 1]         |
 --------------------------------------------------------------------------
This example shows that the value of a named parameter can also be accessed
using the corresponding numbered bind variable. The bind variable `$1`
is assigned the parameter from input parameters at position 1,
it is {[':a'] = 1}, so `$1` takes value 1.

The examples next demonstrate the difference between old and current behavior.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $1, :a;            | {1, {[':a'] = 123}}         | [1, 123]       |
 --------------------------------------------------------------------------
The bind variable `$1` takes value from input parameters at position 1,
it is value 1.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT $2, :a;            | {321, {[':a'] = 123}}       | [123, 123]     |
| SELECT :a, $2;            | {321, {[':a'] = 123}}       | [123, 123]     |
 --------------------------------------------------------------------------
The bind variable `$2` takes value from input parameters at position 2,
it is value 123.

In old behaviour this numbered bind variables take values `NULL`.

- For each anonymous bind variable, the bind variable preceding it
  in the SQL query is identified; the corresponding value for that preceding
  bind variable is then located within an array of input parameters,
  and the value immediately following it in that array of input parameters
  is mapped to the anonymous bind variable.
  If an anonymous bind variable is the first one in the query,
  it is mapped to the first value from input parameters.

The next examples demonstrate the behavior of anonymous bind variables in
current behaviour.

A case where an anonymous bind variable appears first in a query.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT ?, ?, ?, ?;        | {1, 2, 3, 4}                | [1, 2, 3, 4]   |
 --------------------------------------------------------------------------
The first variable is assigned the first input parameter - value 1.
For the second anonymous variable, a parameter corresponding to the preceding
bind variable in the SQL query is found; it is parameter number 1.
The second anonymous variable is assigned to the next input parameter, value 2.
For the third anonymous variable, a parameter corresponding to the preceding
bind variable in the SQL query is found; it is parameter number 2.
The third anonymous variable is assigned to the next input parameter, value 3.
For the fourth anonymous variable, a parameter corresponding to the preceding
bind variable in the SQL query is found; it is parameter number 3.
The fourth anonymous variable is assigned to the next input parameter, value 4.

A case where an anonymous bind variable doesn't appear first in a query.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a, ?;             | {{[':a'] = 1}, 43}          | [1, 43]        |
 --------------------------------------------------------------------------
For the anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter {[':a'] = 1}. The anonymous bind variable is assigned to
the next input parameter, value 43.

A case where anonymous variables are intermixed with others variables.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT ?, :a, ?;          | {1, {[':a'] = 5}, 2}        | [1, 5, 2]      |
 --------------------------------------------------------------------------
The first variable is assigned the first input parameter - value 1.
For the second anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter {[':a'] = 5}. The second anonymous bind variable is assigned to
the next input parameter, value 2.

 -----------------------------------------------------------------------------
| Query                     | Input parameters               | Result         |
|---------------------------|--------------------------------|----------------|
| SELECT :a, :b, :a, ?, ?;  | {{[':a'] = 1}, {[':b'] = 2}, 3}| [1, 2, 1, 2, 3]|
 -----------------------------------------------------------------------------
For the first anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter {[':a'] = 1}. The first anonymous bind variable is assigned to
the next input parameter, value 2.
For the second anonymous variable, a parameter corresponding to the preceding
bind variable in the SQL query is found; it is parameter number 2.
The second anonymous variable is assigned to the next input parameter, value 3.
This example demonstrates the difference between the old and current behavior.
In the old behavior, the first `?` takes the value 3,
whereas in the current behavior, it takes the value 2.

The next example illustrates the differences between the old behavior and
the current behavior.

 --------------------------------------------------------------------------
| Query            | Input parameters                     | Result         |
|------------------|--------------------------------------|----------------|
| SELECT #a, ?, :a;| {111, {['#a'] = 222}, {[':a'] = 333}}| [222, 333, 333]|
 --------------------------------------------------------------------------
In the current behavior, for the anonymous bind variable,
a parameter corresponding to the preceding bind variable
in the SQL query is found;
it is parameter {['#a'] = 222}. The anonymous bind variable is assigned to
the next input parameter, value 333.
In the old behavior, due to a bug, `?` takes a `NULL` value.

This example is provided to demonstrate the differences in behaviour
anonymous bind variables between the current and
the new behavior, which is described in the following section.

 ---------------------------------------------------------------------
| Query                         | Input parameters  | Result          |
|-------------------------------|-------------------|-----------------|
| SELECT :a, ?, $3, ?, :b, ?, ?;| {2, {[':a'] = 1}, | [1, 3, 3, 4, 4, |
|                               |  3, {[':b'] = 4}} |  null, null]    |
 ---------------------------------------------------------------------
For the first anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter {[':a'] = 1}. The first anonymous bind variable is assigned to
the next input parameter, value 3.
For the second anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter {[':b'] = 4}. The second anonymous bind variable is assigned to
the next input parameter, value `NULL`, because parameter `:b` is last in array.
For the third anonymous bind variable, a parameter corresponding
to the preceding bind variable in the SQL query is found;
it is parameter `NULL`. The third anonymous bind variable is assigned to
the next input parameter, value `NULL`.


## Detailed design

### Error when a named variable is not found in an array of input parameters

**Breaking change**

- If a named bind variable from a query is not found in the array of
  input parameters, an error will be thrown. This error is necessary to prevent
  the unintentional overwriting of tables with `NULL` values when upgrading
  to a newer version of Tarantool.
  Such an issue could arise because a query like `([[select :a]], {1})`
  previously resulted in the value `1` being recorded, rather than `NULL`.
  This error does not apply to numbered or anonymous variables (they take on
  a `NULL` value without an error if no corresponding parameter is found for
  them in the array of input parameters).
 ------------------------------------------------------------------------------
| Query                     | Input parameters    | Result                     |
|---------------------------|---------------------|----------------------------|
| SELECT :a;                | {1}                 | No value for parameter ':a'|
| SELECT $1;                | {}                  | [null]                     |
| SELECT ?;                 | {}                  | [null]                     |
 ------------------------------------------------------------------------------

- This error message is intended to protect against the unintentional
  overwriting of data. Requests that explicitly assign `NULL` will not
  trigger this error.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a;                | {{[':a'] = box.NULL}}       | [null]         |
 --------------------------------------------------------------------------

- An option `sql_named_var_default_null` will be introduced that
  allows this error to be disabled. In that case
  (`sql_named_var_default_null` == true) the value of named bind variable `:a`
  becomes `NULL`.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a;                | {1}                         | [null]         |
 --------------------------------------------------------------------------

### Error when mixing anonymous variables and variables of other types (named or numbered) in a single query

**Breaking change**

- By default, using a mix of anonymous and other types of bind variables
  in a single query will be prohibited (mixing numbered and named variables
  is permitted).
  An error will be thrown if such a mix is used. Checking for a mixture
  of variables of different types will take place at the preparation phase.
  Using an additional check at execution phase can help avoid
  the following situation: a prepared statement is created, and subsequently,
  the ability to intermix variables is disabled; but the prepared statement
  still executes without any errors. And using a check during
  the preparation phase will make the API more intuitive.
 -----------------------------------------------------------------------------
| Query                | Input parameters    | Result                         |
|----------------------|---------------------|--------------------------------|
| SELECT :a, ?, $3, ?; | {2, {[':a'] = 1}, 3,| Mixing anonymous variables with|
|                      |  {[':b'] = 4}}      | other types of variables       |
|                      |                     | is not permitted               |
 -----------------------------------------------------------------------------

- An option (`sql_mixed_anon_vars`) will be introduced that disables this
  error. When using this option (`sql_mixed_anon_vars` == true),
  the query will work like this.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT ?, :a;             | {1, {[':a'] = 5}}           | [1, 5]         |
 --------------------------------------------------------------------------

- A check for a mixture of variables of different types is performed during
  the preparation phase. If the `sql_mixed_anon_vars` option is set to `true`
  during the preparation phase, the result of this check is stored.
  Consequently, if the option is subsequently changed during
  the execution phase, there is no need to repeat the check.

### New behavior for anonymous bind variables

**Breaking change**

- New rules for anonymous bind variables: the first anonymous bind variable
  corresponds to the first value from the array of input parameters,
  the second to the second value, the n-th to the n-th value, and so on.
  The change is that a `?` appearing in an SQL query immediately after `:a` will
  now take on the value of parameter that follows the last preceding `?`
  in the array of input parameters, rather than the value that follows parameter
  with name `:a` in that array.
  It is breaking when the mixed variables are allowed.

 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT ?, ?, ?, ?;        | {1, 2, 3, 4}                | [1, 2, 3, 4]   |
 --------------------------------------------------------------------------
The example demonstrates the behavior of anonymous bind variables
in the suggested version.

The next examples are provided to demonstrate the differences in behaviour
anonymous bind variables between the suggested, current and old behavior.

Suggested version:

 --------------------------------------------------------------------------
| Query                         | Input parameters  | Result               |
|-------------------------------|-------------------|----------------------|
| SELECT :a, ?, $3, ?, :b, ?, ?;| {2, {[':a'] = 1}, | [1, 2, 3, 1, 4, 3, 4]|
|                               | 3, {[':b'] = 4}}  |                      |
 --------------------------------------------------------------------------
The first anonymous variable corresponds to the first element of the array: 2.
The second anonymous variable corresponds to the second element of the array: 1.
The third anonymous variable corresponds to the third element of the array: 3.
The fourth anonymous variable corresponds to the fourth element of the array: 4.

Current version:

 -------------------------------------------------------------------
| Query                         | Input parameters | Result         |
|-------------------------------|------------------|----------------|
| SELECT :a, ?, $3, ?, :b, ?, ?;| {2, {[':a'] = 1},| [1, 3, 3, 4, 4,|
|                               | 3, {[':b'] = 4}} |  null, null]   |
 -------------------------------------------------------------------
The first anonymous variable corresponds to the value after `:a`
in the array: 3.
The second anonymous variable corresponds to the value after `$3`
in the array: 4. The third anonymous variable corresponds to the value
after `:b` in the array: `NULL`. The fourth anonymous variable corresponds
to the value after third `?` in the array: `NULL`.

Old version:

 -------------------------------------------------------------------------
| Query                         | Input parameters | Result               |
|-------------------------------|------------------|----------------------|
| SELECT :a, ?, $3, ?, :b, ?, ?;| {2, {[':a'] = 1},| [1, null, 3, null, 4,|
|                               | 3, {[':b'] = 4}} |  null, null]         |
 -------------------------------------------------------------------------
The values of the first and second anonymous variables are bugs.
The third anonymous variable is matched with the value at slot 6 in the array,
which is `NULL`; and the fourth anonymous variable is matched with the value
at slot 7 in the array, which is also `NULL`.

## Rationale and alternatives

### Alternative to introducing option for named bind variable

Alternative to introducing option for named bind variable is introduce
the option for all variables.

If this scenario is implemented, the following situation could arise:
disabling the error for numbered or anonymous variables also results
in the error being disabled for named bind variables, which could lead to
unintentional overwriting with `NULL` values.

 - If a variable of any type from a query is not found in the array of values,
   an error will be thrown.
 ------------------------------------------------------------------------------
| Query                     | Input parameters | Result                        |
|---------------------------|------------------|-------------------------------|
| SELECT :a;                | {1}              | No value for parameter ':a'   |
| SELECT $1;                | {}               | No value for parameter '$1'   |
| SELECT ?;                 | {}               | No value for parameter '?'    |
 ------------------------------------------------------------------------------

- An option `sql_var_default_null` will be introduced that
  allows this error to be disabled. In that case
  (`sql_var_default_null` == true) the values of variables become `NULL`.
 --------------------------------------------------------------------------
| Query                     | Input parameters            | Result         |
|---------------------------|-----------------------------|----------------|
| SELECT :a;                | {1}                         | [null]         |
| SELECT $1;                | {}                          | [null]         |
| SELECT ?;                 | {}                          | [null]         |
 --------------------------------------------------------------------------

### Alternatives to changing behaviour of anonymous bind variables

- Retain current behavior for anonymous bind variables:
  for each anonymous variable, the variable preceding it in the SQL query
  was identified; the corresponding value for that preceding variable
  was then located within an array of values, and the value immediately
  following it in that array was mapped to the anonymous variable.
  If an anonymous variable was the first one in the query,
  it was mapped to the first value in the array.

- This behavior is an alternative, as it is not trivial to calculate
  the position of `?`, especially if there is a named bind variable
  before the `?`.
