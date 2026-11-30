/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "lib/ann/ann_backend.h"
#include "lib/ann/ann_numeric.h"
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

static struct ann_search_control
search_control(uint64_t work_limit)
{
	struct ann_search_control control = {0};
	control.work_limit = work_limit;
	return control;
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

int
main(void)
{
	plan(7);
	test_numeric();
	test_search_control();
	test_validation();
	test_subnormals();
	test_distance_control();
	test_distance_packed();
	test_cosine_validated();
	return check_plan();
}
