/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "lib/ann/ann_backend.h"
#include "lib/ann/ann_numeric.h"
#include "lib/ann/ann_vector.h"
#include "lib/core/mp_embedding.h"
#include "trivia/util.h"

#include <fenv.h>
#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#ifdef __SSE__
#include <pmmintrin.h>
#endif

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"
#include "ann_test_utils.h"

static struct ann_search_control
search_control(uint64_t work_limit)
{
	struct ann_search_control control = {0};
	control.work_limit = work_limit;
	return control;
}

static bool
accept_label(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	(void)vector;
	return label == *(uint64_t *)ctx;
}

static uint64_t
clock_now(void *ctx)
{
	return *(uint64_t *)ctx;
}

static bool
always_stop(void *ctx)
{
	(void)ctx;
	return true;
}

static enum ann_status
ann_distance(const float *query, const float *vector, uint32_t dimension,
	     enum ann_metric metric, struct ann_search_control *control,
	     double *out)
{
	return ann_distance_raw(query, false, vector, false, dimension,
				metric, control, out);
}

static void
test_numeric(void)
{
	header();
	plan(19);
	float huge_a[] = {1e20f};
	float huge_b[] = {-1e20f};
	double distance = 0;
	is(ann_distance(huge_a, huge_b, 1, ANN_L2, NULL, &distance),
	   ANN_OK, "large L2 computed");
	long double delta = (long double)huge_a[0] - huge_b[0];
	long double oracle = delta * delta;
	ok(fabsl((long double)distance - oracle) <=
	   8 * DBL_EPSILON * oracle, "L2 uses float64 arithmetic");
	float ip_a[] = {2, 3};
	float ip_b[] = {4, 5};
	is(ann_distance(ip_a, ip_b, 2, ANN_IP, NULL, &distance), ANN_OK,
	   "IP computed");
	is(distance, -22, "IP distance may be negative");
	is(ann_distance(ip_a, ip_a, 2, ANN_COSINE, NULL, &distance),
	   ANN_OK, "cosine computed");
	ok(distance >= 0 && distance < 1e-14,
	   "cosine is clamped at one");
	float zero[] = {0, 0};
	is(ann_distance(zero, ip_a, 2, ANN_COSINE, NULL, &distance),
	   ANN_INVALID, "zero cosine query rejected");
	is(ann_distance(ip_a, ip_b, 0, ANN_L2, NULL, &distance),
	   ANN_INVALID, "zero dimension rejected");
	is(ann_distance(NULL, ip_b, 2, ANN_L2, NULL, &distance), ANN_INVALID,
	   "missing query rejected");
	is(ann_distance(ip_a, NULL, 2, ANN_L2, NULL, &distance), ANN_INVALID,
	   "missing vector rejected");
	is(ann_distance(ip_a, ip_b, 2, ANN_L2, NULL, NULL), ANN_INVALID,
	   "missing distance output rejected");
	is(ann_distance(ip_a, ip_b, 2, (enum ann_metric)-1, NULL, &distance),
	   ANN_INVALID, "unknown distance metric rejected");
	float bad[] = {NAN, 1};
	is(ann_distance(bad, ip_b, 2, ANN_L2, NULL, &distance),
	   ANN_INVALID, "non-finite canonical component rejected");
	is(ann_vector_validate_f32(ip_a, 2, (enum ann_metric)-1),
	   ANN_INVALID, "unknown distance rejected");
	float subnormal[] = {FLT_TRUE_MIN};
	is(ann_distance(subnormal, subnormal, 1, ANN_COSINE,
			NULL, &distance), ANN_OK,
	   "nonzero float32 subnormal keeps a cosine norm");
	is(distance, 0, "zero cosine distance for equal subnormal vectors");
	/* Both the squared distance and dot product lose a term in float32. */
	float query[] = {10000, 1, 10000};
	float vector[] = {20000, 2, -20000};
	double expected[] = {
		[ANN_L2] = 1000000001,
		[ANN_COSINE] = 1 - 1.0 / 200000001,
		[ANN_IP] = -1,
	};
	for (enum ann_metric metric = ANN_L2; metric <= ANN_IP; ++metric) {
		enum ann_status status = ann_distance(query, vector, 3, metric,
						      NULL, &distance);
		ok(status == ANN_OK &&
		   fabs(distance - expected[metric]) <= DBL_EPSILON,
		   "metric %d retains the middle term", metric);
	}
	check_plan();
	footer();
}

static uint64_t
advancing_clock(void *ctx)
{
	return ++*(uint64_t *)ctx;
}

static bool
stop_on_second_poll(void *ctx)
{
	return advancing_clock(ctx) == 2;
}

static void
test_search_control(void)
{
	header();
	plan(8);

	is(ann_search_control_poll(NULL), ANN_INVALID, "control is required");
	struct ann_search_control control = search_control(0);
	is(ann_search_control_step(&control), ANN_INVALID, "zero work limit");
	control = search_control(UINT64_MAX);
	control.work_done = UINT64_MAX - 1;
	is(ann_search_control_step(&control), ANN_OK, "consume the last unit");
	is(ann_search_control_poll(&control), ANN_OK, "poll consumes no work");
	is(ann_search_control_step(&control), ANN_WORK_LIMIT,
	   "budget exhausted");
	uint64_t polls = 1;
	control.ctx = &polls;
	control.should_stop = stop_on_second_poll;
	is(ann_search_control_step(&control), ANN_STOPPED,
	   "cancellation takes precedence over the work limit");
	control.deadline_ns = polls + 1;
	control.now_ns = advancing_clock;
	is(ann_search_control_step(&control), ANN_TIMEOUT,
	   "deadline takes precedence over the work limit");
	is(control.work_done, UINT64_MAX, "work counter did not wrap");

	check_plan();
	footer();
}

static void
test_validation(void)
{
	header();
	plan(18);

	const float zero = 0;
	const float good[65] = {[64] = 1};
	const float bad[] = {0, INFINITY};
	alignas(4) const char packed[] = "\xff\0\0\0\0\0\0\x80\x7f";
	const char *data = packed + 1;
	is(ann_vector_validate_f32(NULL, 1, ANN_L2), ANN_INVALID,
	   "reject a missing native vector");
	is(ann_vector_validate_le(NULL, 1, ANN_L2), ANN_INVALID,
	   "reject a missing packed vector");
	is(ann_vector_validate_le(data, 0, ANN_L2), ANN_INVALID,
	   "reject an empty packed vector");
	is(ann_vector_validate_le(data, 1, (enum ann_metric)-1), ANN_INVALID,
	   "reject an unknown packed metric");
	is(ann_vector_validate_le(data, 1, ANN_COSINE), ANN_INVALID,
	   "reject a zero packed cosine vector");
	is(ann_vector_validate_le(data, 1, ANN_IP), ANN_OK,
	   "zero is a valid inner product vector");
	is(ann_vector_validate_le(data, 2, ANN_L2), ANN_INVALID,
	   "reject a non-finite packed coordinate");
	is(ann_query_validate(good, 65, ANN_COSINE, NULL), ANN_INVALID,
	   "a search query requires a budget");

	uint64_t polls = 0;
	struct ann_search_control control = search_control(70);
	control.work_done = 5;
	control.ctx = &polls;
	control.deadline_ns = UINT64_MAX;
	control.now_ns = advancing_clock;
	is(ann_query_validate(good, 65, ANN_COSINE, &control), ANN_OK,
	   "exact remaining budget covers the query");
	ok(control.work_done == 70 && polls > 1 && polls < 65,
	   "debit each coordinate and poll between blocks");
	control = search_control(2);
	is(ann_query_validate(bad, 2, ANN_IP, &control), ANN_INVALID,
	   "reject a non-finite query coordinate");
	is(control.work_done, 2, "charge the invalid coordinate");
	control = search_control(1);
	is(ann_query_validate(bad, 2, ANN_IP, &control), ANN_WORK_LIMIT,
	   "stop before an invalid coordinate beyond the budget");
	is(control.work_done, 1, "charge only the available work");

	polls = 0;
	control = search_control(1);
	control.ctx = &polls;
	control.should_stop = stop_on_second_poll;
	is(ann_query_validate(&zero, 1, ANN_L2, &control), ANN_STOPPED,
	   "poll once more before accepting a short query");
	is(control.work_done, 1, "charge the last coordinate before stopping");

	polls = 0;
	control = search_control(65);
	control.ctx = &polls;
	control.now_ns = advancing_clock;
	control.deadline_ns = 2;
	is(ann_query_validate(good, 65, ANN_COSINE, &control), ANN_TIMEOUT,
	   "deadline stops query validation between blocks");
	ok(control.work_done > 0 && control.work_done <= 32,
	   "query validation polls within one block");

	check_plan();
	footer();
}

static void
test_subnormals(void)
{
	header();
	plan(20);

	const float small = FLT_TRUE_MIN, negative = -FLT_TRUE_MIN;
	const float large = FLT_MAX, zero = 0;
	static const char small_le[] = "\x01\0\0\0";
	static const char negative_le[] = "\x01\0\0\x80";
	static const char large_le[] = "\xff\xff\x7f\x7f";
	static const char zero_le[] = "\0\0\0\0";
#ifdef __SSE__
	unsigned int saved = _mm_getcsr();
	if (__builtin_cpu_supports("sse3"))
		_mm_setcsr(saved | _MM_DENORMALS_ZERO_ON | _MM_FLUSH_ZERO_ON);
#endif
	is(ann_vector_validate_f32(&small, 1, ANN_COSINE), ANN_OK,
	   "nonzero native subnormal has a cosine norm");
	is(ann_vector_validate_le(small_le, 1, ANN_COSINE), ANN_OK,
	   "nonzero packed subnormal has a cosine norm");
	struct ann_search_control control = search_control(1);
	is(ann_query_validate(&negative, 1, ANN_COSINE, &control), ANN_OK,
	   "negative subnormal is a valid cosine query");
	is(control.work_done, 1, "subnormal query consumes one unit");

	for (unsigned format = 0; format < 4; ++format) {
		bool q_le = format & 1;
		bool v_le = format & 2;
		const void *q = q_le ? (const void *)small_le : &small;
		const void *x = v_le ? (const void *)zero_le : &zero;
		double distance = -1;
		enum ann_status rc = ann_distance_raw(q, q_le, x, v_le, 1,
						      ANN_L2, NULL, &distance);
		ok(rc == ANN_OK && distance == ldexp(1.0, -298),
		   "format %u preserves squared subnormal distance", format);
		x = v_le ? (const void *)large_le : &large;
		rc = ann_distance_raw(q, q_le, x, v_le, 1, ANN_IP, NULL,
				      &distance);
		ok(rc == ANN_OK && distance == 1 - ldexp((double)large, -149),
		   "format %u retains a subnormal inner product", format);
		x = v_le ? (const void *)negative_le : &negative;
		rc = ann_distance_raw(q, q_le, x, v_le, 1, ANN_COSINE, NULL,
				      &distance);
		ok(rc == ANN_OK && distance == 2,
		   "format %u distinguishes opposite subnormals", format);
		distance = -1;
		rc = ann_distance_cosine_validated(q, q_le, x, v_le, 1, NULL,
						   &distance);
		ok(rc == ANN_OK && distance == 2,
		   "format %u preserves validated subnormals", format);
	}
#ifdef __SSE__
	_mm_setcsr(saved);
#endif
	check_plan();
	footer();
}

static void
test_distance_control(void)
{
	header();
	plan(31);
	enum { DIMENSION = 129 };
	float query[DIMENSION] = {1};
	float vector[DIMENSION] = {0};
	vector[DIMENSION - 1] = 4;
	double distance = -1;
	uint64_t polls = 0;
	struct ann_search_control control = search_control(DIMENSION + 7);
	control.work_done = 7;
	control.deadline_ns = UINT64_MAX;
	control.now_ns = advancing_clock;
	control.ctx = &polls;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_OK, "distance can use the exact remaining budget");
	is(distance, 17, "distance includes components from the tail");
	ok(control.work_done == control.work_limit,
	   "successful distance charges each component");
	ok(polls > 1 && polls < DIMENSION, "distance polls between blocks");

	distance = -1;
	control = search_control(DIMENSION - 1);
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_WORK_LIMIT, "distance stops before exceeding the budget");
	ok(control.work_done == control.work_limit,
	   "work limit charges only the available components");
	is(distance, -1, "work exhaustion leaves the output untouched");

	control = search_control(UINT64_MAX);
	control.work_done = UINT64_MAX - 2;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_WORK_LIMIT, "near maximum, work limit does not wrap");
	ok(control.work_done == UINT64_MAX, "work counter saturates");
	control = search_control(1);
	control.work_done = 2;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_WORK_LIMIT, "distance respects a previously exhausted budget");
	ok(control.work_done == 2, "already exhausted budget is unchanged");

	polls = 0;
	control = search_control(DIMENSION);
	control.deadline_ns = 1;
	control.now_ns = advancing_clock;
	control.ctx = &polls;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_TIMEOUT, "expired deadline stops before processing a block");
	ok(control.work_done == 0, "expired deadline consumes no work");

	polls = 0;
	control.deadline_ns = 2;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_TIMEOUT, "deadline also stops an in-progress distance");
	ok(control.work_done > 0 && control.work_done <= 32,
	   "deadline is checked within one block");
	is(distance, -1, "timeout leaves the output untouched");

	polls = 0;
	control = search_control(DIMENSION);
	control.should_stop = stop_on_second_poll;
	control.ctx = &polls;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_STOPPED, "cancel check also runs without a deadline");
	ok(control.work_done > 0 && control.work_done <= 32,
	   "cancellation is checked within one block");
	is(distance, -1, "cancellation leaves the output untouched");

	polls = 0;
	control = search_control(4);
	control.deadline_ns = 2;
	control.now_ns = advancing_clock;
	control.ctx = &polls;
	is(ann_distance(query, vector, 4, ANN_L2, &control, &distance),
	   ANN_TIMEOUT, "deadline is checked before publishing a short result");
	ok(control.work_done == 4, "timeout at completion charges all work");
	is(distance, -1, "expired result leaves the output untouched");

	polls = 0;
	control.work_done = 0;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_TIMEOUT, "deadline wins when a partial block exhausts work");
	ok(control.work_done == 4, "partial block uses the remaining budget");

	vector[DIMENSION - 2] = NAN;
	control = search_control(DIMENSION);
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_INVALID, "invalid component in the tail is rejected");
	ok(control.work_done == DIMENSION - 1,
	   "invalid component charges only the components visited");
	is(distance, -1, "invalid input leaves the output untouched");

	control = search_control(DIMENSION - 2);
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_WORK_LIMIT, "invalid component beyond budget is not visited");
	ok(control.work_done == control.work_limit,
	   "uncharged component does not extend the work budget");

	control = search_control(DIMENSION);
	control.deadline_ns = 1;
	is(ann_distance(query, vector, DIMENSION, ANN_L2, &control, &distance),
	   ANN_INVALID, "deadline still requires a clock callback");
	ok(control.work_done == 0, "invalid control consumes no work");
	check_plan();
	footer();
}

static void
test_distance_packed(void)
{
	header();
	plan(10);
	enum { DIMENSION = 34 };
	float query[DIMENSION] = {8192, 8192, [31] = 1.5f, [32] = -2.5f,
				  [33] = FLT_TRUE_MIN};
	float vector[DIMENSION] = {8192, -8192, [31] = -2, [32] = 3,
				   [33] = 2 * FLT_TRUE_MIN};
	alignas(4) char query_storage[1 + DIMENSION * sizeof(float)];
	alignas(4) char vector_storage[1 + DIMENSION * sizeof(float)];
	char *packed_query = query_storage + 1;
	char *packed_vector = vector_storage + 1;
	for (uint32_t i = 0; i < DIMENSION; ++i) {
		embedding_f32le_store(packed_query, i, query[i]);
		embedding_f32le_store(packed_vector, i, vector[i]);
	}
	for (enum ann_metric metric = ANN_L2; metric <= ANN_IP; ++metric) {
		double expected;
		fail_unless(ann_distance(query, vector, DIMENSION, metric, NULL,
					 &expected) == ANN_OK);
		for (unsigned format = 1; format <= 3; ++format) {
			bool q_le = format & 1;
			bool v_le = format & 2;
			const void *q = q_le ? (void *)packed_query : query;
			const void *v = v_le ? (void *)packed_vector : vector;
			struct ann_search_control control =
				search_control(DIMENSION);
			double distance;
			enum ann_status status =
				ann_distance_raw(q, q_le, v, v_le, DIMENSION,
						 metric, &control, &distance);
			ok(status == ANN_OK && distance == expected &&
			   control.work_done == DIMENSION,
			   "metric %d format %u preserves distance and debit",
			   metric, format);
		}
	}

	embedding_f32le_store(packed_vector, 32, INFINITY);
	struct ann_search_control control = search_control(33);
	double distance = -1;
	enum ann_status status = ann_distance_raw(query, false, packed_vector,
						  true, DIMENSION, ANN_L2,
						  &control, &distance);
	ok(status == ANN_INVALID && control.work_done == 33 && distance == -1,
	   "packed infinity after the first block is charged and rejected");
	check_plan();
	footer();
}

static void
test_cosine_validated(void)
{
	header();
	plan(17);
	enum { DIMENSION = 67 };
	float query[DIMENSION] = {
		FLT_MAX, -FLT_MAX / 2, -0.0f, FLT_TRUE_MIN, -1,
		[31] = 0.125f, [32] = -1.75f, [66] = 1.25f,
	};
	float vector[DIMENSION] = {
		1, FLT_MAX, FLT_MAX, -FLT_TRUE_MIN, 0.0f,
		[31] = -0.0625f, [32] = 1, [66] = 2,
	};
	alignas(4) char q_storage[1 + sizeof(query)];
	alignas(4) char v_storage[1 + sizeof(vector)];
	char *packed_query = q_storage + 1;
	char *packed_vector = v_storage + 1;
	for (uint32_t i = 0; i < DIMENSION; ++i) {
		embedding_f32le_store(packed_query, i, query[i]);
		embedding_f32le_store(packed_vector, i, vector[i]);
	}
	int original_round = fegetround();
	int modes[] = {FE_TONEAREST, FE_UPWARD, FE_DOWNWARD, FE_TOWARDZERO};
	for (size_t i = 0; i < lengthof(modes); ++i) {
		fail_unless(fesetround(modes[i]) == 0);
		double expected;
		fail_unless(ann_distance(query, vector, DIMENSION, ANN_COSINE,
					 NULL, &expected) == ANN_OK);
		for (unsigned format = 0; format < 4; ++format) {
			bool q_le = format & 1;
			bool v_le = format & 2;
			const void *q = q_le ? (void *)packed_query : query;
			const void *v = v_le ? (void *)packed_vector : vector;
			struct ann_search_control control =
				search_control(DIMENSION);
			double result;
			enum ann_status status = ann_distance_cosine_validated(
				q, q_le, v, v_le, DIMENSION, &control, &result);
			bool matches = status == ANN_OK &&
				       memcmp(&result, &expected, sizeof(result))
				       == 0;
			ok(matches && control.work_done == DIMENSION,
			   "mode %d format %u preserves bits and work",
			   modes[i], format);
		}
	}
	fail_unless(fesetround(original_round) == 0);

	double result = -1;
	struct ann_search_control control = search_control(DIMENSION - 1);
	enum ann_status status = ann_distance_cosine_validated(
		query, false, packed_vector, true, DIMENSION, &control,
		&result);
	ok(status == ANN_WORK_LIMIT && control.work_done == DIMENSION - 1 &&
	   result == -1, "partial block charges only the remaining work");
	check_plan();
	footer();
}

static void
test_lifecycle(void)
{
	header();
	plan(27);
	const struct ann_backend_ops *ops = ann_backend_find("flat");
	ok(ops != NULL,
	   "reference implementation is registered");
	struct owner first = {0}, second = {0};
	struct ann_memory first_mem = owner_memory(&first);
	struct ann_memory second_mem = owner_memory(&second);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend = NULL, *other = NULL;
	is(ops->create(&config, &first_mem, &backend), ANN_OK,
	   "first owner creates a backend");
	is(ops->create(&config, &second_mem, &other), ANN_OK,
	   "second owner creates a backend");
	float one[] = {1, 0}, two[] = {-1, 0}, three[] = {2, 0};
	is(insert(ops, backend, 2, two), ANN_OK, "insert label two");
	is(insert(ops, backend, 1, one), ANN_OK, "insert label one");
	is(insert(ops, backend, 3, three), ANN_OK, "insert label three");
	ok(ops->is_live(backend, 2), "inserted label is live");
	is(insert(ops, other, 9, one), ANN_OK, "second owner inserts");
	struct ann_backend_stats stats;
	ops->stat(backend, &stats);
	ok(stats.live == 3 && stats.retired == 0 && stats.capacity >= 3,
	   "stats describe retained entries");
	struct ann_search_control control = search_control(100);
	uint64_t selected = 3;
	struct ann_filter filter = {accept_label, &selected};
	struct ann_search_opts opts = {
		.candidate_limit = 1, .query_dimension = 2,
		.filter = &filter, .control = &control,
	};
	struct ann_candidate out[3];
	uint32_t count;
	float query[] = {0, 0};
	is(ops->search(backend, query, &opts, out, &count), ANN_OK,
	   "predicate search succeeds");
	ok(count == 1 && out[0].label == 3,
	   "predicate filters before candidate limit");
	struct ann_change *change = NULL;
	is(ops->set_live(backend, 2, false), ANN_OK, "hide the label");
	is(ops->set_live(backend, 2, true), ANN_OK, "restore visibility");
	opts.filter = NULL;
	opts.candidate_limit = 3;
	control = search_control(100);
	is(ops->search(backend, query, &opts, out, &count), ANN_OK,
	   "search after reactivation succeeds");
	ok(count == 3, "reactivation restores the third result");
	is(ops->set_live(backend, 2, false), ANN_OK, "retire the label");
	is(ops->reclaim(backend, 2), ANN_OK, "retired version reclaimed");
	ops->stat(backend, &stats);
	ok(stats.live == 2 && stats.retired == 0 &&
	   stats.resident_bytes == first.bytes,
	   "GC updates retained-version and memory counters");
	is(prepare_insert(ops, backend, 4, one, 1, &change),
	   ANN_INVALID, "insert dimension mismatch rejected");
	opts.query_dimension = 1;
	is(ops->search(backend, query, &opts, out, &count), ANN_INVALID,
	   "query dimension mismatch rejected");
	config.metric = (enum ann_metric)-1;
	struct ann_backend *invalid = (struct ann_backend *)1;
	is(ops->create(&config, &first_mem, &invalid), ANN_INVALID,
	   "invalid backend metric rejected");
	is(invalid, NULL, "invalid create clears output pointer");
	is(prepare_insert(ops, backend, 4, one, 2, &change),
	   ANN_OK, "rollback insert prepared");
	ops->stat(backend, &stats);
	is(stats.resident_bytes, first.bytes, "prepare counts the undo record");
	is(ops->apply(change, NULL), ANN_OK, "rollback insert applied");
	size_t allocations = first.calls;
	first.fail_at = allocations + 1;
	ops->rollback(change);
	ops->finish(change);
	ops->stat(backend, &stats);
	ok(first.calls == allocations &&
	   stats.resident_bytes == first.bytes,
	   "rollback and finish release the undo record without allocating");
	ops->destroy(backend);
	ops->destroy(other);
	ok(first.bytes == 0 && second.bytes == 0 &&
	   first.bad_free == 0 && second.bad_free == 0,
	   "both allocation contexts fully released");
	check_plan();
	footer();
}

static void
test_control(const char *backend_name)
{
	header();
	plan(14);
	const struct ann_backend_ops *ops = ann_backend_find(backend_name);
	struct owner owner = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend = NULL;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "control test backend created");
	float vector[] = {1, 0}, query[] = {0, 0};
	is(insert(ops, backend, 1, vector), ANN_OK, "control test inserted");
	struct ann_candidate out[1];
	uint32_t count = 9;
	struct ann_search_control control = search_control(1);
	struct ann_search_opts opts = {1, 2, NULL, &control, NULL, NULL, NULL};
	is(ops->search(backend, query, &opts, out, &count), ANN_WORK_LIMIT,
	   "query validation obeys work budget");
	is(count, 0, "work error has no successful result");
	control = search_control(3);
	is(ops->search(backend, query, &opts, out, &count), ANN_WORK_LIMIT,
	   "candidate and distance work share one budget");
	is(count, 0, "distance work error has no result");
	uint64_t absent = 99;
	struct ann_filter filter = {accept_label, &absent};
	opts.filter = &filter;
	control = search_control(2);
	is(ops->search(backend, query, &opts, out, &count), ANN_WORK_LIMIT,
	   "filtered-out candidate still consumes work");
	is(count, 0, "filtered scan has no partial result");
	opts.filter = NULL;
	uint64_t now = 10;
	control = search_control(100);
	control.deadline_ns = 10;
	control.now_ns = clock_now;
	control.ctx = &now;
	is(ops->search(backend, query, &opts, out, &count), ANN_TIMEOUT,
	   "expired monotonic deadline stops search");
	control = search_control(100);
	control.should_stop = always_stop;
	is(ops->search(backend, query, &opts, out, &count), ANN_STOPPED,
	   "caller stop callback stops search");
	control = search_control(100);
	opts.candidate_limit = 0;
	is(ops->search(backend, query, &opts, NULL, &count), ANN_OK,
	   "zero candidate limit validates and succeeds");
	is(count, 0, "zero candidate limit is empty");
	float invalid[] = {NAN, 1};
	is(ops->search(backend, invalid, &opts, NULL, &count), ANN_INVALID,
	   "zero limit still validates query");
	ops->destroy(backend);
	is(owner.bytes, 0, "control test memory released");
	check_plan();
	footer();
}

static void
test_metric_search(void)
{
	header();
	plan(12);
	const struct ann_backend_ops *ops = ann_backend_find("flat");
	struct owner owner = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_COSINE, NULL};
	struct ann_backend *backend = NULL;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "cosine backend created");
	float forward[] = {1, 0}, backward[] = {-1, 0};
	float zero[] = {0, 0};
	is(insert(ops, backend, 1, forward), ANN_OK,
	   "cosine forward inserted");
	is(insert(ops, backend, 2, backward), ANN_OK,
	   "cosine backward inserted");
	struct ann_search_control control = search_control(100);
	struct ann_search_opts opts = {2, 2, NULL, &control, NULL, NULL, NULL};
	struct ann_candidate out[2];
	uint32_t count = 0;
	is(ops->search(backend, forward, &opts, out, &count), ANN_OK,
	   "cosine Flat search succeeds");
	ok(count == 2 && out[0].label == 1 && out[0].distance == 0 &&
	   out[1].label == 2 && out[1].distance == 2,
	   "cosine Flat returns exact order and distance");
	struct ann_change *change = NULL;
	is(prepare_insert(ops, backend, 3, zero, 2, &change),
	   ANN_INVALID, "cosine Flat rejects zero norm");
	ops->destroy(backend);
	config.metric = ANN_IP;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "IP backend created");
	float stronger[] = {2, 0};
	is(insert(ops, backend, 10, stronger), ANN_OK,
	   "stronger IP vector inserted");
	is(insert(ops, backend, 11, forward), ANN_OK,
	   "weaker IP vector inserted");
	control = search_control(100);
	is(ops->search(backend, forward, &opts, out, &count), ANN_OK,
	   "IP Flat search succeeds");
	ok(count == 2 && out[0].label == 10 && out[0].distance == -1 &&
	   out[1].label == 11 && out[1].distance == 0,
	   "IP Flat returns negative distance in exact order");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "metric backends release all owner memory");
	check_plan();
	footer();
}

/** Cancellation point during ordering of the completed candidate set. */
struct sort_stop {
	/** Statistics of the search in progress. */
	const struct ann_search_stats *stats;
	/** Total number of candidates in the unfiltered scan. */
	uint32_t total;
	/** Polls since all distances were computed. */
	unsigned polls;
};

static bool
stop_during_sort(void *ctx)
{
	struct sort_stop *stop = ctx;
	return stop->stats->computed_distances == stop->total &&
	       ++stop->polls == 2;
}

static void
test_flat_top_k(void)
{
	header();
	enum { ROW_COUNT = 67 };
	static const uint32_t limits[] = {1, 2, 5, ROW_COUNT, ROW_COUNT + 3};
	plan(lengthof(limits) * 2 + 6);

	const struct ann_backend_ops *ops = ann_backend_find("flat");
	struct owner owner = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {.dimension = 2, .metric = ANN_L2};
	struct ann_backend *backend = NULL;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	/* Visit each label once in an order different from the result. */
	for (uint32_t i = 0; i < ROW_COUNT; ++i) {
		uint32_t label = (i * 17) % ROW_COUNT + 1;
		float vector[] = {(float)(label / 3), 0};
		fail_unless(insert(ops, backend, label, vector) == ANN_OK);
	}

	struct ann_candidate out[ROW_COUNT + 3];
	struct ann_search_stats stats;
	struct ann_search_control control;
	struct ann_search_opts opts = {
		.query_dimension = 2, .control = &control, .stats = &stats,
	};
	const float query[] = {0, 0};
	uint32_t count;
	for (size_t i = 0; i < lengthof(limits); ++i) {
		opts.candidate_limit = limits[i];
		control = search_control(2 + 3 * ROW_COUNT);
		memset(&stats, 0xff, sizeof(stats));
		enum ann_status rc = ops->search(backend, query, &opts, out,
						 &count);
		/* Equal distances within each group are ordered by label. */
		uint32_t n = MIN(limits[i], ROW_COUNT);
		bool ordered = rc == ANN_OK && count == n;
		for (uint32_t j = 0; ordered && j < n; ++j) {
			uint64_t label = j + 1;
			double x = label / 3;
			ordered = out[j].label == label &&
				  out[j].distance == x * x;
		}
		ok(ordered, "nearest %u results in distance/label order", n);
		ok(stats.computed_distances == ROW_COUNT &&
		   stats.expanded_nodes == 0 && stats.restarts == 0 &&
		   control.work_done == control.work_limit,
		   "limit %u charges all visits and resets stats", limits[i]);
	}

	/* Two complete distances, then one coordinate of the third. */
	control = search_control(2 + 2 * 3 + 2);
	is(ops->search(backend, query, &opts, out, &count), ANN_WORK_LIMIT,
	   "budget runs out within a candidate");
	ok(count == 0 && stats.computed_distances == 2,
	   "no partial results and only completed distances in statistics");

	struct sort_stop stop = {.stats = &stats, .total = ROW_COUNT};
	control = search_control(2 + 3 * ROW_COUNT);
	control.ctx = &stop;
	control.should_stop = stop_during_sort;
	is(ops->search(backend, query, &opts, out, &count), ANN_STOPPED,
	   "ordering the final candidates can be cancelled");
	ok(count == 0 && stats.computed_distances == ROW_COUNT &&
	   control.work_done == control.work_limit,
	   "failed ordering preserves work and invalidates the results");

	/* K=1 can publish its single candidate without sorting. */
	control.work_done = 0;
	opts.candidate_limit = 1;
	stop.polls = 1;
	ok(ops->search(backend, query, &opts, out, &count) == ANN_STOPPED &&
	   count == 0, "cancel before publishing the sorted candidates");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release backend storage");

	check_plan();
	footer();
}

static void
test_failure(void)
{
	header();
	plan(11);
	const struct ann_backend_ops *ops = ann_backend_find("flat");
	struct ann_config config = {2, ANN_L2, NULL};
	float vector[] = {1, 0};
	struct owner failed_owner = {.fail_at = 1};
	struct ann_memory failed_memory = owner_memory(&failed_owner);
	struct ann_backend *failed_backend = (struct ann_backend *)1;
	is(ops->create(&config, &failed_memory, &failed_backend),
	   ANN_OUT_OF_MEMORY, "create reports allocation failure");
	is(failed_backend, NULL, "failed create clears output pointer");
	is(failed_owner.bytes, 0, "failed create retains no memory");
	for (int point = 1; point <= 2; ++point) {
		struct owner owner = {0};
		struct ann_memory memory = owner_memory(&owner);
		struct ann_backend *backend = NULL;
		fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
		owner.fail_at = owner.calls + point;
		struct ann_change *change = NULL;
		is(prepare_insert(ops, backend, 1, vector, 2, &change),
		   ANN_OUT_OF_MEMORY, "prepare fails at allocation %d", point);
		is(change, NULL, "failed prepare returns no undo record");
		struct ann_backend_stats stats;
		ops->stat(backend, &stats);
		is(stats.live, 0, "failed prepare leaves logical state empty");
		ops->destroy(backend);
		ok(owner.bytes == 0 && owner.bad_free == 0,
		   "failed prepare releases owner %d", point);
	}
	check_plan();
	footer();
}

static void
release_borrowed(void *ctx)
{
	++*(int *)ctx;
}

static bool
accept_any_label(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	(void)vector;
	(void)label;
	(void)ctx;
	return true;
}

static void
test_nested_changes(void)
{
	header();
	plan(13);

	const struct ann_backend_ops *ops = ann_backend_find("flat");
	struct owner owner = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {.dimension = 2, .metric = ANN_L2};
	struct ann_backend *backend = NULL;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	static const char packed[2][8] = {"\0\0\x80\x3f", "\0\0\0\x40"};
	int released[2] = {0};
	struct ann_change *changes[2];
	for (unsigned i = 0; i < lengthof(changes); ++i) {
		struct ann_vector *v = ann_vector_borrow(
			&memory, packed[i], 2, &released[i], release_borrowed);
		fail_unless(v != NULL);
		fail_unless(ops->prepare_shared(backend, i, v, &changes[i]) ==
			    ANN_OK);
		ann_vector_unref(v);
		fail_unless(ops->apply(changes[i], NULL) == ANN_OK);
	}
	ops->finish(changes[1]);
	ops->rollback(changes[0]);
	ops->finish(changes[0]);
	ok(!ops->contains(backend, 0) && ops->is_live(backend, 1),
	   "rolling back the outer insertion preserves the committed inner one");
	ok(released[0] == 1 && released[1] == 0,
	   "rolling back releases only the outer coordinates");

	struct ann_change *change = NULL;
	const float value[] = {3, 0};
	is(ops->set_live(backend, 0, false), ANN_NOT_FOUND,
	   "cannot hide a rolled-back label");
	is(ops->reclaim(backend, 1), ANN_NOT_FOUND,
	   "cannot reclaim a live label");
	fail_unless(prepare_insert(ops, backend, 3, value, 2, &change) ==
		    ANN_OK);
	is(ops->reserve(backend, 8), ANN_BUSY,
	   "reserve waits for pending publication");
	fail_unless(ops->set_live(backend, 1, false) == ANN_OK);
	ops->rollback(change);
	is(ops->apply(change, NULL), ANN_INVALID,
	   "a rolled-back change cannot be reapplied");
	ops->finish(change);
	ok(!ops->is_live(backend, 1),
	   "undo of an insert preserves independent visibility");
	is(insert(ops, backend, 1, value), ANN_EXISTS,
	   "a retired label cannot be inserted again until reclaimed");

	is(ops->reserve(backend, 1), ANN_OK, "reserved slots can be reused");
	fail_unless(ops->set_live(backend, 1, true) == ANN_OK);
	fail_unless(prepare_insert(ops, backend, 3, value, 2, &change) ==
		    ANN_OK);
	struct ann_change *pending = NULL;
	is(prepare_insert(ops, backend, 2, value, 2, &pending), ANN_BUSY,
	   "a second change waits for the pending change to be applied");
	fail_unless(ops->apply(change, NULL) == ANN_OK);
	fail_unless(prepare_insert(ops, backend, 2, value, 2, &pending) ==
		    ANN_OK);
	struct ann_backend_stats stats;
	ops->stat(backend, &stats);
	is(stats.resident_bytes + ann_vector_overhead(), owner.bytes,
	   "count both undo records and exclude the shared vector");
	ops->destroy(backend);
	ok(released[0] == 1 && released[1] == 1,
	   "destroy releases the remaining external owner once");
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "destroy frees both applied and unapplied changes");

	check_plan();
	footer();
}

/** A predicate can inspect coordinates inserted through the copying API. */
static bool
accept_copied_vector(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	const float *expected = ctx;
	if (label != 17 || vector == NULL ||
	    ann_vector_is_borrowed(vector) ||
	    ann_vector_owner(vector) != NULL || ann_vector_dimension(vector) != 2)
		return false;
	const float *actual = ann_vector_data(vector);
	return actual[0] == expected[0] && actual[1] == expected[1];
}

/** Both backends obey the same contract without implementation extensions. */
static void
test_backend_contract(const char *backend_name)
{
	header();
	plan(43);
	const struct ann_backend_ops *ops = ann_backend_find(backend_name);
	fail_unless(ops != NULL);
	is(ann_backend_find(ops->name), ops,
	   "backend is registered under its own name");
	struct owner owner = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend = NULL;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "%s creates through the common factory", backend_name);
	is(ops->reserve(backend, 8), ANN_OK, "reserve before mutation");
	float expected[] = {1, 2}, input[] = {1, 2};
	struct ann_change *copied = NULL;
	is(prepare_insert(ops, backend, 17, input, 2, &copied), ANN_OK,
	   "prepare privately owned coordinates");
	input[0] = 0;
	is(ops->apply(copied, NULL), ANN_OK, "publish copied coordinates");
	struct ann_search_control copy_control = search_control(1000000);
	struct ann_filter copy_filter = {accept_copied_vector, expected};
	struct ann_search_opts copy_opts = {
		.candidate_limit = 1,
		.query_dimension = 2,
		.control = &copy_control,
		.filter = &copy_filter,
	};
	struct ann_candidate copy_found;
	uint32_t copy_count;
	ok(ops->search(backend, expected, &copy_opts, &copy_found,
		       &copy_count) == ANN_OK && copy_count == 1 &&
	   copy_found.distance == 0 && copy_found.vector != NULL,
	   "filter and result borrow the original copy");
	ops->rollback(copied);
	ops->finish(copied);
	is(ops->prepare_shared(backend, 17, NULL, &copied), ANN_INVALID,
	   "invalid shared payload is rejected");
	is(copied, NULL, "a failed shared change clears its output");
	is(ann_vector_new(&memory, NULL, 2), NULL,
	   "copied owner rejects missing coordinates");
	is(ann_vector_borrow(&memory, NULL, 0, NULL, NULL), NULL,
	   "borrowed owner rejects invalid lifetime and dimension");
	/* Tuple coordinates may be unaligned and have an external owner. */
	alignas(float) const unsigned char packed[] = {
		0, 0, 0, 128, 63, 0, 0, 0, 64,
	};
	int released = 0;
	owner.fail_at = owner.calls + 1;
	is(ann_vector_borrow(&memory, packed + 1, 2, &released,
			     release_borrowed), NULL,
	   "failed borrow returns ownership to the caller");
	is(released, 0, "failed borrow leaves the external owner intact");
	owner.fail_at = 0;
	struct ann_vector *vector =
		ann_vector_borrow(&memory, packed + 1, 2, &released,
				  release_borrowed);
	fail_unless(vector != NULL);
	is(ann_vector_dimension(vector), 2, "owner preserves dimension");
	is(ann_vector_owner(vector), &released, "borrow preserves its owner");
	ok(ann_vector_data(vector) == packed + 1,
	   "borrowed owner preserves the caller's coordinate address");
	struct ann_change *change = NULL;
	ok(!ops->contains(backend, 17), "unpublished label is absent");
	is(ops->prepare_shared(backend, 17, vector, &change), ANN_OK,
	   "prepare borrowed coordinates");
	ok(!ops->contains(backend, 17), "prepare does not publish the label");
	struct ann_search_control control = search_control(1000000);
	is(ops->apply(change, &control), ANN_OK, "publish borrowed vector");
	ops->finish(change);
	ann_vector_unref(vector);
	is(released, 0, "backend retains the external owner");
	ok(ops->contains(backend, 17), "published label is present");
	float query[] = {0, 0};
	struct ann_candidate found[2];
	uint32_t count = 0;
	struct ann_search_opts opts = {2, 2, NULL, &control, NULL, NULL, NULL};
	is(ops->search(backend, query, &opts, found, &count), ANN_OK,
	   "search borrowed coordinates");
	ok(count == 1 && found[0].label == 17 && found[0].distance == 5,
	   "shared numeric contract for unaligned little-endian values");

	is(ops->set_live(backend, 17, false), ANN_OK, "retire the label");
	ok(!ops->is_live(backend, 17) && ops->contains(backend, 17),
	   "retired label remains available to older views");
	is(ops->search(backend, query, &opts, found, &count), ANN_OK,
	   "search current view");
	is(count, 0, "retired label is absent from the current view");
	struct ann_filter filter = {accept_any_label, NULL};
	opts.filter = &filter;
	is(ops->search(backend, query, &opts, found, &count), ANN_OK,
	   "search an external visibility view");
	is(count, 1, "external predicate can expose a retained version");
	is(ops->reclaim(backend, 17), ANN_OK, "GC releases the label");
	ok(!ops->contains(backend, 17), "reclaimed label is absent");
	uint64_t size = 0;
	uint64_t reusable = ops->reclaimable(backend, &size);
	ok(reusable <= size, "maintenance reports physical slot usage");
	float native[] = {3, 4};
	vector = ann_vector_new(&memory, native, 2);
	fail_unless(vector != NULL);
	owner.fail_at = owner.calls + 1;
	is(ops->prepare_shared(backend, 21, vector, &change), ANN_OUT_OF_MEMORY,
	   "failed prepare preserves the caller's shared reference");
	owner.fail_at = 0;
	is(ops->prepare_shared(backend, 21, vector, &change), ANN_OK,
	   "prepare after allocation failure");
	control.should_stop = always_stop;
	is(ops->apply(change, &control), ANN_STOPPED,
	   "stopped mutation remains rollbackable");
	ops->rollback(change);
	ops->finish(change);
	ok(!ops->contains(backend, 21), "rollback keeps the label absent");
	control.should_stop = NULL;
	is(ops->prepare_shared(backend, 21, vector, &change), ANN_OK,
	   "prepare after rollback");
	is(ops->apply(change, &control), ANN_OK, "publish copied coordinates");
	ops->finish(change);
	ann_vector_unref(vector);
	opts.filter = NULL;
	is(ops->search(backend, query, &opts, found, &count), ANN_OK,
	   "search copied coordinates");
	ok(count == 1 && found[0].label == 21 && found[0].distance == 25,
	   "native coordinate ownership has the same search contract");
	ops->destroy(backend);
	is(released, 1, "external owner released exactly once");
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "all shared and backend allocations released through their owner");
	ok(ann_backend_find(NULL) == NULL &&
	   ann_backend_find("missing") == NULL &&
	   ann_backend_find("hnsw") == NULL,
	   "unknown implementations are not silently substituted");
	check_plan();
	footer();
}

static void
test_snapshot_api(void)
{
	header();
	plan(13);
	const struct ann_backend_ops *ops = ann_backend_find("usearch");
	struct owner owner = {0}, views = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_memory view_memory = owner_memory(&views);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend, *view, *other;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	is(ops->snapshot(backend, &view_memory, NULL), ANN_INVALID,
	   "snapshot requires an output address");
	view = backend;
	ok(ops->snapshot(NULL, &view_memory, &view) == ANN_INVALID &&
	   view == NULL, "snapshot requires a source");
	struct ann_memory invalid = view_memory;
	invalid.alloc = NULL;
	is(ops->snapshot(backend, &invalid, &view), ANN_INVALID,
	   "snapshot needs an allocation callback");
	invalid = view_memory;
	invalid.free = NULL;
	is(ops->snapshot(backend, &invalid, &view), ANN_INVALID,
	   "snapshot needs a release callback");
	views.fail_at = views.calls + 1;
	view = backend;
	size_t bytes = owner.bytes;
	ok(ops->snapshot(backend, &view_memory, &view) == ANN_OUT_OF_MEMORY &&
	   view == NULL && owner.bytes == bytes && views.bytes == 0,
	   "snapshot OOM clears the output and preserves both owners");
	float value[] = {1, 0};
	fail_unless(insert(ops, backend, 1, value) == ANN_OK);
	size_t calls = owner.calls;
	fail_unless(ops->snapshot(backend, &view_memory, &view) == ANN_OK);
	is(owner.calls, calls, "pinning a root takes no source storage");
	struct ann_backend_stats stats;
	ops->stat(view, &stats);
	ok(stats.resident_bytes == views.bytes &&
	   stats.lookup_bytes == 0, "a view charges its own header");
	struct ann_change *change = NULL;
	ok(prepare_insert(ops, view, 1, value, 2, &change) == ANN_INVALID &&
	   change == NULL && ops->reserve(view, 8) == ANN_INVALID,
	   "a snapshot rejects writes and capacity changes");
	ok(ops->set_live(view, 1, false) == ANN_INVALID &&
	   ops->reclaim(view, 1) == ANN_INVALID &&
	   !ops->contains(view, 1) && !ops->is_live(view, 1),
	   "a snapshot has no mutable label lookup");
	other = backend;
	ok(ops->snapshot(view, &view_memory, &other) == ANN_INVALID &&
	   other == NULL, "a frozen handle cannot create another snapshot");
	uint64_t size;
	ok(ops->reclaimable(view, &size) == 0 && size == 1,
	   "snapshot reports its physical size and no reusable slots");
	struct ann_search_control control = search_control(UINT64_MAX);
	struct ann_search_opts opts = {
		.query_dimension = 2,
		.control = &control,
	};
	uint32_t count = 7;
	ok(ops->search(view, value, &opts, NULL, &count) == ANN_INVALID &&
	   count == 0, "an empty request still needs a visibility filter");
	ops->destroy(view);
	ops->destroy(backend);
	ok(owner.bytes == 0 && views.bytes == 0 && owner.bad_free == 0 &&
	   views.bad_free == 0, "snapshot and source release their storage");
	check_plan();
	footer();
}

/** Use completed query work as a deterministic monotonic clock. */
static uint64_t
search_work_clock(void *ctx)
{
	return ((const struct ann_search_control *)ctx)->work_done;
}

static void
test_snapshot_lifetime(void)
{
	header();
	plan(7);
	const struct ann_backend_ops *ops = ann_backend_find("usearch");
	struct owner owner = {0}, views = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_memory view_memory = owner_memory(&views);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend, *during;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float original[] = {1, 0}, query[] = {0, 0};
	fail_unless(insert(ops, backend, 1, original) == ANN_OK);
	fail_unless(ops->set_live(backend, 1, false) == ANN_OK);
	fail_unless(ops->reclaim(backend, 1) == ANN_OK);
	alignas(float) char packed[1 + 2 * sizeof(float)];
	embedding_f32le_store(packed + 1, 0, 9);
	embedding_f32le_store(packed + 1, 1, 0);
	int released = 0;
	struct ann_vector *borrowed = ann_vector_borrow(
		&memory, packed + 1, 2, &released, release_borrowed);
	fail_unless(borrowed != NULL);
	struct ann_change *change;
	fail_unless(ops->prepare_shared(backend, 2, borrowed, &change) ==
		    ANN_OK);
	ann_vector_unref(borrowed);
	fail_unless(ops->apply(change, NULL) == ANN_OK);
	fail_unless(ops->snapshot(backend, &view_memory, &during) == ANN_OK);
	size_t calls = owner.calls;
	ops->rollback(change);
	ops->finish(change);
	is(owner.calls, calls,
	   "rollback of a pinned root allocates nothing");
	ops->destroy(backend);
	struct ann_search_control control = search_control(UINT64_MAX);
	struct ann_filter filter = {accept_any_label, NULL};
	struct ann_search_opts opts = {
		.candidate_limit = 1,
		.query_dimension = 2,
		.filter = &filter,
		.control = &control,
	};
	struct ann_candidate found;
	uint32_t count;
	ok(ops->search(during, query, &opts, &found, &count) == ANN_OK &&
	   count == 1 && found.label == 2 && found.distance == 81 &&
	   found.vector == borrowed && released == 0,
	   "pin taken during apply retains borrowed coordinates after rollback");
	uint64_t cost = control.work_done;
	fail_unless(cost > opts.query_dimension);
	control = search_control(cost - 1);
	ok(ops->search(during, query, &opts, &found, &count) ==
	   ANN_WORK_LIMIT && count == 0 && control.work_done == cost - 1,
	   "exhausted work limit publishes no snapshot results");
	control = search_control(UINT64_MAX);
	control.ctx = &control;
	control.now_ns = search_work_clock;
	control.deadline_ns = cost;
	ok(ops->search(during, query, &opts, &found, &count) == ANN_TIMEOUT &&
	   count == 0, "snapshot honors a deadline during traversal");
	control = search_control(UINT64_MAX);
	control.should_stop = always_stop;
	ok(ops->search(during, query, &opts, &found, &count) == ANN_STOPPED &&
	   count == 0, "cancelled snapshot search publishes no results");
	ops->destroy(during);
	is(released, 1, "last snapshot releases the borrowed owner once");
	ok(owner.bytes == 0 && views.bytes == 0 && owner.bad_free == 0 &&
	   views.bad_free == 0, "source and views free their own storage");
	check_plan();
	footer();
}

static void
test_snapshot_write_failure(void)
{
	header();
	plan(3);
	const struct ann_backend_ops *ops = ann_backend_find("usearch");
	struct owner owner = {0}, views = {0};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_memory view_memory = owner_memory(&views);
	struct ann_config config = {2, ANN_L2, NULL};
	struct ann_backend *backend, *view;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float original[] = {1, 0}, replacement[] = {9, 0};
	fail_unless(insert(ops, backend, 1, original) == ANN_OK);
	fail_unless(ops->snapshot(backend, &view_memory, &view) == ANN_OK);
	struct ann_change *change;
	fail_unless(prepare_insert(ops, backend, 2, replacement, 2,
				   &change) == ANN_OK);
	size_t calls = owner.calls;
	fail_unless(ops->apply(change, NULL) == ANN_OK);
	size_t steps = owner.calls - calls;
	ops->rollback(change);
	ops->finish(change);
	ok(steps > 0, "measure allocations for a write to a pinned graph");
	size_t bytes = owner.bytes;
	struct ann_search_control control = search_control(UINT64_MAX);
	struct ann_filter filter = {accept_any_label, NULL};
	struct ann_search_opts opts = {
		.candidate_limit = 2,
		.query_dimension = 2,
		.filter = &filter,
		.control = &control,
	};
	size_t point;
	for (point = 1; point <= steps; ++point) {
		fail_unless(prepare_insert(ops, backend, 2, replacement,
					   2, &change) == ANN_OK);
		owner.fail_at = owner.calls + point;
		enum ann_status status = ops->apply(change, NULL);
		owner.fail_at = 0;
		calls = owner.calls;
		ops->rollback(change);
		ops->finish(change);
		struct ann_candidate found[2];
		uint32_t count;
		control.work_done = 0;
		if (status != ANN_OUT_OF_MEMORY || owner.calls != calls ||
		    owner.bytes != bytes || ops->contains(backend, 2) ||
		    ops->search(view, original, &opts, found, &count) !=
		    ANN_OK || count != 1 || found[0].label != 1 ||
		    found[0].distance != 0)
			break;
	}
	ok(point > steps, "failed write preserves the frozen root (%zu of %zu)",
	   point, steps);
	ops->destroy(backend);
	ops->destroy(view);
	ok(owner.bytes == 0 && views.bytes == 0 && owner.bad_free == 0 &&
	   views.bad_free == 0, "all failed writes release their storage");
	check_plan();
	footer();
}

int
main(void)
{
	plan(19);
	test_numeric();
	test_search_control();
	test_validation();
	test_subnormals();
	test_distance_control();
	test_distance_packed();
	test_cosine_validated();
	test_lifecycle();
	test_control("flat");
	test_control("usearch");
	test_metric_search();
	test_flat_top_k();
	test_nested_changes();
	test_failure();
	test_backend_contract("flat");
	test_backend_contract("usearch");
	test_snapshot_api();
	test_snapshot_lifetime();
	test_snapshot_write_failure();
	return check_plan();
}
