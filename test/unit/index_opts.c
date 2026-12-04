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
decode(struct index_opts *opts, enum index_type type, const char *fmt, ...)
{
	char buf[256];
	va_list ap;
	va_start(ap, fmt);
	size_t size = mp_vformat(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fail_unless(size <= sizeof(buf));
	const char *data = buf;
	int rc = index_opts_decode(opts, &data, type, &fiber()->gc);
	if (rc == 0)
		fail_unless(data == buf + size);
	return rc;
}

static void
test_vector_options(void)
{
	header();
	plan(11);
	struct index_opts opts;
	fail_unless(decode(&opts, VECTOR, "{}") == 0);
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_COSINE,
	   "default distance is cosine");
	is(opts.vector_m, 16, "default graph connectivity");
	is(opts.vector_ef_construction, 200, "default construction width");
	is(opts.vector_ef_search, 64, "default search width");

	fail_unless(decode(&opts, VECTOR,
			   "{%s%u %s%s %s%s %s{%s%u %s%u %s%u}}",
			   "dimension", 7U, "algorithm", "HnSw",
			   "distance", "L2", "opts", "M", 8U,
			   "Ef_Construction", 32U, "ef_search", 10U) == 0);
	is(opts.dimension, 7, "dimension");
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_L2, "L2 distance");
	is(opts.vector_m, 8, "graph connectivity");
	is(opts.vector_ef_construction, 32, "construction search width");
	is(opts.vector_ef_search, 10, "default query search width");
	fail_unless(decode(&opts, VECTOR, "{%s%s}", "distance", "ip") == 0);
	is(opts.vector_distance, VECTOR_INDEX_DISTANCE_IP, "inner product");
	fail_unless(decode(&opts, RTREE, "{%s%s}", "distance", "Manhattan")
		    == 0);
	is(opts.distance, RTREE_INDEX_DISTANCE_TYPE_MANHATTAN,
	   "RTREE decodes its own distance");
	check_plan();
	footer();
}

static void
test_invalid_options(void)
{
	header();
	plan(8);
	struct index_opts opts;
	is(decode(&opts, VECTOR, "{%s%u}", "distance", 4U), -1,
	   "distance must be a string");
	is(decode(&opts, VECTOR, "{%s%u}", "algorithm", 1U), -1,
	   "algorithm must be a string");
	is(decode(&opts, VECTOR, "{%s[%u]}", "opts", 1U), -1,
	   "HNSW options must be a map");
	is(decode(&opts, VECTOR, "{%s{%u%u}}", "opts", 1U, 4U), -1,
	   "HNSW option names must be strings");
	is(decode(&opts, VECTOR, "{%s{%s%u}}", "opts", "unknown", 4U), -1,
	   "unknown HNSW option");
	is(decode(&opts, VECTOR, "{%s{%s%d}}", "opts", "m", -1), -1,
	   "HNSW option values must be unsigned");
	is(decode(&opts, VECTOR, "{%s{%s%llu}}", "opts", "m", 1ULL << 32), -1,
	   "HNSW option value exceeds uint32_t");
	is(decode(&opts, VECTOR, "{%s{%s%u %s%u}}", "opts", "m", 8U,
		  "M", 16U), -1, "case variants of the same key conflict");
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
