#include "salad/learned_tree.h"

#include <limits.h>
#include <stdlib.h>

#include "trivia/util.h"

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"

enum {
	/** Limit of the test keys. */
	KEY_COUNT = 3000,
	/** Number of the read views alive at once. */
	VIEW_COUNT = 4,
};

/** Number of extents the allocator can still give. */
static long extents_left = LONG_MAX;

static void *
extent_alloc(struct matras_allocator *allocator)
{
	if (extents_left == 0)
		return NULL;
	extents_left--;
	return xmalloc(allocator->extent_size);
}

static void
extent_free(struct matras_allocator *allocator, void *extent)
{
	(void)allocator;
	extents_left++;
	free(extent);
}

/**
 * On copy-on-write matras copies an extent, not a block. With an extent of one
 * block a missing touch corrupts the read views instead of going unnoticed.
 */
static const uint32_t BLOCK_SIZE = 256;

/** Reference: the value of key i is refs[i], NULL if it is absent. */
struct ref {
	/** Values by the key number. */
	void *values[KEY_COUNT];
	/** Number of the present keys. */
	size_t size;
};

/** Makes keys of different shapes from their numbers, keeps the order. */
typedef uint64_t (*key_f)(uint32_t i);

static uint64_t
key_dense(uint32_t i)
{
	return i;
}

/** Keys that differ only in the bits double can not hold. */
static uint64_t
key_big(uint32_t i)
{
	return UINT64_MAX - KEY_COUNT + 1 + i;
}

/** Exponential gaps, no line fits them. */
static uint64_t
key_skewed(uint32_t i)
{
	return (1ULL << (i / 60)) * 64 + i % 60;
}

static void
check_content(const struct learned_tree_view *view, const struct ref *ref,
	      key_f key)
{
	fail_unless(learned_tree_check(view));
	fail_unless(view->size == ref->size);
	struct learned_tree_iterator it = learned_tree_lower_bound(view, 0);
	size_t offset = 0;
	for (uint32_t i = 0; i < KEY_COUNT; i++) {
		fail_unless(learned_tree_find(view, key(i)) == ref->values[i]);
		fail_unless(learned_tree_offset(view, key(i)) == offset);
		if (ref->values[i] == NULL)
			continue;
		uint64_t k;
		fail_if(learned_tree_iterator_is_end(&it));
		fail_unless(learned_tree_iterator_get(view, &it, &k) ==
			    ref->values[i]);
		fail_unless(k == key(i));
		struct learned_tree_iterator prev = it;
		learned_tree_iterator_prev(view, &prev);
		fail_unless(learned_tree_iterator_is_end(&prev) ==
			    (offset == 0));
		learned_tree_iterator_next(view, &it);
		offset++;
	}
	fail_unless(learned_tree_iterator_is_end(&it));
}

static void
do_insert(struct learned_tree *tree, struct ref *ref, key_f key, uint32_t i)
{
	void *value = (void *)(uintptr_t)(rand() + 1L);
	void *old;
	fail_if(learned_tree_insert(tree, key(i), value, &old) != 0);
	fail_unless(old == ref->values[i]);
	ref->size += old == NULL;
	ref->values[i] = value;
}

static void
do_delete(struct learned_tree *tree, struct ref *ref, key_f key, uint32_t i)
{
	void *old;
	fail_if(learned_tree_delete(tree, key(i), &old) != 0);
	fail_unless(old == ref->values[i]);
	ref->size -= old != NULL;
	ref->values[i] = NULL;
}

/** Inserts and deletes random keys, compares with the reference. */
static void
test_random(const char *name, key_f key)
{
	struct matras_allocator allocator;
	matras_allocator_create(&allocator, BLOCK_SIZE, extent_alloc,
				extent_free);
	struct learned_tree tree;
	learned_tree_create(&tree, BLOCK_SIZE, &allocator, NULL);
	struct ref *ref = xcalloc(1, sizeof(*ref));
	check_content(&tree.head, ref, key);
	/* Grow, stay and shrink to the empty tree. */
	const int insert_percents[] = {90, 50, 10};
	for (size_t p = 0; p < lengthof(insert_percents); p++) {
		for (int i = 0; i < 4 * KEY_COUNT; i++) {
			uint32_t n = rand() % KEY_COUNT;
			if (rand() % 100 < insert_percents[p])
				do_insert(&tree, ref, key, n);
			else
				do_delete(&tree, ref, key, n);
			if (i % 500 == 0)
				check_content(&tree.head, ref, key);
		}
		check_content(&tree.head, ref, key);
	}
	for (uint32_t i = 0; i < KEY_COUNT; i++)
		do_delete(&tree, ref, key, i);
	check_content(&tree.head, ref, key);
	/* Ascending and descending order. */
	for (uint32_t i = KEY_COUNT / 2; i < KEY_COUNT; i++)
		do_insert(&tree, ref, key, i);
	check_content(&tree.head, ref, key);
	for (uint32_t i = KEY_COUNT / 2; i-- > 0;)
		do_insert(&tree, ref, key, i);
	check_content(&tree.head, ref, key);
	for (uint32_t i = KEY_COUNT; i-- > 0;) {
		do_delete(&tree, ref, key, i);
		if (i % 100 == 0)
			check_content(&tree.head, ref, key);
	}
	learned_tree_destroy(&tree);
	matras_allocator_destroy(&allocator);
	free(ref);
	ok(true, "random operations, %s keys", name);
}

/** Read views do not see the updates made after their creation. */
static void
test_view(const char *name, key_f key)
{
	struct matras_allocator allocator;
	matras_allocator_create(&allocator, BLOCK_SIZE, extent_alloc,
				extent_free);
	struct learned_tree tree;
	learned_tree_create(&tree, BLOCK_SIZE, &allocator, NULL);
	struct ref *ref = xcalloc(1, sizeof(*ref));
	struct learned_tree_view views[VIEW_COUNT];
	struct ref *view_refs = xcalloc(VIEW_COUNT, sizeof(*view_refs));
	for (int i = 0; i < VIEW_COUNT; i++)
		learned_tree_view_create(&views[i], &tree);
	for (int round = 0; round < 40; round++) {
		for (int i = 0; i < 300; i++) {
			uint32_t n = rand() % KEY_COUNT;
			if (rand() % 100 < (round < 20 ? 70 : 30))
				do_insert(&tree, ref, key, n);
			else
				do_delete(&tree, ref, key, n);
		}
		check_content(&tree.head, ref, key);
		for (int i = 0; i < VIEW_COUNT; i++)
			check_content(&views[i], &view_refs[i], key);
		int i = rand() % VIEW_COUNT;
		learned_tree_view_destroy(&views[i]);
		learned_tree_view_create(&views[i], &tree);
		view_refs[i] = *ref;
	}
	for (int i = 0; i < VIEW_COUNT; i++)
		learned_tree_view_destroy(&views[i]);
	check_content(&tree.head, ref, key);
	learned_tree_destroy(&tree);
	matras_allocator_destroy(&allocator);
	free(view_refs);
	free(ref);
	ok(true, "read views, %s keys", name);
}

static void
test_build(void)
{
	struct matras_allocator allocator;
	matras_allocator_create(&allocator, BLOCK_SIZE, extent_alloc,
				extent_free);
	uint64_t keys[KEY_COUNT];
	void *values[KEY_COUNT];
	const uint32_t sizes[] = {0, 1, 12, 13, 144, 145, 1728, KEY_COUNT};
	for (size_t s = 0; s < lengthof(sizes); s++) {
		struct learned_tree tree;
		learned_tree_create(&tree, BLOCK_SIZE, &allocator, NULL);
		struct ref *ref = xcalloc(1, sizeof(*ref));
		for (uint32_t i = 0; i < sizes[s]; i++) {
			keys[i] = key_skewed(i);
			values[i] = (void *)(uintptr_t)(i + 1);
			ref->values[i] = values[i];
		}
		ref->size = sizes[s];
		fail_if(learned_tree_build(&tree, keys, values, sizes[s]) != 0);
		check_content(&tree.head, ref, key_skewed);
		for (int i = 0; i < KEY_COUNT; i++) {
			do_insert(&tree, ref, key_skewed, rand() % KEY_COUNT);
			do_delete(&tree, ref, key_skewed, rand() % KEY_COUNT);
		}
		check_content(&tree.head, ref, key_skewed);
		learned_tree_destroy(&tree);
		free(ref);
	}
	matras_allocator_destroy(&allocator);
	ok(true, "bulk load");
}

/** An update that fails for lack of memory changes nothing. */
static void
test_no_memory(void)
{
	long extents_total = extents_left;
	struct matras_allocator allocator;
	matras_allocator_create(&allocator, BLOCK_SIZE, extent_alloc,
				extent_free);
	struct learned_tree tree;
	learned_tree_create(&tree, BLOCK_SIZE, &allocator, NULL);
	struct ref *ref = xcalloc(1, sizeof(*ref));
	struct ref *view_ref = xcalloc(1, sizeof(*view_ref));
	for (int i = 0; i < KEY_COUNT; i++)
		do_insert(&tree, ref, key_skewed, rand() % KEY_COUNT);
	struct learned_tree_view view;
	learned_tree_view_create(&view, &tree);
	*view_ref = *ref;
	int insert_fails = 0, delete_fails = 0;
	for (int i = 0; i < 4 * KEY_COUNT; i++) {
		extents_left = rand() % 8;
		uint32_t n = rand() % KEY_COUNT;
		uint64_t key = key_skewed(n);
		void *value = (void *)(uintptr_t)(i + 1);
		void *old;
		if (rand() % 2 == 0) {
			if (learned_tree_insert(&tree, key, value, &old) == 0) {
				ref->size += ref->values[n] == NULL;
				ref->values[n] = value;
			} else {
				insert_fails++;
			}
		} else if (learned_tree_delete(&tree, key, &old) == 0) {
			ref->size -= ref->values[n] != NULL;
			ref->values[n] = NULL;
		} else {
			delete_fails++;
		}
		extents_left = 0;
		if (i % 100 == 0) {
			check_content(&tree.head, ref, key_skewed);
			check_content(&view, view_ref, key_skewed);
		}
	}
	ok(insert_fails > 0 && delete_fails > 0, "updates fail without memory");
	check_content(&tree.head, ref, key_skewed);
	check_content(&view, view_ref, key_skewed);
	learned_tree_view_destroy(&view);
	learned_tree_destroy(&tree);
	matras_allocator_destroy(&allocator);
	extents_left = extents_total;
	free(view_ref);
	free(ref);
	ok(true, "failed updates change nothing");
}

int
main(void)
{
	plan(9);
	header();
	srand(1);
	test_random("dense", key_dense);
	test_random("big", key_big);
	test_random("skewed", key_skewed);
	test_view("dense", key_dense);
	test_view("big", key_big);
	test_view("skewed", key_skewed);
	test_build();
	test_no_memory();
	footer();
	return check_plan();
}
