/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <atomic>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

#include "alex_index.h"
#include "bps_index.h"
#include "learned.h"

/** Smaller data nodes are rebuilt by the insert itself. */
static const int ASYNC_MIN_KEYS = 1024;

/** Bigger inner nodes are not expanded, their data nodes split downwards. */
static const int ASYNC_MAX_EXPAND_CHILDREN = 4 * 1024;

/** Number of delayed keys every operation moves to the tree. */
static const int ASYNC_DRAIN_KEYS = 8;

/**
 * ALEX with asynchronous inserts. An insert that has to rebuild a big data node
 * freezes the node, gives it to a helper thread and puts the key into a small
 * bps_tree, the delta. So do the next inserts into the frozen node. The helper
 * only reads the node and makes its replacement. When it is ready, the next
 * operation puts it into the tree, and the operations after that move the
 * delayed keys from the delta to the tree by a few at a time.
 *
 * Everything except the building of the replacement is done by the thread that
 * calls the methods, like the TX thread. A delete from a frozen node waits for
 * the helper.
 */
class AlexAsyncIndex {
public:
	explicit AlexAsyncIndex(int max_node_size)
	{
		if (max_node_size < ALEX_MIN_NODE_SIZE)
			die("ALEX node size must be at least %d",
			    ALEX_MIN_NODE_SIZE);
		tree.set_max_node_size(max_node_size);
		helper = std::thread(&AlexAsyncIndex::helper_f, this);
	}

	~AlexAsyncIndex()
	{
		{
			std::lock_guard<std::mutex> guard(mutex);
			is_stopped = true;
		}
		cond.notify_one();
		helper.join();
		for (auto &job : jobs) {
			node_delete(job->left);
			node_delete(job->right);
		}
		if (getenv("ASYNC_STATS") != NULL)
			fprintf(stderr, "async: jobs %lld, helper ms %.1f, "
				"max job ms %.1f, delayed keys %lld, "
				"max delta %zu, left in delta %zu, waits %lld\n",
				job_count, helper_ns / 1e6, max_job_ns / 1e6,
				delayed_count, max_delta_size, delta.size(),
				wait_count);
	}

	void
	build(const std::vector<struct rec *> &recs)
	{
		std::vector<std::pair<uint64_t, struct rec *>> values;
		values.reserve(recs.size());
		for (struct rec *rec : recs)
			values.emplace_back(rec->key, rec);
		tree.bulk_load(values.data(), values.size());
	}

	struct rec *
	get(uint64_t key)
	{
		poll();
		struct rec **rec = tree.get_payload(key);
		if (rec != NULL)
			return *rec;
		return delta.size() == 0 ? NULL : delta.get(key);
	}

	struct rec *
	lower_bound(uint64_t key)
	{
		poll();
		auto it = tree.lower_bound(key);
		struct rec *rec = it.is_end() ? NULL : it.payload();
		struct rec *delayed = delta.size() == 0 ? NULL :
				      delta.lower_bound(key);
		if (rec == NULL ||
		    (delayed != NULL && delayed->key < it.key()))
			return delayed;
		return rec;
	}

	uint64_t
	scan(uint64_t key, uint64_t len)
	{
		poll();
		uint64_t hash = 0;
		auto it = tree.lower_bound(key);
		struct rec *delayed = delta.size() == 0 ? NULL :
				      delta.lower_bound(key);
		for (uint64_t i = 0; i < len; i++) {
			if (delayed != NULL &&
			    (it.is_end() || delayed->key < it.key())) {
				hash = scan_hash(hash, delayed);
				delayed = delta.lower_bound(delayed->key + 1);
			} else if (!it.is_end()) {
				hash = scan_hash(hash, it.payload());
				++it;
			} else {
				break;
			}
		}
		return hash;
	}

	uint64_t
	count(uint64_t lo, uint64_t hi)
	{
		poll();
		uint64_t count = delta.size() == 0 ? 0 : delta.count(lo, hi);
		auto it = tree.lower_bound(lo);
		for (; !it.is_end() && it.key() < hi; ++it)
			count++;
		return count;
	}

	bool
	insert(struct rec *rec)
	{
		poll();
		if (delta.size() != 0 && delta.get(rec->key) != NULL)
			return false;
		enum insert_result rc = tree_insert(rec);
		if (rc == INSERT_DELAYED) {
			delta.insert(rec);
			delayed_count++;
			max_delta_size = std::max(max_delta_size, delta.size());
		}
		return rc != INSERT_DUPLICATE;
	}

	bool
	erase(struct rec *rec)
	{
		poll();
		if (delta.size() != 0 && delta.get(rec->key) != NULL)
			return delta.erase(rec);
		data_node *leaf = tree.get_leaf(rec->key);
		/* An empty node is merged with a neighbor, maybe frozen. */
		while (job_by_leaf(leaf) != NULL ||
		       (leaf->num_keys_ <= 1 && !jobs.empty())) {
			wait_count++;
			wait_job();
			leaf = tree.get_leaf(rec->key);
		}
		return tree.erase_one(rec->key) == 1;
	}

	size_t
	size()
	{
		return tree.size() + delta.size();
	}

	/** Without the replacements which are not in the tree yet. */
	size_t
	mem_used()
	{
		return tree.model_size() + tree.data_size() + delta.mem_used();
	}

private:
	using alex_tree = alex::Alex<uint64_t, struct rec *, alex::AlexCompare,
		std::allocator<std::pair<uint64_t, struct rec *>>, false>;
	using data_node = alex_tree::data_node_type;
	using model_node = alex_tree::model_node_type;
	using linear_model = alex::LinearModel<uint64_t>;

	/** What a data node needs, the values are of data_node::insert(). */
	enum rebuild_type {
		/** Nothing, there is a place for a key. */
		REBUILD_NONE = -1,
		/** A bigger array with the same model. */
		REBUILD_EXPAND = 0,
		/** A new model or a split, what is cheaper. */
		REBUILD_BY_COST = 1,
		/** A split: too many shifts. */
		REBUILD_CATASTROPHIC = 2,
		/** A split: the node has the maximal size. */
		REBUILD_FULL = 3,
	};

	/** Result of tree_insert(). */
	enum insert_result {
		INSERT_DONE,
		INSERT_DUPLICATE,
		/** The key must stay in the delta for now. */
		INSERT_DELAYED,
	};

	/** Rebuild of one data node. */
	struct job {
		/** The frozen node. */
		data_node *leaf;
		/** A key that belongs to the node. */
		uint64_t key;
		/** Why the node is rebuilt. */
		enum rebuild_type type;
		/** Number of the keys in the tree. */
		int tree_size;
		/** The split makes a new inner node in place of the leaf. */
		bool is_downwards;
		/**
		 * The inner node model the lookups will choose a half with, a
		 * key goes to the right one if it predicts mid or more.
		 */
		linear_model model;
		/** See model. */
		int mid;
		/** Delayed keys of the node, some may be already deleted. */
		std::vector<uint64_t> keys;
		/** The new node or its left half. */
		data_node *left = NULL;
		/** The right half, NULL if the node is not split. */
		data_node *right = NULL;
	};

	static void
	node_delete(data_node *node)
	{
		if (node == NULL)
			return;
		node->~data_node();
		std::allocator<data_node>().deallocate(node, 1);
	}

	/** Tells what data_node::insert() would do before the insertion. */
	static enum rebuild_type
	node_rebuild_type(const data_node *leaf)
	{
		if (leaf->num_inserts_ % 64 == 0 && leaf->catastrophic_cost())
			return REBUILD_CATASTROPHIC;
		if (leaf->num_keys_ < leaf->expansion_threshold_)
			return REBUILD_NONE;
		if (leaf->significant_cost_deviation())
			return REBUILD_BY_COST;
		if (leaf->catastrophic_cost())
			return REBUILD_CATASTROPHIC;
		if (leaf->num_keys_ >
		    leaf->max_slots_ * data_node::kMinDensity_)
			return REBUILD_FULL;
		return REBUILD_EXPAND;
	}

	/** The helper thread: a copy of the node with a bigger array. */
	static data_node *
	node_expand(const data_node *leaf, bool is_retrained)
	{
		auto node = new (std::allocator<data_node>().allocate(1))
			data_node(*leaf);
		node->resize(data_node::kMinDensity_, is_retrained,
			     leaf->is_append_mostly_right(),
			     leaf->is_append_mostly_left());
		node->num_resizes_++;
		return node;
	}

	/** The helper thread: a new node with a part of the keys. */
	data_node *
	node_copy_part(const data_node *leaf, int begin, int end,
		       bool keep_left, bool keep_right)
	{
		auto node = new (std::allocator<data_node>().allocate(1))
			data_node(tree.key_less_, tree.allocator_);
		node->bulk_load_from_existing(leaf, begin, end, keep_left,
					      keep_right);
		node->max_slots_ = leaf->max_slots_;
		node->cost_ = node->compute_expected_cost(leaf->frac_inserts());
		return node;
	}

	/** The helper thread: finds the first position of the right half. */
	static int
	job_find_border(const struct job *job)
	{
		const data_node *leaf = job->leaf;
		/* A gap has the key of the next element. */
		int begin = 0, end = leaf->data_capacity_;
		while (begin < end) {
			int pos = begin + (end - begin) / 2;
			uint64_t key = leaf->get_key(pos);
			if (key != data_node::kEndSentinel_ &&
			    job->model.predict(key) < job->mid)
				begin = pos + 1;
			else
				end = pos;
		}
		return begin;
	}

	/** The helper thread: splits the node in two. */
	void
	job_split(struct job *job)
	{
		const data_node *leaf = job->leaf;
		int border = job_find_border(job);
		job->left = node_copy_part(leaf, 0, border, false,
					   leaf->is_append_mostly_left());
		job->right = node_copy_part(leaf, border, leaf->data_capacity_,
					    leaf->is_append_mostly_right(),
					    false);
	}

	/**
	 * The helper thread: cost of a node made of a part of the keys, weighted
	 * by their number.
	 */
	static double
	node_part_cost(const data_node *leaf, int begin, int end,
		       alex::DataNodeStats *stats)
	{
		linear_model model;
		alex::LinearModelBuilder<uint64_t> builder(&model);
		int count = 0;
		typename data_node::const_iterator_type it(leaf, begin);
		for (; it.cur_idx_ < end && !it.is_end(); it++)
			builder.add(it.key(), count++);
		if (count == 0)
			return 0;
		builder.build();
		return data_node::compute_expected_cost_from_existing(
			leaf, begin, end, data_node::kInitDensity_,
			leaf->frac_inserts(), &model, stats) * count;
	}

	/** The helper thread: makes a replacement of the node. */
	void
	job_run(struct job *job)
	{
		if (job->type == REBUILD_EXPAND) {
			job->left = node_expand(job->leaf, false);
			return;
		}
		if (job->type != REBUILD_BY_COST) {
			job_split(job);
			return;
		}
		/* The choice of find_best_fanout_existing_node(). */
		const data_node *leaf = job->leaf;
		int border = job_find_border(job);
		alex::DataNodeStats stats, half_stats;
		double cost = node_part_cost(leaf, 0, leaf->data_capacity_,
					     &stats);
		double split_cost =
			node_part_cost(leaf, 0, border, &half_stats) +
			node_part_cost(leaf, border, leaf->data_capacity_,
				       &half_stats) +
			alex::kModelSizeWeight * job->tree_size *
			(sizeof(data_node) + sizeof(void *));
		if (split_cost < cost) {
			job_split(job);
			return;
		}
		job->left = node_expand(leaf, true);
		job->left->cost_ = cost / leaf->num_keys_;
		job->left->expected_avg_exp_search_iterations_ =
			stats.num_search_iterations;
		job->left->expected_avg_shifts_ = stats.num_shifts;
		job->left->reset_stats();
	}

	/** Runs the jobs in the order of their creation and frees old nodes. */
	void
	helper_f()
	{
		std::unique_lock<std::mutex> lock(mutex);
		while (true) {
			cond.wait(lock, [this] {
				return is_stopped || !todo.empty() ||
				       !garbage.empty();
			});
			if (!garbage.empty()) {
				std::vector<data_node *> nodes;
				nodes.swap(garbage);
				lock.unlock();
				for (data_node *node : nodes)
					node_delete(node);
				lock.lock();
				continue;
			}
			if (is_stopped)
				return;
			struct job *job = todo.front();
			todo.pop_front();
			lock.unlock();
			struct timespec start, end;
			clock_gettime(CLOCK_MONOTONIC, &start);
			job_run(job);
			clock_gettime(CLOCK_MONOTONIC, &end);
			lock.lock();
			long long ns = (end.tv_sec - start.tv_sec) *
				       1000000000LL + end.tv_nsec -
				       start.tv_nsec;
			helper_ns += ns;
			max_job_ns = std::max(max_job_ns, ns);
			/* The jobs are finished in the order of the queue. */
			ready_count.fetch_add(1, std::memory_order_release);
			ready_cond.notify_one();
		}
	}

	/** Finds the job of a frozen node, NULL if the node is not frozen. */
	struct job *
	job_by_leaf(const data_node *leaf)
	{
		for (auto &job : jobs) {
			if (job->leaf == leaf)
				return job.get();
		}
		return NULL;
	}

	/** Freezes the node and gives it to the helper. */
	struct job *
	job_start(data_node *leaf, uint64_t key, enum rebuild_type type)
	{
		std::vector<alex_tree::TraversalNode> path;
		tree.get_leaf(key, &path);
		model_node *parent = path.back().node;
		if (parent == tree.superroot_)
			tree.update_superroot_key_domain();
		auto job = std::make_unique<struct job>();
		job->leaf = leaf;
		job->key = key;
		job->type = type;
		job->tree_size = tree.size();
		int repeats = 1 << leaf->duplication_factor_;
		int bucket = std::min(std::max(parent->model_.predict(key), 0),
				      parent->num_children_ - 1);
		int start = bucket - bucket % repeats;
		job->is_downwards = parent == tree.superroot_ ||
			(long long)parent->num_children_ * 2 / repeats >
			tree.derived_params_.max_fanout ||
			(repeats == 1 && parent->num_children_ >
					 ASYNC_MAX_EXPAND_CHILDREN);
		if (job->is_downwards) {
			/* The same as in Alex::split_downwards(). */
			double a = parent->model_.a_, b = parent->model_.b_;
			double left = (start - b) / a;
			double right = (start + repeats - b) / a;
			job->model.a_ = 1.0 / (right - left) * 2;
			job->model.b_ = -job->model.a_ * left;
			job->mid = 1;
		} else {
			/*
			 * If the parent is expanded before the job ends, its
			 * predictions are multiplied by a power of two exactly,
			 * so the border does not move.
			 */
			job->model = parent->model_;
			job->model.expand(2);
			job->mid = 2 * start + repeats;
		}
		struct job *result = job.get();
		jobs.push_back(std::move(job));
		job_count++;
		{
			std::lock_guard<std::mutex> guard(mutex);
			todo.push_back(result);
		}
		cond.notify_one();
		return result;
	}

	/** Puts the nodes made by the oldest job into the tree. */
	void
	job_finish()
	{
		std::unique_ptr<struct job> job = std::move(jobs.front());
		jobs.pop_front();
		ready_count.fetch_sub(1, std::memory_order_relaxed);
		data_node *leaf = job->leaf;
		std::vector<alex_tree::TraversalNode> path;
		tree.get_leaf(job->key, &path);
		model_node *parent = path.back().node;
		if (job->right == NULL) {
			parent_replace(parent, job->key, leaf, job->left,
				       job->left);
			job->left->level_ = leaf->level_;
			job->left->duplication_factor_ =
				leaf->duplication_factor_;
			job->left->prev_leaf_ = leaf->prev_leaf_;
			job->left->next_leaf_ = leaf->next_leaf_;
			if (leaf->prev_leaf_ != NULL)
				leaf->prev_leaf_->next_leaf_ = job->left;
			if (leaf->next_leaf_ != NULL)
				leaf->next_leaf_->prev_leaf_ = job->left;
		} else {
			tree.link_data_nodes(leaf, job->left, job->right);
			tree.stats_.num_data_nodes++;
			if (job->is_downwards)
				split_downwards(parent, job.get());
			else
				split_sideways(parent, job.get());
		}
		job->left = NULL;
		job->right = NULL;
		if (!job->keys.empty())
			delayed.push_back(std::move(job->keys));
		{
			std::lock_guard<std::mutex> guard(mutex);
			garbage.push_back(leaf);
		}
		cond.notify_one();
	}

	/** Replaces the pointers to the leaf, a half with each node. */
	void
	parent_replace(model_node *parent, uint64_t key, const data_node *leaf,
		       alex::AlexNode<uint64_t, struct rec *> *left,
		       alex::AlexNode<uint64_t, struct rec *> *right)
	{
		int repeats = 1 << leaf->duplication_factor_;
		int bucket = std::min(std::max(parent->model_.predict(key), 0),
				      parent->num_children_ - 1);
		int start = bucket - bucket % repeats;
		for (int i = 0; i < repeats; i++)
			parent->children_[start + i] =
				i < repeats / 2 ? left : right;
		if (parent == tree.superroot_) {
			tree.root_node_ = left;
			tree.update_superroot_pointer();
		}
	}

	/** Makes the halves children of the parent. */
	void
	split_sideways(model_node *parent, struct job *job)
	{
		data_node *leaf = job->leaf;
		if (leaf->duplication_factor_ == 0)
			parent->expand(1);
		for (data_node *node : {job->left, job->right}) {
			node->level_ = leaf->level_;
			node->duplication_factor_ =
				leaf->duplication_factor_ - 1;
		}
		parent_replace(parent, job->key, leaf, job->left, job->right);
	}

	/** Makes the halves children of a new inner node. */
	void
	split_downwards(model_node *parent, struct job *job)
	{
		data_node *leaf = job->leaf;
		auto node = new (tree.model_node_allocator().allocate(1))
			model_node(leaf->level_, tree.allocator_);
		node->duplication_factor_ = leaf->duplication_factor_;
		node->model_ = job->model;
		node->num_children_ = 2;
		node->children_ = new (tree.pointer_allocator().allocate(2))
			alex::AlexNode<uint64_t, struct rec *> *[2];
		node->children_[0] = job->left;
		node->children_[1] = job->right;
		for (data_node *child : {job->left, job->right}) {
			child->level_ = leaf->level_ + 1;
			child->duplication_factor_ = 0;
		}
		tree.stats_.num_model_nodes++;
		parent_replace(parent, job->key, leaf, node, node);
	}

	/** Waits for the oldest job and puts its nodes into the tree. */
	void
	wait_job()
	{
		{
			std::unique_lock<std::mutex> lock(mutex);
			ready_cond.wait(lock, [this] {
				return ready_count.load() != 0;
			});
		}
		job_finish();
	}

	/** Whether tree.insert() of the key would expand the root. */
	bool
	is_root_expanded_by(uint64_t key)
	{
		auto &s = tree.istats_;
		bool result = false;
		if (key > s.key_domain_max_) {
			s.num_keys_above_key_domain++;
			result = tree.should_expand_right();
			s.num_keys_above_key_domain--;
		} else if (key < s.key_domain_min_) {
			s.num_keys_below_key_domain++;
			result = tree.should_expand_left();
			s.num_keys_below_key_domain--;
		}
		return result;
	}

	/**
	 * Whether a split of the node may copy a big array of pointers. The
	 * tree may split a node several times in one insert, so it does not
	 * matter that the node has several pointers in the parent.
	 */
	bool
	is_parent_big(uint64_t key)
	{
		std::vector<alex_tree::TraversalNode> path;
		tree.get_leaf(key, &path);
		return path.back().node->num_children_ >
		       ASYNC_MAX_EXPAND_CHILDREN;
	}

	/** Inserts into the tree unless it takes long. */
	enum insert_result
	tree_insert(struct rec *rec)
	{
		uint64_t key = rec->key;
		if (!jobs.empty() && is_root_expanded_by(key)) {
			if (tree.get_payload(key) != NULL)
				return INSERT_DUPLICATE;
			delayed.push_back({key});
			return INSERT_DELAYED;
		}
		data_node *leaf = tree.get_leaf(key);
		struct job *job = job_by_leaf(leaf);
		if (job == NULL) {
			enum rebuild_type type = node_rebuild_type(leaf);
			if (type == REBUILD_NONE ||
			    (leaf->num_keys_ < ASYNC_MIN_KEYS &&
			     (type == REBUILD_EXPAND ||
			      !is_parent_big(key))))
				return tree.insert(key, rec).second ?
				       INSERT_DONE : INSERT_DUPLICATE;
			if (leaf->find_key(key) >= 0)
				return INSERT_DUPLICATE;
			job = job_start(leaf, key, type);
		} else if (leaf->find_key(key) >= 0) {
			return INSERT_DUPLICATE;
		}
		job->keys.push_back(key);
		return INSERT_DELAYED;
	}

	/** Does a bit of the delayed work. */
	void
	poll()
	{
		if (ready_count.load(std::memory_order_acquire) != 0)
			job_finish();
		for (int i = 0; i < ASYNC_DRAIN_KEYS && !delayed.empty(); i++) {
			uint64_t key = delayed.front().back();
			delayed.front().pop_back();
			if (delayed.front().empty())
				delayed.pop_front();
			struct rec *rec = delta.get(key);
			if (rec != NULL && tree_insert(rec) == INSERT_DONE)
				delta.erase(rec);
		}
	}

	/** The tree. */
	alex_tree tree;
	/** Keys that wait for a rebuild of their data nodes. */
	BpsIndex delta;
	/** The unfinished jobs in the order of their creation. */
	std::deque<std::unique_ptr<struct job>> jobs;
	/** Keys to move from the delta to the tree, no empty vectors. */
	std::deque<std::vector<uint64_t>> delayed;
	/** Makes the replacements of the frozen nodes. */
	std::thread helper;
	/** Protects the members below. */
	std::mutex mutex;
	/** Wakes up the helper. */
	std::condition_variable cond;
	/** Signaled when a job is done. */
	std::condition_variable ready_cond;
	/** Jobs for the helper. */
	std::deque<struct job *> todo;
	/** Replaced nodes, the helper frees them. */
	std::vector<data_node *> garbage;
	/** Tells the helper to exit. */
	bool is_stopped = false;
	/** Number of the first jobs in the queue that are done. */
	std::atomic<int> ready_count{0};
	/** Total and maximal time of the jobs. */
	long long helper_ns = 0, max_job_ns = 0;
	/** Number of jobs, of delayed keys and of waits in erase(). */
	long long job_count = 0, delayed_count = 0, wait_count = 0;
	/** The maximal number of keys in the delta. */
	size_t max_delta_size = 0;
};
