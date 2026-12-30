/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */

/**
 * How ALEX and small get along.
 *
 *   learned_small_check memory <key file>
 *
 * Loads a random half of the keys into ALEX, inserts the rest and prints how
 * much memory ALEX asked for, how much of it was too large for small and how
 * much was taken from the quota.
 *
 *   learned_small_check oom
 *
 * What is left of ALEX when an insert fails for lack of memory. Each trial
 * loads half of the keys, then inserts the rest. One of the allocations made by
 * the inserts fails, the trials spread over all of them evenly. The exception
 * is caught like it would be done in memtx, the insert is repeated and the
 * content is compared with std::map. A trial runs in its own process, because
 * it may crash or hang. Prints a CSV row per node size.
 */
#include <algorithm>
#include <random>

#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

#include "alex_small_index.h"
#include "learned.h"
#include "map_index.h"

enum trial_result {
	/** The content is right, all the memory is freed. */
	TRIAL_OK,
	/** The content is right, a part of the memory is lost. */
	TRIAL_LEAK,
	/** A wrong result. */
	TRIAL_WRONG,
	/** A crash. */
	TRIAL_CRASH,
	/** No end in TRIAL_TIMEOUT. */
	TRIAL_HANG,
	trial_result_MAX,
};

static const int NODE_SIZES[] = {
	ALEX_DEFAULT_NODE_SIZE, 64 * 1024, 16 * 1024,
};

static const size_t KEY_COUNT = 200 * 1000;
static const int TRIAL_COUNT = 300;
/** In seconds, a normal trial takes a fraction of a second. */
static const unsigned TRIAL_TIMEOUT = 20;

/** Inserts the records, returns the number of failed inserts. */
static int
insert_all(AlexSmallIndex *alex, MapIndex *map, SmallHeap *heap,
	   const std::vector<struct rec *> &recs)
{
	int fail_count = 0;
	for (struct rec *rec : recs) {
		try {
			alex->insert(rec);
		} catch (const std::bad_alloc &) {
			fail_count++;
			heap->allocs_left = UINT64_MAX;
			alex->insert(rec);
		}
		map->insert(rec);
	}
	return fail_count;
}

/**
 * Fails the allocation with the given number. If the number is too large, all
 * of them succeed and their count is returned in the last argument.
 */
static enum trial_result
trial(int node_size, uint64_t alloc_no, uint64_t *alloc_count)
{
	std::mt19937_64 rng(1);
	std::vector<struct rec> rec_mem(KEY_COUNT);
	std::vector<struct rec *> init, rest;
	for (struct rec &rec : rec_mem) {
		rec.key = rng() >> 14;
		(rng() % 2 == 0 ? init : rest).push_back(&rec);
	}
	auto is_less = [](struct rec *a, struct rec *b) {
		return a->key < b->key;
	};
	std::sort(init.begin(), init.end(), is_less);

	std::unique_ptr<AlexSmallIndex> alex(new AlexSmallIndex(node_size));
	std::shared_ptr<SmallHeap> heap = alex->small_heap();
	MapIndex map;
	alex->build(init);
	map.build(init);
	heap->allocs_left = alloc_no;
	if (insert_all(alex.get(), &map, heap.get(), rest) == 0)
		*alloc_count = alloc_no - heap->allocs_left;
	for (struct rec &rec : rec_mem) {
		if (alex->get(rec.key) != &rec)
			return TRIAL_WRONG;
	}
	if (alex->size() != map.size() ||
	    alex->scan(0, SIZE_MAX) != map.scan(0, SIZE_MAX))
		return TRIAL_WRONG;
	alex.reset();
	return heap->live_size == 0 ? TRIAL_OK : TRIAL_LEAK;
}

/** Runs the trial in a child process. */
static enum trial_result
trial_fork(int node_size, uint64_t alloc_no)
{
	pid_t pid = fork();
	if (pid < 0)
		die("cannot fork: %s", strerror(errno));
	if (pid == 0) {
		alarm(TRIAL_TIMEOUT);
		uint64_t alloc_count;
		_exit(trial(node_size, alloc_no, &alloc_count));
	}
	int status;
	if (waitpid(pid, &status, 0) != pid)
		die("cannot wait for a child: %s", strerror(errno));
	if (WIFEXITED(status))
		return (enum trial_result)WEXITSTATUS(status);
	return WTERMSIG(status) == SIGALRM ? TRIAL_HANG : TRIAL_CRASH;
}

/** Prints a CSV row with the memory of the heap. */
static void
print_memory(const char *stage, int node_size, size_t key_count,
	     const SmallHeap *heap)
{
	double count = key_count;
	printf("%s,%d,%zu,%.2f,%.1f,%.2f\n", stage, node_size, key_count,
	       heap->live_size / count,
	       100.0 * heap->large_size / heap->live_size,
	       heap->quota_size() / count);
	fflush(stdout);
}

static void
check_memory(const char *path)
{
	std::vector<uint64_t> keys = keys_load(path);
	std::vector<struct rec> rec_mem(keys.size());
	std::vector<struct rec *> init, rest;
	std::mt19937_64 rng(1);
	for (size_t i = 0; i < keys.size(); i++) {
		rec_mem[i].key = keys[i];
		(rng() % 2 == 0 ? init : rest).push_back(&rec_mem[i]);
	}
	std::shuffle(rest.begin(), rest.end(), rng);
	puts("stage,node_size,keys,live_bytes_per_key,large_percent,"
	     "quota_bytes_per_key");
	for (int node_size : NODE_SIZES) {
		AlexSmallIndex alex(node_size);
		std::shared_ptr<SmallHeap> heap = alex.small_heap();
		alex.build(init);
		print_memory("load", node_size, alex.size(), heap.get());
		for (struct rec *rec : rest)
			alex.insert(rec);
		print_memory("insert", node_size, alex.size(), heap.get());
	}
}

static void
check_oom(void)
{
	puts("node_size,allocs,trials,ok,leak,wrong,crash,hang");
	for (int node_size : NODE_SIZES) {
		uint64_t alloc_count = 0;
		if (trial(node_size, UINT64_MAX, &alloc_count) != TRIAL_OK)
			die("ALEX fails even if there is enough memory");
		int trial_count = MIN(alloc_count, (uint64_t)TRIAL_COUNT);
		int counts[trial_result_MAX] = {};
		for (int i = 0; i < trial_count; i++) {
			uint64_t alloc_no = alloc_count * i / trial_count;
			counts[trial_fork(node_size, alloc_no)]++;
		}
		printf("%d,%llu,%d", node_size,
		       (unsigned long long)alloc_count, trial_count);
		for (int count : counts)
			printf(",%d", count);
		puts("");
		fflush(stdout);
	}
}

int
main(int argc, char **argv)
{
	if (argc == 3 && strcmp(argv[1], "memory") == 0)
		check_memory(argv[2]);
	else if (argc == 2 && strcmp(argv[1], "oom") == 0)
		check_oom();
	else
		die("usage:\n"
		    "  learned_small_check memory <key file>\n"
		    "  learned_small_check oom");
	return 0;
}
