/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"
#include "fio.h"
#include "trivia/config.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <dlfcn.h>
#endif

/** Number of calls to a synchronization primitive. */
static int sync_count;
/** File descriptor passed to the last synchronization call. */
static int sync_fd;
/** Primitive used by the last synchronization call. */
static int sync_op;

static void
record_sync(int fd, int op)
{
	++sync_count;
	sync_fd = fd;
	sync_op = op;
}

#if defined(__APPLE__)
/** System fcntl used to forward intercepted calls. */
static int
(*real_fcntl)(int fd, int cmd, ...);
/** Error to inject for F_FULLFSYNC after all interruptions, or 0. */
static int fullfsync_errno;
/** Number of F_FULLFSYNC calls to interrupt. */
static int fullfsync_eintr_count;

int
fcntl(int fd, int cmd, ...)
{
	if (cmd != F_FULLFSYNC) {
		char command[32];
		snprintf(command, sizeof(command), "%d", cmd);
		fail("unexpected command", command);
	}
	record_sync(fd, cmd);
	if (fullfsync_eintr_count > 0) {
		--fullfsync_eintr_count;
		errno = EINTR;
		return -1;
	}
	if (fullfsync_errno != 0) {
		errno = fullfsync_errno;
		return -1;
	}
	return real_fcntl(fd, cmd);
}
#else
/** System fsync bypassing the linker wrapper. */
int
__real_fsync(int fd);

int
__wrap_fsync(int fd)
{
	record_sync(fd, 0);
	return __real_fsync(fd);
}

#if defined(HAVE_FDATASYNC)
/** System fdatasync bypassing the linker wrapper. */
int
__real_fdatasync(int fd);

int
__wrap_fdatasync(int fd)
{
	record_sync(fd, 1);
	return __real_fdatasync(fd);
}
#endif
#endif

static void
check_sync_error(int (*sync_fn)(int), int fd, int expected_errno,
		 const char *name)
{
	errno = 0;
	int rc = sync_fn(fd);
	int saved_errno = errno;
	is(rc, -1, "%s returns the error", name);
	is(saved_errno, expected_errno, "%s preserves errno", name);
}

static void
check_sync(int (*sync_fn)(int), int fd, int expected_op, const char *name)
{
	sync_count = 0;
	is(sync_fn(fd), 0, "%s succeeds", name);
	is(sync_count, 1, "%s calls the primitive once", name);
	is(sync_fd, fd, "%s passes the file descriptor", name);
	is(sync_op, expected_op, "%s uses the expected primitive", name);
	check_sync_error(sync_fn, -1, EBADF, name);
	is(sync_count, 2, "%s calls the primitive on failure", name);
	is(sync_fd, -1, "%s passes the invalid file descriptor", name);
	is(sync_op, expected_op, "%s uses the expected primitive on failure",
	   name);
}

static void
test_sync(void)
{
	header();
#if defined(__APPLE__)
	plan(36);
	real_fcntl = dlsym(RTLD_NEXT, "fcntl");
	fail_if(real_fcntl == NULL);
#else
	plan(18);
#endif
	char filename[] = "./fio.XXXXXX";
	int fd = mkstemp(filename);
	fail_if(fd < 0);
	fail_if(write(fd, "data", 4) != 4);
#if defined(__APPLE__)
	check_sync(fio_fsync, fd, F_FULLFSYNC, "fio_fsync");
	check_sync(fio_fdatasync, fd, F_FULLFSYNC, "fio_fdatasync");

	sync_count = 0;
	fullfsync_eintr_count = 1;
	is(fio_fsync(fd), 0, "fio_fsync retries after EINTR");
	is(sync_count, 2, "fio_fsync calls F_FULLFSYNC twice");
	sync_count = 0;
	fullfsync_eintr_count = 1;
	is(fio_fdatasync(fd), 0, "fio_fdatasync retries after EINTR");
	is(sync_count, 2, "fio_fdatasync calls F_FULLFSYNC twice");

	int null_fd = open("/dev/null", O_WRONLY);
	fail_if(null_fd < 0);
	is(fio_fsync(null_fd), 0, "fio_fsync succeeds on /dev/null");
	is(fio_fdatasync(null_fd), 0, "fio_fdatasync succeeds on /dev/null");

	fullfsync_errno = ENODEV;
	check_sync_error(fio_fsync, fd, ENODEV, "fio_fsync on a regular file");
	check_sync_error(fio_fsync, -1, ENODEV, "fio_fsync when fstat fails");
	fullfsync_errno = ENOTTY;
	is(fio_fsync(null_fd), 0, "fio_fsync falls back on ENOTTY");
	check_sync_error(fio_fsync, fd, ENOTTY, "fio_fsync on a regular file");
	sync_count = 0;
	fullfsync_eintr_count = 2;
	fullfsync_errno = ENOTSUP;
	check_sync_error(fio_fsync, fd, ENOTSUP, "ENOTSUP after EINTR");
	is(sync_count, 3, "fio_fsync calls F_FULLFSYNC after two EINTRs");
	fullfsync_eintr_count = 0;
	fullfsync_errno = EIO;
	check_sync_error(fio_fsync, null_fd, EIO, "fio_fsync on /dev/null");
	fullfsync_errno = 0;
	fail_if(close(null_fd) != 0);
#else
	check_sync(fio_fsync, fd, 0, "fio_fsync");
#if defined(HAVE_FDATASYNC)
	check_sync(fio_fdatasync, fd, 1, "fio_fdatasync");
#else
	check_sync(fio_fdatasync, fd, 0, "fio_fdatasync");
#endif
#endif
	fail_if(close(fd) != 0);
	fail_if(unlink(filename) != 0);
	check_plan();
	footer();
}

int
main(void)
{
	header();
	plan(1);
	test_sync();
	int rc = check_plan();
	footer();
	return rc;
}
