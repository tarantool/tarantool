## bugfix/vinyl

* Preserve source version LSNs while building indexes, including rows read from
  prepared transactions. Roll back partial batch and multikey insertions, and
  retain concurrent changes during the final dump and recovery.
