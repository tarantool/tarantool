## bugfix/box

* Fixed field type validation of MessagePack extensions with IDs above 31.
  Previously, such values could be accepted by `decimal`, `scalar` and other
  fields or rejected by `any` fields depending on the ID. Now they are
  accepted only by `any` fields (gh-13992).
