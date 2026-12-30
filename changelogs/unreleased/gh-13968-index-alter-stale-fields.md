## bugfix/box

* Fixed the Lua index object keeping the `unique` or `dimension` field after
  `index:alter()` changed the index type to one without this option
  (gh-13968).
