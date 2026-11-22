-- luacheck: ignore 212 unused arguments: this file only holds annotations.
---@diagnostic disable: missing-return

---There are some major problems with using Lua `nil` values in tables.
---For example, you cannot correctly assess the length of a table that is not
---a sequence.
---
---**Example:**
---
---```tarantoolsession
---tarantool> t = {0, nil, 1, 2, nil}
------
---...
---
---tarantool> t
------
---- - 0
---  - null
---  - 1
---  - 2
---...
---
---tarantool> #t
------
---- 4
---...
---```
---
---The console output of `t` processes `nil` values in the middle and at the
---end of the table differently. This is due to undefined behavior.
---
---To avoid this problem, use Tarantool's `box.NULL` constant instead of
---`nil`. `box.NULL` is a placeholder for a `nil` value in tables to
---preserve a key without a value.
---
---**Using box.NULL**
---
---`box.NULL` is a value of the `cdata` type representing a NULL pointer.
---It is similar to `msgpack.NULL`, `json.NULL` and `yaml.NULL`. So it is
---some not `nil` value, even if it is a pointer to NULL.
---
---Use `box.NULL` only with capitalized NULL (`box.null` is incorrect).
---
---Technically speaking, `box.NULL` equals to `ffi.cast('void *', 0)`.
---
---**Example:**
---
---```tarantoolsession
---tarantool> t = {0, box.NULL, 1, 2, box.NULL}
------
---...
---
---tarantool> t
------
---- - 0
---  - null # cdata
---  - 1
---  - 2
---  - null # cdata
---...
---
---tarantool> #t
------
---- 5
---...
---```
---
---**Distinction of nil and box.NULL**
---
---Use the expression `if x == nil` to check if `x` is either a `nil` or a
---`box.NULL`.
---
---To check whether `x` is a `nil` but not a `box.NULL`, use the following
---condition expression:
---
---```lua
---type(x) == 'nil'
---```
---
---If it is true, then `x` is a `nil`, but not a `box.NULL`.
---
---You can use the following for `box.NULL`:
---
---```lua
---x == nil and type(x) == 'cdata'
---```
---
---If the expression above is true, then `x` is a `box.NULL`.
---
---By converting data to different formats (JSON, YAML, msgpack), you shall
---expect that it is possible that `nil` in sparse arrays will be converted to
---`box.NULL`.
---
---```tarantoolsession
---tarantool> type(({1, nil, 2})[2])
------
---- nil
---...
---
---tarantool> type(json.decode(json.encode({1, nil, 2}))[2])
------
---- cdata
---...
---```
---
---Use the explicit comparison `x == nil` for checking for NULL in nullable
---values. It will detect both `nil` and `box.NULL`.
---@type ffi.cdata*
---@diagnostic disable-next-line: missing-fields
local NULL = {}

---Execute a function, provided it has not been executed before. A passed
---value is checked to see whether the function has already been executed.
---If it has been executed before, nothing happens. If it has not been
---executed before, the function is invoked.
---
---The `key` will be stored in the `_schema` system space after `box.once()`
---is called in order to prevent a double run. These keys are global per
---replica set. So a simultaneous call of `box.once()` with the same key on
---two instances of the same replica set may succeed on both of them, but it
---will lead to a transaction conflict.
---
---**Warning:** If an error occurs inside `box.once()` when initializing a
---database, you can re-execute the failed `box.once()` block without
---stopping the database. The solution is to delete the `once` object from
---the `_schema` system space.
---
---**Example:**
---
---```tarantoolsession
---app:instance001> box.space._schema:select{}
------
---- - - ['oncebye']
---  - ['oncehello']
---  - ['replicaset_name', 'replicaset001']
---  - ['replicaset_uuid', '72d2d9bf-5d9f-48c4-ba80-9d657e128fee']
---  - ['version', 3, 1, 0]
---...
---
---app:instance001> box.space._schema:delete('oncehello')
------
---- ['oncehello']
---...
---
---app:instance001> box.once('hello', function() end)
------
---...
---
---app:instance001> box.space._schema:select{}
------
---- - - ['oncebye']
---  - ['oncehello']
---  - ['replicaset_name', 'replicaset001']
---  - ['replicaset_uuid', '72d2d9bf-5d9f-48c4-ba80-9d657e128fee']
---  - ['version', 3, 1, 0]
---...
---```
---@generic T, U
---@param key string A value that will be checked.
---@param func fun(...: T...): U... A function to execute.
---@param ... T... Arguments that must be passed to the function.
---@return U... results of the function.
local function once(key, func, ...) end

---Take a snapshot of all data and store it in the snapshot directory.
---
---To take a snapshot, Tarantool first enters the delayed garbage collection
---mode for all data. In this mode, the garbage collector does not remove
---files that were created before the snapshot started. To preserve
---consistency of the primary key used to iterate over tuples, a
---copy-on-write technique is employed.
---
---Since a snapshot is written sequentially, you can expect a very high write
---performance. You may restrict the speed with the
---`snapshot.snap_io_rate_limit` configuration option.
---
---As long as there are changes to the parent index memory through concurrent
---updates, there are going to be page splits, so some extra free memory is
---needed to run this command. 10% of `memtx_memory` is, on average,
---sufficient. This statement waits until a snapshot is taken and returns
---the operation result.
---
---**Example:**
---
---```tarantoolsession
---tarantool> box.info.version
------
---- 1.7.0-1216-g73f7154
---...
---
---tarantool> box.snapshot()
------
---- ok
---...
---
---tarantool> box.snapshot()
------
---- error: can't save snapshot, errno 17 (File exists)
---...
---```
---
---In vinyl, inserted data is stacked in memory until the `vinyl_memory`
---limit is reached. Then vinyl automatically dumps it to the disk.
---`box.snapshot()` forces this dump in order to have the ability to recover
---from this checkpoint.
---@return 'ok' | nil Result 'ok' if the snapshot is taken.
local function snapshot() end

---@alias box.txn_isolation
---| 'best-effort'
---| 'read-committed'
---| 'read-confirmed'
---| 'linearizable'

---@class box.txn_options
---@field timeout? number A timeout in seconds after which the transaction is
---    rolled back.
---@field txn_isolation? box.txn_isolation The transaction isolation level.
---@field is_sync? boolean Whether the transaction is synchronous.
---@field wait? boolean Whether to wait for the transaction to finish.

---@class box.savepoint
---@field csavepoint ffi.cdata* The internal savepoint descriptor.
---@field txn_id number The transaction identifier.

---Begin the transaction. Disable implicit yields until the transaction ends.
---Signal that writes to the write-ahead log will be deferred until the
---transaction ends.
---
---**Possible errors:** an error if this operation is not permitted because
---there is already an active transaction, if memory cannot be allocated, or
---if the timeout is exceeded.
---
---@param opts? box.txn_options Transaction options.
local function begin(opts) end

---End the transaction and make all its data-change operations permanent.
---
---**Possible errors:** an error and transaction abort in case of a conflict,
---an error if the operation fails to write to disk, or an error if memory
---cannot be allocated.
---@param opts? table Transaction options.
---@return nil
local function commit(opts) end

---End the transaction, but cancel all its data-change operations.
---
---An explicit call to functions outside `box.space` that always yield, such
---as `fiber.sleep()` or `fiber.yield()`, will have the same effect.
---@param opts? table Transaction options.
---@return nil
local function rollback(opts) end

---Return a descriptor of a savepoint, which can be used later by
---`box.rollback_to_savepoint(savepoint)`.
---
---Savepoints can only be created while a transaction is active, and they are
---destroyed when a transaction ends.
---
---@return box.savepoint Savepoint the savepoint descriptor.
local function savepoint() end

---Do not end the transaction, but cancel all its data-change and
---`box.savepoint()` operations that were done after the specified savepoint.
---
---@param savepoint box.savepoint A savepoint returned by `box.savepoint()`.
local function rollback_to_savepoint(savepoint) end

---Execute a function, acting as if the function starts with an implicit
---`box.begin()` and ends with an implicit `box.commit()` if successful, or
---ends with an implicit `box.rollback()` if there is an error.
---
---@overload fun(func: function, ...: any): any...
---@overload fun(opts: box.txn_options, func: function, ...: any): any...
---@param opts_or_func box.txn_options|function Transaction options or a
---    function to execute.
---@param func? function The function to execute when options are passed.
---@param ... any Arguments passed to the function.
---@return any ... result of the function passed to `atomic()`.
local function atomic(opts_or_func, func, ...) end

---Define a trigger for execution when a transaction ends due to an event such
---as `box.commit`.
---
---The trigger function may take an iterator parameter. The trigger function
---should not access any database spaces. If the trigger execution fails and
---raises an error, the effect is severe and should be avoided -- use Lua's
---`pcall()` mechanism around code that might fail.
---
---`box.on_commit()` must be invoked within a transaction, and the trigger
---ceases to exist when the transaction ends.
---
---@param trigger fun(iterator: any) The trigger function.
---@param old_trigger? fun(iterator: any) An existing trigger function to
---    replace.
---@return function|nil Result the installed trigger or nil.
local function on_commit(trigger, old_trigger) end

---Define a trigger for execution when a transaction ends due to an event such
---as `box.rollback`.
---
---The parameters and warnings are exactly the same as for `box.on_commit()`.
---
---@param trigger fun(iterator: any) The trigger function.
---@param old_trigger? fun(iterator: any) An existing trigger function to
---    replace.
---@return function|nil Result the installed trigger or nil.
local function on_rollback(trigger, old_trigger) end

---Return whether a transaction is in progress.
---
---@return boolean Result true if a transaction is in progress, otherwise
---    false.
local function is_in_txn() end

---Return the current transaction identifier.
---
---@return number? Result the transaction identifier or nil if there is no
---    active transaction.
local function txn_id() end

---@class box.lib
---The `box.lib` submodule.
---
---@field load fun(name: string): table Load a C module.

---@type box.lib
---@diagnostic disable-next-line: missing-fields
local box_lib = {}

---@type table<string|integer, box.sequence_object>
---@diagnostic disable-next-line: missing-fields
local box_sequence = {}

---@type table<string|integer, any>
---@diagnostic disable-next-line: missing-fields
local box_func = {}

---@type table<string, integer>
---@diagnostic disable-next-line: missing-fields
local box_txn_isolation_level = {}

---@class box.prepared_table
---Methods and metadata of a prepared SQL statement.
---
---@field stmt_id integer An identifier generated by a hash of the statement
---    string.
---@field param_count integer The number of parameters.
---@field params table<string, string> Parameter descriptions: parameter name
---    to type.
---@field metadata? table<string, string> Result set metadata: column name to
---    type. Present only for SELECT or PRAGMA statements.
---@field execute fun(self: box.prepared_table, params?: table): table Execute
---    the prepared statement.
---@field unprepare fun(self: box.prepared_table) Unprepare the statement.

---Execute the SQL statement contained in the `sql` parameter.
---
---For some statements the returned value contains a `rowcount` field and,
---for statements that generate values for PRIMARY KEY AUTOINCREMENT columns,
---an `autoincrement_id` field. For SELECT or PRAGMA statements the returned
---value is a result set containing `metadata` and `rows` fields.
---
---@overload fun(stmt_id: integer, params?: table): table
---@param sql string An SQL statement.
---@param params? table<string, any>|any[] Values for placeholders in the
---    statement.
---@return table Result the statement result.
local function execute(sql, params) end

---Prepare the SQL statement contained in the `sql` parameter.
---
---Compiling takes a significant amount of time, so preparing a statement
---improves performance when the statement is executed many times.
---
---@param sql string An SQL statement.
---@return box.prepared_table Result the prepared statement object.
local function prepare(sql) end

---Unprepare the prepared SQL statement with the specified identifier.
---
---@param stmt_id integer Prepared statement identifier.
---@return nil
---@return box.error_object? err The error object if the operation fails.
local function unprepare(stmt_id) end

---@class box.watcher
---A watcher handle returned by `box.watch()`.
---
---@field unregister fun(self: box.watcher) Unregister the watcher.

---@alias box.system_event
---| 'box.id' identification of the instance.
---| 'box.status' generic information about the instance status.
---| 'box.election' the most recent writable leader information.
---| 'box.schema' schema-related data.
---| 'box.shutdown' whether there is an active shutdown request.

---Subscribe to events broadcast by a local host.
---
---The watcher callback takes two arguments: the key name and the current key
---value. The callback is always invoked in a new fiber and is never executed
---in parallel with itself.
---
---@param key box.system_event|string The key name of the event to subscribe
---    to.
---@param func function The callback to invoke when the key value is updated.
---@return box.watcher Result a watcher handle with an `unregister()` method.
local function watch(key, func) end

---Return the current value of a given notification key.
---
---This is an alternative to `box.watch()` when the caller only needs the
---current value without subscribing to future changes.
---
---@param key string The key name.
---@return any Result the key value.
local function watch_once(key) end

---Update the value of a particular key and notify all key watchers of the
---update.
---
---@param key string The key name of the event.
---@param value any Data that can be encoded in MsgPack.
---@return nil
local function broadcast(key, value) end

---@class box.schema.sequence.create_options
---@field start? integer The STARTS WITH value. Default: 1.
---@field min? integer The MINIMUM value. Default: 1.
---@field max? integer The MAXIMUM value. Default: 9223372036854775807.
---@field cycle? boolean The CYCLE value. Default: false.
---@field cache? integer The CACHE value. Currently ignored. Default: 0.
---@field step? integer The INCREMENT BY value. Default: 1.

---@class box.schema.sequence
---All functions related to sequences require appropriate privileges.
---
---@field create fun(name: string,
---    opts?: box.schema.sequence.create_options): box.sequence_object,
---    string?
---Create a new sequence generator.

---@class box.sequence_object
---A sequence object returned by `box.schema.sequence.create()`.
---
---@field next fun(self: box.sequence_object): integer Generate and return the
---    next value.
---@field alter fun(self: box.sequence_object,
---    opts: box.schema.sequence.create_options) Change sequence options.
---@field reset fun(self: box.sequence_object) Reset the sequence state.
---@field set fun(self: box.sequence_object, value: integer) Set the new
---    previous value.
---@field current fun(self: box.sequence_object): integer Return the last
---    retrieved value.
---@field drop fun(self: box.sequence_object) Drop the sequence.

---@class box.schema.space
---@field create fun(name: string,
---    opts?: table): box.space_object, string Create a space.

---@class box.schema.user
---@field create fun(name: string, opts?: table) Create a user.
---@field drop fun(name: string, opts?: table) Drop a user.
---@field exists fun(name: string, opts?: table): boolean Check if a user
---    exists.
---@field grant fun(user: string, privileges: string|string[],
---    object_type?: string, object_name?: string,
---    opts?: table) Grant privileges.
---@field revoke fun(user: string, privileges: string|string[],
---    object_type?: string, object_name?: string,
---    opts?: table) Revoke privileges.
---@field enable fun(name: string, opts?: table) Grant usage and session
---    permissions.
---@field disable fun(name: string, opts?: table) Revoke usage and session
---    permissions.
---@field password fun(name: string): string Get a password hash.
---@field passwd fun(name: string, password: string, opts?: table) Set a user
---    password.
---@field info fun(name?: string): table Get user privileges.

---@class box.schema.role
---@field create fun(name: string, opts?: table) Create a role.
---@field drop fun(name: string, opts?: table) Drop a role.
---@field exists fun(name: string, opts?: table): boolean Check if a role
---    exists.
---@field grant fun(role: string, privileges: string|string[],
---    object_type?: string, object_name?: string,
---    opts?: table) Grant privileges.
---@field revoke fun(role: string, privileges: string|string[],
---    object_type?: string, object_name?: string,
---    opts?: table) Revoke privileges.
---@field info fun(name?: string): table Get role privileges.

---@class box.schema.func
---@field create fun(name: string, opts?: table) Create a function tuple.
---@field drop fun(name: string, opts?: table) Drop a function tuple.
---@field exists fun(name: string, opts?: table): boolean Check if a
---    function tuple exists.
---@field reload fun(name: string): boolean Reload a C module with its
---    functions.

---@class box.schema
---@field space box.schema.space The `box.schema.space` namespace.
---@field user box.schema.user The `box.schema.user` namespace.
---@field role box.schema.role The `box.schema.role` namespace.
---@field func box.schema.func The `box.schema.func` namespace.
---@field sequence box.schema.sequence The `box.schema.sequence` namespace.
---@field create_space fun(name: string,
---    opts?: table): box.space_object, string Create a space (alias for
---    box.schema.space.create).
---@field upgrade fun() Upgrade a database.
---@field downgrade fun(version: string) Downgrade a database.
---@field downgrade_issues fun(version: string): string[] List downgrade
---    issues for the specified Tarantool version.
---@field downgrade_versions fun(): string[] List available downgrade
---    versions.

---@type box.schema
---@diagnostic disable-next-line: missing-fields
local schema = {}

---@type box.session
---@diagnostic disable-next-line: missing-fields
local box_session = {}

---@type box.read_view
---@diagnostic disable-next-line: missing-fields
local box_read_view = {}

---@type box.backup
---@diagnostic disable-next-line: missing-fields
local box_backup = {}

---@type box.ctl
---@diagnostic disable-next-line: missing-fields
local box_ctl = {}

---@type box.error
---@diagnostic disable-next-line: missing-fields
local box_error = {}

---@type box.index
---@diagnostic disable-next-line: missing-fields
local box_index = {}

---@type box.info
---@diagnostic disable-next-line: missing-fields
local box_info = {}

---@type box.iproto
---@diagnostic disable-next-line: missing-fields
local box_iproto = {}

---@type box.slab
---@diagnostic disable-next-line: missing-fields
local box_slab = {}

---@type box.runtime
---@diagnostic disable-next-line: missing-fields
local box_runtime = {}

---@type box.space
---@diagnostic disable-next-line: missing-fields
local box_space = {}

---@type box.stat
---@diagnostic disable-next-line: missing-fields
local box_stat = {}

---@type box.tuple
---@diagnostic disable-next-line: missing-fields
local box_tuple = {}

---@type box.cfg
---@diagnostic disable-next-line: missing-fields
local box_cfg = {}

---As well as executing Lua chunks or defining your own functions, you can
---exploit Tarantool's storage functionality with the `box` module and its
---submodules.
---
---Every submodule contains one or more Lua functions. A few submodules
---contain members as well as functions. The functions allow data definition
---(create alter drop), data manipulation (insert delete update upsert
---select replace), and introspection (inspecting contents of spaces,
---accessing server configuration).
---
---To catch errors that functions in box submodules may throw, use `pcall`.
---
---The contents of the `box` module can be inspected at runtime with `box`,
---with no arguments. The `box` module contains:
---
---**Backups**
---
---The `box.backup` submodule contains functions that are helpful for backup
---in certain situations.
---
---**Configuration**
---
---The `box.cfg` submodule is used for specifying server configuration
---parameters.
---
---**Errors**
---
---The `box.error` submodule is used to work with errors in an application.
---It can get information about the last error or raise custom errors.
---
---**Event watchers**
---
---The `box` module contains features related to event subscriptions, also
---known as watchers. An event is a state change or a system update. A state
---is an internally stored key-value pair; its value can be encoded as
---MsgPack. A watcher is a callback invoked when a state change occurs.
---
---A watcher callback takes two arguments: the key name and the current key
---value. It is always invoked in a new fiber, so it is allowed to yield. A
---watcher callback is never executed in parallel with itself.
---
---System events have names starting with the reserved `box.` prefix:
---`box.id`, `box.status`, `box.election`, `box.schema` and `box.shutdown`.
---
---**Functions for SQL**
---
---The `box` module contains functions related to SQL. `box.execute()` makes
---SQL statements callable from Lua routines. `box.prepare()` compiles an SQL
---statement and returns a prepared statement object that can be executed
---multiple times.
---
---**Indexes**
---
---The `box.index` submodule provides read-only access for index definitions
---and index keys. Indexes are contained in `box.space.<space>.index` within
---each space object and provide an API for ordered iteration over tuples.
---
---**Instance information**
---
---The `box.info` submodule provides access to information about a running
---Tarantool instance.
---
---**IPROTO**
---
---The `box.iproto` submodule provides the ability to work with the network
---subsystem of Tarantool and extend the IPROTO functionality from Lua.
---
---**Read views**
---
---The `box.read_view` submodule contains functions related to read views.
---
---**Schema**
---
---The `box.schema` submodule has data-definition functions for spaces,
---users, roles, function tuples and sequences.
---
---**Example:**
---
---```lua
---s = box.schema.space.create('tester')
---box.schema.user.create('user', {password = 'secret'})
---box.schema.user.grant('user', 'read,write', 'space', 'tester')
---```
---
---**Sequences**
---
---An introduction to sequences is in the Sequences section of the Data model
---chapter. All functions related to sequences require appropriate privileges.
---
---**Example:**
---
---```lua
---s = box.schema.sequence.create(
---               'S2',
---               {start=100,
---               min=100,
---               max=200,
---               cache=100000,
---               cycle=false,
---               step=100
---               })
---s:alter({step=6})
---s:next()
---s:reset()
---s:set(150)
---s:drop()
---```
---**Server control**
---
---The `box.ctl` submodule contains functions for controlling the server
---state, recovery and triggers.
---
---**Slab allocator**
---
---The `box.slab` submodule provides access to slab allocator statistics.
---`box.runtime.info()` reports memory usage for the Lua runtime.
---
---**Spaces**
---
---The `box.space` submodule implements CRUD operations and contains space
---objects and system spaces.
---
---**Stat**
---
---The `box.stat` submodule provides access to request and network
---statistics.
---
---**Transaction management**
---
---The `box` module contains functions for transaction management. The
---requests in a transaction must be sent to a server as a single block: put
---them in a function, put them all on one line, or use a delimiter so that
---multi-line requests are handled together.
---
---All database operations in a transaction should use the same storage engine.
---Data-definition requests which change an index or a format are not allowed
---inside transactions except as the first request after `box.begin()`.
---
---**Tuples**
---
---The `box.tuple` submodule provides read-only access to tuple objects.
---
---@class box
box = {
    ---The `box.session` submodule.
    session = box_session,
    ---The `box.cfg` submodule.
    cfg = box_cfg,
    ---The `box.tuple` submodule.
    tuple = box_tuple,
    ---The `box.stat` submodule.
    stat = box_stat,
    ---The `box.space` submodule.
    space = box_space,
    ---The `box.slab` submodule.
    slab = box_slab,
    ---The `box.runtime` submodule.
    runtime = box_runtime,
    ---The `box.iproto` submodule.
    iproto = box_iproto,
    ---The `box.info` submodule.
    info = box_info,
    ---The `box.index` submodule.
    index = box_index,
    ---The `box.error` submodule.
    error = box_error,
    ---The `box.ctl` submodule.
    ctl = box_ctl,
    ---The `box.backup` submodule.
    backup = box_backup,
    ---The `box.read_view` submodule.
    read_view = box_read_view,
    ---The `box.schema` submodule.
    schema = schema,
    ---The `box.lib` submodule.
    lib = box_lib,
    ---A table of all sequences indexed by name and ID.
    sequence = box_sequence,
    ---A table of all persistent functions indexed by name and ID.
    func = box_func,
    ---Create a local watcher.
    watch = watch,
    ---Get the current key value.
    watch_once = watch_once,
    ---Update a state and notify all key watchers.
    broadcast = broadcast,
    ---Make SQL statements callable from Lua functions.
    execute = execute,
    ---Prepare an SQL statement.
    prepare = prepare,
    ---Unprepare the prepared SQL statement.
    unprepare = unprepare,
    ---Begin the transaction.
    begin = begin,
    ---End the transaction and save all changes.
    commit = commit,
    ---End the transaction and discard all changes.
    rollback = rollback,
    ---Get a savepoint descriptor.
    savepoint = savepoint,
    ---Do not end the transaction and discard all changes made after a
    ---savepoint.
    rollback_to_savepoint = rollback_to_savepoint,
    ---Execute a function, treating it as a transaction.
    atomic = atomic,
    ---Define a trigger that will be activated by box.commit.
    on_commit = on_commit,
    ---Define a trigger that will be activated by box.rollback.
    on_rollback = on_rollback,
    ---State whether a transaction is in progress.
    is_in_txn = is_in_txn,
    ---Return the current transaction identifier.
    txn_id = txn_id,
    ---A table of transaction isolation levels and their aliases.
    txn_isolation_level = box_txn_isolation_level,
    ---Execute a function, provided it has not been executed before.
    once = once,
    ---Take a snapshot and return 'ok' | nil.
    snapshot = snapshot,
    ---A placeholder for a nil value in tables.
    NULL = NULL,
}

return box
