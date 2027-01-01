## bugfix/box

* Fixed a crash on insert into a space with a functional index that has more
  key parts than a tuple has fields (gh-14195).
