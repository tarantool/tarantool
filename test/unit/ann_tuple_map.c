/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "box/ann_memory.h"
#include "box/ann_tuple_map.h"
#include "trivia/util.h"

#include <stdint.h>

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"

struct fixture {
	struct quota quota;
	struct ann_quota_memory owner;
	struct ann_tuple_map map;
};

static void
fixture_create(struct fixture *f, bool index_addresses)
{
	quota_init(&f->quota, 1024 * 1024);
	ann_quota_memory_create(&f->owner, &f->quota);
	struct ann_memory memory = ann_quota_memory_bind(&f->owner);
	ann_tuple_map_create(&f->map, &memory, index_addresses);
}

static const void *
fake_tuple(uintptr_t i)
{
	return (const void *)(i * 16 + 0x1000);
}

static uint64_t
insert_tuple(struct ann_tuple_map *map, const void *tuple)
{
	fail_unless(ann_tuple_map_prepare(map) == ANN_OK);
	return ann_tuple_map_insert(map, tuple);
}

static void
test_cluster_removal(void)
{
	header();
	plan(3);
	struct fixture f;
	fixture_create(&f, true);
	struct ann_tuple_map *map = &f.map;
	/*
	 * In the initial table these addresses hash to 14, 15, 14, 0,
	 * and 14. The cluster wraps around the end of the table. Removing
	 * its head must keep the second key at home and move the third.
	 */
	unsigned keys[] = {7, 1, 38, 29, 57};
	for (unsigned i = 0; i < lengthof(keys); ++i)
		fail_unless(insert_tuple(map, fake_tuple(keys[i])) == i + 1);
	is(ann_tuple_map_remove(map, fake_tuple(keys[0])), 1,
	   "remove the head of the wrapped cluster");
	is(ann_tuple_map_find(map, fake_tuple(keys[0])), 0, "head is absent");
	bool found = true;
	for (unsigned i = 1; i < lengthof(keys); ++i)
		found &= ann_tuple_map_find(map, fake_tuple(keys[i])) == i + 1;
	ok(found, "keys on either side of the wrap remain reachable");
	ann_tuple_map_destroy(map);
	check_plan();
	footer();
}

static void
test_quota_and_reuse(void)
{
	header();
	plan(16);
	struct fixture f;
	fixture_create(&f, true);
	struct ann_tuple_map *map = &f.map;
	is(ann_tuple_map_find(map, fake_tuple(1)), 0, "empty lookup");
	is(ann_tuple_map_remove(map, fake_tuple(1)), 0, "empty removal");
	ok(ann_tuple_map_get(map, 0) == NULL &&
	   ann_tuple_map_get(map, UINT64_MAX) == NULL, "invalid labels");
	const uint32_t count = 128;
	for (uint32_t i = 1; i <= count; ++i) {
		fail_unless(insert_tuple(map, fake_tuple(i)) == i);
		map->values[i - 1] = UINTPTR_MAX - i;
	}
	fail_unless(map->capacity == count);
	is(ann_tuple_map_find(map, fake_tuple(count + 1)), 0, "unknown tuple");
	size_t charge = quota_used(&f.quota);
	fail_unless(quota_set(&f.quota, charge) == (ssize_t)charge);
	is(ann_tuple_map_prepare(map), ANN_OUT_OF_MEMORY, "quota stops growth");
	is(quota_used(&f.quota), charge, "failed growth returns its quota");
	bool preserved = true;
	for (uint32_t i = 1; i <= count; ++i) {
		preserved &= ann_tuple_map_get(map, i) == fake_tuple(i) &&
			     ann_tuple_map_find(map, fake_tuple(i)) == i &&
			     map->values[i - 1] == UINTPTR_MAX - i;
	}
	ok(preserved && map->count == count && map->live_count == count,
	   "failed growth keeps the original bindings");

	fail_unless(ann_tuple_map_remove(map, fake_tuple(1)) == 1);
	fail_unless(ann_tuple_map_remove(map, fake_tuple(2)) == 2);
	is(ann_tuple_map_remove(map, fake_tuple(2)), 0, "repeat removal");
	is(map->live_count, count - 2, "only live removals change the count");
	ok(ann_tuple_map_get(map, 1) == NULL &&
	   ann_tuple_map_get(map, 2) == NULL, "vacant labels have no tuple");
	uint64_t first = insert_tuple(map, fake_tuple(count + 1));
	uint64_t second = insert_tuple(map, fake_tuple(count + 2));
	ok((first == 1 && second == 2) || (first == 2 && second == 1),
	   "the two inserts reuse both vacant labels with a full quota");
	ok(map->values[0] == 0 && map->values[1] == 0,
	   "reused slots have zero caller values");
	ok(ann_tuple_map_get(map, first) == fake_tuple(count + 1) &&
	   ann_tuple_map_find(map, fake_tuple(count + 1)) == first &&
	   ann_tuple_map_get(map, second) == fake_tuple(count + 2) &&
	   ann_tuple_map_find(map, fake_tuple(count + 2)) == second,
	   "both lookups resolve the new bindings");
	ok(map->count == count && map->live_count == count,
	   "reuse fills the map without extending the label range");
	fail_unless(quota_set(&f.quota, 1024 * 1024) == 1024 * 1024);
	is(insert_tuple(map, fake_tuple(count + 3)), count + 1,
	   "growth succeeds after restoring the quota");
	ann_tuple_map_destroy(map);
	is(quota_used(&f.quota), 0, "destroy releases the map's quota");
	check_plan();
	footer();
}

static void *
reject_alloc(void *ctx, size_t size)
{
	*(size_t *)ctx = size;
	return NULL;
}

static void
test_capacity_limits(void)
{
	header();
	plan(4);
	size_t requested = SIZE_MAX;
	struct ann_memory memory = {.ctx = &requested, .alloc = reject_alloc};
	struct ann_tuple_map map;
	ann_tuple_map_create(&map, &memory, true);
	/* Only the sizes are needed: no storage backs these slots. */
	map.capacity = UINT32_MAX;
	map.count = map.capacity;
	map.live_count = map.count;
#if SIZE_MAX > UINT32_MAX
	map.hash_capacity = UINT64_C(1) << 33;
#endif
	is(ann_tuple_map_prepare(&map), ANN_INVALID, "label range exhausted");
	map.free_head = 1;
	--map.live_count;
	is(ann_tuple_map_prepare(&map), ANN_OK,
	   "a vacant label is still available at the limit");
	map.free_head = 0;
#if SIZE_MAX == UINT32_MAX
	/* All three arrays fit separately, but their total is 4 GiB. */
	map.capacity = UINT32_C(1) << 27;
#else
	map.capacity = UINT32_C(1) << 31;
#endif
	map.count = map.capacity;
	map.live_count = map.count;
	map.hash_capacity = (size_t)map.capacity * 2;
#if SIZE_MAX == UINT32_MAX
	is(ann_tuple_map_prepare(&map), ANN_INVALID,
	   "map storage exceeds size_t");
	is(requested, SIZE_MAX, "size overflow is caught before allocation");
#else
	is(ann_tuple_map_prepare(&map), ANN_OUT_OF_MEMORY,
	   "the last capacity increase reaches the allocator");
	size_t slots = (size_t)UINT32_MAX *
		       (sizeof(*map.tuples) + sizeof(*map.values));
	size_t hash = (UINT64_C(1) << 33) * sizeof(*map.hash);
	is(requested, slots + hash, "the last allocation fits all labels");
#endif
	check_plan();
	footer();
}

static void
test_label_only(void)
{
	header();
	plan(4);
	struct fixture f;
	fixture_create(&f, false);
	struct ann_tuple_map *map = &f.map;
	for (uint32_t i = 1; i <= 16; ++i)
		fail_unless(insert_tuple(map, fake_tuple(i)) == i);
	is(map->hash_capacity, 0, "growth does not allocate address buckets");
	is(ann_tuple_map_get(map, 12), fake_tuple(12), "label survives growth");
	ann_tuple_map_release_label(map, 12);
	is(ann_tuple_map_get(map, 12), NULL, "released slot is empty");
	is(insert_tuple(map, fake_tuple(17)), 12, "reuse the released label");
	ann_tuple_map_destroy(map);
	check_plan();
	footer();
}

int
main(void)
{
	plan(4);
	test_cluster_removal();
	test_quota_and_reuse();
	test_capacity_limits();
	test_label_only();
	return check_plan();
}
