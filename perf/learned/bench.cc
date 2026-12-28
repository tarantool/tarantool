/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */

/**
 * Runner of the operation streams made by learned_gen.
 *
 *   learned_bench <index> <key file> <ops file>
 *   learned_bench header
 *
 * The runner bulk loads the initial keys into the index, executes the
 * operations and prints a CSV row with the throughput, latency and memory. The
 * results are checked against std::map. The indexes are:
 *
 *   bps                        TREE
 *   bps_exact                  TREE with exact hints for all the keys
 *   alex[:<node size>]         ALEX, the maximal node size is in bytes
 *   alex_async[:<node size>]   ALEX that rebuilds big nodes in a helper thread
 *   alex_small[:<node size>]   ALEX with the memory from small
 *   ltree[:<block size>]       learned_tree from salad
 */
#include <math.h>
#include <time.h>

#include <algorithm>
#include <random>

#include "alex_async_index.h"
#include "alex_index.h"
#include "alex_small_index.h"
#include "bps_index.h"
#include "learned.h"
#include "ltree_index.h"
#include "map_index.h"

/** Everything read from the input files. */
struct workload {
	/** Keys of the key file. */
	std::vector<uint64_t> keys;
	/** The records in random order, like tuples in the memtx arena. */
	std::vector<struct rec> rec_mem;
	/** Record of each key. */
	std::vector<struct rec *> recs;
	/** Records to load before the operations, sorted by key. */
	std::vector<struct rec *> init;
	/** The operations. */
	std::vector<struct op> ops;
};

static void
workload_check_op(const struct workload *w, size_t i, const char *path)
{
	const struct op *op = &w->ops[i];
	if (op->type >= op_type_MAX)
		die("%s: op %zu has unknown type %u", path, i, op->type);
	if (op->idx >= w->keys.size())
		die("%s: op %zu has key position %u out of range", path, i,
		    op->idx);
	if (op->key != w->keys[op->idx])
		die("%s: op %zu has a key different from the key file", path,
		    i);
}

static void
workload_load(struct workload *w, const char *keys_path, const char *ops_path)
{
	w->keys = keys_load(keys_path);
	size_t key_count = w->keys.size();

	FILE *f = xfopen(ops_path, "rb");
	uint64_t file_size = xfsize(f, ops_path);
	struct ops_header h;
	xfread(&h, sizeof(h), f, ops_path);
	if (h.magic != OPS_MAGIC)
		die("%s: not an operation file", ops_path);
	if (h.key_count != key_count || h.key_hash != keys_hash(w->keys))
		die("%s was generated for another key file", ops_path);

	std::vector<uint64_t> bitmap(bitmap_words(key_count));
	uint64_t ops_start = sizeof(h) + bitmap.size() * sizeof(uint64_t);
	if (file_size < ops_start ||
	    (file_size - ops_start) % sizeof(struct op) != 0 ||
	    (file_size - ops_start) / sizeof(struct op) != h.op_count)
		die("%s: file size does not match the header", ops_path);
	xfread(bitmap.data(), bitmap.size() * sizeof(uint64_t), f, ops_path);
	w->ops.resize(h.op_count);
	xfread(w->ops.data(), h.op_count * sizeof(struct op), f, ops_path);
	fclose(f);

	w->rec_mem.resize(key_count);
	for (struct rec &rec : w->rec_mem)
		w->recs.push_back(&rec);
	std::shuffle(w->recs.begin(), w->recs.end(), std::mt19937_64(1));
	for (size_t i = 0; i < key_count; i++) {
		w->recs[i]->key = w->keys[i];
		if (bitmap_test(bitmap, i))
			w->init.push_back(w->recs[i]);
	}
	if (w->init.size() != h.init_count)
		die("%s: corrupted bitmap of the initial keys", ops_path);
	if (w->init.empty() || w->ops.empty())
		die("%s: no initial keys or operations", ops_path);
	for (size_t i = 0; i < w->ops.size(); i++)
		workload_check_op(w, i, ops_path);
}

/** Result of a lookup: reads the record like a user reads the tuple. */
static inline uint64_t
rec_result(const struct rec *rec)
{
	return rec == NULL ? UINT64_MAX : rec->key;
}

/** Executes one operation, the result is comparable between indexes. */
template<class Index>
static inline uint64_t
execute(Index *index, const struct op *op, struct workload *w)
{
	switch (op->type) {
	case OP_GET:
		return rec_result(index->get(op->key));
	case OP_LOWER_BOUND:
		return rec_result(index->lower_bound(op->key));
	case OP_SCAN:
		return index->scan(op->key, op->aux);
	case OP_COUNT:
		return index->count(op->key, op->aux);
	case OP_INSERT:
		return index->insert(w->recs[op->idx]);
	case OP_DELETE:
		return index->erase(w->recs[op->idx]);
	default:
		unreachable();
	}
}

/** Runs the workload on the index and on std::map, compares the results. */
template<class Index>
static bool
verify(Index *index, struct workload *w)
{
	MapIndex map;
	map.build(w->init);
	index->build(w->init);
	for (size_t i = 0; i < w->ops.size(); i++) {
		const struct op *op = &w->ops[i];
		if (execute(index, op, w) != execute(&map, op, w)) {
			fprintf(stderr, "wrong result of op %zu: %s\n", i,
				op_type_strs[op->type]);
			return false;
		}
	}
	for (uint64_t key : w->keys) {
		if (index->get(key) != map.get(key)) {
			fprintf(stderr, "wrong final lookup of key %llu\n",
				(unsigned long long)key);
			return false;
		}
	}
	if (index->size() != map.size() ||
	    index->scan(0, SIZE_MAX) != map.scan(0, SIZE_MAX)) {
		fprintf(stderr, "wrong final content\n");
		return false;
	}
	return true;
}

/** Keeps the results of the operations from being optimized out. */
static volatile uint64_t sink;

static inline uint64_t
now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

/** Columns of the rows printed by run(). */
static const char CSV_HEADER[] =
	"index,init_keys,ops,build_ns_per_key,mops,mops_sd,p50_ns,p99_ns,"
	"p999_ns,max_ns,timer_ns,bytes_per_key_loaded,bytes_per_key_final,"
	"node_resizes,node_retrains,node_splits,split_keys,inner_changes,"
	"key_shifts,pass_max_ns,slow_ops,verified";

/** Only ALEX counts its restructuring. */
template<class Index>
static bool
index_restructs(Index *index, struct restructs *r)
{
	(void)index;
	(void)r;
	return false;
}

template<class Alloc>
static bool
index_restructs(AlexIndexBase<Alloc> *index, struct restructs *r)
{
	index->restructs(r);
	return true;
}

static bool
index_restructs(AlexSmallIndex *index, struct restructs *r)
{
	index->restructs(r);
	return true;
}

/**
 * Number of passes. The work of every pass is the same, so the spread of the
 * passes shows the noise of the machine. The times are averaged.
 */
static const int PASS_COUNT = 10;

/** Operations longer than that are counted as slow. */
static const uint64_t SLOW_NS = 1000000;

static double
mean(const std::vector<double> &v)
{
	double sum = 0;
	for (double x : v)
		sum += x;
	return sum / v.size();
}

/** Sample standard deviation. */
static double
stddev(const std::vector<double> &v)
{
	double m = mean(v), sum = 0;
	for (double x : v)
		sum += (x - m) * (x - m);
	return sqrt(sum / (v.size() - 1));
}

/**
 * Measures the workload on the index and prints a CSV row. Each pass builds a
 * new index, constructed from the args. Returns false on a wrong result.
 */
template<class Index, class... Args>
static bool
run(const char *name, struct workload *w, Args... args)
{
	size_t op_count = w->ops.size();
	std::vector<double> build_ns, mops, timer_ns;
	double loaded_bytes_per_key = 0, final_bytes_per_key = 0;
	/* The passes do the same work, the first one is counted. */
	struct restructs restructs;
	bool has_restructs = false;
	for (int pass = 0; pass < PASS_COUNT; pass++) {
		Index index(args...);
		uint64_t start = now_ns();
		index.build(w->init);
		build_ns.push_back(now_ns() - start);
		loaded_bytes_per_key = (double)index.mem_used() / index.size();

		uint64_t sum = 0;
		start = now_ns();
		for (const struct op &op : w->ops)
			sum += execute(&index, &op, w);
		mops.push_back(op_count * 1e3 / (now_ns() - start));
		sink = sum;
		final_bytes_per_key = (double)index.mem_used() / index.size();
		if (pass == 0)
			has_restructs = index_restructs(&index, &restructs);
	}

	/* The latencies of all the passes go together. */
	std::vector<uint64_t> op_ns, pass_max_ns;
	op_ns.reserve(op_count * PASS_COUNT);
	for (int pass = 0; pass < PASS_COUNT; pass++) {
		Index index(args...);
		index.build(w->init);
		for (size_t i = 0; i < op_count; i++) {
			uint64_t start = now_ns();
			sink = execute(&index, &w->ops[i], w);
			op_ns.push_back(now_ns() - start);
		}
		pass_max_ns.push_back(*std::max_element(op_ns.end() - op_count,
							op_ns.end()));
		uint64_t start = now_ns();
		timer_ns.push_back(now_ns() - start);
	}
	std::sort(op_ns.begin(), op_ns.end());
	std::sort(pass_max_ns.begin(), pass_max_ns.end());
	size_t slow_ops = op_ns.end() - std::upper_bound(op_ns.begin(),
							 op_ns.end(), SLOW_NS);

	Index verified_index(args...);
	bool is_verified = verify(&verified_index, w);

	printf("%s,%zu,%zu,%.1f,%.3f,%.3f,", name, w->init.size(), op_count,
	       mean(build_ns) / w->init.size(), mean(mops), stddev(mops));
	for (double part : {0.5, 0.99, 0.999})
		printf("%llu,", (unsigned long long)op_ns[op_ns.size() * part]);
	printf("%llu,%.0f,%.2f,%.2f,", (unsigned long long)op_ns.back(),
	       mean(timer_ns), loaded_bytes_per_key, final_bytes_per_key);
	if (has_restructs)
		printf("%lld,%lld,%lld,%lld,%lld,%lld,", restructs.node_resizes,
		       restructs.node_retrains, restructs.node_splits,
		       restructs.split_keys, restructs.inner_changes,
		       restructs.key_shifts);
	else
		printf(",,,,,,");
	printf("%llu,%.1f,", (unsigned long long)pass_max_ns[PASS_COUNT / 2],
	       (double)slow_ops / PASS_COUNT);
	printf("%s\n", is_verified ? "yes" : "no");
	return is_verified;
}

/** Parses "<type>" or "<type>:<size>", returns false if it is another type. */
static bool
index_parse(const char *name, const char *type, int default_size, int *size)
{
	size_t type_len = strlen(type);
	if (strncmp(name, type, type_len) != 0)
		return false;
	*size = default_size;
	return name[type_len] == '\0' ||
	       sscanf(name + type_len, ":%d", size) == 1;
}

int
main(int argc, char **argv)
{
	if (argc == 2 && strcmp(argv[1], "header") == 0) {
		puts(CSV_HEADER);
		return 0;
	}
	if (argc != 4)
		die("usage:\n"
		    "  learned_bench <index> <key file> <ops file>\n"
		    "  learned_bench header\n"
		    "index: bps, bps_exact, alex, alex:<max node size>,\n"
		    "alex_async, alex_async:<max node size>,\n"
		    "alex_small, alex_small:<max node size>, ltree or "
		    "ltree:<block size>");
	struct workload w;
	workload_load(&w, argv[2], argv[3]);
	const char *name = argv[1];
	int size;
	bool is_ok;
	if (strncmp(name, "alex", strlen("alex")) == 0 &&
	    w.keys.back() == UINT64_MAX)
		die("ALEX uses key UINT64_MAX as a sentinel");
	if (strcmp(name, "bps") == 0)
		is_ok = run<BpsIndex>(name, &w);
	else if (strcmp(name, "bps_exact") == 0)
		is_ok = run<BpsExactIndex>(name, &w);
	else if (index_parse(name, "alex", ALEX_DEFAULT_NODE_SIZE, &size))
		is_ok = run<AlexIndex>(name, &w, size);
	else if (index_parse(name, "alex_async", ALEX_DEFAULT_NODE_SIZE, &size))
		is_ok = run<AlexAsyncIndex>(name, &w, size);
	else if (index_parse(name, "alex_small", ALEX_DEFAULT_NODE_SIZE, &size))
		is_ok = run<AlexSmallIndex>(name, &w, size);
	else if (index_parse(name, "ltree", LTREE_DEFAULT_BLOCK_SIZE, &size))
		is_ok = run<LtreeIndex>(name, &w, size);
	else
		die("unknown index '%s'", name);
	return is_ok ? 0 : 2;
}
