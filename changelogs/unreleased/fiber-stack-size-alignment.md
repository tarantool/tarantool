## bugfix/build

* The `FIBER_STACK_SIZE` CMake option now correctly aligns values already
  aligned to a multiple of 4 KiB, without adding an extra 4 KiB (gh-14139). The
  default fiber stack size is changed back from 516 KiB to 512 KiB.
