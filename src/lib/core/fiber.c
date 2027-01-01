/*
 * Copyright 2010-2016, Tarantool AUTHORS, please see AUTHORS file.
 *
 * Redistribution and use in source and binary forms, with or
 * without modification, are permitted provided that the following
 * conditions are met:
 *
 * 1. Redistributions of source code must retain the above
 *    copyright notice, this list of conditions and the
 *    following disclaimer.
 *
 * 2. Redistributions in binary form must reproduce the above
 *    copyright notice, this list of conditions and the following
 *    disclaimer in the documentation and/or other materials
 *    provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY <COPYRIGHT HOLDER> ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
 * TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL
 * <COPYRIGHT HOLDER> OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT,
 * INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
 * BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
 * LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF
 * THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */
#include "fiber.h"

#include <trivia/config.h>
#include <trivia/util.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pmatomic.h>
#include <tarantool_ev.h>

#include "assoc.h"
#include "memory.h"
#include "trigger.h"
#include "errinj.h"
#include "clock.h"
#include "tt_sigaction.h"
#include "tt_static.h"

extern void cord_on_yield(void);

static struct fiber_slice zero_slice = {.warn = 0.0, .err = 0.0};

/**
 * ASAN build is slow. Turn slice check off to suppress noisy failures
 * on exceeding slice limit in this case.
 */
#if ENABLE_ASAN
static struct fiber_slice default_slice = {
	.warn = TIMEOUT_INFINITY,
	.err = TIMEOUT_INFINITY,
};
#else
static struct fiber_slice default_slice = {.warn = 0.5, .err = 1.0};
#endif

pid_t fiber_sigurg_pid = -1;

/** Number of cord-threads still running right now. */
static int cord_count = 0;

static inline void
clock_stat_add_delta(struct clock_stat *stat, uint64_t clock_delta)
{
	stat->delta += clock_delta;
}

/**
 * Calculate the exponential moving average for the clock deltas
 * per loop iteration. The coeffitient is 1/16.
 */
static inline uint64_t
clock_diff_accumulate(uint64_t acc, uint64_t delta)
{
	return delta / 16 + 15 * acc / 16;
}

static inline void
clock_stat_update(struct clock_stat *stat, double nsec_per_clock)
{
	stat->acc = clock_diff_accumulate(stat->acc, stat->delta);
	stat->prev_delta = stat->delta;
	stat->cputime += stat->delta * nsec_per_clock;
	stat->delta = 0;
}

static inline void
clock_stat_reset(struct clock_stat *stat)
{
	stat->acc = 0;
	stat->delta = 0;
	stat->prev_delta = 0;
	stat->cputime = 0;
}

static void
cpu_stat_start(struct cpu_stat *stat)
{
	stat->prev_clock = clock_monotonic64();
	/*
	 * We want to measure thread cpu time here to calculate
	 * each fiber's cpu time, so don't use libev's ev_now() or
	 * ev_time() since they use either monotonic or realtime
	 * system clocks.
	 */
	stat->prev_cputime = clock_thread64();
}

static inline void
cpu_stat_reset(struct cpu_stat *stat)
{
	cpu_stat_start(stat);
}

static uint64_t
cpu_stat_on_csw(struct cpu_stat *stat)
{
	uint64_t delta, clock = clock_monotonic64();
	/*
	 * Just in case. On Linux CLOCK_MONOTONIC guarantee that the
	 * time returned by consecutive calls to clock_gettime will not
	 * go backwards, however for other systems it might not be true.
	 */
	if (clock < stat->prev_clock)
		delta = 0;
	else
		delta = clock - stat->prev_clock;

	stat->prev_clock = clock;
	return delta;
}

static double
cpu_stat_end(struct cpu_stat *stat, struct clock_stat *cord_clock_stat)
{
	double nsec_per_clock = 0;
	uint64_t delta_time = clock_thread64();
	if (delta_time > stat->prev_cputime && cord_clock_stat->delta > 0) {
		delta_time -= stat->prev_cputime;
		nsec_per_clock = (double)delta_time / cord()->clock_stat.delta;
	}
	return nsec_per_clock;
}

#include <valgrind/memcheck.h>

static int (*fiber_invoke)(fiber_func f, va_list ap);

#if ENABLE_ASAN
#include <sanitizer/asan_interface.h>

#define ASAN_START_SWITCH_FIBER(fake_stack_save, will_switch_back, bottom,     \
				size)					       \
	/*								       \
	 * When leaving a fiber definitely, NULL must be passed as the first   \
	 * argument so that the fake stack is destroyed.		       \
	 */								       \
	void *fake_stack_save = NULL;					       \
	__sanitizer_start_switch_fiber((will_switch_back) ? &fake_stack_save   \
							  : NULL,	       \
                                       (bottom), (size))
#if ASAN_INTERFACE_OLD
#define ASAN_FINISH_SWITCH_FIBER(fake_stack_save) \
	__sanitizer_finish_switch_fiber(fake_stack_save)
#else
#define ASAN_FINISH_SWITCH_FIBER(fake_stack_save) \
	__sanitizer_finish_switch_fiber(fake_stack_save, NULL, NULL)
#endif

#else
#define ASAN_START_SWITCH_FIBER(fake_stack_save, will_switch_back, bottom, size)
#define ASAN_FINISH_SWITCH_FIBER(fake_stack_save)
#endif

static inline int
fiber_madvise(void *addr, size_t len, int advice)
{
	int rc = 0;

	ERROR_INJECT(ERRINJ_FIBER_MADVISE, {
		errno = ENOMEM;
		rc = -1;
	});

	if (rc != 0 || madvise(addr, len, advice) != 0) {
		diag_set(SystemError, "fiber madvise failed");
		return -1;
	}
	return 0;
}

static int
fiber_mprotect(void *addr, size_t len, int prot)
{
	struct errinj *inj = errinj(ERRINJ_FIBER_MPROTECT, ERRINJ_INT);
	if (inj != NULL && inj->iparam == prot) {
		errno = ENOMEM;
		goto error;
	}
	if (mprotect(addr, len, prot) != 0)
		goto error;
	return 0;
error:
	diag_set(SystemError, "fiber mprotect failed");
	return -1;
}

/**
 * Sets an alternative signal stack.
 *
 * We use an alternative signal stack so that we can print the stack trace on
 * stack overflow, which makes the current stack unusable. This function should
 * be called in each thread because the SIGSEGV signal is thread-directed.
 * At thread exit, one should call signal_stack_free() to free the stack set by
 * this function.
 *
 * We skip this for ASAN because it installs its own signal stack.
 */
static void
signal_stack_init(struct cord *cord)
{
#ifndef ENABLE_ASAN
	stack_t stack;
	stack.ss_flags = 0;
	/* SIGSTKSZ doesn't seem to be enough for libunwind. */
	stack.ss_size = 4 * SIGSTKSZ;
	stack.ss_sp = xmalloc(stack.ss_size);
	cord->signal_stack = NULL;
	if (sigaltstack(&stack, &cord->prev_signal_stack) != 0) {
		say_syserror("sigaltstack");
		free(stack.ss_sp);
		return;
	}
	cord->signal_stack = stack.ss_sp;
	/* Darwin can check ss_size even with SS_DISABLE set. */
	if (cord->prev_signal_stack.ss_flags & SS_DISABLE) {
		cord->prev_signal_stack = (stack_t){
			.ss_flags = SS_DISABLE,
			.ss_size = MINSIGSTKSZ,
		};
	}
#else
	(void)cord;
#endif
}

/**
 * Frees the cord's signal stack and restores the previous settings if the cord
 * still owns the registered stack.
 */
static void
signal_stack_free(struct cord *cord)
{
#ifndef ENABLE_ASAN
	if (cord->signal_stack == NULL)
		return;
	stack_t stack;
	if (sigaltstack(NULL, &stack) != 0) {
		say_syserror("sigaltstack");
		return;
	}
	if (!(stack.ss_flags & SS_DISABLE) &&
	    stack.ss_sp == cord->signal_stack &&
	    sigaltstack(&cord->prev_signal_stack, NULL) != 0) {
		/* The kernel can still use this stack. */
		say_syserror("sigaltstack");
		return;
	}
	free(cord->signal_stack);
	cord->signal_stack = NULL;
#else
	(void)cord;
#endif
}

static __thread bool fiber_top_enabled = false;

#ifdef ENABLE_BACKTRACE
#ifndef NDEBUG
__thread bool fiber_leak_backtrace_enable = true;
#else
__thread bool fiber_leak_backtrace_enable = false;
#endif
#endif

#ifdef ABORT_ON_LEAK
__thread bool fiber_abort_on_gc_leak = true;
#else
__thread bool fiber_abort_on_gc_leak = false;
#endif

#ifdef ENABLE_BACKTRACE
static __thread bool fiber_parent_backtrace_enabled;
#endif /* ENABLE_BACKTRACE */

/**
 * An action performed each time a context switch happens.
 * Used to count each fiber's processing time.
 */
#if ENABLE_UB_SANITIZER
static inline void
clock_set_on_csw(struct fiber *caller)
  __attribute__((no_sanitize("signed-integer-overflow")));
#endif
static inline void
clock_set_on_csw(struct fiber *caller)
{
	caller->csw++;

	if (!fiber_top_enabled)
		return;

	uint64_t delta = cpu_stat_on_csw(&cord()->cpu_stat);

	clock_stat_add_delta(&cord()->clock_stat, delta);
	clock_stat_add_delta(&caller->clock_stat, delta);
}

/*
 * Defines a handler to be executed on exit from cord's thread func,
 * accessible via cord()->on_exit (normally NULL). It is used to
 * implement cord_cojoin.
 */
struct cord_on_exit {
	void (*callback)(void*);
	void *argument;
};

/*
 * A special value distinct from any valid pointer to cord_on_exit
 * structure AND NULL. This value is stored in cord()->on_exit by the
 * thread function prior to thread termination.
 */
static const struct cord_on_exit cord_on_exit_sentinel = { NULL, NULL };
#define CORD_ON_EXIT_WONT_RUN (&cord_on_exit_sentinel)

static struct cord main_cord;
__thread struct cord *cord_ptr = NULL;
pthread_t main_thread_id;

static size_t page_size;
static int stack_direction;

#ifndef FIBER_STACK_SIZE_DEFAULT
#error "Default fiber stack size is not set"
#endif

enum {
	/* The minimum requested fiber stack size in bytes. */
	FIBER_STACK_SIZE_MINIMAL = 16384,
	/* Minimum usable space after excluding the guard and slab metadata. */
	FIBER_STACK_SIZE_USABLE_MIN = 8192,
	/* Stack pointer alignment required by the coroutine ABI. */
	FIBER_STACK_ALIGNMENT = 16,
	/* Stack size watermark in bytes. */
	FIBER_STACK_SIZE_WATERMARK = 65536,
};

/** Default fiber attributes */
static const struct fiber_attr fiber_attr_default = {
       .stack_size = FIBER_STACK_SIZE_DEFAULT,
       .flags = FIBER_DEFAULT_FLAGS
};

#ifdef HAVE_MADV_DONTNEED
/*
 * Random values generated with uuid.
 * Used for stack poisoning.
 */
static const uint64_t poison_pool[] = {
	0x74f31d37285c4c37, 0xb10269a05bf10c29,
	0x0994d845bd284e0f, 0x9ffd4f7129c184df,
	0x357151e6711c4415, 0x8c5e5f41aafe6f28,
	0x6917dd79e78049d5, 0xba61957c65ca2465,
};

/*
 * We poison by 8 bytes as it's natural for stack
 * step on x86-64. Also 128 byte gap between poison
 * values should cover common cases.
 */
#define POISON_SIZE	(sizeof(poison_pool) / sizeof(poison_pool[0]))
#define POISON_OFF	(128 / sizeof(poison_pool[0]))

#endif /* HAVE_MADV_DONTNEED */

void
fiber_attr_create(struct fiber_attr *fiber_attr)
{
       *fiber_attr = fiber_attr_default;
}

struct fiber_attr *
fiber_attr_new(void)
{
	struct fiber_attr *fiber_attr = malloc(sizeof(*fiber_attr));
	if (fiber_attr == NULL)  {
		diag_set(OutOfMemory, sizeof(*fiber_attr),
			 "runtime", "fiber attr");
		return NULL;
	}
	fiber_attr_create(fiber_attr);
	return fiber_attr;
}

void
fiber_attr_delete(struct fiber_attr *fiber_attr)
{
	free(fiber_attr);
}

int
fiber_attr_setstacksize(struct fiber_attr *fiber_attr, size_t stack_size)
{
	/*
	 * Reserve space for the usable stack and for the guard page aligned
	 * past the slab header.
	 */
	size_t min_stack_size = 2 * (size_t)small_getpagesize() +
				FIBER_STACK_SIZE_USABLE_MIN;
	if (stack_size < MAX(FIBER_STACK_SIZE_MINIMAL, min_stack_size)) {
		errno = EINVAL;
		diag_set(SystemError, "stack size is too small");
		return -1;
	}
	fiber_attr->stack_size = stack_size;
	if (stack_size != FIBER_STACK_SIZE_DEFAULT) {
		fiber_attr->flags |= FIBER_CUSTOM_STACK;
	} else {
		fiber_attr->flags &= ~FIBER_CUSTOM_STACK;
	}
	return 0;
}

size_t
fiber_attr_getstacksize(struct fiber_attr *fiber_attr)
{
	return fiber_attr != NULL ? fiber_attr->stack_size :
				    fiber_attr_default.stack_size;
}

void
fiber_on_stop(struct fiber *f)
{
	/*
	 * The most common case is when the list is empty. Do an
	 * inlined check before calling trigger_run().
	 */
	if (rlist_empty(&f->on_stop))
		return;
	if (trigger_run(&f->on_stop, f) != 0)
		panic("On_stop triggers can't fail");
	/*
	 * All on_stop triggers are supposed to remove themselves.
	 * So as no to waste time on that here, and to make them
	 * all work uniformly.
	 */
	assert(rlist_empty(&f->on_stop));
}

static void
fiber_recycle(struct fiber *fiber);

static void
fiber_stack_recycle(struct fiber *fiber);

static void
fiber_delete(struct cord *cord, struct fiber *f);

/**
 * Try to delete a fiber right now or later if can't do now. The latter happens
 * for self fiber - can't delete own stack.
 */
static void
cord_add_garbage(struct cord *cord, struct fiber *f);

/**
 * Reset slice for currently running fiber.
 * The function is used on yields by main cord.
 */
static inline void
cord_reset_slice(struct fiber *f)
{
	cord()->call_time = clock_lowres_monotonic();
	struct fiber_slice new_slice = cord()->max_slice;
	if ((f->flags & FIBER_CUSTOM_SLICE) != 0)
		new_slice = f->max_slice;
	cord()->slice = new_slice;
}

/**
 * True if a fiber with `fiber_flags` can be reused.
 * A fiber can not be reused if it is somehow non-standard.
 */
static bool
fiber_is_reusable(uint32_t fiber_flags)
{
	/* For now we can not reuse fibers with custom stack size. */
	return (fiber_flags & FIBER_CUSTOM_STACK) == 0;
}

/**
 * Transfer control to callee fiber.
 */
static void
fiber_call_impl(struct fiber *callee)
{
	struct fiber *caller = fiber();
	struct cord *cord = cord();

	/* Ensure we aren't switching to a fiber parked in fiber_loop */
	assert(callee->f != NULL && callee->fid != 0);
	assert(callee->flags & FIBER_IS_READY || callee == &cord->sched);
	assert(! (callee->flags & FIBER_IS_DEAD));
	/*
	 * Ensure the callee was removed from cord->ready list.
	 * If it wasn't, the callee will observe a 'spurious' wakeup
	 * later, due to a fiber_wakeup() performed in the past.
	 */
	assert(rlist_empty(&callee->state));
	assert(caller);
	assert(caller != callee);
	assert((caller->flags & FIBER_IS_RUNNING) != 0);
	assert((callee->flags & FIBER_IS_RUNNING) == 0);

	caller->flags &= ~FIBER_IS_RUNNING;
	cord->fiber = callee;
	callee->flags = (callee->flags & ~FIBER_IS_READY) | FIBER_IS_RUNNING;

	cord_reset_slice(callee);

	ASAN_START_SWITCH_FIBER(asan_state, 1,
				callee->stack,
				callee->stack_size);
	coro_transfer(&caller->ctx, &callee->ctx);
	ASAN_FINISH_SWITCH_FIBER(asan_state);
}

void
fiber_call(struct fiber *callee)
{
	struct fiber *caller = fiber();
	assert(! (caller->flags & FIBER_IS_READY));
	assert(rlist_empty(&callee->state));
	assert(! (callee->flags & FIBER_IS_READY));

	/** By convention, these triggers must not throw. */
	if (! rlist_empty(&caller->on_yield))
		trigger_run(&caller->on_yield, NULL);

	cord_on_yield();

	clock_set_on_csw(caller);
	callee->caller = caller;
	callee->flags |= FIBER_IS_READY;
	caller->flags |= FIBER_IS_READY;
	fiber_call_impl(callee);
}

void
fiber_start(struct fiber *callee, ...)
{
	va_start(callee->f_data, callee);
	fiber_call(callee);
	va_end(callee->f_data);
}

static void
fiber_make_ready(struct fiber *f)
{
	/**
	 * Do nothing if the fiber is already in cord->ready
	 * list *or* is in the call chain created by
	 * fiber_schedule_list(). While it's harmless to re-add
	 * a fiber to cord->ready, even if it's already there,
	 * but the same game is deadly when the fiber is in
	 * the callee list created by fiber_schedule_list().
	 *
	 * To put it another way, fiber_make_ready() is a 'request' to
	 * schedule the fiber for execution, and once it is executing
	 * the 'make ready' request is considered complete and it must be
	 * removed.
	 */
	assert((f->flags & (FIBER_IS_DEAD | FIBER_IS_READY)) == 0);
	struct cord *cord = cord();
	if (rlist_empty(&cord->ready)) {
		/*
		 * ev_feed_event(EV_CUSTOM) gets scheduled in the
		 * same event loop iteration, and we rely on this
		 * for quick scheduling. For a wakeup which
		 * actually can invoke a poll() in libev,
		 * use fiber_sleep(0)
		 */
		ev_feed_event(cord->loop, &cord->wakeup_event, EV_CUSTOM);
	}
	/**
	 * Removes the fiber from whatever wait list it is on.
	 *
	 * It's critical that the newly scheduled fiber is
	 * added to the tail of the list, to preserve correct
	 * transaction commit order after a successful WAL write.
	 * (see tx_schedule_queue() in box/wal.c)
	 */
	rlist_move_tail_entry(&cord->ready, f, state);
	f->flags |= FIBER_IS_READY;
}

void
fiber_set_ctx(struct fiber *f, void *f_arg)
{
	if (f == NULL)
		f = fiber();
	f->f_arg = f_arg;
}

void *
fiber_get_ctx(struct fiber *f)
{
	if (f == NULL)
		f = fiber();
	return f->f_arg;
}

void
fiber_set_audit_context(struct fiber *f, const char *ctx, size_t size)
{
	assert(f != NULL);
	char *copy = NULL;
	if (ctx != NULL) {
		copy = runtime_memory_alloc(size + 1);
		memcpy(copy, ctx, size);
		copy[size] = '\0';
	}
	fiber_move_audit_context(f, copy, size);
}

void
fiber_move_audit_context(struct fiber *f, char *ctx, size_t size)
{
	if (f->storage.audit_context != NULL)
		runtime_memory_free(f->storage.audit_context,
				    f->storage.audit_context_len + 1);
	f->storage.audit_context = ctx;
	f->storage.audit_context_len = size;
}

const char *
fiber_get_audit_context(struct fiber *f, size_t *size)
{
	assert(f != NULL);
	if (size != NULL)
		*size = f->storage.audit_context_len;
	return f->storage.audit_context;
}

void
fiber_wakeup(struct fiber *f)
{
	/*
	 * DEAD fiber can be lingering in the cord fiber list
	 * if it is joinable. And once its execution is complete
	 * it should be reaped with fiber_join() call.
	 *
	 * Still our API allows to call fiber_wakeup() on dead
	 * joinable fibers so simply ignore it.
	 */
	assert((f->flags & FIBER_IS_DEAD) == 0 ||
	       (f->flags & FIBER_IS_JOINABLE) != 0);
	const int no_flags = FIBER_IS_READY | FIBER_IS_DEAD | FIBER_IS_RUNNING;
	if ((f->flags & no_flags) == 0)
		fiber_make_ready(f);
}

void
fiber_cancel(struct fiber *f)
{
	/**
	 * Do nothing if the fiber is dead, since cancelling
	 * the fiber would clear the diagnostics area and
	 * the cause of death would be lost.
	 */
	if (fiber_is_dead(f)) {
		if ((f->flags & FIBER_IS_JOINABLE) == 0) {
			panic("Cancel of a finished and already "
			      "recycled fiber");
		}
		assert(f->fid != 0);
		return;
	}

	f->flags |= FIBER_IS_CANCELLED;
	fiber_wakeup(f);
}

bool
fiber_set_cancellable(MAYBE_UNUSED bool yesno)
{
	return true;
}

bool
fiber_is_cancelled(void)
{
	return fiber()->flags & FIBER_IS_CANCELLED;
}

void
fiber_set_joinable(struct fiber *fiber, bool yesno)
{
	if (fiber == NULL)
		fiber = fiber();

	/*
	 * The C fiber API does not allow to report any error to the caller. At
	 * the same time using the function in some conditions is unsafe. So in
	 * case if such a condition is met the function panics.
	 *
	 * Here're the conditions the function may be called in:
	 * 1. The fiber is not joinable and hasn't finished yet. We're good to
	 *    change the fiber's joinability.
	 * 2. The fiber is not joinable and is finished. That means the fiber
	 *    is recycled already, so this is a use after free. This case is
	 *    impossible from the Lua world, but can be done with C API, so it
	 *    is to be prohibited.
	 * 3. The fiber is joinable, not finished and not joined. We're good to
	 *    change its joinability.
	 * 4. The fiber is joinable, not finished, but joined already. Making
	 *    the fiber non-joinable will lead to a double free: one in the
	 *    fiber_loop, the second one in the active fiber_join_timeout.
	 *    Making it joinable is a sign of attempt to join it later, so we
	 *    can expect the second join in the future - detect it now, while
	 *    we can do it, because in the future the fiber struct may be
	 *    reused and it will be much more difficult to find the root cause
	 *    of the double join (or we won't be able to detect it at all).
	 * 5. The fiber is joinable, finished and not joined. The fiber should
	 *    be joined in order to be recycled, so making it non-joinable can
	 *    lead to a fiber leak and to be prohibited. The point about making
	 *    it joinable from the statement #4 is applied here too.
	 * 6. The fiber is joinable, finished and joined. In order to avoid
	 *    introducing a new fiber flag, a joined fiber becomes non-joinable
	 *    on death (see the fiber_join_timeout implementation), so this
	 *    condition transforms into #2. And it's a use after free too.
	 *
	 * Simplifying:
	 *   OK:
	 *     1: !is_joinable && !is_dead
	 *     3: is_joinable && !is_dead && !is_joined
	 *   NOT OK:
	 *     2: !is_joinable && is_dead
	 *     4: is_joinable && !is_dead && is_joined
	 *     5: is_joinable && is_dead && !is_joined
	 *     6. is_joinable && is_dead && is_joined
	 *
	 *  Othervice, OK: !is_dead && (!is_joinable || !is_joined)
	 *  So NOT OK: is_dead || (is_joinable && is_joined)
	 *  So NOT OK: is_dead || is_joined, because joined implies joinable.
	 */
	if ((fiber->flags & FIBER_IS_DEAD) != 0 ||
	    (fiber->flags & FIBER_JOIN_BEEN_INVOKED) != 0)
		panic("%s on a dead or joined fiber detected", __func__);

	if (yesno == true)
		fiber->flags |= FIBER_IS_JOINABLE;
	else
		fiber->flags &= ~FIBER_IS_JOINABLE;
}

/** Report libev time (cheap). */
double
fiber_time(void)
{
	return ev_now(loop());
}

int64_t
fiber_time64(void)
{
	return (int64_t)(ev_now(loop()) * 1000000 + 0.5);
}

double
fiber_clock(void)
{
	return ev_monotonic_now(loop());
}

int64_t
fiber_clock64(void)
{
	return (int64_t)(ev_monotonic_now(loop()) * 1000000 + 0.5);
}

/**
 * Move current fiber to the end of ready fibers list and switch to next
 */
void
fiber_reschedule(void)
{
	struct fiber *f = fiber();
	/*
	 * The current fiber can't be dead, the flag is set when the fiber
	 * function returns. Can't be ready, because such status is assigned
	 * only to the queued fibers in the ready-list.
	 */
	assert((f->flags & (FIBER_IS_READY | FIBER_IS_DEAD)) == 0);
	fiber_make_ready(f);
	fiber_yield();
}

int
fiber_join(struct fiber *fiber)
{
	return fiber_join_timeout(fiber, TIMEOUT_INFINITY);
}

bool
fiber_wait_on_deadline(struct fiber *fiber, double deadline)
{
	rlist_add_tail_entry(&fiber->wake, fiber(), state);

	return fiber_yield_deadline(deadline);
}

int
fiber_join_timeout(struct fiber *fiber, double timeout)
{
	if ((fiber->flags & FIBER_IS_JOINABLE) == 0)
		panic("the fiber is not joinable");

	if ((fiber->flags & FIBER_JOIN_BEEN_INVOKED) != 0)
		panic("join of a joined fiber detected");

	if (fiber() == fiber)
		panic("cannot join itself");

	/* Prohibit joining the fiber and changing its joinability. */
	fiber->flags |= FIBER_JOIN_BEEN_INVOKED;

	if (!fiber_is_dead(fiber)) {
		double deadline = fiber_clock() + timeout;
		while (!fiber_wait_on_deadline(fiber, deadline) &&
		       !fiber_is_dead(fiber)) {
		}
		if (!fiber_is_dead(fiber)) {
			/*
			 * Not exactly the right error message for this place.
			 * Error message is generated based on the ETIMEDOUT
			 * code, that is used for network timeouts in linux. But
			 * in other places, this type of error is always used
			 * when the timeout expires, regardless of whether it is
			 * related to the network (see cbus_call for example).
			 */
			diag_set(TimedOut);
			return -1;
		}
	}
	assert((fiber->flags & FIBER_IS_RUNNING) == 0);
	assert((fiber->flags & FIBER_IS_JOINABLE) != 0);
	/*
	 * This line is here just to make the following statement true: if
	 * a fiber is dead and is not joinable, that means it's recycled.
	 * So we don't have to introduce a new FIBER_IS_RECYCLED flag.
	 */
	fiber->flags &= ~FIBER_IS_JOINABLE;

	/* Move exception to the caller */
	int ret = fiber->f_ret;
	if (ret != 0) {
		assert(!diag_is_empty(&fiber->diag));
		diag_move(&fiber->diag, &fiber()->diag);
	}
	/* The fiber is already dead. */
	fiber_recycle(fiber);
	return ret;
}

/**
 * Implementation of `fiber_yield()` and `fiber_yield_final()`.
 * `will_switch_back` argument is used only by ASAN.
 */
static void
fiber_yield_impl(MAYBE_UNUSED bool will_switch_back)
{
	struct cord *cord = cord();
	struct fiber *caller = cord->fiber;
	struct fiber *callee = caller->caller;
	caller->caller = &cord->sched;

	/** By convention, these triggers must not throw. */
	if (! rlist_empty(&caller->on_yield))
		trigger_run(&caller->on_yield, NULL);

	cord_on_yield();
	cord_reset_slice(callee);

	clock_set_on_csw(caller);

	assert(callee->flags & FIBER_IS_READY || callee == &cord->sched);
	assert(! (callee->flags & FIBER_IS_DEAD));
	assert((caller->flags & FIBER_IS_RUNNING) != 0);
	assert((callee->flags & FIBER_IS_RUNNING) == 0);

	caller->flags &= ~FIBER_IS_RUNNING;
	if (unlikely(cord->is_shutdown) &&
	    !(caller->flags & (FIBER_IS_CANCELLED |
			       FIBER_IS_DEAD)) &&
	    (!(caller->flags & FIBER_IS_SYSTEM) ||
	     (caller->flags & FIBER_MANAGED_SHUTDOWN)))
		fiber_cancel(caller);
	cord->fiber = callee;
	callee->flags = (callee->flags & ~FIBER_IS_READY) | FIBER_IS_RUNNING;

	ASAN_START_SWITCH_FIBER(asan_state, will_switch_back, callee->stack,
				callee->stack_size);
	coro_transfer(&caller->ctx, &callee->ctx);
	ASAN_FINISH_SWITCH_FIBER(asan_state);
}

void
fiber_yield(void)
{
	fiber_yield_impl(true);
}

/**
 * Like `fiber_yield()`, but should be used when this is the last switch from
 * a dead fiber to the scheduler.
 */
static void
fiber_yield_final(void)
{
	fiber_yield_impl(false);
}

struct fiber_watcher_data {
	struct fiber *f;
	bool timed_out;
};

static void
fiber_schedule_timeout(ev_loop *loop,
		       ev_timer *watcher, int revents)
{
	(void) loop;
	(void) revents;

	assert(fiber() == &cord()->sched);
	struct fiber_watcher_data *state =
			(struct fiber_watcher_data *) watcher->data;
	state->timed_out = true;
	fiber_wakeup(state->f);
}

/**
 * @brief yield & check timeout
 * @return true if timeout exceeded
 */
bool
fiber_yield_timeout(ev_tstamp delay)
{
	struct ev_timer timer;
	ev_timer_init(&timer, fiber_schedule_timeout, delay, 0);
	struct fiber_watcher_data state = { fiber(), false };
	timer.data = &state;
	ev_timer_start(loop(), &timer);
	fiber_yield();
	ev_timer_stop(loop(), &timer);
	return state.timed_out;
}

bool
fiber_yield_deadline(ev_tstamp deadline)
{
	ev_tstamp timeout = deadline - ev_monotonic_now(loop());
	return fiber_yield_timeout(timeout);
}

/**
 * Yield the current fiber to events in the event loop.
 */
void
fiber_sleep(double delay)
{
	/*
	 * libev sleeps at least backend_mintime, which is 1 ms in
	 * case of poll()/Linux, unless there are idle watchers.
	 * So, to properly implement fiber_sleep(0), i.e. a sleep
	 * with a zero timeout, we set up an idle watcher, and
	 * it triggers libev to poll() with zero timeout.
	 */
	if (delay == 0) {
		ev_idle_start(loop(), &cord()->idle_event);
	}
	fiber_yield_timeout(delay);

	if (delay == 0) {
		ev_idle_stop(loop(), &cord()->idle_event);
	}
}

void
fiber_schedule_cb(ev_loop *loop, ev_watcher *watcher, int revents)
{
	(void) loop;
	(void) revents;
	struct fiber *fiber = watcher->data;
	assert(fiber() == &cord()->sched);
	fiber_wakeup(fiber);
}

static inline void
fiber_schedule_list(struct rlist *list)
{
	struct fiber *first;
	struct fiber *last;

	/*
	 * Happens when a fiber exits and is removed from cord->ready
	 * resulting in the empty list.
	 */
	if (rlist_empty(list))
		return;

	first = last = rlist_shift_entry(list, struct fiber, state);
	assert(last->flags & FIBER_IS_READY);

	while (! rlist_empty(list)) {
		last->caller = rlist_shift_entry(list, struct fiber, state);
		last = last->caller;
		assert(last->flags & FIBER_IS_READY);
	}
	last->caller = fiber();
	assert(fiber() == &cord()->sched);
	clock_set_on_csw(fiber());
	fiber_call_impl(first);
}

static void
fiber_schedule_wakeup(ev_loop *loop, ev_async *watcher, int revents)
{
	(void) loop;
	(void) watcher;
	(void) revents;
	struct cord *cord = cord();
	fiber_check_gc();
	fiber_schedule_list(&cord->ready);
}

static void
fiber_schedule_idle(ev_loop *loop, ev_idle *watcher,
		    int revents)
{
	(void) loop;
	(void) watcher;
	(void) revents;
}


struct fiber *
fiber_find(uint64_t fid)
{
	struct mh_i64ptr_t *fiber_registry = cord()->fiber_registry;
	mh_int_t k = mh_i64ptr_find(fiber_registry, fid, NULL);

	if (k == mh_end(fiber_registry))
		return NULL;
	return mh_i64ptr_node(fiber_registry, k)->val;
}

static void
register_fid(struct fiber *fiber)
{
	struct mh_i64ptr_node_t node = { fiber->fid, fiber };
	mh_i64ptr_put(cord()->fiber_registry, &node, NULL, NULL);
}

static void
unregister_fid(struct fiber *fiber)
{
	struct mh_i64ptr_node_t node = { fiber->fid, NULL };
	mh_i64ptr_remove(cord()->fiber_registry, &node, NULL);
}

struct fiber *
fiber_self(void)
{
	return fiber();
}

/** Common part of fiber_new() and fiber_recycle(). */
static void
fiber_reset(struct fiber *fiber)
{
	rlist_create(&fiber->on_yield);
	rlist_create(&fiber->on_stop);
	rlist_create(&fiber->on_destroy);
	clock_stat_reset(&fiber->clock_stat);
	fiber_set_audit_context(fiber, NULL, 0);
}

/** Destroy an active fiber and prepare it for reuse or delete it. */
static void
fiber_recycle(struct fiber *fiber)
{
	assert((fiber->flags & FIBER_IS_DEAD) != 0);
	/* no exceptions are leaking */
	assert(diag_is_empty(&fiber->diag));
	/* no pending wakeup */
	assert(rlist_empty(&fiber->state));
	assert(rlist_empty(&fiber->on_stop));
	if (trigger_run(&fiber->on_destroy, fiber) != 0)
		panic("on_destroy triggers can't fail");
	/* On destroy triggers are expected to remove themselves. */
	assert(rlist_empty(&fiber->on_destroy));
	fiber_stack_recycle(fiber);
	fiber_reset(fiber);
	fiber->name[0] = '\0';
	fiber->f = NULL;
	fiber->wait_pad = NULL;
	memset(&fiber->storage, 0, sizeof(fiber->storage));
	fiber->storage.lua.storage_ref = FIBER_LUA_NOREF;
	fiber->storage.lua.fid_ref = FIBER_LUA_NOREF;
	unregister_fid(fiber);
	fiber->fid = 0;
	fiber->gc_initial_size = 0;
#ifdef ENABLE_BACKTRACE
	fiber->parent_bt = NULL;
	fiber->first_alloc_bt = NULL;
	region_set_callbacks(&fiber->gc, NULL, NULL, NULL);
#endif
	region_free(&fiber->gc);
	if (fiber_is_reusable(fiber->flags)) {
		rlist_move_entry(&cord()->dead, fiber, link);
	} else {
		cord_add_garbage(cord(), fiber);
	}
}

#ifdef ENABLE_BACKTRACE
/**
 * Called on allocation on region gc. Saves allocation caller backtrace
 * to report it later if region gc leak is found.
 */
static void
fiber_on_gc_alloc(struct region *region, size_t size, void *opaque)
{
	(void)region;
	(void)size;
	struct fiber *fiber = opaque;

	assert(region_used(&fiber->gc) >= fiber->gc_initial_size);
	if (region_used(&fiber->gc) == fiber->gc_initial_size) {
		/* 1 is to skip not interesting frames. */
		backtrace_collect(fiber->first_alloc_bt, NULL, 1);
		assert(fiber->first_alloc_bt->frame_count > 0);
	}
}

/**
 * Called on region gc truncation. Resets previously saved backtrace so
 * it won't be falsely reported in case of programmatic mistake.
 */
static void
fiber_on_gc_truncate(struct region *region, size_t used, void *opaque)
{
	(void)region;
	struct fiber *fiber = opaque;

	assert(used >= fiber->gc_initial_size);
	if (used == fiber->gc_initial_size)
		fiber->first_alloc_bt->frame_count = 0;
}
#endif /* ENABLE_BACKTRACE */

void
fiber_check_gc(void)
{
	struct fiber *fiber = fiber();

	assert(region_used(&fiber->gc) >= fiber->gc_initial_size);
	if (region_used(&fiber->gc) == fiber->gc_initial_size)
		return;

#ifdef ENABLE_BACKTRACE
	if (fiber->first_alloc_bt) {
		say_error("Fiber gc leak is found. "
			  "First leaked fiber gc allocation"
			  " backtrace:\n%s",
			  TOSTR(backtrace_snprint, fiber->first_alloc_bt));
	} else {
		say_error("Fiber gc leak is found. "
			  "Leak backtrace is not available. "
			  "Make sure fiber.leak_backtrace_enable() is called"
			  " before starting this fiber to obtain "
			  " the backtrace.");
	}
#else
	say_error("Fiber gc leak is found. "
		  "Leak backtrace is not available on your platform.");
#endif

	if (fiber_abort_on_gc_leak)
		abort();
}

static void
fiber_loop(MAYBE_UNUSED void *data)
{
	ASAN_FINISH_SWITCH_FIBER(NULL);
	for (;;) {
		struct fiber *fiber = fiber();

		assert(fiber != NULL && fiber->f != NULL && fiber->fid != 0);
		fiber->f_ret = fiber_invoke(fiber->f, fiber->f_data);
		fiber_check_gc();
		if (fiber->f_ret != 0) {
			struct error *e = diag_last_error(&fiber->diag);
			/* diag must not be empty on error */
			assert(e != NULL || fiber->flags & FIBER_IS_CANCELLED);
			/*
			 * For joinable fibers, it's the business
			 * of the caller to deal with the error.
			 */
			if (!(fiber->flags & FIBER_IS_JOINABLE)) {
				if (!(fiber->flags & FIBER_IS_CANCELLED))
					error_log(e);
				diag_clear(&fiber()->diag);
			}
		} else {
			/*
			 * Make sure a leftover exception does not
			 * propagate up to the joiner.
			 */
			diag_clear(&fiber()->diag);
		}
		fiber->flags |= FIBER_IS_DEAD;
		while (! rlist_empty(&fiber->wake)) {
		       struct fiber *f;
		       f = rlist_shift_entry(&fiber->wake, struct fiber,
					     state);
		       assert(f != fiber);
		       fiber_wakeup(f);
	        }
		if (!(fiber->flags & FIBER_IS_SYSTEM)) {
			assert(cord()->client_fiber_count > 0);
			cord()->client_fiber_count--;
		}
		if (fiber->flags & FIBER_MANAGED_SHUTDOWN) {
			assert(cord()->managed_shutdown_fiber_count > 0);
			cord()->managed_shutdown_fiber_count--;
		}
		if (unlikely(cord()->shutdown_fiber != NULL) &&
		    cord()->client_fiber_count == 0 &&
		    cord()->managed_shutdown_fiber_count == 0)
			fiber_wakeup(cord()->shutdown_fiber);
		fiber_on_stop(fiber);
		/* reset pending wakeups */
		rlist_del(&fiber->state);
		if (! (fiber->flags & FIBER_IS_JOINABLE))
			fiber_recycle(fiber);
		/*
		 * Crash if spurious wakeup happens, don't call the old
		 * function again, ap is garbage by now.
		 */
		fiber->f = NULL;
		/*
		 * Give control back to the scheduler.
		 * If the fiber is not reusable, this is its final yield.
		 */
		if (fiber_is_reusable(fiber->flags))
			fiber_yield();
		else
			fiber_yield_final();
	}
}

void
fiber_set_name_n(struct fiber *fiber, const char *name, uint32_t len)
{
	if (fiber == NULL)
		fiber = fiber();
	size_t size = len + 1;
	if (size <= FIBER_NAME_INLINE) {
		if (fiber->name != fiber->inline_name) {
			free(fiber->name);
			fiber->name = fiber->inline_name;
		}
	} else {
		if (size > FIBER_NAME_MAX)
			size = FIBER_NAME_MAX;
		char *new_name;
		if (fiber->name != fiber->inline_name)
			new_name = realloc(fiber->name, size);
		else
			new_name = malloc(size);
		if (new_name == NULL)
			panic("fiber_set_name() failed with OOM");
		fiber->name = new_name;
	}
	--size;
	memcpy(fiber->name, name, size);
	fiber->name[size] = 0;
}

const char *
fiber_name(const struct fiber *fiber)
{
	if (fiber == NULL)
		fiber = fiber();
	return fiber->name;
}

uint64_t
fiber_id(const struct fiber *fiber)
{
	if (fiber == NULL)
		fiber = fiber();
	return fiber->fid;
}

uint64_t
fiber_csw(const struct fiber *fiber)
{
	if (fiber == NULL)
		fiber = fiber();
	return fiber->csw;
}

static inline void *
page_align_down(void *ptr)
{
	return (void *)((intptr_t)ptr & ~(page_size - 1));
}

static inline void *
page_align_up(void *ptr)
{
	return page_align_down(ptr + page_size - 1);
}

/**
 * Call madvise(2) on given range but align start on page up and
 * end on page down.
 *
 * This way madvise(2) requirement on alignment of start address is met.
 * Also we won't touch memory after end due to rounding up of range length.
 */
static inline int
fiber_madvise_unaligned(void *start, void *end, int advice)
{
	start = page_align_up(start);
	end = page_align_down(end);
	return fiber_madvise(start, (char *)end - (char *)start, advice);
}

#ifdef HAVE_MADV_DONTNEED
/**
 * Check if stack poison values are present starting from
 * the address provided.
 */
static bool
stack_has_watermark(void *addr)
{
	const uint64_t *src = poison_pool;
	const uint64_t *dst = addr;
	size_t i;

	for (i = 0; i < POISON_SIZE; i++) {
		if (*dst != src[i])
			return false;
		dst += POISON_OFF;
	}
	return true;
}

/**
 * Put stack poison values starting from the address provided.
 */
static void
stack_put_watermark(void *addr)
{
	const uint64_t *src = poison_pool;
	uint64_t *dst = addr;
	size_t i;

	for (i = 0; i < POISON_SIZE; i++) {
		*dst = src[i];
		dst += POISON_OFF;
	}
}

/**
 * Free stack memory above the watermark when a fiber is recycled.
 * To avoid a pointless syscall invocation in case the fiber hasn't
 * touched memory above the watermark, we only call madvise() if
 * the fiber has overwritten a poison value.
 */
static void
fiber_stack_recycle(struct fiber *fiber)
{
	if (fiber->stack_watermark == NULL ||
	    stack_has_watermark(fiber->stack_watermark))
		return;
	/*
	 * When dropping pages make sure the page containing
	 * the watermark isn't touched since we're updating
	 * it anyway.
	 */
	void *start, *end;
	if (stack_direction < 0) {
		start = fiber->stack;
		end = fiber->stack_watermark;
	} else {
		start = fiber->stack_watermark;
		end = fiber->stack + fiber->stack_size;
	}

	/*
	 * Ignore errors on MADV_DONTNEED because this is
	 * just a hint for OS and not critical for
	 * functionality.
	 */
	fiber_madvise_unaligned(start, end, MADV_DONTNEED);
	stack_put_watermark(fiber->stack_watermark);
}

/**
 * Initialize fiber stack watermark.
 */
static void
fiber_stack_watermark_create(struct fiber *fiber,
			     const struct fiber_attr *fiber_attr)
{
	assert(fiber->stack_watermark == NULL);

	/* No tracking on custom stacks for simplicity. */
	if (fiber_attr->flags & FIBER_CUSTOM_STACK)
		return;

	/*
	 * We don't expect the whole stack usage in regular
	 * loads, let's try to minimize rss pressure. But do
	 * not exit if MADV_DONTNEED failed, it is just a hint
	 * for OS, not critical one.
	 */
	fiber_madvise_unaligned(fiber->stack, fiber->stack + fiber->stack_size,
				MADV_DONTNEED);
	/*
	 * To increase probability of stack overflow detection
	 * we put the first mark at a random position.
	 */
	size_t offset = rand() % POISON_OFF * sizeof(poison_pool[0]);
	if (stack_direction < 0) {
		fiber->stack_watermark  = fiber->stack + fiber->stack_size;
		fiber->stack_watermark -= FIBER_STACK_SIZE_WATERMARK;
		fiber->stack_watermark += offset;
	} else {
		fiber->stack_watermark  = fiber->stack;
		fiber->stack_watermark += FIBER_STACK_SIZE_WATERMARK;
		fiber->stack_watermark -= page_size;
		fiber->stack_watermark += offset;
	}
	stack_put_watermark(fiber->stack_watermark);
}
#else
static void
fiber_stack_recycle(struct fiber *fiber)
{
	(void)fiber;
}

static void
fiber_stack_watermark_create(struct fiber *fiber,
			     const struct fiber_attr *fiber_attr)
{
	(void)fiber;
	(void)fiber_attr;
}
#endif /* HAVE_MADV_DONTNEED */

static void
fiber_stack_destroy(struct fiber *fiber, struct slab_cache *slabc)
{
	static const int mprotect_flags = PROT_READ | PROT_WRITE;

	if (fiber->stack != NULL) {
		VALGRIND_STACK_DEREGISTER(fiber->stack_id);
		void *guard;
		if (stack_direction < 0)
			guard = page_align_down(fiber->stack - page_size);
		else
			guard = page_align_up(fiber->stack + fiber->stack_size);

		if (fiber->has_guard &&
		    fiber_mprotect(guard, page_size, mprotect_flags) != 0) {
			/*
			 * FIXME: We need some intelligent handling:
			 * say put this slab into a queue and retry
			 * to setup the original protection back in
			 * background.
			 *
			 * For now lets keep such slab referenced and
			 * leaked: if mprotect failed we must not allow
			 * to reuse such slab with PROT_NONE'ed page
			 * inside.
			 *
			 * Note that in case if we're called from
			 * fiber_stack_create() the @a mprotect_flags is
			 * the same as the slab been created with, so
			 * calling mprotect for VMA with same flags
			 * won't fail.
			 */
			say_syserror("fiber: Can't put guard page to slab. "
				     "Leak %zu bytes", (size_t)fiber->stack_size);
			/*
			 * Suppress memory leak report for this object.
			 *
			 * Works even though it is not a beginning of
			 * allocation (there is ASAN slab cache allocation
			 * header).
			 */
			LSAN_IGNORE_OBJECT(fiber->stack_slab);
		} else {
			slab_put(slabc, fiber->stack_slab);
		}
	}
}

static void
fiber_stack_create(struct fiber *fiber, const struct fiber_attr *fiber_attr,
		   struct slab_cache *slabc)
{
	size_t stack_size = fiber_attr->stack_size - slab_sizeof();
	fiber->stack_slab = xslab_get(slabc, stack_size);
	void *data = slab_data(fiber->stack_slab);
	void *end = data + stack_size;
	void *guard;
	/* Adjust begin and size for stack memory chunk. */
	if (stack_direction < 0) {
		/*
		 * A stack grows down. First page after begin of a
		 * stack memory chunk should be protected and memory
		 * after protected page until end of memory chunk can be
		 * used for coro stack usage.
		 */
		guard = page_align_up(data);
		fiber->stack = guard + page_size;
		fiber->stack_size = small_align_down(end - fiber->stack,
						     FIBER_STACK_ALIGNMENT);
	} else {
		/*
		 * A stack grows up. Last page should be protected and
		 * memory from begin of chunk until protected page can
		 * be used for coro stack usage
		 */
		guard = page_align_down(end) - page_size;
		fiber->stack = (void *)small_align((uintptr_t)data,
						   FIBER_STACK_ALIGNMENT);
		fiber->stack_size = guard - fiber->stack;
	}

	fiber->stack_id = VALGRIND_STACK_REGISTER(fiber->stack,
						  (char *)fiber->stack +
						  fiber->stack_size);

#ifndef ENABLE_ASAN
	fiber->has_guard = fiber_mprotect(guard, page_size, PROT_NONE) == 0;
	if (!fiber->has_guard)
		say_syserror("can't create guard page");
#else
	/*
	 * If we panic then fiber stacks remain protected which cause leak
	 * sanitizer failures. Disable memory protection under ASAN.
	 */
	fiber->has_guard = false;
#endif

	fiber_stack_watermark_create(fiber, fiber_attr);
}

static void
fiber_gc_checker_init(struct fiber *fiber)
{
#ifdef ENABLE_BACKTRACE
	if (!fiber_leak_backtrace_enable) {
		fiber->first_alloc_bt = NULL;
		fiber->gc_initial_size = 0;
		return;
	}

	fiber->first_alloc_bt =
		xregion_alloc_object(&fiber->gc,
				     typeof(*fiber->first_alloc_bt));
	fiber->gc_initial_size = region_used(&fiber->gc);
	region_set_callbacks(&fiber->gc,
			     fiber_on_gc_alloc, fiber_on_gc_truncate,
			     fiber);
#else
	fiber->gc_initial_size = 0;
#endif
}

struct fiber *
fiber_new_ex(const char *name, const struct fiber_attr *fiber_attr,
	     fiber_func f)
{
	struct cord *cord = cord();
	struct fiber *fiber = NULL;
	assert(fiber_attr != NULL);
	cord_collect_garbage(cord);

	if (fiber_is_reusable(fiber_attr->flags) && !rlist_empty(&cord->dead)) {
		fiber = rlist_first_entry(&cord->dead, struct fiber, link);
		rlist_move_entry(&cord->alive, fiber, link);
		assert(fiber_is_dead(fiber));
	} else {
		fiber = xmempool_alloc(&cord->fiber_mempool);
		memset(fiber, 0, sizeof(struct fiber));
		fiber->storage.lua.storage_ref = FIBER_LUA_NOREF;
		fiber->storage.lua.fid_ref = FIBER_LUA_NOREF;

		fiber_stack_create(fiber, fiber_attr, &cord()->slabc);
		coro_create(&fiber->ctx, fiber_loop, NULL,
			    fiber->stack, fiber->stack_size);

		region_create(&fiber->gc, &cord->slabc);

		rlist_create(&fiber->state);
		rlist_create(&fiber->wake);
		diag_create(&fiber->diag);
		fiber_reset(fiber);

		rlist_add_entry(&cord->alive, fiber, link);
	}
	fiber->flags = fiber_attr->flags;
	fiber->f = f;
	struct fiber *creator = fiber();
	if (creator != NULL && !(fiber->flags & FIBER_IS_SYSTEM)) {
		size_t size;
		const char *ctx = fiber_get_audit_context(creator, &size);
		if (ctx != NULL)
			fiber_set_audit_context(fiber, ctx, size);
	}
	fiber->fid = cord->next_fid;
	fiber_set_name(fiber, name);
	register_fid(fiber);
	fiber->max_slice = zero_slice;
	fiber->csw = 0;
#ifdef ENABLE_BACKTRACE
	fiber->parent_bt = NULL;
#endif /* ENABLE_BACKTRACE */
	fiber_gc_checker_init(fiber);
	cord->next_fid++;
	assert(cord->next_fid > FIBER_ID_MAX_RESERVED);
	if (!(fiber->flags & FIBER_IS_SYSTEM))
		cord()->client_fiber_count++;

	return fiber;

}

struct fiber *
fiber_new(const char *name, fiber_func f)
{
	return fiber_new_ex(name, &fiber_attr_default, f);
}

struct fiber *
fiber_new_system(const char *name, fiber_func f)
{
	struct fiber_attr system_attrs;
	fiber_attr_create(&system_attrs);
	system_attrs.flags |= FIBER_IS_SYSTEM;
	return fiber_new_ex(name, &system_attrs, f);
}

/** Free all fiber's resources. */
static void
fiber_destroy(struct cord *cord, struct fiber *f)
{
	assert(f != cord->fiber);
	trigger_destroy(&f->on_yield);
	trigger_destroy(&f->on_stop);
	trigger_destroy(&f->on_destroy);
	rlist_del(&f->state);
	rlist_del(&f->link);
	rlist_del(&f->wake);
	fiber_set_audit_context(f, NULL, 0);
#ifdef ENABLE_BACKTRACE
	region_set_callbacks(&f->gc, NULL, NULL, NULL);
#endif
	region_destroy(&f->gc);
	fiber_stack_destroy(f, &cord->slabc);
	diag_destroy(&f->diag);
	if (f->name != f->inline_name)
		free(f->name);
	TRASH(f);
}

/** Free all fiber's resources and the fiber itself. */
static void
fiber_delete(struct cord *cord, struct fiber *f)
{
	assert(f != &cord->sched);
	fiber_destroy(cord, f);
	mempool_free(&cord->fiber_mempool, f);
}

/** Delete all fibers in the given list so it becomes empty. */
static void
cord_delete_fibers_in_list(struct cord *cord, struct rlist *list)
{
	while (!rlist_empty(list)) {
		struct fiber *f = rlist_first_entry(list, struct fiber, link);
		fiber_delete(cord, f);
	}
}

void
fiber_delete_all(struct cord *cord)
{
	cord_collect_garbage(cord);
	cord_delete_fibers_in_list(cord, &cord->alive);
	cord_delete_fibers_in_list(cord, &cord->dead);
	cord_delete_fibers_in_list(cord, &cord->ready);
}

static void
loop_on_iteration_start(ev_loop *loop, ev_check *watcher, int revents)
{
	(void) loop;
	(void) watcher;
	(void) revents;

	cpu_stat_start(&cord()->cpu_stat);
}

static void
loop_on_iteration_end(ev_loop *loop, ev_prepare *watcher, int revents)
{
	(void) loop;
	(void) watcher;
	(void) revents;
	struct fiber *fiber;
	assert(fiber() == &cord()->sched);

	/*
	 * Record the scheduler's latest clock change, even though
	 * it's not a context switch, but an event loop iteration
	 * end.
	 */
	clock_set_on_csw(&cord()->sched);

	double nsec_per_clock = cpu_stat_end(&cord()->cpu_stat,
					     &cord()->clock_stat);

	clock_stat_update(&cord()->clock_stat, nsec_per_clock);
	clock_stat_update(&cord()->sched.clock_stat, nsec_per_clock);

	rlist_foreach_entry(fiber, &cord()->alive, link) {
		clock_stat_update(&fiber->clock_stat, nsec_per_clock);
	}
}

static inline void
fiber_top_init(void)
{
	ev_prepare_init(&cord()->prepare_event, loop_on_iteration_end);
	ev_check_init(&cord()->check_event, loop_on_iteration_start);
}

bool
fiber_top_is_enabled(void)
{
	return fiber_top_enabled;
}

inline void
fiber_top_enable(void)
{
	if (!fiber_top_enabled) {
		ev_prepare_start(cord()->loop, &cord()->prepare_event);
		ev_check_start(cord()->loop, &cord()->check_event);
		fiber_top_enabled = true;

		cpu_stat_reset(&cord()->cpu_stat);
		clock_stat_reset(&cord()->clock_stat);
		clock_stat_reset(&cord()->sched.clock_stat);

		struct fiber *fiber;
		rlist_foreach_entry(fiber, &cord()->alive, link) {
			clock_stat_reset(&fiber->clock_stat);
		}
	}
}

inline void
fiber_top_disable(void)
{
	if (fiber_top_enabled) {
		ev_prepare_stop(cord()->loop, &cord()->prepare_event);
		ev_check_stop(cord()->loop, &cord()->check_event);
		fiber_top_enabled = false;
	}
}

#ifdef ENABLE_BACKTRACE
bool
fiber_parent_backtrace_is_enabled(void)
{
	return fiber_parent_backtrace_enabled;
}

void
fiber_parent_backtrace_enable(void)
{
	fiber_parent_backtrace_enabled = true;
}

void
fiber_parent_backtrace_disable(void)
{
	fiber_parent_backtrace_enabled = false;
}
#endif /* ENABLE_BACKTRACE */

size_t
box_region_used(void)
{
	return region_used(&fiber()->gc);
}

void *
box_region_alloc(size_t size)
{
	void *res = region_alloc(&fiber()->gc, size);
	if (res == NULL)
		diag_set(OutOfMemory, size, "region_alloc", "data");
	return res;
}

void *
box_region_aligned_alloc(size_t size, size_t alignment)
{
	void *res = region_aligned_alloc(&fiber()->gc, size, alignment);
	if (res == NULL)
		diag_set(OutOfMemory, size, "region_alloc", "aligned data");
	return res;
}

void
box_region_truncate(size_t size)
{
	return region_truncate(&fiber()->gc, size);
}

/**
 * Callback for cord's cancel_event.
 *
 * If the cord has main_fiber (i.e. it was started with cord_costart),
 * cancels the fiber. The event loop will be broken by fiber's on_stop
 * trigger. If there's no main_fiber, breaks the event loop immediately.
 * The latter is useful if the cord was started with cord_start and
 * the cord function called ev_run directly.
 */
static void
cord_cancel_callback(ev_loop *loop, ev_async *watcher, int revents)
{
	(void)loop;
	(void)watcher;
	(void)revents;
	if (cord()->main_fiber != NULL) {
		fiber_cancel(cord()->main_fiber);
	} else {
		ev_break(loop(), EVBREAK_ALL);
	}
}

void
cord_create(struct cord *cord, const char *name)
{
	cord_ptr = cord;
	slab_cache_set_thread(&cord()->slabc);

	cord->id = pthread_self();
	cord->on_exit = NULL;
	slab_cache_create(&cord->slabc, &runtime);
	mempool_create(&cord->fiber_mempool, &cord->slabc,
		       sizeof(struct fiber));

	const int RUNTIME_OBJSIZE_MIN = 16;
	const double RUNTIME_ALLOC_FACTOR = 1.05;
	float actual_alloc_factor;
	small_alloc_create(
		&cord->small, &cord()->slabc, RUNTIME_OBJSIZE_MIN,
		sizeof(intptr_t), RUNTIME_ALLOC_FACTOR, &actual_alloc_factor);

	rlist_create(&cord->alive);
	rlist_create(&cord->ready);
	rlist_create(&cord->dead);
	cord->garbage = NULL;
	cord->fiber_registry = mh_i64ptr_new();

	/* sched fiber is not present in alive/ready/dead list. */
	memset(&cord->sched, 0, sizeof(cord->sched));
	rlist_create(&cord->sched.state);
	rlist_create(&cord->sched.link);
	rlist_create(&cord->sched.wake);
	cord->sched.fid = FIBER_ID_SCHED;
	fiber_reset(&cord->sched);
	cord->sched.f_ret = 0;
	diag_create(&cord->sched.diag);
	region_create(&cord->sched.gc, &cord->slabc);
	fiber_gc_checker_init(&cord->sched);
	cord->sched.name = NULL;
	fiber_set_name(&cord->sched, "sched");
	cord->fiber = &cord->sched;
	cord->sched.flags = FIBER_IS_RUNNING | FIBER_IS_SYSTEM;
	cord->sched.max_slice = zero_slice;
	cord->max_slice = default_slice;

	cord->next_fid = FIBER_ID_MAX_RESERVED + 1;
	/*
	 * No need to start this event since it's only used for
	 * ev_feed_event(). Saves a few cycles on every
	 * event loop iteration.
	 */
	ev_async_init(&cord->wakeup_event, fiber_schedule_wakeup);

	cord->main_fiber = NULL;
	ev_async_init(&cord()->cancel_event, cord_cancel_callback);

	ev_idle_init(&cord->idle_event, fiber_schedule_idle);

	fiber_top_init();
	cord_set_name(name);

	trigger_init_in_thread();
#if ENABLE_ASAN
	/* Record stack extents */
	tt_pthread_attr_getstack(cord->id, &cord->sched.stack,
				 &cord->sched.stack_size);
#else
	cord->sched.stack = NULL;
	cord->sched.stack_size = 0;
#endif

#ifdef HAVE_MADV_DONTNEED
	cord->sched.stack_watermark = NULL;
#endif
	signal_stack_init(cord);
	cord->shutdown_fiber = NULL;
	cord->client_fiber_count = 0;
	cord->managed_shutdown_fiber_count = 0;
	cord->is_shutdown = false;
}

void
cord_collect_garbage(struct cord *cord)
{
	struct fiber *garbage = cord->garbage;
	if (garbage == NULL)
		return;
	fiber_delete(cord, garbage);
	cord->garbage = NULL;
}

static void
cord_add_garbage(struct cord *cord, struct fiber *f)
{
	cord_collect_garbage(cord);
	assert(cord->garbage == NULL);
	if (f != cord->fiber)
		fiber_delete(cord, f);
	else
		cord->garbage = f;
}

void
cord_exit(struct cord *cord)
{
	assert(cord == cord());
	trigger_free_in_thread();
	signal_stack_free(cord);
}

void
cord_destroy(struct cord *cord)
{
	assert(cord->id == 0 || pthread_equal(cord->id, pthread_self()));
	cord->id = 0;
	slab_cache_set_thread(&cord->slabc);
	if (cord->loop)
		ev_loop_destroy(cord->loop);
	/* Only clean up if initialized. */
	if (cord->fiber_registry) {
		fiber_delete_all(cord);
		mh_i64ptr_delete(cord->fiber_registry);
	}
	cord->fiber = NULL;
#if ENABLE_ASAN
	cord->sched.stack = NULL;
	cord->sched.stack_size = 0;
#endif
	fiber_destroy(cord, &cord->sched);
	small_alloc_destroy(&cord->small);
	slab_cache_destroy(&cord->slabc);
}

struct cord_thread_arg
{
	struct cord *cord;
	const char *name;
	void *(*f)(void *);
	void *arg;
	bool is_started;
	pthread_mutex_t start_mutex;
	pthread_cond_t start_cond;
};

/**
 * Cord main thread function. It's not exception-safe, the
 * body function must catch all exceptions instead.
 */
void *cord_thread_func(void *p)
{
	struct cord_thread_arg *ct_arg = (struct cord_thread_arg *) p;
	cord_create(ct_arg->cord, (ct_arg->name));
	/*
	 * cancel_event must be started before notifying cord_start so that
	 * the caller may use it as soon as cord_start returns.
	 */
	ev_async_start(loop(), &cord()->cancel_event);
	/** Can't possibly be the main thread */
	assert(cord()->id != main_thread_id);
	tt_pthread_mutex_lock(&ct_arg->start_mutex);
	void *(*f)(void *) = ct_arg->f;
	void *arg = ct_arg->arg;
	ct_arg->is_started = true;
	tt_pthread_cond_signal(&ct_arg->start_cond);
	tt_pthread_mutex_unlock(&ct_arg->start_mutex);
	ERROR_INJECT_SIGILL(ERRINJ_SIGILL_NONMAIN_THREAD);
	void *res = f(arg);
	/*
	 * cord()->on_exit initially holds NULL. This field is
	 * change-once.
	 * Either handler installation succeeds (in cord_cojoin())
	 * or prior to thread exit the thread function discovers
	 * that no handler was installed so far and it stores
	 * CORD_ON_EXIT_WONT_RUN to prevent a future handler
	 * installation (since a handler won't run anyway).
	 */
	const struct cord_on_exit *handler = NULL; /* expected value */
	bool changed;

	changed = pm_atomic_compare_exchange_strong(&cord()->on_exit,
	                                            &handler,
	                                            CORD_ON_EXIT_WONT_RUN);
	if (!changed)
		handler->callback(handler->argument);

	ev_async_stop(loop(), &cord()->cancel_event);
	cord_exit(cord());

	return res;
}

int
cord_start(struct cord *cord, const char *name, void *(*f)(void *), void *arg)
{
	int res = -1;
	struct cord_thread_arg ct_arg = { cord, name, f, arg, false,
		PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER };
	tt_pthread_mutex_lock(&ct_arg.start_mutex);
	cord->loop = ev_loop_new(EVFLAG_AUTO | EVFLAG_ALLOCFD);
	if (cord->loop == NULL) {
		diag_set(OutOfMemory, 0, "ev_loop_new", "ev_loop");
		goto end;
	}
	if (tt_pthread_create(&cord->id, NULL,
			      cord_thread_func, &ct_arg) != 0) {
		diag_set(SystemError, "failed to create thread");
		goto end;
	}
	pm_atomic_fetch_add(&cord_count, 1);
	res = 0;
	while (! ct_arg.is_started)
		tt_pthread_cond_wait(&ct_arg.start_cond, &ct_arg.start_mutex);
end:
	if (res != 0) {
		if (cord->loop) {
			ev_loop_destroy(cord->loop);
			cord->loop = NULL;
		}
	}
	tt_pthread_mutex_unlock(&ct_arg.start_mutex);
	tt_pthread_mutex_destroy(&ct_arg.start_mutex);
	tt_pthread_cond_destroy(&ct_arg.start_cond);
	return res;
}

int
cord_join(struct cord *cord)
{
	assert(cord() != cord);
	assert(cord->id != 0);

	void *retval = NULL;
	int res = tt_pthread_join(cord->id, &retval);
	if (res == 0) {
		int old_cord_count = pm_atomic_fetch_sub(&cord_count, 1);
		assert(old_cord_count > 0);
		(void)old_cord_count;
		cord->id = 0;
		struct fiber *f = cord->fiber;
		if (f->f_ret != 0) {
			assert(!diag_is_empty(&f->diag));
			diag_move(&f->diag, diag_get());
			res = -1;
		}
	} else {
		diag_set(SystemError, "failed to join with thread");
	}
	cord_destroy(cord);
	return res;
}

void
cord_cancel(struct cord *cord)
{
	ev_async_send(cord->loop, &cord->cancel_event);
}

/** The state of the waiter for a thread to complete. */
struct cord_cojoin_ctx
{
	struct ev_loop *loop;
	/** Waiting fiber. */
	struct fiber *fiber;
	/*
	 * This event is signalled when the subject thread is
	 * about to die.
	 */
	struct ev_async async;
	bool task_complete;
};

static void
cord_cojoin_on_exit(void *arg)
{
	struct cord_cojoin_ctx *ctx = (struct cord_cojoin_ctx *)arg;

	ev_async_send(ctx->loop, &ctx->async);
}

static void
cord_cojoin_wakeup(struct ev_loop *loop, struct ev_async *ev, int revents)
{
	(void)loop;
	(void)revents;

	struct cord_cojoin_ctx *ctx = (struct cord_cojoin_ctx *)ev->data;

	ctx->task_complete = true;
	fiber_wakeup(ctx->fiber);
}

int
cord_cojoin(struct cord *cord)
{
	assert(cord() != cord);
	assert(cord->id != 0);

	struct cord_cojoin_ctx ctx;
	ctx.loop = loop();
	ctx.fiber = fiber();
	ctx.task_complete = false;

	ev_async_init(&ctx.async, cord_cojoin_wakeup);
	ctx.async.data = &ctx;
	ev_async_start(loop(), &ctx.async);

	struct cord_on_exit handler = { cord_cojoin_on_exit, &ctx };

	/*
	 * cord->on_exit initially holds a NULL value. This field is
	 * change-once.
	 */
	const struct cord_on_exit *prev_handler = NULL; /* expected value */
	bool changed = pm_atomic_compare_exchange_strong(&cord->on_exit,
	                                                 &prev_handler,
	                                                 &handler);
	/*
	 * A handler installation fails either if the thread did exit or
	 * if someone is already joining this cord (BUG).
	 */
	if (!changed) {
		/* Assume cord's thread already exited. */
		assert(prev_handler == CORD_ON_EXIT_WONT_RUN);
	} else {
		/*
		 * Wait until the thread exits. Prior to exit the
		 * thread invokes cord_cojoin_on_exit, signaling
		 * ev_async, making the event loop call
		 * cord_cojoin_wakeup, waking up this fiber again.
		 */
		do {
			assert(cord->id != 0);
			if (fiber_is_cancelled())
				cord_cancel(cord);
			fiber_yield();
		} while (!ctx.task_complete);
	}

	ev_async_stop(loop(), &ctx.async);
	return cord_join(cord);
}

int
break_ev_loop_f(struct trigger *trigger, void *event)
{
	(void) event;
	trigger_clear(trigger);
	ev_break(loop(), EVBREAK_ALL);
	return 0;
}

struct costart_ctx
{
	fiber_func run;
	void *arg;
};

/** Replication acceptor fiber handler. */
static void *
cord_costart_thread_func(void *arg)
{
	struct costart_ctx ctx = *(struct costart_ctx *) arg;
	free(arg);

	struct fiber *f = fiber_new("main", ctx.run);
	cord()->main_fiber = f;

	TRIGGER(break_ev_loop, break_ev_loop_f);
	/*
	 * Got to be in a trigger, to break the loop even
	 * in case of an exception.
	 */
	trigger_add(&f->on_stop, &break_ev_loop);
	fiber_set_joinable(f, true);
	fiber_start(f, ctx.arg);
	if (!fiber_is_dead(f)) {
		/* The fiber hasn't died right away at start. */
		ev_run(loop(), 0);
	}
	/*
	 * Preserve the exception with which the main fiber
	 * terminated, if any.
	 */
	assert(fiber_is_dead(f));
	fiber()->f_ret = fiber_join(f);
	fiber_check_gc();
	cord()->main_fiber = NULL;

	return NULL;
}

int
cord_costart(struct cord *cord, const char *name, fiber_func f, void *arg)
{
	/** Must be allocated to avoid races. */
	struct costart_ctx *ctx = (struct costart_ctx *) malloc(sizeof(*ctx));
	if (ctx == NULL) {
		diag_set(OutOfMemory, sizeof(struct costart_ctx),
			 "malloc", "costart_ctx");
		return -1;
	}
	ctx->run = f;
	ctx->arg = arg;
	if (cord_start(cord, name, cord_costart_thread_func, ctx) == -1) {
		free(ctx);
		return -1;
	}
	return 0;
}

void
cord_set_name(const char *name)
{
	snprintf(cord()->name, sizeof(cord()->name), "%s",
		 name != NULL ? name : "unknown");
	/*
	 * Main thread's name will replace process title in ps, skip it.
	 * Also, skip anonymous cord - its thread's name is set by creator.
	 */
	if (cord_is_main() || name == NULL)
		return;
	tt_pthread_setname(name);
}

bool
cord_is_main(void)
{
	return cord() == &main_cord;
}

static NOINLINE int
check_stack_direction(void *prev_stack_frame)
{
	return __builtin_frame_address(0) < prev_stack_frame ? -1: 1;
}

void
fiber_init(int (*invoke)(fiber_func f, va_list ap))
{
	page_size = small_getpagesize();
	stack_direction = check_stack_direction(__builtin_frame_address(0));
	fiber_invoke = invoke;
	main_thread_id = pthread_self();
	main_cord.loop = ev_default_loop(EVFLAG_AUTO | EVFLAG_ALLOCFD);
	if (main_cord.loop == NULL)
		panic("can't init event loop");
	cord_create(&main_cord, "main");
}

void
fiber_free(void)
{
	assert(pm_atomic_load(&cord_count) == 0);
	cord_exit(&main_cord);
	cord_destroy(&main_cord);
}

int
fiber_wakeup_trigger_cb(struct trigger *trigger, void *event)
{
	(void)event;
	fiber_wakeup(trigger->data);
	return 0;
}

/** Reset current slice on SIGURG. */
static void
signal_sigurg_cb(int signum, siginfo_t *info, void *ctx)
{
	(void)signum;
	(void)ctx;

	assert(cord_is_main());

	/*
	 * Reset the slice and remember the first SIGURG
	 * sender to log it in the next fiber slice check.
	 *
	 * Pass if a SIGURG was received before and not logged.
	 */
	fiber_set_slice(zero_slice);
	if (fiber_sigurg_pid == -1)
		fiber_sigurg_pid = info->si_pid;
}

void
fiber_signal_init(void)
{
	assert(cord_is_main());
	clock_lowres_signal_init();

	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_flags = SA_SIGINFO;
	sa.sa_sigaction = signal_sigurg_cb;
	if (tt_sigaction(SIGURG, &sa) == -1)
		panic_syserror("cannot set fiber sigurg handler");
}

int fiber_stat(fiber_stat_cb cb, void *cb_ctx)
{
	struct fiber *fiber;
	struct cord *cord = cord();
	int res;
	rlist_foreach_entry(fiber, &cord->alive, link) {
		res = cb(fiber, cb_ctx);
		if (res != 0)
			return res;
	}
	return 0;
}

struct lua_State *
fiber_lua_state(struct fiber *f)
{
	return f->storage.lua.stack;
}

void
fiber_set_system(struct fiber *f, bool yesno)
{
	if (yesno) {
		if (!(f->flags & FIBER_IS_SYSTEM)) {
			f->flags |= FIBER_IS_SYSTEM;
			assert(cord()->client_fiber_count > 0);
			cord()->client_fiber_count--;
			if (cord()->shutdown_fiber != NULL &&
			    cord()->client_fiber_count == 0 &&
			    cord()->managed_shutdown_fiber_count == 0)
				fiber_wakeup(cord()->shutdown_fiber);
		}
	} else {
		if (f->flags & FIBER_IS_SYSTEM) {
			f->flags &= ~FIBER_IS_SYSTEM;
			cord()->client_fiber_count++;
		}
	}
}

void
fiber_set_managed_shutdown(struct fiber *f)
{
	if (!(f->flags & FIBER_MANAGED_SHUTDOWN)) {
		f->flags |= FIBER_MANAGED_SHUTDOWN;
		cord()->managed_shutdown_fiber_count++;
	}
}

int
fiber_shutdown(double timeout)
{
	assert(cord()->shutdown_fiber == NULL);
	cord()->is_shutdown = true;
	struct fiber *fiber;
	rlist_foreach_entry(fiber, &cord()->alive, link) {
		if (!(fiber->flags & FIBER_IS_SYSTEM) ||
		    (fiber->flags & FIBER_MANAGED_SHUTDOWN))
			fiber_cancel(fiber);
	}
	cord()->shutdown_fiber = fiber();
	double deadline = ev_monotonic_now(loop()) + timeout;
	while (cord()->client_fiber_count != 0 ||
	       cord()->managed_shutdown_fiber_count != 0) {
		if (fiber_yield_deadline(deadline)) {
			diag_set(TimedOut);
			break;
		}
	}
	cord()->shutdown_fiber = NULL;
	if (cord()->client_fiber_count != 0 ||
	    cord()->managed_shutdown_fiber_count != 0)
		return -1;
	return 0;
}
