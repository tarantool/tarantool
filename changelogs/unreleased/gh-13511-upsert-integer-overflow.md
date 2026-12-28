## bugfix/box

* Fixed a bug when an integer overflow in an arithmetic `upsert` operation
  corrupted the field if it had already been changed by a previous operation
  of the same request (gh-13511).
