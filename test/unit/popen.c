#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <unistd.h>
#include <sys/resource.h>

#include "trivia/util.h"

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"

#include "coio.h"
#include "coio_task.h"
#include "memory.h"
#include "fiber.h"
#include "popen.h"
#include "say.h"

static char popen_child_path[PATH_MAX];

#define TEST_POPEN_COMMON_FLAGS			\
	(POPEN_FLAG_SETSID		|	\
	POPEN_FLAG_RESTORE_SIGNALS)

/**
 * A real return value of main_f(), see a comment in swim.c.
 */
static int test_result = 1;

static int
wait_exit(struct popen_handle *handle, int *state, int *exit_code)
{
	for (;;) {
		popen_state(handle, state, exit_code);
		if (*state == POPEN_STATE_EXITED ||
		    *state == POPEN_STATE_SIGNALED)
			break;
		fiber_sleep(0.1);
	}
	return 0;
}

static void
popen_write_exit(void)
{
	struct popen_handle *handle;
	char *child_argv[] = {
		popen_child_path,
		"read", "-n", "5",
		NULL,
	};

	const char data[] = "12345";
	int state, exit_code;

	struct popen_opts opts = {
		.argv		= child_argv,
		.nr_argv	= lengthof(child_argv),
		.env		= NULL,
		.flags		=
			POPEN_FLAG_FD_STDIN		|
			POPEN_FLAG_FD_STDOUT		|
			POPEN_FLAG_FD_STDERR		|
			TEST_POPEN_COMMON_FLAGS,
	};
	int rc;

	plan(6);
	header();

	handle = popen_new(&opts);
	ok(handle != NULL, "popen_new");
	if (handle == NULL)
		goto out;

	popen_state(handle, &state, &exit_code);

	ok(state == POPEN_STATE_ALIVE, "state %s",
	   popen_state_str(state));

	rc = popen_write_timeout(handle, (void *)data,
				 (int)strlen(data),
				 POPEN_FLAG_FD_STDOUT, 180);
	ok(rc == -1, "write flag check");

	rc = popen_write_timeout(handle, (void *)data,
				 (int)strlen(data),
				 POPEN_FLAG_FD_STDIN, 180);
	ok(rc == (int)strlen(data), "write to pipe");
	if (rc != (int)strlen(data))
		goto out_kill;

	rc = wait_exit(handle, &state, &exit_code);
	if (rc) {
		ok(false, "child wait");
		goto out_kill;
	}

	ok(state == POPEN_STATE_EXITED, "child exited");

out_kill:
	rc = popen_delete(handle);
	ok(rc == 0, "popen_delete");

out:
	footer();
	check_plan();
}

static void
popen_read_exit(void)
{
	struct popen_handle *handle;
	char *child_argv[] = {
		popen_child_path,
		"echo", "1 2 3 4 5",
		NULL,
	};

	int state, exit_code;
	char data[32] = { };

	struct popen_opts opts = {
		.argv		= child_argv,
		.nr_argv	= lengthof(child_argv),
		.env		= NULL,
		.flags		=
			POPEN_FLAG_FD_STDIN		|
			POPEN_FLAG_FD_STDOUT		|
			POPEN_FLAG_FD_STDERR		|
			TEST_POPEN_COMMON_FLAGS,
	};
	int rc;

	plan(5);
	header();

	handle = popen_new(&opts);
	ok(handle != NULL, "popen_new");
	if (handle == NULL)
		goto out;

	rc = wait_exit(handle, &state, &exit_code);
	if (rc) {
		ok(false, "child wait");
		goto out_kill;
	}
	ok(state == POPEN_STATE_EXITED, "child exited");

	rc = popen_read_timeout(handle, data, sizeof(data),
				POPEN_FLAG_FD_STDIN, 180);
	ok(rc == -1, "read flag check");

	rc = popen_read_timeout(handle, data, sizeof(data),
				POPEN_FLAG_FD_STDOUT, 180);
	ok(rc >= 9 && !strncmp(data, "1 2 3 4 5", 9), "read from pipe");

out_kill:
	rc = popen_delete(handle);
	ok(rc == 0, "popen_delete");

out:
	footer();
	check_plan();
}

static void
popen_kill(void)
{
	struct popen_handle *handle;
	char *child_argv[] = {
		popen_child_path,
		"loop",
		NULL,
	};

	int state, exit_code;

	struct popen_opts opts = {
		.argv		= child_argv,
		.nr_argv	= lengthof(child_argv),
		.env		= NULL,
		.flags		=
			POPEN_FLAG_FD_STDIN		|
			POPEN_FLAG_FD_STDOUT		|
			POPEN_FLAG_FD_STDERR		|
			TEST_POPEN_COMMON_FLAGS,
	};
	int rc;

	plan(4);
	header();

	handle = popen_new(&opts);
	ok(handle != NULL, "popen_new");
	if (handle == NULL)
		goto out;

	rc = popen_send_signal(handle, SIGTERM);
	ok(rc == 0, "popen_send_signal");
	if (rc != 0)
		goto out_kill;

	rc = wait_exit(handle, &state, &exit_code);
	if (rc) {
		ok(false, "child wait");
		goto out_kill;
	}
	ok(state == POPEN_STATE_SIGNALED, "child terminated");

out_kill:
	rc = popen_delete(handle);
	ok(rc == 0, "popen_delete");

out:
	footer();
	check_plan();
}

/**
 * Closing the inherited stdout makes the child log after the early signal
 * reset. Redirect stdout to /dev/null so the command can write after execve().
 */
static struct popen_handle *
popen_new_with_log_fd(int log_fd)
{
	char *child_argv[] = {popen_child_path, "echo", "hello", NULL};
	struct popen_opts opts = {
		.argv = child_argv,
		.nr_argv = lengthof(child_argv),
		.flags = POPEN_FLAG_RESTORE_SIGNALS | POPEN_FLAG_CLOSE_FDS |
			 POPEN_FLAG_FD_STDOUT_DEVNULL,
	};

	/* The boot logger always writes to stderr, ignoring log_set_fd(). */
	int old_log_level = say_get_log_level();
	say_logger_init(NULL, S_DEBUG, 0, "plain");
	int old_log_fd = log_get_fd();
	log_set_fd(log_fd);
	struct popen_handle *handle = popen_new(&opts);
	log_set_fd(old_log_fd);
	say_logger_free();
	say_set_log_level(old_log_level);
	return handle;
}

static void
popen_expect_success(struct popen_handle *handle)
{
	fail_unless(handle != NULL);
	int rc = popen_wait_timeout(handle, 5);
	int state, exit_code;
	popen_state(handle, &state, &exit_code);
	fail_unless(popen_delete(handle) == 0);
	fail_unless(rc == 0);
	is(state, POPEN_STATE_EXITED, "child state is %s",
	   popen_state_str(state));
	is(exit_code, EXIT_SUCCESS, "child status is %d", exit_code);
}

static void
popen_restore_sigpipe_after_setup(void)
{
	plan(2);
	header();

	/* Only the parent relies on the mask to survive its own log writes. */
	struct sigaction sa = { .sa_handler = SIG_DFL };
	struct sigaction old_sa;
	sigemptyset(&sa.sa_mask);
	fail_unless(sigaction(SIGPIPE, &sa, &old_sa) == 0);
	sigset_t mask, old_mask;
	sigemptyset(&mask);
	fail_unless(sigaddset(&mask, SIGPIPE) == 0);
	fail_unless(pthread_sigmask(SIG_BLOCK, &mask, &old_mask) == 0);

	/* With no reader, the setup log write generates SIGPIPE. */
	int log_pipe[2];
	fail_unless(pipe(log_pipe) == 0);
	fail_unless(close(log_pipe[0]) == 0);
	struct popen_handle *handle = popen_new_with_log_fd(log_pipe[1]);
	fail_unless(close(log_pipe[1]) == 0);
	/* Discard the parent's pending SIGPIPE before restoring the mask. */
	sa.sa_handler = SIG_IGN;
	fail_unless(sigaction(SIGPIPE, &sa, NULL) == 0);
	fail_unless(pthread_sigmask(SIG_SETMASK, &old_mask, NULL) == 0);
	fail_unless(sigaction(SIGPIPE, &old_sa, NULL) == 0);
	popen_expect_success(handle);

	footer();
	check_plan();
}

static void
popen_restore_sigxfsz_after_setup(void)
{
	plan(2);
	header();

	FILE *log_file = tmpfile();
	fail_unless(log_file != NULL);
	struct sigaction sa = { .sa_handler = SIG_IGN };
	struct sigaction old_sa;
	sigemptyset(&sa.sa_mask);
	fail_unless(sigaction(SIGXFSZ, &sa, &old_sa) == 0);
	/*
	 * Start with the log file at the size limit so its first write raises
	 * SIGXFSZ. Leave room for the coverage files the child writes on exit.
	 */
	struct rlimit old_limit;
	fail_unless(getrlimit(RLIMIT_FSIZE, &old_limit) == 0);
	const rlim_t max_size = 16 * 1024 * 1024;
	struct rlimit limit = old_limit;
	limit.rlim_cur = MIN(limit.rlim_cur, max_size);
	int log_fd = fileno(log_file);
	fail_unless(ftruncate(log_fd, limit.rlim_cur) == 0);
	fail_unless(lseek(log_fd, 0, SEEK_END) == (off_t)limit.rlim_cur);
	fail_unless(setrlimit(RLIMIT_FSIZE, &limit) == 0);
	struct popen_handle *handle = popen_new_with_log_fd(log_fd);
	fail_unless(setrlimit(RLIMIT_FSIZE, &old_limit) == 0);
	fail_unless(sigaction(SIGXFSZ, &old_sa, NULL) == 0);
	fail_unless(fclose(log_file) == 0);
	popen_expect_success(handle);

	footer();
	check_plan();
}

static void
popen_restore_signal(int signo)
{
	plan(4);
	header();

	struct sigaction sa = { .sa_handler = SIG_IGN };
	struct sigaction old_sa;
	sigemptyset(&sa.sa_mask);
	fail_unless(sigaction(signo, &sa, &old_sa) == 0);

	sigset_t mask, old_mask;
	sigemptyset(&mask);
	fail_unless(sigaddset(&mask, signo) == 0);
	fail_unless(pthread_sigmask(SIG_BLOCK, &mask, &old_mask) == 0);

	char signal_arg[16];
	snprintf(signal_arg, sizeof(signal_arg), "%d", signo);
	char *child_argv[] = {popen_child_path, "check-signal", signal_arg,
			     NULL, NULL};
	struct popen_opts opts = {
		.argv = child_argv,
		.nr_argv = lengthof(child_argv),
	};
	const unsigned int flags[] = {POPEN_FLAG_RESTORE_SIGNALS, 0};
	for (size_t i = 0; i < lengthof(flags); i++) {
		opts.flags = flags[i];
		bool restore = (opts.flags & POPEN_FLAG_RESTORE_SIGNALS) != 0;
		child_argv[3] = restore ? "default" : "inherit";
		struct popen_handle *handle = popen_new(&opts);
		fail_unless(handle != NULL);
		int rc = popen_wait_timeout(handle, 5);
		int state, exit_code;
		popen_state(handle, &state, &exit_code);
		fail_unless(popen_delete(handle) == 0);
		fail_unless(rc == 0);

		is(state, POPEN_STATE_EXITED, "child exited normally");
		is(exit_code, EXIT_SUCCESS, "signal %d was %s", signo,
		   restore ? "reset" : "inherited");
	}
	fail_unless(pthread_sigmask(SIG_SETMASK, &old_mask, NULL) == 0);
	fail_unless(sigaction(signo, &old_sa, NULL) == 0);

	footer();
	check_plan();
}

static int
main_f(va_list ap)
{
	const int signals[] = {
		SIGPIPE, SIGXFSZ, SIGUSR2, SIGABRT,
#ifdef SIGRTMAX
		SIGRTMAX,
#endif
	};
	plan(5 + lengthof(signals));
	header();

	popen_write_exit();
	popen_read_exit();
	popen_kill();
	for (size_t i = 0; i < lengthof(signals); ++i)
		popen_restore_signal(signals[i]);
	popen_restore_sigpipe_after_setup();
	popen_restore_sigxfsz_after_setup();

	ev_break(loop(), EVBREAK_ALL);

	footer();
	test_result = check_plan();

	return 0;
}

int
main(int argc, char *argv[])
{
#if 0
	say_logger_init(NULL, S_DEBUG, 0, "plain");
#endif
	memory_init();

	if (getenv("BUILDDIR") == NULL) {
		size_t size = sizeof(popen_child_path);
		strncpy(popen_child_path, "./test/unit/popen-child", size);
		popen_child_path[size-1] = '\0';
	} else {
		snprintf(popen_child_path, sizeof(popen_child_path),
			 "%s/test/unit/popen-child", getenv("BUILDDIR"));
	}

	fiber_init(fiber_c_invoke);
	popen_init();
	coio_init();
	coio_enable();

	if (!loop())
		panic("%s", "can't init event loop");

	struct fiber *test = fiber_new("main", main_f);
	fiber_wakeup(test);

	ev_now_update(loop());
	ev_run(loop(), 0);
	popen_free();
	fiber_free();
	memory_free();

	return test_result;
}
