## feature/lua

* Added EmmyLua annotations for the `box` transaction management
  functions: `box.begin()`, `box.commit()`, `box.rollback()`,
  `box.savepoint()`, `box.rollback_to_savepoint()`, `box.atomic()`,
  `box.on_commit()`, `box.on_rollback()`, and `box.is_in_txn()`
  (gh-13020).
