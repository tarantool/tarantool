/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "box/index_def.h"
#include "core/fiber.h"
#include "core/memory.h"
#include "msgpuck/msgpuck.h"

#include <stdarg.h>

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"

static int
decode(struct index_opts *opts, const char *fmt, ...)
{
	char buf[256];
	va_list ap;
	va_start(ap, fmt);
	size_t size = mp_vformat(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fail_unless(size <= sizeof(buf));
	const char *data = buf;
	index_opts_create(opts);
	int rc = opts_decode(opts, index_opts_reg, &data, &fiber()->gc);
	if (rc == 0)
		fail_unless(data == buf + size);
	return rc;
}

static void
test_vector_options(void)
{
	header();
	plan(12);
	struct index_opts opts;
	fail_unless(decode(&opts, "{}") == 0);
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_COSINE,
	   "default distance is cosine");
	is(opts.vector_connectivity, 16, "default graph connectivity");
	is(opts.vector_ef_construction, 200, "default construction width");
	is(opts.vector_ef_search, 64, "default search width");

	fail_unless(decode(&opts,
			   "{%s%u %s%s %s%s %s%u %s%u %s%u}",
			   "dimension", 7U, "algorithm", "HnSw",
			   "distance", "EUCLID", "connectivity", 8U,
			   "ef_construction", 32U, "ef_search", 10U) == 0);
	is(opts.dimension, 7, "dimension");
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_EUCLID,
	   "VECTOR Euclidean distance");
	is(opts.distance, RTREE_INDEX_DISTANCE_TYPE_EUCLID,
	   "RTREE Euclidean distance");
	is(opts.vector_connectivity, 8, "graph connectivity");
	is(opts.vector_ef_construction, 32, "construction search width");
	is(opts.vector_ef_search, 10, "default query search width");
	fail_unless(decode(&opts, "{%s%s}", "distance", "inner_product") == 0);
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_INNER_PRODUCT,
	   "inner product");
	fail_unless(decode(&opts, "{%s%s}", "distance", "Manhattan") == 0);
	is(opts.distance, RTREE_INDEX_DISTANCE_TYPE_MANHATTAN,
	   "RTREE decodes its own distance");
	check_plan();
	footer();
}

static void
test_invalid_options(void)
{
	header();
	plan(4);
	struct index_opts opts;
	is(decode(&opts, "{%s%u}", "algorithm", 1U), -1,
	   "algorithm must be a string");
	is(decode(&opts, "{%s%u}", "CONNECTIVITY", 8U), -1,
	   "HNSW option names are case-sensitive");
	is(decode(&opts, "{%s%d}", "connectivity", -1), -1,
	   "HNSW option values must be unsigned");
	is(decode(&opts, "{%s%llu}", "ef_search", 1ULL << 32), -1,
	   "HNSW option value exceeds uint32_t");
	check_plan();
	footer();
}

int
main(void)
{
	memory_init();
	fiber_init(fiber_c_invoke);
	plan(2);
	test_vector_options();
	test_invalid_options();
	fiber_free();
	memory_free();
	return check_plan();
}
