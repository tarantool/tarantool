# This module provides a CMake configuration variable to set
# fiber stack size. If no value is given the default size equals
# to 512Kb (see [1] and [2] for more info). Possible types of values
# are described below.
# The given size is converted to bytes and aligned up to be
# multiple of 4Kb. As a result the corresponding define value is
# propagated to the sources.
# 1. https://github.com/tarantool/tarantool/issues/3418
# 2. https://github.com/tarantool/security/issues/153

if (ENABLE_ASAN AND CMAKE_BUILD_TYPE STREQUAL "Debug" AND
    CMAKE_C_COMPILER_ID MATCHES "Clang")
    set(FIBER_STACK_SIZE "1Mb" CACHE STRING "Fiber stack size")
    set(FIBER_STACK_SIZE_IN_BYTES_MIN 1048576)
else()
    set(FIBER_STACK_SIZE "512Kb" CACHE STRING "Fiber stack size")
    set(FIBER_STACK_SIZE_IN_BYTES_MIN 524288)
endif()

# Possible values of the stack size:
# * Just a bunch of digits: the size is given in bytes
# * Digits with "KB"|"Kb" suffix: the size is given in kilobytes
# * Digits with "MB"|"Mb" suffix: the size is given in megabytes
# All other values are considered as invalid.
if(FIBER_STACK_SIZE MATCHES "^([0-9]+)$")
    set(FIBER_STACK_SIZE_IN_BYTES ${CMAKE_MATCH_1})
elseif(FIBER_STACK_SIZE MATCHES "([0-9]+)K[bB]$")
    math(EXPR FIBER_STACK_SIZE_IN_BYTES "${CMAKE_MATCH_1} << 10")
elseif(FIBER_STACK_SIZE MATCHES "([0-9]+)M[bB]$")
    math(EXPR FIBER_STACK_SIZE_IN_BYTES "${CMAKE_MATCH_1} << 20")
else()
    message(FATAL_ERROR "Invalid size of the fiber stack")
endif()

# XXX: Align the stack size in bytes up to be multiple of 4Kb.
math(EXPR FIBER_STACK_SIZE_IN_BYTES
    "((${FIBER_STACK_SIZE_IN_BYTES} + 4095) >> 12) << 12")

# See the rationale for the minimal fiber stack size in [1] and [2].
if(FIBER_STACK_SIZE_IN_BYTES LESS FIBER_STACK_SIZE_IN_BYTES_MIN)
    message(FATAL_ERROR "[SetFiberStackSize] Minimal fiber stack size is"
        " ${FIBER_STACK_SIZE_IN_BYTES_MIN},"
        " but ${FIBER_STACK_SIZE} is given as a default")
else()
    message(STATUS "[SetFiberStackSize] Default fiber stack size: "
        " ${FIBER_STACK_SIZE} (adjusted to ${FIBER_STACK_SIZE_IN_BYTES} bytes)")
endif()

# Propagate the value to the sources.
add_definitions(-DFIBER_STACK_SIZE_DEFAULT=${FIBER_STACK_SIZE_IN_BYTES})

# XXX: Unset variables to avoid spoiliing CMake environment.
unset(FIBER_STACK_SIZE_IN_BYTES_MIN)
unset(FIBER_STACK_SIZE_IN_BYTES)
unset(FIBER_STACK_SIZE)
