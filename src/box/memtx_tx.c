/*
 * Copyright 2010-2020, Tarantool AUTHORS, please see AUTHORS file.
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
#include "txn.h"
#include "memtx_tx.h"
#include "memtx_space.h"
#include "memtx_index.h"

#include <assert.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>

#include "key_list.h"
#include "schema_def.h"
#include "small/mempool.h"
#include "space_cache.h"

enum {
	/**
	 * Virtual PSN that will be set to del_psn of rolled-back story.
	 * Must be less that any existing "real" PSN.
	 */
	MEMTX_TX_ROLLBACKED_PSN = 1,
};

static_assert((int)MEMTX_TX_ROLLBACKED_PSN < (int)TXN_MIN_PSN,
	      "There must be a range for TX manager's internal use");

/**
 * Link that connects a memtx story with older and newer stories of one logical
 * index entry.
 *
 * Links are created lazily for clean tuples: a caller that has read or
 * replaced a concrete memtx_index_entry calls memtx_tx_story_link_get() with
 * that entry, and the missing link is materialized from the entry key data.
 * Operations that walk or rewrite all entries of a story must force all links
 * first. Excluded entries are not physically stored in indexes and never get
 * story links. Functional keys in the key data are referenced by their links
 * and released when the links are destroyed.
 */
struct memtx_story_link {
	/** Backlink to the story this key is associated with. */
	struct memtx_story *story;
	/**
	 * Entry discriminator; see memtx_index_entry::key_data. Regular
	 * links keep HINT_NONE and are resolved directly from
	 * story->link[index_id].
	 */
	hint_t key_data;
	/**
	 * Whether this link owns a reference to the functional key in
	 * key_data.
	 */
	bool is_func;
	/**
	 * For a statement in transaction `TXN`, `is_own_change == true`
	 * in story `A` for index `I` means:
	 * - The tuple `A` replaced a tuple `B` that was added by
	 *   this same transaction, and `A->tuple[I] == B->tuple[I]`;
	 * - OR the key `A->tuple[I]` was not present in index `I` because this
	 *   transaction `TXN` had previously executed a statement that removed/
	 *   replaced a tuple `B`, such that `A->tuple[I] == B->tuple[I]` and
	 *   this is guaranteed to always remain true (due to the presence of a
	 *   read tracker or some other conditions).
	 */
	bool is_own_change;
	/** Story that was happened after that story was ended. */
	struct memtx_story_link *newer_link;
	/** Story that was happened before that story was started. */
	struct memtx_story_link *older_link;
	/** List of gap items @sa gap_item. */
	struct rlist read_gaps;
	/**
	 * If the tuple of story is physically in index, here the pointer
	 * to that index is stored.
	 */
	struct index *in_index;
	/** Link in the list of the story's entries. */
	struct rlist link;
};

/** Story links in one index. */
struct memtx_story_index_links {
	/** List of the links, the first one included. */
	struct rlist list;
	/**
	 * Storage for the first link, so that the common case of one link
	 * per index needs no allocation. Unused while story == NULL.
	 */
	struct memtx_story_link first;
};

/**
 * A link to a deleted story and to another statement the story
 * has been deleted by and to the next deleted story (if any).
 */
struct memtx_del_story_link {
	/** A story deleted by the statement. */
	struct memtx_story *story;
	/** Another story deleted by the statement. */
	struct memtx_del_story_link *next;
	/** Another statement that has deleted @a story. */
	struct txn_stmt *next_del_stmt;
};

/** An uncommitted write whose history was discarded by space invalidation. */
struct memtx_tx_discarded_history_tracker {
	/** First affected statement. A savepoint rollback can undo it. */
	struct txn_stmt *stmt;
	/** Affected incarnation of the space, or NULL after its deletion. */
	struct memtx_space *space;
	/** Link in memtx_space::discarded_history_trackers. */
	struct rlist in_space;
	/** Link in txn::memtx_discarded_history_trackers. */
	struct rlist in_txn;
};

/**
 * A part of a history of a value in space.
 * It's a story about a tuple, from the point it was added to space to the
 * point when it was deleted from a space. Materialized story links connect
 * stories into lists of the same key of each index.
 */
struct memtx_story {
	/** The story is about this tuple. The tuple is referenced. */
	struct tuple *tuple;
	/**
	 * Statement that introduced this story. Is set to NULL when the
	 * statement's transaction becomes committed. Can also be NULL if we
	 * don't know who introduced that story, the tuple was added by a
	 * transaction that was completed and destroyed some time ago.
	 */
	struct txn_stmt *add_stmt;
	/**
	 * Prepare sequence number of add_stmt's transaction. Is set when
	 * the transaction is prepared. Can be 0 if the transaction is
	 * in progress or we don't know who introduced that story.
	 */
	int64_t add_psn;
	/**
	 * Statement that ended this story. Is set to NULL when the statement's
	 * transaction becomes committed. Can also be NULL if the tuple has not
	 * been deleted yet.
	 */
	struct txn_stmt *del_stmt;
	/**
	 * Prepare sequence number of del_stmt's transaction. Is set when
	 * the transaction is prepared. Can be 0 if the transaction is
	 * in progress or if nobody has deleted the tuple.
	 */
	int64_t del_psn;
	/**
	 * List of trackers - transactions that has read this tuple.
	 */
	struct rlist reader_list;
	/**
	 * Link in tx_manager::all_stories
	 */
	struct rlist in_all_stories;
	/**
	 * Link in space::memtx_tx_stories.
	 */
	struct rlist in_space_stories;
	/**
	 * Space that owns this story. Used to force lazily-created links
	 * before GC and full index rewrites.
	 */
	struct space *space;
	/**
	 * Number of indexes in this space - and the count of link[].
	 */
	uint32_t index_count;
	/**
	 * Status of story, describes the reason why story cannot be deleted.
	 * It is initialized in memtx_story constructor and is changed only in
	 * memtx_tx_story_gc.
	 */
	enum memtx_tx_story_status status;
	/**
	 * Flag is set when @a tuple is not placed in primary key and
	 * the story is the only reason why @a tuple cannot be deleted.
	 */
	bool tuple_is_retained;
	/** Total memory overhead of this story. */
	size_t size;
	/** Story links for each index respectively. */
	struct memtx_story_index_links link[];
};

static uint32_t
memtx_tx_story_key_hash(const struct tuple *a)
{
	uintptr_t u = (uintptr_t)a;
	if (sizeof(uintptr_t) <= sizeof(uint32_t))
		return u;
	else
		return u ^ (u >> 32);
}

/** Node in mh_history_t. */
struct mh_history_node {
	/** Pointer to the story. */
	struct memtx_story *story;
};

#define mh_name _history
#define mh_key_t struct tuple *
#define mh_node_t struct mh_history_node
#define mh_arg_t int
#define mh_hash(a, arg) (memtx_tx_story_key_hash((a)->story->tuple))
#define mh_hash_key(a, arg) (memtx_tx_story_key_hash(a))
#define mh_cmp(a, b, arg) ((a)->story->tuple != (b)->story->tuple)
#define mh_cmp_key(a, b, arg) ((a) != (b)->story->tuple)
#define MH_SOURCE
#include "salad/mhash.h"

/**
 * Record that links transaction and a story that the transaction have read.
 */
struct tx_read_tracker {
	/** The TX that read story. */
	struct txn *reader;
	/** The story that was read by reader. */
	struct memtx_story *story;
	/** Link in story->reader_list. */
	struct rlist in_reader_list;
	/** Link in reader->read_set. */
	struct rlist in_read_set;
};

/**
 * An element that stores the fact that some transaction have read
 * a full key and found nothing.
 */
struct point_hole_item {
	/** A link of headless list of items with the same index and key. */
	struct rlist ring;
	/** Link in txn->point_holes_list. */
	struct rlist in_point_holes_list;
	/** Saved index. */
	struct index *index;
	/** Saved txn. */
	struct txn *txn;
	/** Saved key. Points to @a short_key or allocated in txn's region. */
	const char *key;
	/** Storage for short key. @key may point here. */
	char short_key[16];
	/** Precalculated hash for storing in hash table. */
	uint32_t hash;
	/** Flag that the hash tables stores pointer to this item. */
	bool is_head;
};

/** Type of gap item. */
enum gap_item_type {
	/**
	 * The transaction have read some tuple that is not committed and thus
	 * not visible. In this case the further commit of that tuple can cause
	 * a conflict, as well as any overwrite of that tuple.
	 */
	GAP_INPLACE,
	/**
	 * The transaction made a select or range scan, reading a key or range
	 * between two adjacent tuples of the index. For that case a consequent
	 * write to that range can cause a conflict. Such an item will be stored
	 * in successor's story, or index->read_gaps if there's no successor.
	 */
	GAP_NEARBY,
	/**
	 * A transaction has completed a count of tuples matching a key and
	 * iterator. After that any consequent delete or insert of any tuple
	 * matching the key+iterator pair must lead to a conflict. Such an
	 * item will be stored in index->read_gaps.
	 */
	GAP_COUNT,
	/**
	 * A transaction completed a full scan of unordered index. After that
	 * any consequent write to any new place of the index must lead to
	 * conflict. Such an item will be store in index->read_gaps.
	 */
	GAP_FULL_SCAN,
};

/**
 * Common base of elements that store the fact that some transaction have read
 * something and found nothing. There are three cases of such a fact, described
 * by enum @sa gap_item_type.
 */
struct gap_item_base {
	/** Type of gap record. */
	enum gap_item_type type;
	/** A link in memtx_story_link::read_gaps OR index::read_gaps. */
	struct rlist in_read_gaps;
	/** Link in txn->gap_list. */
	struct rlist in_gap_list;
	/** The transaction that read it. */
	struct txn *txn;
};

/**
 * Derived class for inplace gap, @sa GAP_INPLACE.
 */
struct inplace_gap_item {
	/** Base class. */
	struct gap_item_base base;
	/**
	 * This flag controls whether the transaction that read this gap should
	 * be aborted during rollback. Some gap readers should only be aborted
	 * while preparing a replace/insert statement.
	 */
	bool abort_on_rollback;
};

/**
 * Derived class for nearby gap, @sa GAP_NEARBY.
 */
struct nearby_gap_item {
	/** Base class. */
	struct gap_item_base base;
	/** The key. Can be NULL. */
	const char *key;
	uint32_t key_len;
	uint32_t part_count;
	/** Search mode. */
	enum iterator_type type;
	/** Storage for short key. @key may point here. */
	char short_key[16];
};

/**
 * Derived class for full scan gap, @sa GAP_FULL_SCAN.
 */
struct full_scan_gap_item {
	/** Base class. */
	struct gap_item_base base;
};

/**
 * Derived class for count gap, @sa GAP_COUNT.
 */
struct count_gap_item {
	/** Base class. */
	struct gap_item_base base;
	/** The key. Can be NULL. */
	const char *key;
	/* Length of the key. */
	uint32_t key_len;
	/* Part count of the key. */
	uint32_t part_count;
	/** Search mode. */
	enum iterator_type type;
	/** Storage for short key. @key may point here. */
	char short_key[16];
	/**
	 * The bound tuple. Referenced, because the counting transaction does
	 * not necessarily read it: the bound may be an uncommitted tuple of
	 * another transaction, and its story may be garbage collected while
	 * the tracker is alive, e.g. after that transaction is rolled back.
	 */
	struct tuple *until;
	/**
	 * The bound tuple hint. A functional index key is referenced for
	 * the same reason as the bound tuple.
	 */
	hint_t until_hint;
	/** Whether @a until_hint is a referenced functional index key. */
	bool until_hint_is_func_key;
};

/**
 * Initialize common part of gap item, except for in_read_gaps member,
 * which initialization is specific for gap item type.
 */
static void
gap_item_base_create(struct gap_item_base *item, enum gap_item_type type,
		     struct txn *txn)
{
	item->type = type;
	item->txn = txn;
	rlist_add(&txn->gap_list, &item->in_gap_list);
}

/**
 * Allocate and create inplace gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct inplace_gap_item *
memtx_tx_inplace_gap_item_new(struct txn *txn, bool abort_on_rollback);

/**
 * Allocate and create nearby gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct nearby_gap_item *
memtx_tx_nearby_gap_item_new(struct txn *txn, enum iterator_type type,
			     const char *key, uint32_t part_count);

/**
 * Allocate and create full scan gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct full_scan_gap_item *
memtx_tx_full_scan_gap_item_new(struct txn *txn);

/**
 * Allocate and create count gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct count_gap_item *
memtx_tx_count_gap_item_new(struct txn *txn, enum iterator_type type,
			    const char *key, uint32_t part_count,
			    struct tuple *until, hint_t until_hint,
			    bool until_hint_is_func_key);

/**
 * Destroy and free any kind of gap item.
 */
static void
memtx_tx_delete_gap(struct gap_item_base *item);

/**
 * Helper structure for searching for point_hole_item in the hash table,
 * @sa point_hole_item_pool.
 */
struct point_hole_key {
	/** Index in which we are looking. */
	struct index *index;
	/** Index entry which we are looking for. */
	struct memtx_index_entry entry;
};

/** Combine hash of index with hash of tuple. */
static uint32_t
point_hole_storage_combine_index_and_tuple_hash(struct index *index,
						uint32_t tuple_hash)
{
	return (uintptr_t)index ^ tuple_hash;
}

/** Hash the logical key of an index entry, consistently with its key_def. */
static uint32_t
memtx_tx_index_entry_hash(struct index *index, struct memtx_index_entry entry)
{
	struct key_def *def = index->def->key_def;
	if (likely(!def->is_multikey && !def->for_func_index)) {
		assert(entry.key_data == HINT_NONE);
		return def->tuple_hash(entry.tuple, def);
	}
	assert(entry.key_data != HINT_NONE);
	if (def->for_func_index) {
		struct tuple *func_key = (struct tuple *)entry.key_data;
		const char *data = tuple_data(func_key);
		mp_decode_array(&data);
		return key_hash(data, def);
	}
	return tuple_hash_multikey(entry.tuple, def, (int)entry.key_data);
}

/** Hash calculatore for the key. */
static uint32_t
point_hole_storage_key_hash(struct point_hole_key *key)
{
	uint32_t tuple_hash = memtx_tx_index_entry_hash(key->index, key->entry);
	return point_hole_storage_combine_index_and_tuple_hash(key->index,
							       tuple_hash);
}

/** point_hole_item comparator. */
static int
point_hole_storage_equal(const struct point_hole_item *obj1,
			 const struct point_hole_item *obj2)
{
	if (obj1->index != obj2->index)
		return 1;
	struct key_def *key_def = obj1->index->def->key_def;
	uint32_t part_count = key_def->part_count;
	return key_compare(obj1->key, part_count, HINT_NONE,
			   obj2->key, part_count, HINT_NONE,
			   key_def) != 0;
}

/** point_hole_item comparator with key. */
static int
point_hole_storage_key_equal(const struct point_hole_key *key,
			     const struct point_hole_item *object)
{
	if (key->index != object->index)
		return 1;
	assert(key->index != NULL);
	assert(key->entry.tuple != NULL);
	struct key_def *def = key->index->def->key_def;
	/*
	 * Note that it's OK to always pass HINT_NONE for the key - hints
	 * won't be used then if the index is not functional.
	 */
	return tuple_compare_with_key(key->entry.tuple, key->entry.key_data,
				      object->key, def->part_count, HINT_NONE,
				      def);
}

/**
 * Hash table definition for hole read storage.
 * The key is constructed by unique index ID and search key.
 * Actually it stores pointers to point_hole_item structures.
 * If more than one point_hole_item is added to the hash table,
 * it is simply added to the headless list in existing point_hole_item.
 */

/** Node in mh_point_holes_t. */
struct mh_point_holes_node {
	/** Pointer to the item. */
	struct point_hole_item *item;
};

#define mh_name _point_holes
#define mh_key_t struct point_hole_key *
#define mh_node_t struct mh_point_holes_node
#define mh_arg_t int
#define mh_hash(a, arg) ((a)->item->hash)
#define mh_hash_key(a, arg) ( point_hole_storage_key_hash(a) )
#define mh_cmp(a, b, arg) point_hole_storage_equal((a)->item, (b)->item)
#define mh_cmp_key(a, b, arg) point_hole_storage_key_equal((a), (b)->item)
#define MH_SOURCE
#include "salad/mhash.h"

/** Key for search in story_link_storage. */
struct story_link_storage_key {
	/** Index entry whose `memtx_story_link` we are searching for. */
	struct memtx_index_entry entry;
	/** Dense id of the index. */
	uint32_t index_id;
};

/**
 * Hash a story-link lookup by tuple and index.
 *
 * Neither the key data nor the key contents are hashed: functional keys are
 * pointers and duplicate multikey positions may compare equal, and equal keys
 * of some field types are encoded differently (e.g. integer 1 and decimal 1
 * in a `number` field, or the same moment in different time zones), so equal
 * entries would get different hashes. Equality compares the keys after the
 * tuple and index hash match, so all entries of one tuple share a probe chain
 * and linking a tuple with N keys takes O(N^2) comparisons.
 */
static uint32_t
story_link_storage_key_hash(const struct story_link_storage_key *key)
{
	static_assert(sizeof(uintptr_t) > sizeof(uint32_t),
		      "The following code relies on it");
	uintptr_t u = (uintptr_t)key->entry.tuple;
	u ^= u >> 32;
	return key->index_id ^ u;
}

/** An element of story_link_storage. */
struct story_link_storage_item {
	/** Stored story link. */
	struct memtx_story_link *link;
	/** Index used to compare colliding logical entries. */
	struct index *index;
	/** Dense index identifier. */
	uint32_t index_id;
	/** Hash of the item. */
	uint32_t hash;
};

/** Compare two stored logical index entries. */
static int
story_link_storage_equal(const struct story_link_storage_item *obj1,
			 const struct story_link_storage_item *obj2)
{
	if (obj1->index_id != obj2->index_id ||
	    obj1->link->story->tuple != obj2->link->story->tuple)
		return 1;
	assert(obj1->link->key_data != HINT_NONE);
	assert(obj2->link->key_data != HINT_NONE);
	return tuple_compare(obj1->link->story->tuple, obj1->link->key_data,
			     obj2->link->story->tuple, obj2->link->key_data,
			     obj1->index->def->key_def);
}

/** Compare a lookup key with a stored logical index entry. */
static int
story_link_storage_key_equal(const struct story_link_storage_key *key,
			     const struct story_link_storage_item *object)
{
	if (key->index_id != object->index_id ||
	    key->entry.tuple != object->link->story->tuple)
		return 1;
	assert(key->entry.key_data != HINT_NONE);
	assert(object->link->key_data != HINT_NONE);
	return tuple_compare(key->entry.tuple, key->entry.key_data,
			     object->link->story->tuple, object->link->key_data,
			     object->index->def->key_def);
}

#define mh_name _story_link_storage
#define mh_key_t struct story_link_storage_key *
#define mh_node_t struct story_link_storage_item
#define mh_arg_t int
#define mh_hash(a, arg) ((a)->hash)
#define mh_hash_key(a, arg) story_link_storage_key_hash(a)
#define mh_cmp(a, b, arg) story_link_storage_equal((a), (b))
#define mh_cmp_key(a, b, arg) story_link_storage_key_equal((a), (b))
#define MH_SOURCE
#include "salad/mhash.h"

/**
 * Collect an allocation to memtx_tx_stats.
 */
static inline void
memtx_tx_stats_collect(struct memtx_tx_stats *stats, size_t size)
{
	stats->count++;
	stats->total += size;
}

/**
 * Discard an allocation collected by memtx_tx_stats.
 */
static inline void
memtx_tx_stats_discard(struct memtx_tx_stats *stats, size_t size)
{
	assert(stats->count > 0);
	assert(stats->total >= size);

	stats->count--;
	stats->total -= size;
}

/**
 * Collect allocation statistics.
 */
static inline void
memtx_tx_track_allocation(struct txn *txn, size_t size,
			  enum memtx_tx_alloc_type alloc_type)
{
	assert(alloc_type < MEMTX_TX_ALLOC_TYPE_MAX);
	txn->memtx_tx_alloc_stats[alloc_type] += size;
}

/**
 * Collect deallocation statistics.
 */
static inline void
memtx_tx_track_deallocation(struct txn *txn, size_t size,
			    enum memtx_tx_alloc_type alloc_type)
{
	assert(alloc_type < MEMTX_TX_ALLOC_TYPE_MAX);
	assert(txn->memtx_tx_alloc_stats[alloc_type] >= size);
	txn->memtx_tx_alloc_stats[alloc_type] -= size;
}

/**
 * A wrapper over mempool.
 * Use it instead of mempool to track allocations!
 */
struct memtx_tx_mempool {
	/**
	 * Wrapped mempool.
	 */
	struct mempool pool;
	/**
	 * Each allocation is accounted with this type.
	 */
	enum memtx_tx_alloc_type alloc_type;
};

static inline void
memtx_tx_mempool_create(struct memtx_tx_mempool *mempool, uint32_t objsize,
			enum memtx_tx_alloc_type alloc_type)
{
	mempool_create(&mempool->pool, cord_slab_cache(), objsize);
	mempool->alloc_type = alloc_type;
}

static inline void
memtx_tx_mempool_destroy(struct memtx_tx_mempool *mempool)
{
	mempool_destroy(&mempool->pool);
	mempool->alloc_type = MEMTX_TX_ALLOC_TYPE_MAX;
}

/**
 * Allocate an object on given @a mempool and account allocated size in
 * statistics of transaction @a txn.
 */
static void *
memtx_tx_xmempool_alloc(struct txn *txn, struct memtx_tx_mempool *mempool)
{
	void *allocation = xmempool_alloc(&mempool->pool);
	uint32_t size = mempool->pool.objsize;
	memtx_tx_track_allocation(txn, size, mempool->alloc_type);
	return allocation;
}

static void
memtx_tx_mempool_free(struct txn *txn, struct memtx_tx_mempool *mempool, void *ptr)
{
	uint32_t size = mempool->pool.objsize;
	memtx_tx_track_deallocation(txn, size, mempool->alloc_type);
	mempool_free(&mempool->pool, ptr);
}

/**
 * Choose memtx_tx_alloc_type for alloc_obj.
 */
static inline enum memtx_tx_alloc_type
memtx_tx_region_object_to_type(enum memtx_tx_alloc_object alloc_obj)
{
	enum memtx_tx_alloc_type alloc_type = MEMTX_TX_ALLOC_TYPE_MAX;
	switch (alloc_obj) {
	case MEMTX_TX_OBJECT_CONFLICT_TRACKER:
	case MEMTX_TX_OBJECT_READ_TRACKER:
	case MEMTX_TX_OBJECT_STMT_DEL_STORY_LINK:
	case MEMTX_TX_OBJECT_DISCARDED_HISTORY_TRACKER:
		alloc_type = MEMTX_TX_ALLOC_TRACKER;
		break;
	default:
		unreachable();
	};
	assert(alloc_type < MEMTX_TX_ALLOC_TYPE_MAX);
	return alloc_type;
}

/**
 * Alloc object on region. Pass object as enum memtx_tx_alloc_object.
 * Use this method to track txn's allocations!
 */
static inline void *
memtx_tx_xregion_alloc_object(struct txn *txn,
			      enum memtx_tx_alloc_object alloc_obj)
{
	size_t size = 0;
	void *alloc = NULL;
	enum memtx_tx_alloc_type alloc_type =
		memtx_tx_region_object_to_type(alloc_obj);
	switch (alloc_obj) {
	case MEMTX_TX_OBJECT_READ_TRACKER:
		alloc = xregion_alloc_object(&txn->region,
					     struct tx_read_tracker);
		size = sizeof(struct tx_read_tracker);
		break;
	case MEMTX_TX_OBJECT_STMT_DEL_STORY_LINK:
		alloc = xregion_alloc_object(&txn->region,
					     struct memtx_del_story_link);
		size = sizeof(struct memtx_del_story_link);
		break;
	case MEMTX_TX_OBJECT_DISCARDED_HISTORY_TRACKER:
		alloc = xregion_alloc_object(
			&txn->region,
			struct memtx_tx_discarded_history_tracker);
		size = sizeof(struct memtx_tx_discarded_history_tracker);
		break;
	default:
		unreachable();
	}
	assert(alloc_type < MEMTX_TX_ALLOC_TYPE_MAX);
	memtx_tx_track_allocation(txn, size, alloc_type);
	return alloc;
}

/**
 * Tx_region method for allocations of arbitrary size.
 * You must pass allocation type explicitly to categorize an allocation.
 * Use this method to track allocations!
 */
static inline void *
memtx_tx_xregion_alloc(struct txn *txn, size_t size,
		       enum memtx_tx_alloc_type alloc_type)
{
	void *allocation = xregion_alloc(&txn->region, size);
	if (allocation != NULL)
		memtx_tx_track_allocation(txn, size, alloc_type);
	return allocation;
}

/** String representation of enum memtx_tx_alloc_type. */
const char *memtx_tx_alloc_type_strs[MEMTX_TX_ALLOC_TYPE_MAX] = {
	"trackers",
	"conflicts",
};

/** String representation of enum memtx_tx_story_status. */
const char *memtx_tx_story_status_strs[MEMTX_TX_STORY_STATUS_MAX] = {
	"used",
	"read_view",
	"tracking",
};

struct tx_manager
{
	/**
	 * List of all transactions that are in a read view.
	 * New transactions are added to the tail of this list,
	 * so the list is ordered by rv_psn.
	 */
	struct rlist read_view_txs;
	/**
	 * Mempools for tx_story objects with different index count.
	 * We use bare mempool in memtx_tx because we cannot account story
	 * allocation to any particular txn.
	 */
	struct mempool memtx_tx_story_pool[BOX_INDEX_MAX];
	/**
	 * Mempool for tx_story_link objects.
	 * We use bare mempool in memtx_tx because we cannot account link entry
	 * allocation to any particular txn.
	 */
	struct mempool memtx_tx_story_link_pool;
	/** Hash table tuple -> memtx_story of that tuple. */
	struct mh_history_t *history;
	/**
	 * Hash table of lazily created multikey and functional story links for
	 * dirty tuples. Regular links are resolved directly from the story.
	 */
	struct mh_story_link_storage_t *story_link_storage;
	/** Mempool for point_hole_item objects. */
	struct memtx_tx_mempool point_hole_item_pool;
	/** Hash table that hold point selects with empty result. */
	struct mh_point_holes_t *point_holes;
	/** Mempool for inplace_gap_item objects. */
	struct memtx_tx_mempool inplace_gap_item_mempoool;
	/** Mempool for nearby_gap_item objects. */
	struct memtx_tx_mempool nearby_gap_item_mempoool;
	/** Mempool for count_gap_item objects. */
	struct memtx_tx_mempool count_gap_item_mempool;
	/** Mempool for full_scan_gap_item objects. */
	struct memtx_tx_mempool full_scan_gap_item_mempool;
	/** List of all memtx_story objects. */
	struct rlist all_stories;
	struct memtx_tx_stats story_stats[MEMTX_TX_STORY_STATUS_MAX];
	struct memtx_tx_stats retained_tuple_stats[MEMTX_TX_STORY_STATUS_MAX];
	/** Iterator that sequentially traverses all memtx_story objects. */
	struct rlist *traverse_all_stories;
	/** Accumulated number of GC steps that should be done. */
	size_t must_do_gc_steps;
};

enum {
	/**
	 * Number of iterations that is allowed for TX manager to do for
	 * searching and deleting no more used memtx_tx_stories per creation of
	 * a new story.
	 */
		TX_MANAGER_GC_STEPS_SIZE = 2,
};

/** That's a definition, see declaration for description. */
bool memtx_tx_manager_use_mvcc_engine = false;

/** The one and only instance of tx_manager. */
static struct tx_manager txm;

/** Find a story of a dirty tuple. */
static struct memtx_story *
memtx_tx_story_get(struct tuple *tuple);

/**
 * Return true if index entries need keyed story-link lookup storage.
 * Functional indexes need it even when they have one functional key.
 */
static inline bool
memtx_tx_index_uses_story_link_storage(struct index *index)
{
	return index->def->key_def->is_multikey ||
	       index->def->key_def->for_func_index;
}

/** Look up a story link by its complete logical index entry identity. */
static inline struct memtx_story_link *
memtx_tx_story_link_find(struct memtx_story *story, struct index *index,
			 hint_t key_data)
{
	if (!memtx_tx_index_uses_story_link_storage(index)) {
		if (rlist_empty(&story->link[index->dense_id].list))
			return NULL;
		assert(rlist_first(&story->link[index->dense_id].list) ==
		       rlist_last(&story->link[index->dense_id].list));
		struct memtx_story_link *link =
			rlist_first_entry(&story->link[index->dense_id].list,
					  struct memtx_story_link, link);
		assert(link->key_data == HINT_NONE);
		assert(!link->is_func);
		return link;
	}
	struct story_link_storage_key key = {
		.entry = {
			.tuple = story->tuple,
			.key_data = key_data,
		},
		.index_id = index->dense_id,
	};
	mh_int_t pos =
		mh_story_link_storage_find(txm.story_link_storage, &key,
					   /*arg=*/0);
	if (pos == mh_end(txm.story_link_storage))
		return NULL;
	return mh_story_link_storage_node(txm.story_link_storage, pos)->link;
}

/**
 * Return the comparison hint for a story link.
 *
 * Multikey and functional links retain their entry discriminator. Regular
 * indexes calculate comparison-only hints on demand.
 *
 * NB: must be called only for dirty tuples. Can call a Lua function
 *     from the index under the hood.
 */
static hint_t
memtx_tx_story_link_hint(struct memtx_story_link *link, struct index *index,
			 struct key_def *def)
{
	/* R-tree does not support tuple hint. */
	if (unlikely(index->def->type == RTREE))
		return HINT_NONE;
	if (unlikely(index->def->key_def->is_multikey ||
		     index->def->key_def->for_func_index))
		return link->key_data;
	return tuple_hint(link->story->tuple, def);
}

void
memtx_tx_statistics_collect(struct memtx_tx_statistics *stats)
{
	memset(stats, 0, sizeof(*stats));
	for (size_t i = 0; i < MEMTX_TX_STORY_STATUS_MAX; ++i) {
		stats->stories[i] = txm.story_stats[i];
		stats->retained_tuples[i] = txm.retained_tuple_stats[i];
	}
	if (rlist_empty(&txns)) {
		return;
	}
	struct txn *txn;
	size_t txn_count = 0;
	rlist_foreach_entry(txn, &txns, in_txns) {
		txn_count++;
		for (size_t i = 0; i < MEMTX_TX_ALLOC_TYPE_MAX; ++i) {
			size_t txn_stat = txn->memtx_tx_alloc_stats[i];
			stats->memtx_tx_total[i] += txn_stat;
			if (txn_stat > stats->memtx_tx_max[i])
				stats->memtx_tx_max[i] = txn_stat;
		}
		for (size_t i = 0; i < TX_ALLOC_TYPE_MAX; ++i) {
			size_t txn_stat = txn->alloc_stats[i];
			stats->tx_total[i] += txn_stat;
			if (txn_stat > stats->tx_max[i])
				stats->tx_max[i] = txn_stat;
		}
	}
	stats->txn_count = txn_count;
}

void
memtx_tx_register_txn(struct txn *tx)
{
	rlist_create(&tx->memtx_discarded_history_trackers);
	tx->memtx_tx_alloc_stats =
		xregion_alloc_array(&tx->region,
				    typeof(*tx->memtx_tx_alloc_stats),
				    MEMTX_TX_ALLOC_TYPE_MAX);
	memset(tx->memtx_tx_alloc_stats, 0,
	       sizeof(*tx->memtx_tx_alloc_stats) * MEMTX_TX_ALLOC_TYPE_MAX);
}

void
memtx_tx_acquire_ddl(struct txn *tx)
{
	tx->is_schema_changed = true;
	(void) txn_can_yield(tx, false);
}

/**
 * Clean and clear all read lists of @a txn.
 */
static void
memtx_tx_clear_txn_read_lists(struct txn *txn);

/**
 * Fix position of @a txn in global read view list to preserve the list to
 * be ordered by rv_psn. Can only move txn to the beginning of the list.
 * The function must be called when a transaction A sends itself to a read view
 * (perhaps a deeper read view in case when it's already in a read view) because
 * it has to skip a statement of another B, prepared transaction.
 * The transaction is always added to the tail of read view list, but in this
 * case there's no guarantee that psn of B is the greatest psn of all prepared
 * transactions, so we have to additionally and push A in the global read view
 * list, jumping over read views with greater rv_psn.
 */
static void
memtx_tx_adjust_position_in_read_view_list(struct txn *txn)
{
	if (txn->in_read_view_txs.prev == &txm.read_view_txs)
		return; /* No transaction before */
	struct txn *prev_txn = rlist_prev_entry(txn, in_read_view_txs);
	if (prev_txn->rv_psn <= txn->rv_psn)
		return; /* The order is already correct. */
	/* Remove from list for a while. */
	rlist_del(&txn->in_read_view_txs);
	while (prev_txn->in_read_view_txs.prev != &txm.read_view_txs) {
		struct txn *scan = rlist_prev_entry(prev_txn, in_read_view_txs);
		if (scan->rv_psn <= txn->rv_psn)
			break;
		prev_txn = scan;
	}
	/* Insert before prev_txn. */
	rlist_add_tail(&prev_txn->in_read_view_txs, &txn->in_read_view_txs);
}

void
memtx_tx_abort_with_conflict(struct txn *txn)
{
	if (txn->status == TXN_IN_READ_VIEW)
		rlist_del(&txn->in_read_view_txs);
}

void
memtx_tx_send_to_read_view(struct txn *txn, int64_t psn)
{
	assert((txn->status == TXN_IN_READ_VIEW) == (txn->rv_psn != 0));
	if (txn->status != TXN_IN_READ_VIEW) {
		txn->rv_psn = psn;
		rlist_add_tail(&txm.read_view_txs, &txn->in_read_view_txs);
	} else if (txn->rv_psn > psn) {
		/*
		 * Note that in every case for every key we may choose
		 * any read view psn between confirmed level and the
		 * oldest prepared transaction that changes that key.
		 * But we choose the latest level because it generally
		 * costs less, and if there are several breakers - we
		 * must sequentially decrease read view level.
		 */
		txn->rv_psn = psn;
	}
	memtx_tx_adjust_position_in_read_view_list(txn);
}

/**
 * Notify memory manager that a tuple referenced by @a story
 * was replaced from primary key and that is why @a story
 * is the only reason why the tuple cannot be deleted.
 */
static inline void
memtx_tx_story_track_retained_tuple(struct memtx_story *story)
{
	assert(!story->tuple_is_retained);
	assert(story->status < MEMTX_TX_STORY_STATUS_MAX);

	story->tuple_is_retained = true;
	struct memtx_tx_stats *stats = &txm.retained_tuple_stats[story->status];
	size_t tuplesize = tuple_size(story->tuple);
	memtx_tx_stats_collect(stats, tuplesize);
}

/**
 * Notify memory manager that a tuple referenced by @a story
 * was placed to primary key.
 */
static inline void
memtx_tx_story_untrack_retained_tuple(struct memtx_story *story)
{
	assert(story->tuple_is_retained);
	assert(story->status < MEMTX_TX_STORY_STATUS_MAX);

	story->tuple_is_retained = false;
	struct memtx_tx_stats *stats = &txm.retained_tuple_stats[story->status];
	size_t tuplesize = tuple_size(story->tuple);
	memtx_tx_stats_discard(stats, tuplesize);
}

/** Set status of story (see memtx_tx_story_status) */
static inline void
memtx_tx_story_set_status(struct memtx_story *story,
			  enum memtx_tx_story_status new_status)
{
	assert(story->status < MEMTX_TX_STORY_STATUS_MAX);
	enum memtx_tx_story_status old_status = story->status;
	if (old_status == new_status)
		return;
	story->status = new_status;
	struct memtx_tx_stats *old_story_stats = &txm.story_stats[old_status];
	struct memtx_tx_stats *new_story_stats = &txm.story_stats[new_status];
	memtx_tx_stats_discard(old_story_stats, story->size);
	memtx_tx_stats_collect(new_story_stats, story->size);
	if (story->tuple_is_retained) {
		size_t tuplesize = tuple_size(story->tuple);
		struct memtx_tx_stats *old =
			&txm.retained_tuple_stats[old_status];
		struct memtx_tx_stats *new =
			&txm.retained_tuple_stats[new_status];
		memtx_tx_stats_discard(old, tuplesize);
		memtx_tx_stats_collect(new, tuplesize);
	}
}

/**
 * Use this method to ref tuple that belongs to @a story
 * by primary index. Do not use bare tuple_ref!!!
 */
static inline void
memtx_tx_ref_to_primary(struct memtx_story *story)
{
	assert(story != NULL);
	tuple_ref(story->tuple);
	if (story->tuple_is_retained)
		memtx_tx_story_untrack_retained_tuple(story);
}

/**
 * Use this method to unref tuple that belongs to @a story
 * from primary index. Do not use bare tuple_unref!!!
 */
static inline void
memtx_tx_unref_from_primary(struct memtx_story *story)
{
	assert(story != NULL);
	tuple_unref(story->tuple);
	if (!story->tuple_is_retained)
		memtx_tx_story_track_retained_tuple(story);
}

/** Initialize a link of @a story to its entry, @a key_data in @a index. */
static inline void
memtx_tx_story_link_create(struct memtx_story_link *link,
			   struct memtx_story *story, struct index *index,
			   hint_t key_data)
{
	link->story = story;
	link->key_data = key_data;
	link->is_func = false;
	link->is_own_change = false;
	link->newer_link = NULL;
	link->older_link = NULL;
	rlist_create(&link->read_gaps);
	link->in_index = index;
	rlist_add(&story->link[index->dense_id].list, &link->link);
}

#ifndef NDEBUG
/**
 * Check that a functional index @a entry holds a key of the index format:
 * only such keys may be put into the index, see
 * memtx_tx_story_link_take_index_func_key().
 */
static inline bool
memtx_tx_index_entry_has_index_key(struct index *index,
				   struct memtx_index_entry entry)
{
	if (entry.tuple == NULL || !index->def->key_def->for_func_index)
		return true;
	struct tuple_format *index_format =
		((struct memtx_engine *)index->engine)->func_key_format;
	return tuple_format((struct tuple *)entry.key_data) == index_format;
}
#endif

/**
 * Create and register one owned story link.
 *
 * A functional key is referenced by the link. Existing links are returned
 * unchanged, so each story owns at most one link for a logical index entry.
 * Only non-excluded entries that have a physical index value may be linked.
 * Regular links are stored directly in story->link[index_id]. Multikey and
 * functional links are additionally indexed in story_link_storage by the full
 * entry identity because one story may have several entries in the same index.
 */
static struct memtx_story_link *
memtx_tx_story_add_link(struct memtx_story *story, struct index *index,
			hint_t key_data)
{
	struct key_def *key_def = index->def->key_def;
	struct tuple *tuple = story->tuple;
	int mk_idx;
	if (key_def->for_func_index) {
		assert(!key_def->is_multikey);
		assert(key_data != HINT_NONE);
		tuple = (struct tuple *)key_data;
		mk_idx = MULTIKEY_NONE;
	} else if (key_def->is_multikey) {
		assert(key_data != HINT_NONE);
		mk_idx = (int)key_data;
	} else {
		assert(key_data == HINT_NONE);
		mk_idx = MULTIKEY_NONE;
	}
	(void)tuple;
	(void)mk_idx;
	assert(!tuple_key_is_excluded(tuple, key_def, mk_idx));
	struct memtx_index_entry entry = {
		.tuple = story->tuple,
		.key_data = key_data,
	};
	struct memtx_story_link *existing =
		memtx_tx_story_link_find(story, index, entry.key_data);
	if (existing != NULL)
		return existing;
	struct memtx_story_link *link = &story->link[index->dense_id].first;
	if (link->story != NULL) {
		struct mempool *pool = &txm.memtx_tx_story_link_pool;
		link = xmempool_alloc(pool);
		txm.story_stats[story->status].total += pool->objsize;
		story->size += pool->objsize;
	}
	memtx_tx_story_link_create(link, story, index, key_data);
	if (key_def->for_func_index) {
		link->is_func = true;
		tuple_ref((struct tuple *)key_data);
	}
	if (!memtx_tx_index_uses_story_link_storage(index))
		return link;
	struct story_link_storage_key key = {
		.entry = {
			.tuple = link->story->tuple,
			.key_data = link->key_data,
		},
		.index_id = index->dense_id,
	};
	struct story_link_storage_item node = {
		.link = link,
		.index = index,
		.index_id = index->dense_id,
		.hash = story_link_storage_key_hash(&key),
	};
	struct story_link_storage_item replaced;
	struct story_link_storage_item *preplaced = &replaced;
	mh_story_link_storage_put(txm.story_link_storage, &node, &preplaced, 0);
	assert(preplaced == NULL);
	return link;
}

/**
 * Return a story link by its complete logical index entry identity.
 *
 * Clean stories may not have all links materialized. If the requested link is
 * absent, create exactly that link using the entry key data provided by the
 * caller.
 */
static struct memtx_story_link *
memtx_tx_story_link_get(struct index *index, struct memtx_index_entry entry)
{
	assert(entry.tuple != NULL);
	assert(tuple_has_flag(entry.tuple, TUPLE_IS_DIRTY));
	struct memtx_story *story = memtx_tx_story_get(entry.tuple);
	hint_t key_data = memtx_tx_index_uses_story_link_storage(index) ?
			  entry.key_data : HINT_NONE;
	return memtx_tx_story_add_link(story, index, key_data);
}

/**
 * Add all story links for an index by inspecting the tuple.
 *
 * This forces lazy links for full-link walks. Existing links are reused, so it
 * is safe to call before GC, full index rewrites, and index-wide scans. This
 * is required for multikey and functional indexes: a partial chain may have
 * been materialized by point reads or replace results, while old-only keys are
 * still physically present and must be visited before unlinking a story.
 * Excluded entries are skipped because they have no physical index value.
 */
static void
memtx_tx_story_add_index_links(struct memtx_story *story, struct index *index)
{
	struct tuple *tuple = story->tuple;
	struct index_def *index_def = index->def;
	struct key_def *key_def = index_def->key_def;
	if (key_def->is_multikey) {
		size_t mk_count =
			tuple_multikey_count(tuple, index_def->cmp_def);
		for (size_t i = 0; i < mk_count; ++i) {
			if (tuple_key_is_excluded(tuple, key_def, (int)i))
				continue;
			memtx_tx_story_add_link(story, index, i);
		}
	} else if (key_def->for_func_index) {
		/*
		 * A disabled functional index, whose function is detached,
		 * has no function to build the keys with and holds no
		 * entries.
		 */
		if (key_def->func_index_func == NULL)
			return;
		struct region *region = &fiber()->gc;
		size_t region_svp = region_used(region);
		struct key_list_iterator it;
		struct tuple *key;
		int rc = key_list_iterator_create(&it, tuple, index_def, false,
						  tuple_format_runtime);
		while (rc == 0 &&
		       (rc = key_list_iterator_next(&it, &key)) == 0 &&
		       key != NULL) {
			if (tuple_key_is_excluded(key, key_def, MULTIKEY_NONE))
				continue;
			memtx_tx_story_add_link(story, index, (hint_t)key);
		}
		if (rc != 0) {
			/*
			 * The function is deterministic and has already built
			 * the keys of this tuple on its insertion, but it is
			 * user code and can still fail here: raise an error or
			 * return a key of a wrong format. Story GC and the
			 * snapshot cleaner cannot propagate the failure, so
			 * panic here.
			 */
			diag_log();
			panic("failed to rebuild the keys of functional index "
			      "'%s' of space '%s'", index_def->name,
			      story->space->def->name);
		}
		region_truncate(region, region_svp);
	}
}

/**
 * Make the @a link of a functional index @a entry hold the key stored in the
 * index.
 *
 * A link created from the tuple rather than from an index entry (by story
 * garbage collection, the snapshot cleaner or the linking of a deleted story)
 * holds a key of its own, of the runtime format, which is freed as soon as it
 * is dereferenced, unlike the index keys, which are freed lazily while read
 * views exist. The index releases its key with a replaced entry, but the
 * key is needed again to put the entry back on rollback or garbage
 * collection, which must not allocate and thus must not fail: take it over
 * here, before the entry becomes an older version in its chain.
 */
static void
memtx_tx_story_link_take_index_func_key(struct memtx_story_link *link,
					struct memtx_index_entry entry)
{
	if (!link->is_func || link->key_data == entry.key_data)
		return;
	tuple_ref((struct tuple *)entry.key_data);
	tuple_unref((struct tuple *)link->key_data);
	link->key_data = entry.key_data;
}

/**
 * Add story links for a newly inserted tuple from the corresponding index
 * replace results. Multikey result streams have one step per new multikey
 * position, including excluded positions; null inserted records keep positions
 * aligned and do not create links. Functional inserted entries carry their
 * already calculated non-excluded keys.
 */
static void
memtx_tx_story_add_insert_links(struct memtx_story *story, struct space *space,
				struct rlist *results)
{
	for (uint32_t i = 0; i < space->index_count; i++) {
		struct index *index = space->index[i];
		struct key_def *key_def = index->def->key_def;
		if (key_def->is_multikey) {
			uint32_t count =
				tuple_multikey_count(story->tuple,
						     index->def->cmp_def);
			struct memtx_index_replace_result *result =
				rlist_first_entry(
					&results[i],
					struct memtx_index_replace_result,
					link);
			for (hint_t key_data = 0; key_data < count;
			     key_data++) {
				assert(!rlist_entry_is_head(result, &results[i],
							    link));
				if (result->inserted.tuple != NULL)
					memtx_tx_story_add_link(story, index,
								key_data);
				result = rlist_next_entry(result, link);
			}
			/* The replace has no old tuple with MVCC. */
			assert(rlist_entry_is_head(result, &results[i], link));
		} else if (key_def->for_func_index) {
			struct memtx_index_replace_result *result;
			rlist_foreach_entry(result, &results[i], link) {
				if (result->inserted.tuple == NULL)
					continue;
				hint_t key_data = result->inserted.key_data;
				struct memtx_story_link *link =
					memtx_tx_story_add_link(story, index,
								key_data);
				/*
				 * The link may have been created from the
				 * tuple while a function of an index yielded.
				 */
				memtx_tx_story_link_take_index_func_key(
					link, result->inserted);
			}
		}
	}
}

/**
 * Create a new story and link it with the @a tuple.
 * There are two known scenarios of using this function:
 * * The story is created for a clean tuple that is in space (and thus in
 *   space indexes) now. Multikey and functional links are created lazily from
 *   actual read/replaced entries or forced before full walks. Such a story is
 *   a top of degenerate chains that consist of this story only.
 * * The story is created for a new tuple that is to be inserted into space.
 *   Its multikey and functional links are added from the index replace
 *   results by memtx_tx_story_add_insert_links. Such a story will become the
 *   top of chains, and a special function memtx_tx_story_link_top must be
 *   called for that.
 * In any case this story is expected to be a top of chains, so materialized
 * links get in_index members set to appropriate values.
 */
static struct memtx_story *
memtx_tx_story_new(struct space *space, struct tuple *tuple)
{
	txm.must_do_gc_steps += TX_MANAGER_GC_STEPS_SIZE;
	assert(!tuple_has_flag(tuple, TUPLE_IS_DIRTY));
	uint32_t index_count = space->index_count;
	assert(index_count > 0 && index_count <= BOX_INDEX_MAX);
	struct mempool *pool = &txm.memtx_tx_story_pool[index_count - 1];
	struct memtx_story *story = (struct memtx_story *)xmempool_alloc(pool);
	story->tuple = tuple;
	story->space = space;

	struct mh_history_node put_story = {.story = story};
	struct mh_history_node replaced;
	struct mh_history_node *preplaced = &replaced;
	mh_history_put(txm.history, &put_story, &preplaced, 0);
	assert(preplaced == NULL);
	tuple_set_flag(tuple, TUPLE_IS_DIRTY);
	tuple_ref(tuple);
	story->status = MEMTX_TX_STORY_USED;
	struct memtx_tx_stats *stats = &txm.story_stats[story->status];
	story->size = pool->objsize;
	story->tuple_is_retained = false;
	story->index_count = index_count;
	story->add_stmt = NULL;
	story->add_psn = 0;
	story->del_stmt = NULL;
	story->del_psn = 0;
	rlist_create(&story->reader_list);
	memtx_tx_stats_collect(stats, story->size);
	rlist_add_tail(&txm.all_stories, &story->in_all_stories);
	rlist_add(&space->memtx_stories, &story->in_space_stories);
	for (uint32_t i = 0; i < index_count; i++) {
		rlist_create(&story->link[i].list);
		story->link[i].first.story = NULL;
		/* A regular index has one entry per tuple: link it now. */
		struct index *index = space->index[i];
		if (!memtx_tx_index_uses_story_link_storage(index) &&
		    !tuple_key_is_excluded(tuple, index->def->key_def,
					   MULTIKEY_NONE))
			memtx_tx_story_link_create(&story->link[i].first,
						   story, index, HINT_NONE);
	}
	return story;
}

/**
 * Deletes a story. Expects the story to be fully unlinked.
 */
static void
memtx_tx_story_delete(struct memtx_story *story)
{
	assert(story->add_stmt == NULL);
	assert(story->del_stmt == NULL);
	assert(rlist_empty(&story->reader_list));
	for (uint32_t i = 0; i < story->index_count; i++) {
		struct memtx_story_link *link;
		struct memtx_story_link *tmp;
		rlist_foreach_entry_safe(link, &story->link[i].list, link,
					 tmp) {
			assert(link->newer_link == NULL);
			assert(link->older_link == NULL);
			assert(rlist_empty(&link->read_gaps));
			if (link->is_func || link->key_data != HINT_NONE) {
				struct story_link_storage_key key = {
					.entry = {
						.tuple = story->tuple,
						.key_data = link->key_data,
					},
					.index_id = i,
				};
				mh_int_t pos = mh_story_link_storage_find(
					txm.story_link_storage, &key, 0);
				assert(pos != mh_end(txm.story_link_storage));
				mh_story_link_storage_del(
					txm.story_link_storage, pos, 0);
			}
			if (link->is_func)
				tuple_unref((struct tuple *)link->key_data);
			rlist_del_entry(link, link);
			if (link != &story->link[i].first)
				mempool_free(&txm.memtx_tx_story_link_pool,
					     link);
		}
	}

	memtx_tx_stats_discard(&txm.story_stats[story->status], story->size);
	if (story->tuple_is_retained)
		memtx_tx_story_untrack_retained_tuple(story);

	if (txm.traverse_all_stories == &story->in_all_stories)
		txm.traverse_all_stories = rlist_next(txm.traverse_all_stories);
	rlist_del(&story->in_all_stories);
	rlist_del(&story->in_space_stories);

	mh_int_t pos = mh_history_find(txm.history, story->tuple, 0);
	assert(pos != mh_end(txm.history));
	mh_history_del(txm.history, pos, 0);

	tuple_clear_flag(story->tuple, TUPLE_IS_DIRTY);
	tuple_unref(story->tuple);

	assert(story->index_count > 0);
	struct mempool *pool = &txm.memtx_tx_story_pool[story->index_count - 1];
	mempool_free(pool, story);
}

/**
 * Find a story of a @a tuple and validate its statement/PSN snapshot.
 */
static struct memtx_story *
memtx_tx_story_get(struct tuple *tuple)
{
	assert(tuple_has_flag(tuple, TUPLE_IS_DIRTY));
	mh_int_t pos = mh_history_find(txm.history, tuple, 0);
	assert(pos != mh_end(txm.history));
	struct memtx_story *story = mh_history_node(txm.history, pos)->story;
	if (story->add_stmt != NULL)
		assert(story->add_psn == story->add_stmt->txn->psn);
	if (story->del_stmt != NULL)
		assert(story->del_psn == story->del_stmt->txn->psn);
	return story;
}

/**
 * Link that @a story was added by @a stmt.
 */
static void
memtx_tx_story_link_added_by(struct memtx_story *story,
			     struct txn_stmt *stmt)
{
	assert(story->add_stmt == NULL);
	assert(stmt->add_story == NULL);
	story->add_stmt = stmt;
	stmt->add_story = story;
}

/**
 * Unlink that @a story from @a stmt which added it.
 * Effectively undo memtx_tx_story_link_added_by.
 */
static void
memtx_tx_story_unlink_added_by(struct memtx_story *story,
			       struct txn_stmt *stmt)
{
	assert(stmt->add_story == story);
	assert(story->add_stmt == stmt);
	stmt->add_story = NULL;
	story->add_stmt = NULL;
}

/**
 * Link that @a story was deleted by @a stmt.
 */
static void
memtx_tx_story_link_deleted_by(struct memtx_story *story,
			       struct txn_stmt *stmt)
{
	struct memtx_del_story_link *prev = stmt->del_stories;
	stmt->del_stories = memtx_tx_xregion_alloc_object(
				stmt->txn, MEMTX_TX_OBJECT_STMT_DEL_STORY_LINK);
	stmt->del_stories->story = story;
	stmt->del_stories->next = prev;
	stmt->del_stories->next_del_stmt = story->del_stmt;
	story->del_stmt = stmt;
}

/**
 * Find an entry deleting @a story in @a stmt->del_stories.
 *
 * @return NULL if no entry found.
 */
static struct memtx_del_story_link *
memtx_tx_stmt_del_story_find(struct txn_stmt *stmt, struct memtx_story *story)
{
	for (struct memtx_del_story_link *link = stmt->del_stories;
	     link != NULL; link = link->next) {
		if (link->story == story)
			return link;
	}
	return NULL;
}

/**
 * Unlink that @a story from @a stmt that deleted it.
 * Effectively undo memtx_tx_story_link_deleted_by.
 */
static void
memtx_tx_story_unlink_deleted_by(struct memtx_story *story,
				 struct txn_stmt *stmt)
{
	assert(memtx_tx_stmt_del_story_find(stmt, story) != NULL);

	/*
	 * Unlink the entry from del_stories->next_del_stmt:
	 * the story is not deleted by the statement anymore.
	 */
	struct txn_stmt **ptr = &story->del_stmt;
	struct memtx_del_story_link *link = memtx_tx_stmt_del_story_find(*ptr,
									 story);
	while (*ptr != stmt) {
		ptr = &link->next_del_stmt;
		link = memtx_tx_stmt_del_story_find(*ptr, story);
		assert(link != NULL);
	}
	*ptr = link->next_del_stmt;

	/*
	 * Unlink the entry from del_stories->next:
	 * the statement does not delete the story anymore.
	 */
	struct memtx_del_story_link **plink = &stmt->del_stories;
	while ((*plink)->story != story)
		plink = &(*plink)->next;
	assert(*plink == link); /* The one unlinked above. */
	*plink = (*plink)->next;

	/* The dropped del_stories entry will be freed with the stmt->txn. */
}

/**
 * Link a @a story with @a old_story in @a index (in both directions).
 * @a old_story is allowed to be NULL.
 */
static void
memtx_tx_story_link_old_link(struct memtx_story_link *link,
			     struct memtx_story_link *old_link)
{
	assert(link->older_link == NULL);
	if (old_link == NULL)
		return;
	assert(old_link->newer_link == NULL);
	link->older_link = old_link;
	old_link->newer_link = link;
}

/**
 * Unlink a @a story with @a old_story in @a index (in both directions).
 * Older story is allowed to be NULL.
 */
static void
memtx_tx_story_link_old_unlink(struct memtx_story_link *link,
			       struct memtx_story_link *old_link)
{
	assert(link->older_link == old_link);
	if (old_link == NULL)
		return;
	assert(old_link->newer_link == link);
	link->older_link = NULL;
	old_link->newer_link = NULL;
}

/**
 * Link a @a new_top with @a old_top in @a idx (in both directions), where
 * @a old_top was at the top of chain.
 * There are two different but close in implementation scenarios in which
 * this function should be used:
 * * @a is_new_tuple is true:
 *   @a new_top is a newly created story of a new tuple, that (by design) was
 *   just inserted into indexes. @a old_top is the story that was previously
 *   in the top of chain or NULL if the chain was empty.
 * * @a is_new_tuple is false:
 *   @a old_top was in the top of chain while @a new_top was a story next to it,
 *   and the chain must be reordered and @a new_top must become at the top of
 *   chain and @a old_top must be linked after it. This case also requires
 *   physical replacement in index - it will point to new_top->tuple.
 */
static void
memtx_tx_story_link_top(struct memtx_story_link *new_top,
			struct memtx_story_link *old_top,
			bool is_new_tuple)
{
	assert(old_top != NULL || is_new_tuple);
	if (is_new_tuple && old_top == NULL) {
		if (new_top->in_index->dense_id == 0)
			memtx_tx_ref_to_primary(new_top->story);
		return;
	}
	assert(old_top->in_index != NULL);
	assert(old_top->newer_link == NULL);
	struct index *index = old_top->in_index;
	if (is_new_tuple) {
		assert(new_top->newer_link == NULL);
		assert(new_top->older_link == NULL);
	} else {
		assert(new_top->newer_link == old_top);
		assert(old_top->older_link == new_top);
	}

	if (!is_new_tuple) {
		/* Make the change in index. */
		struct memtx_index_entry old_entry = {
			.tuple = old_top->story->tuple,
			.key_data = old_top->key_data,
		};
		struct memtx_index_entry new_entry = {
			.tuple = new_top->story->tuple,
			.key_data = new_top->key_data,
		};
		assert(memtx_tx_index_entry_has_index_key(index, new_entry));
		struct tuple *removed;
		if (memtx_index_replace_entry(index, old_entry, new_entry,
					      DUP_REPLACE, &removed) != 0) {
			diag_log();
			unreachable();
			panic("failed to rebind story in index");
		}
		assert(old_entry.tuple == removed);
	}

	/* Link the list. */
	if (is_new_tuple) {
		memtx_tx_story_link_old_link(new_top, old_top);
		/* in_index must be set in story_new. */
		assert(new_top->in_index == old_top->in_index);
		old_top->in_index = NULL;
	} else {
		struct memtx_story_link *older_link =
			new_top->older_link;
		memtx_tx_story_link_old_unlink(old_top, new_top);
		memtx_tx_story_link_old_unlink(new_top, older_link);
		memtx_tx_story_link_old_link(new_top, old_top);
		memtx_tx_story_link_old_link(old_top, older_link);
		new_top->in_index = old_top->in_index;
		old_top->in_index = NULL;
	}

	/*
	 * A space holds references to all his tuples.
	 * All tuples that are physically in the primary index are referenced.
	 * Thus we have to reference the tuple that was added to the primary
	 * index and dereference the tuple that was removed from it.
	 */
	if (index->dense_id == 0) {
		memtx_tx_ref_to_primary(new_top->story);
		memtx_tx_unref_from_primary(old_top->story);
	}

	/* Rebind gap records to the top of the list */
	rlist_splice(&new_top->read_gaps, &old_top->read_gaps);
}

/**
 * Change the order of stories in history chain.
 */
static void
memtx_tx_story_link_reorder(struct memtx_story_link *link,
			    struct memtx_story_link *old_link)
{
	assert(link->older_link == old_link);
	assert(old_link->newer_link == link);
	struct memtx_story_link *newer_link = link->newer_link;
	struct memtx_story_link *older_link = old_link->older_link;

	/*
	 * We have a list of stories, and we have to reorder it.
	 *           What we have                 What we want
	 *      [ index/newer_story ]        [ index/newer_story ]
	 *      [       story       ]        [     old_story     ]
	 *      [     old_story     ]        [       story       ]
	 *      [    older_story    ]        [    older_story    ]
	 */
	if (newer_link != NULL) {
		/* Simple relink in list. */
		memtx_tx_story_link_old_unlink(newer_link, link);
		memtx_tx_story_link_old_unlink(link, old_link);
		memtx_tx_story_link_old_unlink(old_link, older_link);

		memtx_tx_story_link_old_link(newer_link, old_link);
		memtx_tx_story_link_old_link(old_link, link);
		memtx_tx_story_link_old_link(link, older_link);
	} else {
		/*
		 * story was in the top of history chain. In terms of reorder,
		 * we have to make old_story the new top of chain. */
		memtx_tx_story_link_top(old_link, link, false);
	}
}

/**
 * Fully unlinks @a story - unlinks it from all story chains, unlinks
 * all transaction statements and deletes all associated trackers.
 */
static void
memtx_tx_story_full_unlink_on_space_delete(struct memtx_story *story)
{
	/* Unlink from all story chains. */
	for (uint32_t i = 0; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			if (link->newer_link == NULL) {
				assert(link->in_index == NULL);
				memtx_tx_story_link_old_unlink(
					link, link->older_link);
			} else {
				/* Just unlink from list */
				link->newer_link->older_link = link->older_link;
				if (link->older_link != NULL)
					link->older_link->newer_link =
						link->newer_link;
				link->older_link = NULL;
				link->newer_link = NULL;
			}
		}
	}

	/* Unlink all transaction statements. */
	if (story->add_stmt != NULL)
		memtx_tx_story_unlink_added_by(story, story->add_stmt);
	while (story->del_stmt != NULL)
		memtx_tx_story_unlink_deleted_by(story, story->del_stmt);
	/*
	 * Unlink and delete all gaps since they belong to the story that
	 * is going to be deleted.
	 */
	for (uint32_t i = 0; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			struct rlist *read_gaps = &link->read_gaps;
			while (!rlist_empty(&link->read_gaps)) {
				struct gap_item_base *item =
					rlist_first_entry(read_gaps,
							  struct gap_item_base,
							  in_read_gaps);
				memtx_tx_delete_gap(item);
			}
		}
	}
	/*
	 * Remove all read trackers since they point to the story that
	 * is going to be deleted.
	 */
	while (!rlist_empty(&story->reader_list)) {
		struct tx_read_tracker *tracker =
			rlist_first_entry(&story->reader_list,
					  struct tx_read_tracker,
					  in_reader_list);
		rlist_del(&tracker->in_reader_list);
		rlist_del(&tracker->in_read_set);
	}
}

/**
 * Find a top story in chain of @a story by index @a ind.
 */
static struct memtx_story_link *
memtx_tx_story_link_find_top(struct memtx_story_link *link)
{
	while (link->newer_link != NULL)
		link = link->newer_link;
	return link;
}

/**
 * Unlink one story link during story garbage collection.
 */
static void
memtx_tx_story_full_unlink_story_link_gc_step(struct memtx_story_link *link)
{
	if (link->newer_link == NULL) {
		/*
		 * We are at the top of the chain. That means
		 * that story->tuple is in index or the story is a
		 * rollbacked one. If the story actually deletes the
		 * tuple and is present in index, it must be deleted
		 * from index.
		 */
		assert(link->in_index != NULL);
		/*
		 * Invariant that the top of the history chain
		 * is always in the index: here we delete
		 * (sic: not replace) a tuple from the index,
		 * and  it must be the last story left in the
		 * history chain, otherwise `link->older_link`
		 * starts to be at the top of the history chain
		 * and is not present in index, which violates
		 * our invariant.
		 */
		assert(link->older_link == NULL);
		if (link->story->del_psn > 0 && link->in_index != NULL) {
			struct index *index = link->in_index;
			struct memtx_index_entry old_entry = {
				.tuple = link->story->tuple,
				.key_data = link->key_data,
			};
			struct tuple *removed;
			struct key_def *key_def = index->def->key_def;
			if (memtx_index_replace_entry(index, old_entry,
						      memtx_index_entry_null,
						      DUP_INSERT,
						      &removed) != 0) {
				diag_log();
				unreachable();
				panic("failed to rollback change");
			}
			bool is_mk_or_func =
				key_def->is_multikey || key_def->for_func_index;
			bool is_expected = old_entry.tuple == removed ||
					   (removed == NULL &&
					    is_mk_or_func);
			(void)key_def;
			(void)is_mk_or_func;
			(void)is_expected;
			assert(is_expected);
			link->in_index = NULL;
			/*
			 * All tuples in pk are referenced.
			 * Once removed it must be unreferenced.
			 */
			if (index->dense_id == 0)
				memtx_tx_unref_from_primary(link->story);
		}

		memtx_tx_story_link_old_unlink(link, link->older_link);
	} else {
		/* Just unlink from list */
		link->newer_link->older_link =
			link->older_link;
		if (link->older_link != NULL)
			link->older_link->newer_link = link->newer_link;
		link->older_link = NULL;
		link->newer_link = NULL;
	}
}

/**
 * Unlink @a story from all chains and remove corresponding tuple from
 * indexes if necessary: used in garbage collection step and preserves the top
 * of the history chain invariant (as opposed to
 * `memtx_tx_story_full_unlink_on_space_delete`).
 *
 * Note that it doesn't unlink transaction statements and trackers - they
 * are expected to be absent, otherwise garbage collector wouldn't unlink
 * the story.
 */
static void
memtx_tx_story_full_unlink_story_gc_step(struct memtx_story *story)
{
	for (uint32_t i = 0; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link)
			memtx_tx_story_full_unlink_story_link_gc_step(link);
	}
}

/**
 * Run one step of a crawler that traverses all stories and removes no more
 * used stories.
 */
void
memtx_tx_story_gc_step()
{
	if (txm.traverse_all_stories == &txm.all_stories) {
		/* We came to the head of the list. */
		txm.traverse_all_stories = txm.traverse_all_stories->next;
		return;
	}

	/*
	 * Lowest read view PSN.
	 * Default value is txn_next_psn because if it is not so some
	 * stories (stories produced by last txn at least) will be marked as
	 * potentially in read view even though there are no txns in read view.
	 */
	int64_t lowest_rv_psn = txn_next_psn;
	if (!rlist_empty(&txm.read_view_txs)) {
		struct txn *txn =
			rlist_first_entry(&txm.read_view_txs, struct txn,
					  in_read_view_txs);
		assert(txn->rv_psn != 0);
		lowest_rv_psn = txn->rv_psn;
	}

	struct memtx_story *story =
		rlist_entry(txm.traverse_all_stories, struct memtx_story,
			    in_all_stories);
	txm.traverse_all_stories = txm.traverse_all_stories->next;
	if (story->del_psn != 0 || story->del_stmt != NULL) {
		/*
		 * A deleted story may have only the links touched by reads or
		 * replacement overlap materialized. Force the rest before GC so
		 * value-delete removes old entries without touching a surviving
		 * newer entry with the same multikey or functional key.
		 */
		for (uint32_t i = 0; i < story->index_count; i++) {
			struct index *index = story->space->index[i];
			if (memtx_tx_index_uses_story_link_storage(index))
				memtx_tx_story_add_index_links(story, index);
		}
	}

	/**
	 * The order in which conditions are checked is important,
	 * see description of enum memtx_tx_story_status.
	 */
	if (story->add_stmt != NULL || story->del_stmt != NULL ||
	    !rlist_empty(&story->reader_list)) {
		memtx_tx_story_set_status(story, MEMTX_TX_STORY_USED);
		/* The story is used directly by some transactions. */
		return;
	}
	if (story->add_psn >= lowest_rv_psn ||
	    story->del_psn >= lowest_rv_psn) {
		memtx_tx_story_set_status(story, MEMTX_TX_STORY_READ_VIEW);
		/* The story can be used by a read view. */
		return;
	}
	for (uint32_t i = 0; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			if (link->newer_link == NULL) {
				assert(link->in_index != NULL);
				/*
				 * We would have to unlink this tuple (and
				 * perhaps delete it from index if
				 * story->del_psn > 0), but we cannot do this
				 * since after that `link->older_link` starts
				 * to be at the top of the history chain, and it
				 * is not present in index, which violates our
				 * invariant.
				 */
				if (link->older_link != NULL) {
					memtx_tx_story_set_status(
						story, MEMTX_TX_STORY_USED);
					return;
				}
			} else if (i > 0 &&
				   link->newer_link->story->add_stmt != NULL) {
				/*
				 * We need to retain the story since the newer
				 * story can get rolled back (this is maintained
				 * by delete statement list in case of primary
				 * index).
				 */
				memtx_tx_story_set_status(story,
							  MEMTX_TX_STORY_USED);
				return;
			}
			if (!rlist_empty(&link->read_gaps)) {
				memtx_tx_story_set_status(
					story, MEMTX_TX_STORY_TRACK_GAP);
				/* The story is used for gap tracking. */
				return;
			}
		}
	}

	/* Unlink and delete the story */
	memtx_tx_story_full_unlink_story_gc_step(story);
	memtx_tx_story_delete(story);
}

/**
 * Run several rounds of story garbage collection process.
 */
void
memtx_tx_story_gc()
{
	for (size_t i = 0; i < txm.must_do_gc_steps; i++)
		memtx_tx_story_gc_step();
	txm.must_do_gc_steps = 0;
}

/**
 * Check whether the beginning of a @a story (that is insertion of its tuple)
 * is visible for transaction @a txn.
 * @param is_prepared_ok - whether prepared, not confirmed change is acceptable.
 * @param is_own_change - return true if the change was made by @txn itself.
 * @return true if the story beginning is visible, false otherwise.
 */
static bool
memtx_tx_story_insert_is_visible(struct memtx_story *story, struct txn *txn,
				 bool is_prepared_ok, bool *is_own_change)
{
	*is_own_change = false;

	if (story->add_stmt != NULL && story->add_stmt->txn == txn) {
		/* Tuple is added by us (@txn). */
		*is_own_change = true;
		return true;
	}

	int64_t rv_psn = INT64_MAX;
	if (txn != NULL && txn->rv_psn != 0)
		rv_psn = txn->rv_psn;

	if (is_prepared_ok && story->add_psn != 0 && story->add_psn < rv_psn)
		return true; /* Tuple is added by another prepared TX. */

	if (story->add_psn != 0 && story->add_stmt == NULL &&
	    story->add_psn < rv_psn)
		return true; /* Tuple is added by committed TX. */

	if (story->add_psn == 0 && story->add_stmt == NULL)
		return true; /* Added long time ago. */

	return false;
}

/**
 * Check whether a @a story is deleted by a transaction @a txn.
 * @param is_own_change - return true if the change was made by @txn itself,
 * and this is guaranteed to always remain true (due to the presence of a
 * read tracker or some other conditions).
 * @return true if a story is deleted by a transaction, false otherwise.
 */
static bool
memtx_tx_story_is_deleted_by_txn(struct memtx_story *story, struct txn *txn,
				 bool *is_own_change)
{
	struct txn_stmt *dels = story->del_stmt;
	while (dels != NULL) {
		if (dels->txn == txn) {
			if (story->add_stmt != NULL &&
			    story->add_stmt->txn == txn) {
				*is_own_change = true;
				return true;
			}
			/*
			 * - DELETE or a REPLACE operation with on_replace
			 *   triggers tracks a read.
			 * - If a transaction @txn has left a read-tracker for
			 *   @story, it can act as if no other transaction can
			 *   delete or replace @story. Because if that happens,
			 *   @txn will be aborted. Therefore, as long as @txn is
			 *   not aborted, @story has definitely not been touched
			 *   by any other transaction.
			 * Thus, the presence of a statement stmt inside @txn
			 * such that one of stmt->del_stories->story == story
			 * combined with the presence of a read-tracker (@story,
			 * @txn), guarantees that either @txn will be aborted,
			 * or it will commit successfully, and in that case no
			 * other transaction will delete or replace @story.
			 */
			*is_own_change = false;
			struct tx_read_tracker *tracker;
			rlist_foreach_entry(tracker, &story->reader_list,
					    in_reader_list) {
				if (tracker->reader == txn) {
					*is_own_change = true;
					break;
				}
			}
			return true;
		}
		dels = memtx_tx_stmt_del_story_find(dels, story)->next_del_stmt;
	}
	*is_own_change = false;
	return false;
}

/**
 * Check whether the end of a @a story (that is deletion of its tuple) is
 * visible for transaction @a txn.
 * @param is_prepared_ok - whether prepared, not confirmed change is acceptable.
 * @param is_own_change - return true if the change was made by @txn itself.
 * @return true if the story end is visible, false otherwise.
 */
static bool
memtx_tx_story_delete_is_visible(struct memtx_story *story, struct txn *txn,
				 bool is_prepared_ok, bool *is_own_change)
{
	if (memtx_tx_story_is_deleted_by_txn(story, txn, is_own_change))
		return true;

	assert(!*is_own_change);

	int64_t rv_psn = INT64_MAX;
	if (txn != NULL && txn->rv_psn != 0)
		rv_psn = txn->rv_psn;

	if (is_prepared_ok && story->del_psn != 0 && story->del_psn < rv_psn)
		return true; /* Tuple is deleted by prepared TX. */

	if (story->del_psn != 0 && story->del_stmt == NULL &&
	    story->del_psn < rv_psn)
		return true; /* Tuple is deleted by committed TX. */

	return false;
}

/**
 * Scan a history starting with @a story in @a index for a @a visible_tuple.
 * If @a is_prepared_ok is true that prepared statements are visible for
 * that lookup, and not visible otherwise.
 *
 * `is_own_change` is set to true iff `visible_tuple` was modified (either
 * added or deleted) by `txn`.
 */
static void
memtx_tx_story_link_find_visible_entry(struct memtx_story_link *link,
				       struct txn *txn, bool is_prepared_ok,
				       struct memtx_index_entry *visible_entry,
				       bool *is_own_change)
{
	for (; link != NULL; link = link->older_link) {
		if (memtx_tx_story_delete_is_visible(link->story, txn,
						     is_prepared_ok,
						     is_own_change)) {
			*visible_entry = memtx_index_entry_null;
			return;
		}
		if (memtx_tx_story_insert_is_visible(link->story, txn,
						     is_prepared_ok,
						     is_own_change)) {
			visible_entry->tuple = link->story->tuple;
			visible_entry->key_data = link->key_data;
			return;
		}
	}
	*visible_entry = memtx_index_entry_null;
}

/** Find the visible tuple in a story-link chain. */
static void
memtx_tx_story_link_find_visible_tuple(struct memtx_story_link *link,
				       struct txn *txn, bool is_prepared_ok,
				       struct tuple **visible_tuple,
				       bool *is_own_change)
{
	struct memtx_index_entry entry;
	memtx_tx_story_link_find_visible_entry(link, txn, is_prepared_ok,
					       &entry, is_own_change);
	*visible_tuple = entry.tuple;
}

/**
 * Track the fact that transaction @a txn have read @a story in @a space.
 * This fact could lead this transaction to read view or conflict state.
 */
static void
memtx_tx_track_read_story(struct txn *txn, struct space *space,
			  struct memtx_story *story);

/**
 * Track that the @a story was read by @a txn and in index @a ind,
 * by no tuple was visible here. The @a story must be on top of chain.
 */
static void
memtx_tx_track_story_gap(struct txn *txn,
			 struct memtx_story_link *link);

/**
 * Deletes the point hole item. The deletion of the item from the point hole
 * storage is handled separately.
 */
static void
point_hole_item_delete(struct point_hole_item *object)
{
	rlist_del(&object->ring);
	rlist_del(&object->in_point_holes_list);
	index_unref(object->index);
	struct memtx_tx_mempool *pool = &txm.point_hole_item_pool;
	memtx_tx_mempool_free(object->txn, pool, object);
}

/**
 * Check for possible conflict relations during insertion of @a new tuple,
 * (with the corresponding @a story) into index @a ind. It is needed if and
 * only if that was real insertion - there was no replaced tuple in the index.
 * It's the moment where we can search for stored point hole trackers and find
 * conflict causes. If some transactions have been reading the key in the
 * index (and found nothing) - those transactions will be removed from
 * point hole tracker and will be rebind as normal reader of given tuple.
 */
static void
memtx_tx_handle_point_hole_write(struct memtx_story_link *link)
{
	assert(link->newer_link == NULL);
	struct index *index = link->in_index;
	struct mh_point_holes_t *ht = txm.point_holes;
	struct point_hole_key key;
	key.index = index;
	key.entry.tuple = link->story->tuple;
	key.entry.key_data = link->key_data;
	mh_int_t pos = mh_point_holes_find(ht, &key, 0);
	if (pos == mh_end(ht))
		return;
	struct point_hole_item *item = mh_point_holes_node(ht, pos)->item;
	/*
	 * Remove from the storage before deleting the element because
	 * it still can be used under the hood.
	 */
	mh_point_holes_del(ht, pos, 0);

	bool has_more_items;
	do {
		memtx_tx_track_story_gap(item->txn, link);

		struct point_hole_item *next_item =
			rlist_entry(item->ring.next,
				    struct point_hole_item, ring);
		has_more_items = next_item != item;
		point_hole_item_delete(item);
		item = next_item;
	} while (has_more_items);
}

static bool
memtx_tx_tuple_matches(struct key_def *def, struct tuple *tuple,
		       hint_t tuple_hint, enum iterator_type type,
		       const char *key, uint32_t part_count)
{
	if (key == NULL) {
		assert(part_count == 0);
		assert(type == ITER_LE || type == ITER_GE);

		/* An empty key matches to any tuple. */
		return true;
	}

	hint_t hint = key_hint(key, part_count, def);
	int cmp = tuple_compare_with_key(tuple, tuple_hint, key,
					 part_count, hint, def);

	bool equal_matches = type == ITER_EQ || type == ITER_REQ ||
			     type == ITER_LE || type == ITER_GE;
	bool less_matches = type == ITER_LT || type == ITER_LE;
	bool greater_matches = type == ITER_GT || type == ITER_GE;

	return (equal_matches && cmp == 0) ||
	       (greater_matches && cmp > 0) ||
	       (less_matches && cmp < 0);
}

/**
 * Check if @a tuple is positioned prior to @a until in @a index according
 * to the iterator @a type direction and the given @a cmp_def.
 */
static bool
memtx_tx_tuple_is_before(struct key_def *cmp_def, struct tuple *tuple,
			 hint_t tuple_hint, struct tuple *until,
			 hint_t until_hint, enum iterator_type type)
{
	int dir = iterator_direction(type);
	int until_cmp = tuple_compare(until, until_hint,
				      tuple, tuple_hint, cmp_def);
	return dir * until_cmp > 0;
}

/**
 * Check if @a tuple matches the given @a key and iterator @a type by the
 * given @a cmp_def and is positioned prior to @a until in index according
 * to the iterator @a type direction and the given @a cmp_def.
 *
 * The @a until parameter is optional (can be NULL).
 */
static bool
memtx_tx_tuple_matches_until(struct key_def *cmp_def, struct tuple *tuple,
			     hint_t tuple_hint, enum iterator_type type,
			     const char *key, uint32_t part_count,
			     struct tuple *until, hint_t until_hint)
{
	/* Check the border (if any) using the cmp_def. */
	if (until != NULL && !memtx_tx_tuple_is_before(cmp_def, tuple,
						       tuple_hint, until,
						       until_hint, type))
		return false;

	return memtx_tx_tuple_matches(cmp_def, tuple, tuple_hint, type, key,
				      part_count);
}

/**
 * Check for possible conflict relations with GAP_COUNT entries during insertion
 * or deletion of tuple (with the corresponding @a story) in index @a ind. It is
 * needed if and only if there was no replaced tuple in the index for insertion
 * or in case of a deletion. It's the moment where we can search for count gaps
 * and find conflict causes. If some transactions have counted tuples by the key
 * and iterator matching the tuple - those transactions will be bind as readers
 * of the tuple.
 */
static void
memtx_tx_handle_counted_write(struct space *space, struct index *index,
			      struct memtx_story_link *link)
{
	bool is_insert = link->story->del_stmt == NULL;

	assert(link->newer_link == NULL || !is_insert);

	struct gap_item_base *item_base, *tmp;
	rlist_foreach_entry_safe(item_base, &index->read_gaps,
				 in_read_gaps, tmp) {
		if (item_base->type != GAP_COUNT)
			continue;

		struct count_gap_item *item =
			(struct count_gap_item *)item_base;

		hint_t hint = memtx_tx_story_link_hint(link, index,
						       index->def->cmp_def);
		bool tuple_matches = memtx_tx_tuple_matches_until(
			index->def->cmp_def, link->story->tuple, hint,
			item->type, item->key, item->part_count, item->until,
			item->until_hint);

		/*
		 * Someone has counted tuples in the index by a key and iterator
		 * matching to the inserted or deleted tuple, it's a conflict.
		 */
		if (tuple_matches) {
			if (is_insert) {
				/*
				 * Record like the counted transaction had read
				 * by a key matching the tuple and got nothing
				 * there. Now this insertion is conflicting.
				 */
				memtx_tx_track_story_gap(item_base->txn,
							 link);
			} else {
				/*
				 * Record like the counted transaction had read
				 * the tuple. Now this deletion is conflicting.
				 */
				memtx_tx_track_read_story(item_base->txn,
							  space,
							  link->story);
			}
		}
	}
}

/**
 * Record in TX manager that a transaction @txn have read a @tuple in @space.
 *
 * NB: can trigger story garbage collection.
 */
static void
memtx_tx_track_read(struct txn *txn, struct space *space, struct tuple *tuple);

/**
 * Check that replaced tuples in space's indexes does not violate common
 * replace rules. See memtx_space_replace_all_keys comment.
 * @return 0 on success or -1 on fail.
 *
 * `is_own_change` is set to true iff `old_tuple` was modified (either
 * added or deleted) by `stmt`'s transaction.
 */
static int
check_dup(struct txn_stmt *stmt, struct rlist *results,
	  struct tuple **old_tuple, enum dup_replace_mode mode)
{
	struct space *space = stmt->space;
	struct txn *txn = stmt->txn;
	struct memtx_story *add_story = stmt->add_story;
	assert(add_story != NULL);
	struct tuple *new_tuple = add_story->tuple;

	struct tuple *visible_replaced;
	struct memtx_index_replace_result *primary_result =
		rlist_first_entry(&results[0],
				  struct memtx_index_replace_result,
				  link);
	struct tuple *primary_replaced = primary_result->replaced.tuple;
	struct memtx_story_link *pk_link =
		rlist_first_entry(&add_story->link[0].list,
				  struct memtx_story_link, link);
	if (primary_replaced == NULL ||
	    !tuple_has_flag(primary_replaced, TUPLE_IS_DIRTY)) {
		pk_link->is_own_change = false;
		visible_replaced = primary_replaced;
	} else {
		struct memtx_story_link *link =
			memtx_tx_story_link_get(space->index[0],
						primary_result->replaced);
		memtx_tx_story_link_find_visible_tuple(link, txn, true,
						       &visible_replaced,
						       &pk_link->is_own_change);
	}

	if (index_check_dup(space->index[0], *old_tuple, new_tuple,
			    visible_replaced, mode) != 0) {
		memtx_tx_track_read(txn, space, visible_replaced);
		return -1;
	}

	for (uint32_t i = 1; i < space->index_count; i++) {
		/*
		 * Check that visible tuple is NULL or the same as in the
		 * primary index, namely replaced[0].
		 */
		struct memtx_index_replace_result *result;
		rlist_foreach_entry(result, &results[i], link) {
			if (result->inserted.tuple == NULL)
				continue;
			struct memtx_story_link *link =
				memtx_tx_story_link_find(
					add_story, space->index[i],
					result->inserted.key_data);
			assert(link != NULL);
			struct tuple *secondary_replaced =
				result->replaced.tuple;
			if (secondary_replaced == NULL)
				continue; /* NULL is OK in any case. */
			struct tuple *visible;
			if (!tuple_has_flag(secondary_replaced,
					    TUPLE_IS_DIRTY)) {
				visible = secondary_replaced;
				link->is_own_change = false;
			} else {
				/*
				 * The replaced tuple is dirty. A chain of
				 * changes cannot lead to clean tuple, but in
				 * can lead to NULL, that's the only chance to
				 * be OK.
				 */
				struct memtx_story_link *secondary_link =
					memtx_tx_story_link_get(
						space->index[i],
						result->replaced);
				memtx_tx_story_link_find_visible_tuple(
					secondary_link, txn, true, &visible,
					&link->is_own_change);
			}

			if (index_check_dup(space->index[i], visible_replaced,
					    new_tuple, visible,
					    DUP_INSERT) != 0) {
				memtx_tx_track_read(txn, space, visible);
				return -1;
			}
		}
	}

	*old_tuple = visible_replaced;
	return 0;
}

static void
memtx_tx_track_story_gap(struct txn *txn,
			 struct memtx_story_link *link)
{
	assert(link->newer_link == NULL);
	assert(txn != NULL);
	bool unused;
	bool abort_on_rollback =
		!memtx_tx_story_is_deleted_by_txn(link->story, txn,
						  &unused);
	struct inplace_gap_item *item =
		memtx_tx_inplace_gap_item_new(txn, abort_on_rollback);
	rlist_add(&link->read_gaps, &item->base.in_read_gaps);
}

/**
 * Handle insertion to a new place in index. There can be readers which
 * have read from this gap and thus must be sent to read view or conflicted.
 */
static void
memtx_tx_handle_gap_write(struct memtx_story_link *link,
			  struct memtx_index_entry successor)
{
	assert(link->newer_link == NULL);
	struct tuple *tuple = link->story->tuple;
	struct index *index = link->in_index;
	struct gap_item_base *item_base, *tmp;
	rlist_foreach_entry_safe(item_base, &index->read_gaps,
				 in_read_gaps, tmp) {
		if (item_base->type != GAP_FULL_SCAN)
			continue;
		memtx_tx_track_story_gap(item_base->txn, link);
	}
	if (successor.tuple != NULL &&
	    !tuple_has_flag(successor.tuple, TUPLE_IS_DIRTY))
		return; /* no gap records */

	struct rlist *list = &index->read_gaps;
	if (successor.tuple != NULL) {
		assert(tuple_has_flag(successor.tuple, TUPLE_IS_DIRTY));
		struct memtx_story_link *succ_link =
			memtx_tx_story_link_get(index, successor);
		list = &succ_link->read_gaps;
		assert(list->next != NULL && list->prev != NULL);
	}
	rlist_foreach_entry_safe(item_base, list, in_read_gaps, tmp) {
		if (item_base->type != GAP_NEARBY)
			continue;
		struct nearby_gap_item *item =
			(struct nearby_gap_item *)item_base;
		int cmp = 0;
		if (item->key != NULL) {
			struct key_def *def = index->def->key_def;
			hint_t oh = key_hint(item->key, item->part_count, def);
			hint_t kh = memtx_tx_story_link_hint(link, index, def);
			cmp = tuple_compare_with_key(tuple, kh, item->key,
						     item->part_count, oh,
						     def);
		}
		int dir = iterator_direction(item->type);
		bool is_full_key = item->part_count ==
				   index->def->cmp_def->part_count;
		bool is_eq = item->type == ITER_EQ || item->type == ITER_REQ;
		bool is_e = item->type == ITER_LE || item->type == ITER_GE;
		bool need_split = item->key == NULL ||
				  (dir * cmp > 0 && !is_eq) ||
				  (!is_full_key && cmp == 0 && (is_e || is_eq));
		bool need_move = !need_split &&
				 ((dir < 0 && cmp > 0) ||
				  (cmp > 0 && item->type == ITER_EQ) ||
				  (cmp == 0 && ((dir < 0 && is_full_key) ||
						item->type == ITER_LT)));
		bool need_track = need_split ||
				  (is_full_key && cmp == 0 && is_e);
		if (need_track)
			memtx_tx_track_story_gap(item_base->txn, link);
		if (need_split) {
			/*
			 * The insertion divided the gap into two parts.
			 * Old tracker is left in one gap, let's copy tracker
			 * to another.
			 */
			struct nearby_gap_item *copy =
				memtx_tx_nearby_gap_item_new(item_base->txn,
							     item->type,
							     item->key,
							     item->part_count);

			rlist_add(&link->read_gaps,
				  &copy->base.in_read_gaps);
		} else if (need_move) {
			/* The tracker must be moved to the left gap. */
			rlist_del(&item->base.in_read_gaps);
			rlist_add(&link->read_gaps,
				  &item->base.in_read_gaps);
		} else {
			assert((dir > 0 && cmp < 0) ||
			       (cmp < 0 && item->type == ITER_REQ) ||
			       (cmp == 0 && ((dir > 0 && is_full_key) ||
					     item->type == ITER_GT)));
		}
	}
}

/**
 * Helper of memtx_tx_history_add_stmt, that sets @a result pointer to
 * @old_tuple and reference is if necessary.
 */
static void
memtx_tx_history_add_stmt_prepare_result(struct tuple *old_tuple,
					 struct tuple **result)
{
	*result = old_tuple;
	if (*result != NULL) {
		/*
		 * The result must be a referenced pointer. The caller must
		 * unreference it by itself.
		 */
		tuple_ref(*result);
	}
}

/**
 * Helper of @sa memtx_tx_history_add_stmt, does actual work in case when
 * new_tuple != NULL.
 * Just for understanding, that might be:
 * REPLACE, and old_tuple is NULL because it is unknown yet.
 * INSERT, and old_tuple is NULL because there's no such tuple.
 * UPDATE, and old_tuple is not NULL and is the updated tuple.
 *
 * The story of @a new_tuple is created before the index replacements, the
 * caller deletes it if they or late conflict resolution fail.
 */
static int
memtx_tx_history_add_insert_stmt(struct txn_stmt *stmt,
				 struct tuple *old_tuple,
				 struct tuple *new_tuple,
				 struct rlist *direct_results,
				 enum dup_replace_mode mode,
				 struct tuple **result)
{
	assert(new_tuple != NULL);
	struct space *space = stmt->space;

	/* Link add_story. */
	struct memtx_story *add_story = memtx_tx_story_get(new_tuple);
	memtx_tx_story_add_insert_links(add_story, space, direct_results);
	memtx_tx_story_link_added_by(add_story, stmt);

	/* Check overwritten tuple. */
	if (check_dup(stmt, direct_results, &old_tuple, mode) != 0) {
		memtx_tx_story_unlink_added_by(add_story, stmt);
		return -1;
	}

	/* Create next story in the primary index if necessary. */
	struct memtx_index_replace_result *pk_result =
		rlist_first_entry(&direct_results[0],
				  struct memtx_index_replace_result,
				  link);
	struct tuple *next_pk = pk_result->replaced.tuple;
	struct memtx_story *next_pk_story = NULL;
	if (next_pk != NULL && tuple_has_flag(next_pk, TUPLE_IS_DIRTY)) {
		next_pk_story = memtx_tx_story_get(next_pk);
	} else if (next_pk != NULL) {
		next_pk_story = memtx_tx_story_new(space, next_pk);
	}

	/* Collect conflicts or form chains. */
	for (uint32_t i = 0; i < space->index_count; i++) {
		struct memtx_index_replace_result *result;
		rlist_foreach_entry(result, &direct_results[i], link) {
			if (result->inserted.tuple == NULL)
				continue;
			struct tuple *next = result->replaced.tuple;
			struct memtx_story_link *link =
				memtx_tx_story_link_find(
					add_story, space->index[i],
					result->inserted.key_data);
			assert(link != NULL);
			if (next == NULL) {
				/* Collect conflicts. */
				memtx_tx_handle_gap_write(link,
							  result->successor);
				memtx_tx_handle_point_hole_write(link);
				struct index *index = space->index[i];
				memtx_tx_handle_counted_write(space, index,
							      link);
				memtx_tx_story_link_top(link, NULL, true);
			} else {
				/* Form chains. */
				struct memtx_story_link *next_link =
					next == next_pk ?
					memtx_tx_story_add_link(
						next_pk_story, space->index[i],
						result->replaced.key_data) :
					memtx_tx_story_link_get(
						space->index[i],
						result->replaced);
				memtx_tx_story_link_take_index_func_key(
					next_link, result->replaced);
				memtx_tx_story_link_top(link, next_link, true);
			}
		}
	}

	/*
	 * Now old_tuple points to a tuple that is actually replaced by this
	 * statement. Let's find its story and link with the statement.
	 */
	struct memtx_story *del_story = NULL;
	if (old_tuple != NULL) {
		/* Link story of old_tuple as deleted_by. */
		assert(tuple_has_flag(old_tuple, TUPLE_IS_DIRTY));
		if (old_tuple == next_pk)
			del_story = next_pk_story;
		else
			del_story = memtx_tx_story_get(old_tuple);
		memtx_tx_story_link_deleted_by(del_story, stmt);
		/*
		 * Multikey and functional entries of the old tuple that have
		 * no counterpart in the new tuple are deleted like the entries
		 * of a deleted tuple, let's see if anyone had counted them.
		 * Such an entry may be physically replaced by an entry of
		 * another in-progress transaction, it is still deleted by this
		 * statement from the point of view of the counting ones.
		 */
		for (uint32_t i = 0; i < space->index_count; i++) {
			struct index *index = space->index[i];
			if (!memtx_tx_index_uses_story_link_storage(index))
				continue;
			memtx_tx_story_add_index_links(del_story, index);
			struct memtx_story_link *link;
			rlist_foreach_entry(link, &del_story->link[i].list,
					    link) {
				/*
				 * The chains have just been formed above: the
				 * link of the new story for a retained key
				 * tops the chain of the old link, whatever
				 * versions of other transactions are in
				 * between. The old and the new tuple share
				 * the primary key, so the chain of a
				 * non-unique index is the same one too.
				 */
				if (memtx_tx_story_link_find_top(link)->story !=
				    add_story)
					memtx_tx_handle_counted_write(
						space, index, link);
			}
		}
	}

	/*
	 * In case of DUP_INSERT there must be no visible replaced tuple. It is
	 * correct by now (checked in check_dup), but we must prevent further
	 * insertion to this place, so we have to track gap.
	 * In case of replace we usually does not depend on presence of absence
	 * of old tuple, but if there is a trigger - it takes old_tuple (NULL or
	 * non-NULL) as a side effect, so we must track it to remain the same.
	 * Note that none of the above is needed the previous action in this
	 * point of in index is made by the same transaction. For example, if
	 * a transaction replaces, deletes and then inserts some key - no other
	 * transaction can interfere with insert: due to serialization the
	 * previous delete statement guarantees that the insert will not fail.
	 */
	struct memtx_story_link *pk_link =
		rlist_first_entry(&add_story->link[0].list,
				  struct memtx_story_link, link);
	if (!pk_link->is_own_change &&
	    (mode == DUP_INSERT ||
	     space_has_before_replace_triggers(stmt->space) ||
	     space_has_on_replace_triggers(stmt->space))) {
		assert(mode != DUP_INSERT || del_story == NULL);
		if (del_story == NULL)
			memtx_tx_track_story_gap(stmt->txn, pk_link);
		else
			memtx_tx_track_read_story(stmt->txn, space, del_story);
	}

	/* Finalize the result. */
	memtx_tx_history_add_stmt_prepare_result(old_tuple, result);
	return 0;
}

/**
 * Helper of @sa memtx_tx_history_add_stmt, does actual work in case when
 * new_tuple == NULL and old_tuple is deleted (and obviously not NULL).
 * Just for understanding, that's DELETE and DELETE_RANGE statements.
 */
static int
memtx_tx_history_add_delete_stmt(struct txn_stmt *stmt,
				 struct tuple *old_tuple,
				 struct tuple **result)
{
	/*
	 * Find deleted story and link it with the statement.
	 * The funny thing is that specific API of space->replace function
	 * requires old_tuple as an argument, which can only be acquired
	 * through mvcc clarification. That means that the story of old_tuple
	 * must have been already created and it already contains a read
	 * record by this transaction. That's why we expect old_tuple to
	 * be dirty and do not set read tracker as would be logically
	 * correct in this function, something like that:
	 * memtx_tx_track_read_story(stmt->txn, stmt->space, del_story)
	 */
	assert(tuple_has_flag(old_tuple, TUPLE_IS_DIRTY));
	struct memtx_story *del_story = memtx_tx_story_get(old_tuple);
	struct space *space = stmt->space;
	if (del_story->add_stmt != NULL)
		stmt->is_own_delete = del_story->add_stmt->txn == stmt->txn;
	memtx_tx_story_link_deleted_by(del_story, stmt);

	/*
	 * The tuple is deleted from the space, let's see if anyone had
	 * counted it in the indexes the tuple is contained in.
	 */
	for (uint32_t i = 0; i < del_story->index_count; i++)
		memtx_tx_story_add_index_links(del_story, space->index[i]);
	for (uint32_t i = 0; i < space->index_count; i++) {
		struct index *index = space->index[i];
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &del_story->link[i].list, link)
			memtx_tx_handle_counted_write(space, index, link);
	}

	/* Notify statistics. */
	if (!del_story->tuple_is_retained)
		memtx_tx_story_track_retained_tuple(del_story);

	/* Finalize the result. */
	memtx_tx_history_add_stmt_prepare_result(old_tuple, result);
	return 0;
}

int
memtx_tx_add_stmt(struct space *space, struct tuple *old_tuple,
		  struct tuple *new_tuple, enum dup_replace_mode mode,
		  struct tuple **result)
{
	/* Update the primary key */
	struct index *pk = index_find(space, 0);
	if (pk == NULL)
		return -1;
	assert(pk->def->opts.is_unique);

	/* Replace must be done in transaction, except ephemeral spaces. */
	assert(space->def->opts.is_ephemeral ||
	       (in_txn() != NULL && txn_current_stmt(in_txn()) != NULL));
	/*
	 * Don't use MVCC engine for ephemeral in any case.
	 * MVCC engine requires txn to be present as a storage for
	 * reads/writes/conflicts.
	 * Also, now there's no way to turn MVCC engine off: once MVCC engine
	 * starts to manage a space - direct access to it must be prohibited.
	 * Since modification of ephemeral spaces are allowed without txn,
	 * we must not use MVCC for those spaces even if txn is present now.
	 */
	bool use_mvcc = memtx_tx_manager_use_mvcc_engine &&
			!space->def->opts.is_ephemeral;
	if (use_mvcc && memtx_tx_check_invalidation_conflict(in_txn(), space) != 0)
		return -1;
	struct txn_stmt *stmt = use_mvcc ? txn_current_stmt(in_txn()) : NULL;
	if (use_mvcc && new_tuple == NULL) {
		/*
		 * With MVCC, we do not physically modify the indexes. Instead,
		 * we mark the tuple as deleted, track `old_tuple`, determine
		 * `result` tuple and return early.
		 */
		memtx_tx_history_add_delete_stmt(stmt, old_tuple, result);
		return 0;
	}

	/*
	 * Save the positional replace result of each index to track read and
	 * write sets in the transaction manager.
	 */
	static_assert(BOX_INDEX_MAX == 128,
		      "size of `direct_results` array on the stack");
	struct rlist direct_results[space->index_count];
	struct region *region = &fiber()->gc;
	size_t region_svp = region_used(region);

	/*
	 * Create story to make `new_tuple` dirty during replace.
	 */
	if (use_mvcc)
		memtx_tx_story_new(space, new_tuple);

	/*
	 * Update primary index.
	 * Without MVCC, we need to delete `old_tuple`, if any, from the index,
	 * and insert `new_tuple`, if any, respecting the conflict resolution
	 * `mode` for duplicates.
	 * With MVCC, we do not delete `old_tuple`, since it can be read by
	 * other transactions, and we also do not care whether a duplicate of
	 * `new_tuple` exists, since we keep the `directly_replaced` tuple and
	 * defer conflict resolution to `memtx_tx_add_insert_stmt`.
	 */
	uint32_t i = 0;
	if (memtx_index_replace(pk, use_mvcc ? NULL : old_tuple, new_tuple,
				use_mvcc ? DUP_REPLACE_OR_INSERT : mode,
				&direct_results[i]) != 0)
		goto rollback;
	struct memtx_index_replace_result *primary_result =
		rlist_first_entry(&direct_results[i],
				  struct memtx_index_replace_result, link);
	struct tuple *primary_replaced = primary_result->replaced.tuple;
	assert(primary_replaced != NULL || new_tuple != NULL);

	/*
	 * Update secondary indexes.
	 * Without MVCC, we need to delete the tuple that we replaced in the
	 * primary index, if any, from the index, and insert `new_tuple`, if
	 * any, failing if find a duplicate.
	 * With MVCC, we do not delete any tuple from the index, since it can be
	 * read by other transactions, and we also do not care whether a
	 * duplicate of `new_tuple` exists, since we save `directly_replaced`
	 * tuple and defer conflict resolution to `memtx_tx_add_insert_stmt`.
	 */
	for (i++; i < space->index_count; i++) {
		struct index *index = space->index[i];
		if (memtx_index_replace(index,
					use_mvcc ? NULL : primary_replaced,
					new_tuple,
					use_mvcc ? DUP_REPLACE_OR_INSERT
						: DUP_INSERT,
					&direct_results[i]) != 0)
			goto rollback;
	}

	if (use_mvcc) {
		/*
		 * With MVCC, we perform late conflict resolution, determine
		 * `result` tuple and track `old_tuple`, `new_tuple`,
		 * positional index replace results.
		 */
		if (memtx_tx_history_add_insert_stmt(stmt, old_tuple, new_tuple,
						     direct_results,
						     mode, result) != 0)
			goto rollback;
	} else {
		/*
		 * Without MVCC, we update the engine stats, reference
		 * `new_tuple` and set `result` tuples using the tuple that we
		 * replaced in the primary index.
		 */
		memtx_space_update_tuple_stat(space, primary_replaced,
					      new_tuple);
		if (new_tuple != NULL)
			tuple_ref(new_tuple);
		*result = primary_replaced;
	}
	for (; i > 0; i--)
		memtx_index_replace_results_cleanup(
			space->index[i - 1], &direct_results[i - 1]);
	region_truncate(region, region_svp);
	return 0;
rollback:
	/*
	 * Rollback index changes.
	 */
	for (; i > 0; i--)
		memtx_index_replace_rollback(space->index[i - 1],
					     &direct_results[i - 1]);
	region_truncate(region, region_svp);
	/*
	 * Delete story created for `new_tuple`.
	 */
	if (use_mvcc)
		memtx_tx_story_delete(memtx_tx_story_get(new_tuple));
	return -1;
}

/*
 * Abort with conflict all transactions that have read @a story.
 */
static void
memtx_tx_abort_story_readers(struct memtx_story *story)
{
	struct tx_read_tracker *tracker, *tmp;
	rlist_foreach_entry_safe(tracker, &story->reader_list,
				 in_reader_list, tmp)
		txn_abort_with_conflict(tracker->reader);
}

/**
 * After the last prepared story in a chain is modified (either when another
 * story becomes last or when the del_psn of the last story becomes 0), some
 * subsequent transactions may become duplicates. This function aborts all
 * in-progress transactions that would lead to duplicates.
 *
 * @param link - the link that became the last prepared/committed in the
 * chain.
 * @return a top story in chain of @a story by index @a ind.
 */
static struct memtx_story_link *
memtx_tx_handle_dups_in_secondary_index(struct memtx_story_link *link)
{
	if (link == NULL)
		return NULL;

	/* The last prepared/committed story in the chain. */
	assert(link->story->add_psn != 0 || link->story->add_stmt == NULL);
	assert(link->newer_link == NULL ||
	       (link->newer_link->story->add_psn == 0 &&
		link->newer_link->story->add_stmt != NULL));

	struct txn_stmt *stmt = link->story->add_stmt;

	/*
	 * Handle secondary cross-write conflict. This case is too
	 * complicated and deserves an explanation with example.
	 * Imagine a space with primary index (pk) by the first field
	 * and secondary index (sk) by the second field.
	 * Imagine then three in-progress transactions that executes
	 * replaces {1, 1, 1}, {2, 1, 2} and {1, 1, 3} correspondingly.
	 * What must happen when the first transaction commits?
	 * Both other transactions intersect the current in the sk.
	 * But the second transaction with {2, 1, 2} must be aborted
	 * (or sent to read view) because of conflict: it now introduces
	 * duplicate insertion to the sk.
	 * On the other hand the third transactions with {1, 1, 3} has
	 * a right to live since it tends to overwrite {1, 1, 1} in
	 * both pk and sk.
	 * To handle those conflicts in general we must scan chains
	 * towards the top and check insert statements.
	 */
	struct memtx_story_link *newer_link = link;
	while (newer_link->newer_link != NULL) {
		newer_link = newer_link->newer_link;
		struct txn_stmt *test_stmt = newer_link->story->add_stmt;
		/* Don't conflict own changes. */
		if (stmt != NULL && test_stmt->txn == stmt->txn)
			continue;
		assert(test_stmt->txn->psn == 0);
		/*
		 * Ignore case when other TX executes insert after
		 * precedence delete.
		 */
		if (newer_link->is_own_change &&
		    test_stmt->del_stories == NULL)
			continue;
		/*
		 * Ignore the case when other TX overwrites in both
		 * primary and secondary index.
		 */
		if (memtx_tx_stmt_del_story_find(test_stmt,
						 link->story) != NULL) {
			/* It's a replace, no range delete can add a story. */
			assert(test_stmt->del_stories != NULL &&
			       test_stmt->del_stories->next == NULL);
			continue;
		}
		txn_abort_with_conflict(test_stmt->txn);
	}

	return newer_link;
}

/**
 * Abort with conflict all transactions that have read the absence of the key
 * corresponding to the @top_story->link[@ind] chain.
 */
static void
memtx_tx_abort_gap_readers_on_rollback(struct memtx_story_link *top_link);

/**
 * A rollback helper that combines the abortion of duplicates in secondary
 * indexes and gap readers.
 *
 * @param story - the story that became the last prepared/committed in the
 * chain after a rollback.
 */
static void
memtx_tx_handle_dups_and_gaps_on_rollback(struct memtx_story *story)
{
	struct memtx_story_link *pk_link =
		rlist_first_entry(&story->link[0].list, struct memtx_story_link,
				  link);
	struct memtx_story_link *top_link =
		memtx_tx_story_link_find_top(pk_link);
	memtx_tx_abort_gap_readers_on_rollback(top_link);

	for (uint32_t i = 1; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			top_link =
				memtx_tx_handle_dups_in_secondary_index(link);
			/*
			 * If a transaction managed to read absence this story
			 * it must be aborted.
			 */
			memtx_tx_abort_gap_readers_on_rollback(top_link);
		}
	}
}

/*
 * Rollback addition of story by statement.
 */
static void
memtx_tx_history_rollback_added_story(struct txn_stmt *stmt)
{
	struct memtx_story *add_story = stmt->add_story;
	struct memtx_story *del_story = stmt->del_stories != NULL ?
					stmt->del_stories->story : NULL;
	/* If has add_story, should have no more than one del_story. */
	if (del_story != NULL)
		assert(stmt->del_stories->next == NULL);

	/*
	 * Sink the story to the end of chain and mark it as deleted long
	 * time ago (with some very low del_psn). After that the story will
	 * be invisible to any reader (that's what is needed) and still be
	 * able to store read set, if necessary.
	 */
	for (uint32_t i = 0; i < add_story->index_count; ++i) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &add_story->link[i].list, link) {
			struct memtx_story_link *old_link = link->older_link;
			while (old_link != NULL) {
				memtx_tx_story_link_reorder(link, old_link);
				old_link = link->older_link;
			}
		}
	}

	/*
	 * In case of rollback of prepared statement we need to rollback
	 * preparation actions and abort other transactions that managed
	 * to read this prepared state.
	 */
	if (stmt->txn->psn != 0) {
		/*
		 * During preparation of this statement there were two cases:
		 * * del_story != NULL: all in-progress transactions that were
		 *   to delete del_story were relinked to delete add_story.
		 * * del_story == NULL: all in-progress transactions that were
		 *   to delete same nothing were relinked to delete add_story.
		 * See memtx_tx_history_prepare_insert_stmt for details.
		 * Note that by design of rollback, all statements are rolled
		 * back in reverse order, and thus at this point there can be no
		 * statements of the same transaction that deletes add_story.
		 * So we must scan delete statements and relink them to delete
		 * del_story if it's not NULL or to delete nothing otherwise.
		 */
		while (add_story->del_stmt != NULL) {
			struct txn_stmt *test_stmt = add_story->del_stmt;
			assert(memtx_tx_stmt_del_story_find(test_stmt,
							    add_story) != NULL);
			assert(test_stmt->txn != stmt->txn);
			struct memtx_story *test_story = test_stmt->add_story;
			(void)test_story;
			bool is_own_change;
			if (test_story == NULL) {
				is_own_change = test_stmt->is_own_delete;
			} else {
				struct memtx_story_link *pk_link =
					rlist_first_entry(
						&test_story->link[0].list,
						struct memtx_story_link, link);
				is_own_change = pk_link->is_own_change;
			}
			assert(!is_own_change);
			(void)is_own_change;
			assert(test_stmt->txn->psn == 0);

			/* Unlink from add_story list. */
			memtx_tx_story_unlink_deleted_by(add_story, test_stmt);

			if (del_story != NULL) {
				/* Link to del_story's list. */
				memtx_tx_story_link_deleted_by(del_story,
							       test_stmt);
			}
		}

		/* Revert psn assignment. */
		add_story->add_psn = 0;

		if (del_story != NULL) {
			del_story->del_psn = 0;

			memtx_tx_handle_dups_and_gaps_on_rollback(del_story);
		}

		/*
		 * If a transaction managed to read this story it must
		 * be aborted.
		 */
		memtx_tx_abort_story_readers(add_story);
	}

	/* Unlink stories from the statement. */
	memtx_tx_story_unlink_added_by(add_story, stmt);
	if (del_story != NULL)
		memtx_tx_story_unlink_deleted_by(del_story, stmt);

	add_story->del_psn = MEMTX_TX_ROLLBACKED_PSN;
}

static void
memtx_tx_abort_gap_readers_on_rollback(struct memtx_story_link *top_link)
{
	/*
	 * We rely on the fact that all gap trackers are stored in the
	 * top story of history chain.
	 */
	assert(top_link->newer_link == NULL);

	struct gap_item_base *item_base, *tmp;
	rlist_foreach_entry_safe(item_base, &top_link->read_gaps, in_read_gaps,
				 tmp) {
		if (item_base->type != GAP_INPLACE)
			continue;
		struct inplace_gap_item *item =
			(struct inplace_gap_item *)item_base;
		if (!item->abort_on_rollback)
			continue;
		txn_abort_with_conflict(item_base->txn);
	}
}

/*
 * Rollback deletion of story by statement.
 */
static void
memtx_tx_history_rollback_deleted_story(struct txn_stmt *stmt,
					struct memtx_story *del_story)
{
	/*
	 * In case of rollback of prepared statement we need to rollback
	 * preparation actions and abort other transactions that managed
	 * to read this prepared state.
	 */
	if (stmt->txn->psn != 0) {
		/*
		 * During preparation of deletion we could unlink other
		 * transactions that want to overwrite this story. Now we have
		 * to restore the link. Replace-like statements can be found in
		 * the story chain of primary index. Unfortunately DELETE
		 * statements cannot be found since after unlink they are not
		 * present in chains. The good news is that by design all their
		 * transactions are surely conflicted because of read-write
		 * conflict and thus does not matter anymore.
		 */
		struct memtx_story_link *test_link;
		struct memtx_story_link *pk_link =
			rlist_first_entry(&del_story->link[0].list,
					  struct memtx_story_link,
					  link);
		for (test_link = pk_link->newer_link;
		     test_link != NULL;
		     test_link = test_link->newer_link) {
			struct txn_stmt *test_stmt = test_link->story->add_stmt;
			if (test_link->is_own_change)
				continue;
			assert(test_stmt->txn != stmt->txn);
			assert(test_stmt->del_stories == NULL);
			assert(test_stmt->txn->psn == 0);
			memtx_tx_story_link_deleted_by(del_story, test_stmt);
		}

		memtx_tx_handle_dups_and_gaps_on_rollback(del_story);

		/* Revert psn assignment. */
		del_story->del_psn = 0;
	}

	/* Unlink the story from the statement. */
	memtx_tx_story_unlink_deleted_by(del_story, stmt);
}

/*
 * Rollback all story deletions of a statement.
 */
static void
memtx_tx_history_rollback_deleted_stories(struct txn_stmt *stmt)
{
	for (struct memtx_del_story_link *link = stmt->del_stories;
	     link != NULL; link = link->next) {
		memtx_tx_history_rollback_deleted_story(stmt, link->story);
	}
}

/**
 * The helper rolls back a statements that is empty - has no stories
 * linked. It can happen due to several reasons:
 * 1. MVCC hasn't created stories for the stmt. It happens when space is
 *    ephemeral or when the statement has deleted nothing. In this case
 *    helper does nothing.
 * 2. MVCC created stories for the statement, but they were deleted due to
 *    DDL - here are 3 types of such transactions. First one is concurrent
 *    with DDL. We shouldn't roll them back because we have already handled
 *    them on DDL. Second one is DDL itself (`is_schema_changed` flag is set)
 *    since stories of all the DML operations that happened before DDL were
 *    deleted. We must roll its statements back because now the space contain
 *    all its tuples. Third type is transactions prepared before DDL. We've
 *    also removed their stories on DDL, so here we should roll them back
 *    without stories if they have failed to commit.
 */
static void
memtx_tx_history_rollback_empty_stmt(struct txn_stmt *stmt)
{
	struct memtx_stmt_rollback_info *undo =
		(typeof(undo))stmt->engine_savepoint;
	struct memtx_tuple_list *old_tuples = undo->old_tuples;
	struct tuple *new_tuple = undo->new_tuple;
	if (!stmt->txn->is_schema_changed && stmt->txn->psn == 0)
		return;
	if (stmt->space->def->opts.is_ephemeral ||
	    (old_tuples == NULL && new_tuple == NULL))
		return;
	struct tuple *old_tuple;
	for (size_t i = 0; i < stmt->space->index_count; i++) {
		/*
		 * It's either <= 1 in old_tuples or no new new_tuple
		 * (see a comment in the memtx_engine_rollback_statement).
		 */
		memtx_tuple_list_foreach_or_null(old_tuples, old_tuple, {
			if (memtx_index_replace(stmt->space->index[i],
						new_tuple, old_tuple,
						DUP_REPLACE_OR_INSERT,
						NULL) != 0) {
				panic("failed to rebind story in index on "
				      "rollback of statement without story");
			}
		});
	}
	/* We have no stories here so reference bare tuples instead. */
	memtx_tuple_list_foreach(old_tuples, old_tuple, {
		tuple_ref(old_tuple);
	});
	if (new_tuple != NULL)
		tuple_unref(new_tuple);
}

void
memtx_tx_history_rollback_stmt(struct txn_stmt *stmt)
{
	/* Consistency asserts. */
	if (stmt->add_story != NULL) {
		struct memtx_stmt_rollback_info *undo =
			(typeof(undo))stmt->engine_savepoint;
		assert(stmt->add_story->tuple == undo->new_tuple);
		assert(stmt->add_story->add_psn == stmt->txn->psn);
	}
	if (stmt->del_stories != NULL) {
		for (struct memtx_del_story_link *link = stmt->del_stories;
		     link != NULL; link = link->next) {
			assert(link->story->del_psn == stmt->txn->psn);
			/*
			 * There can be no more than one prepared statement
			 * deleting a story at any point in time.
			 */
			assert(stmt->txn->psn == 0 ||
			       link->next_del_stmt == NULL);
		}
	}

	/*
	 * Note that both add_story and del_stories can be NULL,
	 * see comment in memtx_tx_history_prepare_stmt.
	 */
	if (stmt->add_story != NULL)
		memtx_tx_history_rollback_added_story(stmt);
	else if (stmt->del_stories != NULL)
		memtx_tx_history_rollback_deleted_stories(stmt);
	else
		memtx_tx_history_rollback_empty_stmt(stmt);
	assert(stmt->add_story == NULL && stmt->del_stories == NULL);
}

/**
 * Abort or send to read view readers of @a story, except the transaction
 * @a writer that is actually deletes the story.
 */
static void
memtx_tx_handle_conflict_story_readers(struct memtx_story *story,
				       struct txn *writer)
{
	struct tx_read_tracker *tracker, *tmp;
	rlist_foreach_entry_safe(tracker, &story->reader_list,
				 in_reader_list, tmp) {
		if (tracker->reader == writer)
			continue;
		txn_send_to_read_view(tracker->reader, writer->psn);
	}
}

/**
 * Abort or send to read view readers of @a story, except the transaction
 * @a writer that is actually deletes the story.
 */
static void
memtx_tx_handle_conflict_gap_readers(struct memtx_story_link *top_link,
				     struct txn *writer)
{
	assert(top_link->newer_link == NULL);
	struct gap_item_base *item, *tmp;
	rlist_foreach_entry_safe(item, &top_link->read_gaps, in_read_gaps,
				 tmp) {
		if (item->txn == writer || item->type != GAP_INPLACE)
			continue;
		txn_send_to_read_view(item->txn, writer->psn);
	}
}

/**
 * Helper of memtx_tx_history_prepare_stmt. Do the job in case when
 * stmt->add_story != NULL, that is REPLACE, INSERT, UPDATE etc.
 */
static void
memtx_tx_history_prepare_insert_stmt(struct txn_stmt *stmt)
{
	struct memtx_story *story = stmt->add_story;
	assert(story != NULL);
	/**
	 * History of a key in an index can consist of several stories.
	 * The list of stories is started with a dirty tuple that is in index.
	 * The list begins with several (or zero) of stories that are added by
	 * in-progress transactions, then the list continues with several
	 * (or zero) of prepared stories, which are followed by several
	 * (or zero) of committed stories, followed by rollbacked stories.
	 * We have the following totally ordered set over tuple stories:
	 *
	 * —————————————————————————————————————————————————> serialization time
	 * |- - - - - - - -|— — — — — -|— — — — — |— — — — — — -|— — — — — — — -
	 * | Rolled back   | Committed | Prepared | In-progress | One dirty
	 * |               |           |          |             | story in index
	 * |- - - - - - - -|— — — — — -| — — — — —|— — — — — — -|— — — — — — — —
	 *
	 * If a statement becomes prepared, the story it adds must be 'sunk' to
	 * the level of prepared stories.
	 */
	for (uint32_t i = 0; i < story->index_count; ++i) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			struct memtx_story_link *old_link = link->older_link;
			while (old_link != NULL &&
			       old_link->story->add_psn == 0 &&
			       old_link->story->add_stmt != NULL) {
				memtx_tx_story_link_reorder(link, old_link);
				old_link = link->older_link;
			}
		}
	}

	struct memtx_story_link *pk_link =
		rlist_first_entry(&story->link[0].list, struct memtx_story_link,
				  link);
	/* Consistency asserts. */
	{
		assert(story->del_stmt == NULL ||
		       memtx_tx_stmt_del_story_find(
				story->del_stmt, story)->next_del_stmt == NULL);
		struct memtx_story_link *old_link = pk_link->older_link;
		if (stmt->del_stories == NULL)
			assert(old_link == NULL ||
			       old_link->story->del_psn != 0);
		else
			assert(stmt->del_stories->story == old_link->story &&
			       stmt->del_stories->next == NULL);
		(void)old_link;
	}

	/*
	 * Set newer (in-progress) statements in the primary chain to delete
	 * this story.
	 */
	struct memtx_story *del_story = stmt->del_stories != NULL ?
					stmt->del_stories->story : NULL;
	if (del_story == NULL) {
		/*
		 * This statement replaced nothing. That means that before
		 * this preparation there was no visible tuple in index, and
		 * now there is.
		 * There could be some in-progress transactions that think
		 * that the replaced nothing. They must be told that they
		 * replace this tuple now.
		 */
		struct memtx_story_link *test_link;
		for (test_link = pk_link->newer_link;
		     test_link != NULL;
		     test_link = test_link->newer_link) {
			struct txn_stmt *test_stmt = test_link->story->add_stmt;
			if (test_link->is_own_change)
				continue;
			assert(test_stmt->txn != stmt->txn);
			assert(test_stmt->del_stories == NULL);
			assert(test_stmt->txn->psn == 0);
			memtx_tx_story_link_deleted_by(story, test_stmt);
		}
	} else {
		/*
		 * This statement replaced older story. That means that before
		 * this preparation there was another visible tuple in this
		 * place of index.
		 * There could be some in-progress transactions that think
		 * they deleted or replaced that another tuple. They must be
		 * told that they replace this tuple now.
		 */
		struct txn_stmt **from = &del_story->del_stmt;
		while (*from != NULL) {
			struct txn_stmt *test_stmt = *from;
			assert(memtx_tx_stmt_del_story_find(test_stmt,
							    del_story) != NULL);
			if (test_stmt == stmt) {
				/* Leave this statement, go to the next. */
				struct memtx_del_story_link *link =
					memtx_tx_stmt_del_story_find(*from,
								     del_story);
				from = &link->next_del_stmt;
				continue;
			}
			assert(test_stmt->txn != stmt->txn);
			assert(test_stmt->txn->psn == 0);

			/* Unlink from old story list. */
			memtx_tx_story_unlink_deleted_by(del_story, test_stmt);

			/* Link to story's list. */
			memtx_tx_story_link_deleted_by(story, test_stmt);
		}
	}

	/* Handle main conflicts. */
	if (del_story != NULL) {
		/*
		 * The story del_story ends by now. Every TX that
		 * depend on it must go to read view or be aborted.
		 */
		memtx_tx_handle_conflict_story_readers(del_story, stmt->txn);
	} else {
		/*
		 * A tuple is inserted. Every TX that depends on absence of
		 * a tuple (in any index) must go to read view or be aborted.
		 * We check only primary index here, we will check all other
		 * indexes below.
		 */
		struct memtx_story_link *top_link =
			memtx_tx_story_link_find_top(pk_link);
		memtx_tx_handle_conflict_gap_readers(top_link, stmt->txn);
	}

	/* Finally set PSNs in stories to mark them add/delete as prepared. */
	stmt->add_story->add_psn = stmt->txn->psn;
	if (del_story != NULL)
		del_story->del_psn = stmt->txn->psn;

	for (uint32_t i = 1; i < story->index_count; i++) {
		struct memtx_story_link *link;
		rlist_foreach_entry(link, &story->link[i].list, link) {
			struct memtx_story_link *top_link =
				memtx_tx_handle_dups_in_secondary_index(link);
			/*
			 * We have already checked gap readers before for the
			 * case of insertion to the primary index.
			 * In any (replace or insert) case we must handle gap
			 * readers in the secondary indexes as well since in all
			 * kinds of statements can insert new value to secondary
			 * index.
			 * Note that newer_link is in top of chain due to
			 * previous manipulations.
			 */
			memtx_tx_handle_conflict_gap_readers(top_link,
							     stmt->txn);
		}
	}
}

/**
 * Prepare a single story deleted by the DELETE and DELETE_RANGE.
 */
static void
memtx_tx_history_prepare_deleted_story(struct txn_stmt *stmt,
				       struct memtx_story *del_story)
{
	assert(memtx_tx_stmt_del_story_find(stmt, del_story) != NULL);
	/*
	 * There can be other transactions that want to delete old_story.
	 * Since the story ends, all of them must be unlinked from the story.
	 */
	struct txn_stmt **from = &del_story->del_stmt;
	while (*from != NULL) {
		struct txn_stmt *test_stmt = *from;
		assert(memtx_tx_stmt_del_story_find(test_stmt,
						    del_story) != NULL);
		if (test_stmt == stmt) {
			/* Leave this statement, go to the next. */
			struct memtx_del_story_link *link =
				memtx_tx_stmt_del_story_find(*from, del_story);
			from = &link->next_del_stmt;
			continue;
		}
		assert(test_stmt->txn != stmt->txn);
		assert(test_stmt->txn->psn == 0);

		/* Unlink from old story list. */
		memtx_tx_story_unlink_deleted_by(del_story, test_stmt);
	}

	/*
	 * The story del_story ends by now. Every TX that
	 * depend on it must go to read view or be aborted.
	 */
	memtx_tx_handle_conflict_story_readers(del_story, stmt->txn);

	/* Finally set PSN in story to mark its deletion as prepared. */
	del_story->del_psn = stmt->txn->psn;
}

/**
 * Helper of memtx_tx_history_prepare_stmt. Do the job in case when
 * stmt->add_story == NULL, that is DELETE, DELETE_RANGE etc.
 */
static void
memtx_tx_history_prepare_delete_stmt(struct txn_stmt *stmt)
{
	assert(stmt->add_story == NULL);
	assert(stmt->del_stories != NULL);

	for (struct memtx_del_story_link *link = stmt->del_stories;
	     link != NULL; link = link->next) {
		memtx_tx_history_prepare_deleted_story(stmt, link->story);
	}
}

void
memtx_tx_history_prepare_stmt(struct txn_stmt *stmt)
{
	assert(stmt->txn->psn != 0);
	assert(stmt->space != NULL);
	if (stmt->space->def->opts.is_ephemeral)
		assert(stmt->add_story == NULL && stmt->del_stories == NULL);

	/*
	 * Note that both add_story and del_stories can be NULL in cases:
	 * * The space is is_ephemeral.
	 * * It's an initial recovery.
	 * * It's a deletion from space by key that was not found in the space.
	 * In all these cases nothing must be done in MVCC engine.
	 */
	if (stmt->add_story != NULL)
		memtx_tx_history_prepare_insert_stmt(stmt);
	else if (stmt->del_stories != NULL)
		memtx_tx_history_prepare_delete_stmt(stmt);

	memtx_tx_story_gc();
}

void
memtx_tx_prepare_finalize_slow(struct txn *txn)
{
	/* Just free all other lists - we don't need 'em anymore. */
	memtx_tx_clear_txn_read_lists(txn);
}

void
memtx_tx_history_commit_stmt(struct txn_stmt *stmt)
{
	if (stmt->add_story != NULL || stmt->del_stories != NULL) {
		struct memtx_space *space = (struct memtx_space *)stmt->space;
		space->last_committed_psn =
			MAX(space->last_committed_psn, stmt->txn->psn);
	}
	if (stmt->add_story != NULL) {
		assert(stmt->add_story->add_stmt == stmt);
		memtx_space_update_tuple_stat(stmt->space, NULL,
					      stmt->add_story->tuple);
		memtx_tx_story_unlink_added_by(stmt->add_story, stmt);
	}
	for (struct memtx_del_story_link *link = stmt->del_stories;
	     link != NULL; link = link->next) {
		assert(link->story->del_stmt == stmt);
		memtx_space_update_tuple_stat(stmt->space,
					      link->story->tuple, NULL);
		memtx_tx_story_unlink_deleted_by(link->story, stmt);
	}
	memtx_tx_story_gc();
}

/**
 * Helper of @sa memtx_tx_index_entry_clarify.
 * Do actual work. Return the link of the visible version of the chain
 * of @a top_link, or NULL if no version is visible.
 */
static struct memtx_story_link *
memtx_tx_story_link_clarify_impl(struct txn *txn, struct space *space,
				 struct memtx_story_link *top_link,
				 bool is_prepared_ok)
{
	struct memtx_story_link *link = top_link;
	bool own_change = false;
	struct memtx_story_link *result = NULL;

	while (true) {
		if (memtx_tx_story_delete_is_visible(link->story, txn,
						     is_prepared_ok,
						     &own_change)) {
			result = NULL;
			break;
		}
		if (link->story->del_psn != 0 &&
		    link->story->del_stmt != NULL && txn != NULL) {
			assert(link->story->del_psn ==
			       link->story->del_stmt->txn->psn);
			/*
			 * If we skip deletion of a tuple by prepared
			 * transaction then the transaction must be before
			 * prepared in serialization order.
			 * That can be a read view or conflict already.
			 */
			txn_send_to_read_view(txn,
					      link->story->del_stmt->txn->psn);
		}

		if (memtx_tx_story_insert_is_visible(link->story, txn,
						     is_prepared_ok,
						     &own_change)) {
			result = link;
			break;
		}
		if (link->story->add_psn != 0 &&
		    link->story->add_stmt != NULL && txn != NULL) {
			assert(link->story->add_psn ==
			       link->story->add_stmt->txn->psn);
			/*
			 * If we skip addition of a tuple by prepared
			 * transaction then the transaction must be before
			 * prepared in serialization order.
			 * That can be a read view or conflict already.
			 */
			txn_send_to_read_view(txn,
					      link->story->add_stmt->txn->psn);
		}

		if (link->older_link == NULL)
			break;
		link = link->older_link;
	}
	if (txn != NULL && !own_change) {
		/*
		 * If the result tuple exists (is visible) - it is visible in
		 * every index. But if we found a story of deleted tuple - we
		 * should record that only in the given index this transaction
		 * have found nothing by this key.
		 */
		if (result == NULL)
			memtx_tx_track_story_gap(txn, top_link);
		else
			memtx_tx_track_read_story(txn, space, link->story);
	}
	return result;
}

/**
 * Helper of @sa memtx_tx_index_entry_clarify.
 * Do actual work.
 */
static struct tuple *
memtx_tx_index_entry_clarify_impl(struct txn *txn, struct space *space,
				  struct index *index,
				  struct memtx_index_entry entry,
				  bool is_prepared_ok)
{
	struct memtx_story_link *link =
		memtx_tx_story_link_get(index, entry);
	struct memtx_story_link *visible =
		memtx_tx_story_link_clarify_impl(txn, space, link,
						 is_prepared_ok);
	return visible != NULL ? visible->story->tuple : NULL;
}

/**
 * Helper of @sa memtx_tx_index_entry_clarify.
 * Detect whether the transaction can see prepared, but unconfirmed commits.
 */
static bool
detect_whether_prepared_ok(struct txn *txn, struct space *space)
{
	if (space_is_system(space))
		return true;
	if (txn == NULL)
		return false;
	else if (txn->isolation == TXN_ISOLATION_READ_COMMITTED)
		return true;
	else if (txn->isolation == TXN_ISOLATION_READ_CONFIRMED ||
		 txn->isolation == TXN_ISOLATION_LINEARIZABLE)
		return false;
	assert(txn->isolation == TXN_ISOLATION_BEST_EFFORT);
	/*
	 * The best effort that we can make is to determine whether the
	 * transaction is read-only or not. For read only (including autocommit
	 * select, that is txn == NULL) we should see only confirmed changes,
	 * ignoring prepared. For read-write transaction we should see prepared
	 * changes in order to avoid conflicts.
	 */
	return !stailq_empty(&txn->stmts);
}

int
memtx_tx_check_invalidation_conflict_slow(struct txn *txn, struct space *space)
{
	/* Internal commit and rollback triggers also read system indexes. */
	if (txn != NULL && txn->status != TXN_INPROGRESS &&
	    txn->status != TXN_IN_READ_VIEW)
		return 0;
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	int64_t psn = memtx_space->discarded_committed_psn;
	struct memtx_tx_discarded_history_tracker *item;
	rlist_foreach_entry(item, &memtx_space->discarded_history_trackers,
			    in_space) {
		struct txn *writer = item->stmt->txn;
		if (item->stmt->space == NULL || writer == txn)
			continue;
		if (writer->psn == 0 || !detect_whether_prepared_ok(txn, space))
			goto conflict;
		psn = MAX(psn, writer->psn);
	}
	if (txn != NULL && txn->rv_psn != 0 && txn->rv_psn <= psn)
		goto conflict;
	return 0;
conflict:
	if (txn != NULL)
		txn_abort_with_conflict(txn);
	diag_set(ClientError, ER_TRANSACTION_CONFLICT);
	return -1;
}

void
memtx_tx_track_discarded_history(struct space *space, struct txn_stmt *stmt)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct txn *txn = stmt->txn;
	struct memtx_tx_discarded_history_tracker *item;
	rlist_foreach_entry(item, &txn->memtx_discarded_history_trackers,
			    in_txn) {
		if (item->space == memtx_space && item->stmt == stmt)
			return;
	}
	item = memtx_tx_xregion_alloc_object(
		txn, MEMTX_TX_OBJECT_DISCARDED_HISTORY_TRACKER);
	item->stmt = stmt;
	item->space = memtx_space;
	rlist_add_entry(&txn->memtx_discarded_history_trackers, item, in_txn);
	rlist_add_entry(&memtx_space->discarded_history_trackers, item,
			in_space);
}

void
memtx_tx_unlink_discarded_history(struct space *space)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct memtx_tx_discarded_history_tracker *item, *tmp;
	rlist_foreach_entry_safe(item, &memtx_space->discarded_history_trackers,
				 in_space, tmp) {
		rlist_del(&item->in_space);
		item->space = NULL;
	}
}

void
memtx_tx_complete_discarded_history(struct txn *txn)
{
	struct memtx_tx_discarded_history_tracker *item;
	rlist_foreach_entry(item, &txn->memtx_discarded_history_trackers,
			    in_txn) {
		struct memtx_space *space = item->space;
		if (space == NULL)
			continue;
		if (txn->status == TXN_COMMITTED && item->stmt->space != NULL)
			space->discarded_committed_psn =
				MAX(space->discarded_committed_psn, txn->psn);
		rlist_del(&item->in_space);
	}
	rlist_create(&txn->memtx_discarded_history_trackers);
}

/**
 * Helper of @sa memtx_tx_index_entry_clarify.
 * Detect is_prepared_ok flag and pass the job to
 * `memtx_tx_index_entry_clarify_impl`.
 */
int
memtx_tx_index_entry_clarify_slow(struct txn *txn, struct space *space,
				  struct index *index,
				  struct memtx_index_entry entry,
				  bool force_read_prepared,
				  struct tuple **result)
{
	if (entry.tuple == NULL) {
		*result = NULL;
	} else if (!tuple_has_flag(entry.tuple, TUPLE_IS_DIRTY)) {
		memtx_tx_track_read(txn, space, entry.tuple);
		*result = entry.tuple;
	} else {
		bool is_prepared_ok = force_read_prepared ||
			detect_whether_prepared_ok(txn, space);
		*result = memtx_tx_index_entry_clarify_impl(txn, space,
							    index, entry,
							    is_prepared_ok);
	}
	/* Clarification can move the transaction to an older read view. */
	return memtx_tx_check_invalidation_conflict(txn, space);
}

/**
 * Run @a code on stories of tuples actually existing in @a index of @a space.
 * Excluded entries are not actually inserted into indexes and therefore have
 * no story links to visit.
 */
#define memtx_tx_foreach_in_index_tuple_story_link(space, index, link, code)   \
do {									       \
	struct memtx_story *story;					       \
	rlist_foreach_entry(story, &((space)->memtx_stories),		       \
			    in_space_stories) {				       \
		assert((index)->dense_id < story->index_count);		       \
		memtx_tx_story_add_index_links(story, (index));		       \
		rlist_foreach_entry(link,                                      \
				    &story->link[(index)->dense_id].list,      \
				    link) {                                    \
			if ((link)->in_index == NULL) {			       \
				assert((link)->newer_link != NULL);	       \
				continue;				       \
			}						       \
			assert((link)->newer_link == NULL);		       \
			code;						       \
		}							       \
	}								       \
} while (0)

int
memtx_tx_index_invisible_count_matching_until_slow(
	struct txn *txn, struct space *space, struct index *index,
	enum iterator_type type, const char *key, uint32_t part_count,
	struct tuple *until, hint_t until_hint, uint32_t *result)
{
	if (memtx_tx_check_invalidation_conflict(txn, space) != 0)
		return -1;
	struct key_def *cmp_def = index->def->cmp_def;

	/*
	 * The border is only valid if it's located at or after the first
	 * tuple in the index according to the iterator direction and key.
	 */
	assert(until == NULL ||
	       memtx_tx_tuple_matches(cmp_def, until, until_hint,
				      type == ITER_EQ ? ITER_GE :
				      type == ITER_REQ ? ITER_LE :
				      type, key, part_count));

	uint32_t res = 0;
	struct memtx_story_link *link;
	memtx_tx_foreach_in_index_tuple_story_link(space, index, link, {
		hint_t hint = memtx_tx_story_link_hint(link, index, cmp_def);
		/* All tuples in the story chain share the same key. */
		if (!memtx_tx_tuple_matches_until(cmp_def, story->tuple, hint,
						  type, key, part_count,
						  until, until_hint))
			continue;

		struct tuple *visible = NULL;
		bool is_prepared_ok = detect_whether_prepared_ok(txn, space);
		bool unused;
		memtx_tx_story_link_find_visible_tuple(link, txn,
						       is_prepared_ok, &visible,
						       &unused);
		if (visible == NULL)
			res++;
	});
	*result = res;
	return 0;
}

/**
 * Detect whether @a entry from @a index of @a space is visible to @a txn.
 */
bool
memtx_tx_index_entry_is_visible_slow(struct txn *txn, struct space *space,
				     struct index *index,
				     struct memtx_index_entry entry)
{
	if (!tuple_has_flag(entry.tuple, TUPLE_IS_DIRTY))
		return true;

	struct memtx_story_link *link =
		memtx_tx_story_link_get(index, entry);

	struct tuple *visible = NULL;
	bool is_prepared_ok = detect_whether_prepared_ok(txn, space);
	bool unused;
	memtx_tx_story_link_find_visible_tuple(link, txn, is_prepared_ok,
					       &visible, &unused);
	return visible != NULL;
}

static void
memtx_tx_delete_gap(struct gap_item_base *item)
{
	rlist_del(&item->in_gap_list);
	rlist_del(&item->in_read_gaps);
	struct memtx_tx_mempool *pool;
	switch (item->type) {
	case GAP_INPLACE:
		pool = &txm.inplace_gap_item_mempoool;
		break;
	case GAP_NEARBY:
		pool = &txm.nearby_gap_item_mempoool;
		break;
	case GAP_COUNT: {
		pool = &txm.count_gap_item_mempool;
		struct count_gap_item *count_item =
			(struct count_gap_item *)item;
		if (count_item->until_hint_is_func_key)
			tuple_unref((struct tuple *)count_item->until_hint);
		if (count_item->until != NULL)
			tuple_unref(count_item->until);
		break;
	}
	case GAP_FULL_SCAN:
		pool = &txm.full_scan_gap_item_mempool;
		break;
	default:
		unreachable();
	}
	memtx_tx_mempool_free(item->txn, pool, item);
}

/**
 * Abort all concurrent readers of the old schema of the space.
 * Note that only active transaction can have trackers since when a transaction
 * is rolled back or prepared all its trackers are deleted.
 */
static void
memtx_tx_abort_space_schema_readers(struct space *space, struct txn *ddl_owner)
{
	/* Abort all story and gap-with-sucessor readers. */
	struct memtx_story *story;
	rlist_foreach_entry(story, &space->memtx_stories, in_space_stories) {
		struct tx_read_tracker *tracker, *tmp;
		rlist_foreach_entry_safe(tracker, &story->reader_list,
					 in_reader_list, tmp) {
			if (tracker->reader != ddl_owner)
				txn_abort_with_conflict(tracker->reader);
		}

		for (uint32_t i = 0; i < story->index_count; i++) {
			struct memtx_story_link *link;
			rlist_foreach_entry(link, &story->link[i].list, link) {
				if (link->newer_link != NULL)
					continue;
				struct gap_item_base *item, *tmp;
				rlist_foreach_entry_safe(item, &link->read_gaps,
							 in_read_gaps, tmp) {
					if (item->txn != ddl_owner)
						txn_abort_with_conflict(
							item->txn);
				}
			}
		}
	}

	/* Abort all gap-without-successor readers. */
	for (uint32_t i = 0; i < space->index_count; i++) {
		struct index *index = space->index[i];
		struct gap_item_base *item, *tmp;
		rlist_foreach_entry_safe(item, &index->read_gaps,
					 in_read_gaps, tmp) {
			if (item->txn != ddl_owner)
				txn_abort_with_conflict(item->txn);
		}
	}

	/*
	 * Iterate over all transactions in order to:
	 * 1. Abort all writers.
	 * 2. Abort all point hole readers.
	 */
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns) {
		if (txn->status != TXN_INPROGRESS &&
		    txn->status != TXN_IN_READ_VIEW)
			continue;
		if (txn == ddl_owner)
			continue;
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &txn->stmts, next) {
			if (stmt->space == space) {
				txn_abort_with_conflict(txn);
				break;
			}
		}
		struct point_hole_item *hole_item;
		rlist_foreach_entry(hole_item, &txn->point_holes_list,
				    in_point_holes_list) {
			if (space->def->id == hole_item->index->def->space_id) {
				txn_abort_with_conflict(txn);
				break;
			}
		}
	}
}

void
memtx_tx_invalidate_space(struct space *space, struct txn *ddl_owner)
{
	/*
	 * Before space invalidation, we should abort all concurrent readers of
	 * the old schema since we are going to delete primitives that are
	 * needed to provide them with transactional isolation.
	 */
	memtx_tx_abort_space_schema_readers(space, ddl_owner);

	struct memtx_story *story;
	/*
	 * Phase one: fill the indexes with actual tuples. Here we insert
	 * all tuples visible to `ddl_owner`.
	 */
	rlist_foreach_entry(story, &space->memtx_stories, in_space_stories) {
		assert(story->index_count == space->index_count);

		for (uint32_t i = 0; i < story->index_count; i++) {
			memtx_tx_story_add_index_links(story, space->index[i]);
			struct memtx_story_link *link;
			rlist_foreach_entry(link, &story->link[i].list, link) {
				struct index *index = link->in_index;
				if (index == NULL)
					continue;

				/* Mark as not in index. */
				link->in_index = NULL;

				struct memtx_index_entry new_entry;
				bool unused;
				memtx_tx_story_link_find_visible_entry(
					link, ddl_owner, /*is_prepared_ok*/true,
					&new_entry, &unused);

				/* Visible tuple is already in index. */
				if (new_entry.tuple == story->tuple &&
				    new_entry.key_data == link->key_data)
					continue;
				struct memtx_index_entry old_entry = {
					.tuple = story->tuple,
					.key_data = link->key_data,
				};
				assert(memtx_tx_index_entry_has_index_key(
					index, new_entry));
				struct tuple *result;
				if (memtx_index_replace_entry(index, old_entry,
							      new_entry,
							      DUP_REPLACE,
							      &result) != 0) {
					diag_log();
					unreachable();
					panic("failed to delete story in index "
					      "on space invalidation");
				}
				bool is_mk_or_func =
					index->def->key_def->is_multikey ||
					index->def->key_def->for_func_index;
				bool is_expected =
					old_entry.tuple == result ||
					(result == NULL && is_mk_or_func);
				(void)is_expected;
				assert(is_expected);
				(void)is_mk_or_func;
				if (i == 0) {
					if (new_entry.tuple != NULL) {
						struct tuple *new_tuple =
							new_entry.tuple;
						struct memtx_story *new_story =
							memtx_tx_story_get(
								new_tuple);
						memtx_tx_ref_to_primary(
							new_story);
					}
					memtx_tx_unref_from_primary(story);
				}
			}
		}
	}

	/*
	 * Phase two: destroy all the stories. They are expected to be unlinked
	 * from the indexes during the first phase.
	 */
	while (!rlist_empty(&space->memtx_stories)) {
		story = rlist_first_entry(&space->memtx_stories,
					  struct memtx_story,
					  in_space_stories);
		memtx_tx_story_full_unlink_on_space_delete(story);
		memtx_tx_story_delete(story);
	}

	/*
	 * Phase three: remove savepoints from all affected statements so that
	 * they won't be rolled back because we already did it. Moreover, they
	 * could access the old space that is going to be deleted leading to
	 * use-after-free.
	 *
	 * Skip oneselves as we could be invalidating the space during rollback,
	 * so our status can be TXN_ABORTED too.
	 */
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns) {
		/*
		 * A prepared writer or the DDL's own DML has become visible
		 * without its stories. Its PSN is final only on commit.
		 * Track the first surviving change. Rolling it back to a
		 * savepoint also rolls back all later changes to this space.
		 */
		if (txn->status == TXN_PREPARED ||
		    (txn == ddl_owner && txn->status == TXN_INPROGRESS)) {
			struct txn_stmt *stmt;
			stailq_foreach_entry(stmt, &txn->stmts, next) {
				if (stmt->space == space &&
				    stmt->engine_savepoint != NULL) {
					memtx_tx_track_discarded_history(
						space, stmt);
					break;
				}
			}
			continue;
		}
		if (txn == ddl_owner ||
		    txn->status != TXN_ABORTED || txn->psn != 0)
			continue;
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &txn->stmts, next) {
			if (stmt->space == space) {
				struct memtx_stmt_rollback_info *undo =
					(typeof(undo))stmt->engine_savepoint;
				if (undo != NULL)
					memtx_stmt_rollback_info_delete(undo);
				stmt->engine_savepoint = NULL;
			}
		}
	}

	/*
	 * Both incarnations lose these versions. A rollback can put the old
	 * space back into the cache, but cannot put its stories back.
	 */
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	memtx_space->discarded_committed_psn =
		MAX(memtx_space->discarded_committed_psn,
		    memtx_space->last_committed_psn);
	struct memtx_space *replacement =
		(struct memtx_space *)space_by_id(space->def->id);
	if (replacement != NULL) {
		replacement->discarded_committed_psn =
			MAX(replacement->discarded_committed_psn,
			    memtx_space->discarded_committed_psn);
		struct memtx_tx_discarded_history_tracker *item;
		rlist_foreach_entry(item,
				    &memtx_space->discarded_history_trackers,
				    in_space) {
			if (item->stmt->space != NULL)
				memtx_tx_track_discarded_history(
					&replacement->base, item->stmt);
		}
	}

	/*
	 * Phase four: remove all read trackers from the space indexes. Since
	 * all concurrent transactions are aborted, we don't need them anymore.
	 */
	for (size_t i = 0; i < space->index_count; i++) {
		struct index *index = space->index[i];
		while (!rlist_empty(&index->read_gaps)) {
			struct gap_item_base *item =
				rlist_first_entry(&index->read_gaps,
						  struct gap_item_base,
						  in_read_gaps);
			memtx_tx_delete_gap(item);
		}
	}
}

/**
 * Allocate and initialize tx_read_tracker, return NULL in case of error
 * (diag is set). Links in lists are not initialized though.
 */
static struct tx_read_tracker *
tx_read_tracker_new(struct txn *reader, struct memtx_story *story)
{
	struct tx_read_tracker *tracker;
	tracker = memtx_tx_xregion_alloc_object(reader,
						MEMTX_TX_OBJECT_READ_TRACKER);
	tracker->reader = reader;
	tracker->story = story;
	return tracker;
}

/**
 * Track the fact that transaction @a txn have read @a story in @a space.
 * This fact could lead this transaction to read view or conflict state.
 */
static void
memtx_tx_track_read_story(struct txn *txn, struct space *space,
			  struct memtx_story *story)
{
	if (txn == NULL || space == NULL || space->def->opts.is_ephemeral)
		return;
	(void)space;
	assert(story != NULL);
	struct tx_read_tracker *tracker = NULL;

	struct rlist *r1 = story->reader_list.next;
	struct rlist *r2 = txn->read_set.next;
	while (r1 != &story->reader_list && r2 != &txn->read_set) {
		tracker = rlist_entry(r1, struct tx_read_tracker,
				      in_reader_list);
		assert(tracker->story == story);
		if (tracker->reader == txn)
			break;
		tracker = rlist_entry(r2, struct tx_read_tracker,
				      in_read_set);
		assert(tracker->reader == txn);
		if (tracker->story == story)
			break;
		tracker = NULL;
		r1 = r1->next;
		r2 = r2->next;
	}
	if (tracker != NULL) {
		/* Move to the beginning of a list for faster further lookups.*/
		rlist_del(&tracker->in_reader_list);
		rlist_del(&tracker->in_read_set);
	} else {
		tracker = tx_read_tracker_new(txn, story);
	}
	rlist_add(&story->reader_list, &tracker->in_reader_list);
	rlist_add(&txn->read_set, &tracker->in_read_set);
}

/**
 * Record in TX manager that a transaction @txn have read a @tuple in @space.
 *
 * NB: can trigger story garbage collection.
 */
static void
memtx_tx_track_read(struct txn *txn, struct space *space, struct tuple *tuple)
{
	if (tuple == NULL)
		return;
	if (txn == NULL || space == NULL || space->def->opts.is_ephemeral)
		return;

	if (tuple_has_flag(tuple, TUPLE_IS_DIRTY)) {
		struct memtx_story *story = memtx_tx_story_get(tuple);
		memtx_tx_track_read_story(txn, space, story);
	} else {
		struct memtx_story *story =
			memtx_tx_story_new(space, tuple);
		struct tx_read_tracker *tracker;
		tracker = tx_read_tracker_new(txn, story);
		rlist_add(&story->reader_list, &tracker->in_reader_list);
		rlist_add(&txn->read_set, &tracker->in_read_set);
	}
}

/**
 * Create new point_hole_item by given arguments and put it to hash table.
 */
static void
point_hole_storage_new(struct index *index, const char *key,
		       size_t key_len, struct txn *txn)
{
	struct memtx_tx_mempool *pool = &txm.point_hole_item_pool;
	struct point_hole_item *object = memtx_tx_xmempool_alloc(txn, pool);

	rlist_create(&object->ring);
	rlist_create(&object->in_point_holes_list);
	object->txn = txn;
	object->index = index;
	index_ref(index);
	if (key_len <= sizeof(object->short_key)) {
		object->key = object->short_key;
	} else {
		object->key = memtx_tx_xregion_alloc(txn, key_len,
						     MEMTX_TX_ALLOC_TRACKER);
	}
	memcpy((char *)object->key, key, key_len);
	object->is_head = true;

	struct key_def *def = index->def->key_def;
	uint32_t hash = key_hash(key, def);
	object->hash = point_hole_storage_combine_index_and_tuple_hash(index,
								       hash);

	struct mh_point_holes_node put = {.item = object};
	struct mh_point_holes_node replaced;
	struct mh_point_holes_node *preplaced = &replaced;
	mh_point_holes_put(txm.point_holes, &put, &preplaced, 0);
	if (preplaced != NULL) {
		/*
		 * The item in hash table was overwitten. It's OK, but
		 * we need replaced item to the item list.
		 * */
		rlist_add(&replaced.item->ring, &object->ring);
		assert(replaced.item->is_head);
		replaced.item->is_head = false;
	}
	rlist_add(&txn->point_holes_list, &object->in_point_holes_list);
}

static void
point_hole_storage_delete(struct point_hole_item *object)
{
	if (!object->is_head) {
		/*
		 * The deleting item is linked list, and the hash table
		 * doesn't point directly to this item. Delete from the
		 * list and that's enough.
		 */
		assert(!rlist_empty(&object->ring));
	} else if (!rlist_empty(&object->ring)) {
		/*
		 * Hash table point to this item, but there are more
		 * items in the list. Relink the hash table with any other
		 * item in the list, and delete this item from the list.
		 */
		struct point_hole_item *another =
			rlist_next_entry(object, ring);

		struct mh_point_holes_node put = {.item = another};
		struct mh_point_holes_node replaced;
		struct mh_point_holes_node *preplaced = &replaced;
		mh_point_holes_put(txm.point_holes, &put, &preplaced, 0);
		assert(replaced.item == object);
		another->is_head = true;
	} else {
		/*
		 * Hash table point to this item, and it's the last in the
		 * list. We have to remove the item from the hash table.
		 */
		struct mh_point_holes_node node = {.item = object};
		mh_int_t pos = mh_point_holes_get(txm.point_holes, &node, 0);
		assert(pos != mh_end(txm.point_holes));
		mh_point_holes_del(txm.point_holes, pos, 0);
	}
	point_hole_item_delete(object);
}

/**
 * Record in TX manager that a transaction @a txn have read a nothing
 * from @a space and @a index with @a key.
 * The key is expected to be full, that is has part count equal to part
 * count in unique cmp_key of the index.
 */
void
memtx_tx_track_point_slow(struct txn *txn, struct index *index, const char *key)
{
	if (txn->status != TXN_INPROGRESS)
		return;

	struct key_def *def = index->def->key_def;
	const char *tmp = key;
	for (uint32_t i = 0; i < def->part_count; i++)
		mp_next(&tmp);
	size_t key_len = tmp - key;
	point_hole_storage_new(index, key, key_len, txn);
}

/**
 * Allocate and create inplace gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct inplace_gap_item *
memtx_tx_inplace_gap_item_new(struct txn *txn, bool abort_on_rollback)
{
	struct memtx_tx_mempool *pool = &txm.inplace_gap_item_mempoool;
	struct inplace_gap_item *item = memtx_tx_xmempool_alloc(txn, pool);
	gap_item_base_create(&item->base, GAP_INPLACE, txn);
	item->abort_on_rollback = abort_on_rollback;
	return item;
}

/*
 * Saves the given @a key in the @a short_key buffer of size @a short_key_size
 * if it fits or allocates a new one on the @a txn's region. Returns the key
 * length in the @a key_len output parameter.
 */
static char *
memtx_tx_save_key(struct txn *txn, const char *key, uint32_t part_count,
		  char *short_key, size_t short_key_size, uint32_t *key_len)
{
	const char *tmp = key;
	for (uint32_t i = 0; i < part_count; i++)
		mp_next(&tmp);
	*key_len = tmp - key;
	if (part_count == 0)
		return NULL;
	char *result = short_key;
	if (*key_len > short_key_size) {
		result = memtx_tx_xregion_alloc(txn, *key_len,
						MEMTX_TX_ALLOC_TRACKER);
	}
	memcpy(result, key, *key_len);
	return result;
}

/**
 * Allocate and create nearby gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct nearby_gap_item *
memtx_tx_nearby_gap_item_new(struct txn *txn, enum iterator_type type,
			     const char *key, uint32_t part_count)
{
	struct memtx_tx_mempool *pool = &txm.nearby_gap_item_mempoool;
	struct nearby_gap_item *item = memtx_tx_xmempool_alloc(txn, pool);
	gap_item_base_create(&item->base, GAP_NEARBY, txn);

	item->type = type;
	item->part_count = part_count;
	item->key = memtx_tx_save_key(txn, key, part_count, item->short_key,
				      sizeof(item->short_key), &item->key_len);
	return item;
}

/**
 * Allocate and create count gap item. The @a until tuple's story must have
 * a gap item from the @a txn transaction or be tracked by it, so the story
 * is not deleted by the garbage collector and the tuple is not deleted (if
 * it's not NULL).
 *
 * Note that in_read_gaps base member must be initialized later.
 */
static struct count_gap_item *
memtx_tx_count_gap_item_new(struct txn *txn, enum iterator_type type,
			    const char *key, uint32_t part_count,
			    struct tuple *until, hint_t until_hint,
			    bool until_hint_is_func_key)
{
	assert(until == NULL || tuple_has_flag(until, TUPLE_IS_DIRTY));
	assert(until != NULL || !until_hint_is_func_key);

	struct memtx_tx_mempool *pool = &txm.count_gap_item_mempool;
	struct count_gap_item *item = memtx_tx_xmempool_alloc(txn, pool);
	gap_item_base_create(&item->base, GAP_COUNT, txn);

	item->type = type;
	item->part_count = part_count;
	item->key = memtx_tx_save_key(txn, key, part_count, item->short_key,
				      sizeof(item->short_key), &item->key_len);
	item->until = until;
	item->until_hint = until_hint;
	item->until_hint_is_func_key = until_hint_is_func_key;
	if (until != NULL)
		tuple_ref(until);
	if (until_hint_is_func_key)
		tuple_ref((struct tuple *)until_hint);

	return item;
}

/**
 * Allocate and create full scan gap item.
 * Note that in_read_gaps base member must be initialized later.
 */
static struct full_scan_gap_item *
memtx_tx_full_scan_gap_item_new(struct txn *txn)
{
	struct memtx_tx_mempool *pool = &txm.full_scan_gap_item_mempool;
	struct full_scan_gap_item *item = memtx_tx_xmempool_alloc(txn, pool);
	gap_item_base_create(&item->base, GAP_FULL_SCAN, txn);
	return item;
}

/**
 * Record in TX manager that a transaction @a txn have read nothing
 * from @a space and @a index with @a key, somewhere from interval between
 * some unknown predecessor and @a successor.
 * This function must be used for ordered indexes, such as TREE, for queries
 * when iteration type is not EQ or when the key is not full (otherwise
 * it's faster to use memtx_tx_track_point).
 */
void
memtx_tx_track_gap_slow(struct txn *txn, struct space *space, struct index *index,
			struct memtx_index_entry successor,
			enum iterator_type type, const char *key,
			uint32_t part_count)
{
	if (txn->status != TXN_INPROGRESS)
		return;

	struct nearby_gap_item *item =
		memtx_tx_nearby_gap_item_new(txn, type, key, part_count);

	if (successor.tuple != NULL) {
		if (!tuple_has_flag(successor.tuple, TUPLE_IS_DIRTY))
			memtx_tx_story_new(space, successor.tuple);
		struct memtx_story_link *link =
			memtx_tx_story_link_get(index, successor);
		assert(link->in_index != NULL);
		rlist_add(&link->read_gaps, &item->base.in_read_gaps);
	} else {
		rlist_add(&index->read_gaps, &item->base.in_read_gaps);
	}
}

/**
 * Check if a full count had been performed by the @a txn in @a index and
 * recorded in the MVCC already. See the @a memtx_tx_track_count_until_slow
 * for more details on how such a gap item is inserted into the index gap list.
 */
static bool
memtx_tx_index_full_count_recorded_already(struct index *index, struct txn *txn)
{
	struct gap_item_base *item_base;
	rlist_foreach_entry_reverse(item_base, &index->read_gaps,
				    in_read_gaps) {
		/* Not a count item = no full count items expected next. */
		if (item_base->type != GAP_COUNT)
			break;

		/* Skip if not gap item of the current transaction. */
		if (item_base->txn != txn)
			continue;

		/* Not a full count = no full count items expected next. */
		struct count_gap_item *item =
			(struct count_gap_item *)item_base;
		if (item->part_count != 0)
			break;

		/* Same if not a full count without `until` specified. */
		if (item->until != NULL)
			break;

		/* Found a full count gap item of the txn created previously. */
		return true;
	}
	return false;
}

/**
 * Record in TX manager that a transaction @a txn have counted @a index of @a
 * space by @a key and iterator @a type. This function must be used for queries
 * that count tuples in indexes (for example, index:size or index:count) or if
 * tuples are skipped by a transaction without reading.
 *
 * @param[out] result The amount of invisible tuples counted.
 * @return 0 on success, -1 on error.
 *
 * @pre The @a until tuple (if not NULL) must be clarified by @a txn.
 */
int
memtx_tx_track_count_until_slow(struct txn *txn, struct space *space,
				struct index *index, enum iterator_type type,
				const char *key, uint32_t part_count,
				struct tuple *until, hint_t until_hint,
				uint32_t *result)
{
	struct key_def *cmp_def = index->def->cmp_def;

	/*
	 * The border is only valid if it's located at or after the first
	 * tuple in the index according to the iterator direction and key.
	 */
	assert(until == NULL ||
	       memtx_tx_tuple_matches(cmp_def, until, until_hint,
				      type == ITER_EQ ? ITER_GE :
				      type == ITER_REQ ? ITER_LE :
				      type, key, part_count));

	/* Check if a full index count happened previously by the txn. */
	if (txn != NULL && part_count == 0 && until == NULL &&
	    memtx_tx_index_full_count_recorded_already(index, txn)) {
		return memtx_tx_index_invisible_count_matching_until(
			txn, space, index, type, key,
			part_count, until, until_hint, result);
	}

	if (txn != NULL && txn->status == TXN_INPROGRESS) {
		struct count_gap_item *item = memtx_tx_count_gap_item_new(
			txn, type, key, part_count, until, until_hint,
			until != NULL && cmp_def->for_func_index);
		/*
		 * Empty key count trackers are inserted in the end of the index
		 * gap list, so we can search for an existing empty key gap item
		 * without traversing the whole list and check if a new one will
		 * be a duplicate.
		 */
		if (part_count == 0 && until == NULL) {
			rlist_add_tail(&index->read_gaps,
				       &item->base.in_read_gaps);
		} else {
			rlist_add(&index->read_gaps, &item->base.in_read_gaps);
		}
	}

	/*
	 * There may be stories that we have (or have not) counted. Since we
	 * don't iterate over the counted tuples, the fact we have counted
	 * these stories is not recorded anywhere. Let's make the counting
	 * transaction a reader of the stories he has counted and gap reader
	 * of the matching stories that hadn't been counted.
	 *
	 * So rollback of counted stories will roll this TX back too, and
	 * commit of the matching not counted stories will conflict with it.
	 *
	 * The downside is that we'll not only conflict with insertions and
	 * deletions, but also with replace stories.
	 */
	uint32_t invisible_count = 0;
	struct memtx_story_link *link;
	memtx_tx_foreach_in_index_tuple_story_link(space, index, link, {
		hint_t hint = memtx_tx_story_link_hint(link, index, cmp_def);
		/* All tuples in the story chain share the same key. */
		if (!memtx_tx_tuple_matches_until(cmp_def, link->story->tuple,
						  hint, type, key, part_count,
						  until, until_hint))
			continue;

		/*
		 * Track the story as read or gap read and conflict with the
		 * prepared transactions whose changes are invisible to us.
		 *
		 * Let's count invisible BTW, it's free.
		 */
		bool is_prepared_ok = detect_whether_prepared_ok(txn, space);
		if (memtx_tx_story_link_clarify_impl(txn, space, link,
						     is_prepared_ok) == NULL)
			invisible_count++;
	});

	if (memtx_tx_check_invalidation_conflict(txn, space) != 0)
		return -1;
	*result = invisible_count;
	return 0;
}

/**
 * Record in TX manager that a transaction @a txn have read full @a index.
 * This function must be used for unordered indexes, such as HASH, for queries
 * when iteration type is ALL.
 */
void
memtx_tx_track_full_scan_slow(struct txn *txn, struct index *index)
{
	if (txn->status != TXN_INPROGRESS)
		return;

	struct full_scan_gap_item *item = memtx_tx_full_scan_gap_item_new(txn);
	rlist_add(&index->read_gaps, &item->base.in_read_gaps);
}

/**
 * Clean and clear all read lists of @a txn.
 */
static void
memtx_tx_clear_txn_read_lists(struct txn *txn)
{
	while (!rlist_empty(&txn->point_holes_list)) {
		struct point_hole_item *object =
			rlist_first_entry(&txn->point_holes_list,
					  struct point_hole_item,
					  in_point_holes_list);
		point_hole_storage_delete(object);
	}
	while (!rlist_empty(&txn->gap_list)) {
		struct gap_item_base *item =
			rlist_first_entry(&txn->gap_list,
					  struct gap_item_base,
					  in_gap_list);
		memtx_tx_delete_gap(item);
	}

	struct tx_read_tracker *tracker, *tmp;
	rlist_foreach_entry_safe(tracker, &txn->read_set,
				 in_read_set, tmp) {
		rlist_del(&tracker->in_reader_list);
		rlist_del(&tracker->in_read_set);
	}
	assert(rlist_empty(&txn->read_set));

	rlist_del(&txn->in_read_view_txs);
}

/**
 * Clean memtx_tx part of @a txm.
 */
void
memtx_tx_clean_txn(struct txn *txn)
{
	memtx_tx_clear_txn_read_lists(txn);

	memtx_tx_story_gc();
}

/**
 * Hash a snapshot cleaner entry by its tuple and key data.
 *
 * Multikey entries are hashed by their position: the cleaner has an entry for
 * each position of the logical key, see memtx_tx_snapshot_cleaner_create().
 * Functional entries are hashed by their tuple only: a story link may hold a
 * different functional key tuple than the index for the same logical entry
 * (lazily created links extract their own keys), and equal keys of some field
 * types are encoded differently, so neither the key tuple nor its contents
 * identify the entry.
 *
 * NB: a snapshot is written by another thread, which has no tuple formats, so
 *     the tuple fields must not be accessed: the sort data of multikey
 *     indexes is cleaned by that thread, functional indexes have none.
 */
static uint32_t
memtx_tx_snapshot_cleaner_hash(const struct memtx_index_entry *a,
			       struct index *index)
{
	uintptr_t u = (uintptr_t)a->tuple;
	uint32_t h = sizeof(uintptr_t) <= sizeof(uint32_t) ? u : u ^ (u >> 32);
	if (a->key_data == HINT_NONE || !index->def->key_def->is_multikey)
		return h;
	return h ^ (uint32_t)a->key_data;
}

/** Compare snapshot cleaner entries, see memtx_tx_snapshot_cleaner_hash(). */
static inline bool
memtx_tx_snapshot_cleaner_entry_equal(const struct memtx_index_entry *a,
				      const struct memtx_index_entry *b,
				      struct index *index)
{
	if (a->tuple != b->tuple)
		return false;
	/* The records of a cleaner either all have a key or all have none. */
	assert((a->key_data == HINT_NONE) == (b->key_data == HINT_NONE));
	if (a->key_data == HINT_NONE || index->def->key_def->is_multikey)
		return a->key_data == b->key_data;
	return tuple_compare(a->tuple, a->key_data, b->tuple, b->key_data,
			     index->def->key_def) == 0;
}

struct memtx_tx_snapshot_cleaner_entry
{
	/*
	 * A dirty index entry that is present in read-view but should be
	 * cleaned. Multikey and functional indexes may have several entries of
	 * one tuple, each one is cleaned separately.
	 */
	struct memtx_index_entry from;
	/*
	 * Cleaned version of the entry. Its key data is the multikey position
	 * in the cleaned tuple, functional keys are not kept.
	 */
	struct memtx_index_entry to;
	/* The tuples share the same key, so one hint is enough. */
	hint_t hint;
	/*
	 * Whether this record duplicates another record of the same index
	 * entry. A regular multikey index identifies an entry by a position
	 * of the tuple. When several positions of the tuple have equal keys,
	 * the index holds one of them, not necessarily the one of the story
	 * link. The records cannot be looked up by the key value, because a
	 * snapshot is written by another thread, which has no tuple formats.
	 * So each position with the key gets a record, all cleaned to the same
	 * tuple: the record at the position of the link is the original one,
	 * the others are duplicates, which the snapshot count must skip.
	 */
	bool is_duplicate;
};

#define mh_name _snapshot_cleaner
#define mh_key_t struct memtx_index_entry *
#define mh_node_t struct memtx_tx_snapshot_cleaner_entry
#define mh_arg_t struct index *
#define mh_hash(a, arg) (memtx_tx_snapshot_cleaner_hash(&(a)->from, arg))
#define mh_hash_key(a, arg) (memtx_tx_snapshot_cleaner_hash(a, arg))
#define mh_cmp(a, b, arg) \
	(!memtx_tx_snapshot_cleaner_entry_equal(&(a)->from, &(b)->from, arg))
#define mh_cmp_key(a, b, arg) \
	(!memtx_tx_snapshot_cleaner_entry_equal((a), &(b)->from, arg))
#define MH_SOURCE
#include "salad/mhash.h"

/**
 * Add a cleaner entry for the index entry of @a link stored at @a key_data,
 * unless the entry is clean.
 */
static void
memtx_tx_snapshot_cleaner_add(struct mh_snapshot_cleaner_t *ht,
			      struct space *space, struct index *index,
			      struct memtx_story_link *link, hint_t key_data,
			      bool is_duplicate)
{
	struct memtx_story_link *visible =
		memtx_tx_story_link_clarify_impl(NULL, space, link, true);
	if (visible == link)
		return;
	struct memtx_index_entry to = memtx_index_entry_null;
	if (visible != NULL) {
		to.tuple = visible->story->tuple;
		/*
		 * The sort data needs the multikey position of the clean
		 * tuple, it differs from the dirty one. The functional key is
		 * not needed: the sort data is not saved for functional
		 * indexes, and the key of a lazily created link is not
		 * referenced by the cleaner.
		 */
		if (index->def->key_def->is_multikey)
			to.key_data = visible->key_data;
	}
	struct memtx_tx_snapshot_cleaner_entry entry = {
		.from = {
			.tuple = link->story->tuple,
			.key_data = key_data,
		},
		.to = to,
		.hint = memtx_tx_story_link_hint(link, index,
						 index->def->cmp_def),
		.is_duplicate = is_duplicate,
	};
	mh_snapshot_cleaner_put(ht, &entry, NULL, index);
	/*
	 * The story may be garbage collected while the read view is alive,
	 * but its functional key must outlive the read view, unlike the
	 * tuples, which are freed lazily by the engine.
	 */
	if (index->def->key_def->for_func_index)
		tuple_ref((struct tuple *)key_data);
}

void
memtx_tx_snapshot_cleaner_create(struct memtx_tx_snapshot_cleaner *cleaner,
				 struct space *space, struct index *index)
{
	cleaner->ht = NULL;
	cleaner->index = index;
	if (rlist_empty(&space->memtx_stories) &&
	    rlist_empty(&space->alter_stmts))
		return;
	struct mh_snapshot_cleaner_t *ht = mh_snapshot_cleaner_new();
	struct key_def *key_def = index->def->key_def;
	struct memtx_story *story;
	rlist_foreach_entry(story, &space->memtx_stories, in_space_stories) {
		assert(index->dense_id < story->index_count);
		memtx_tx_story_add_index_links(story, index);
		if (!key_def->is_multikey) {
			struct memtx_story_link *link;
			rlist_foreach_entry(link,
					    &story->link[index->dense_id].list,
					    link) {
				if (link->in_index == NULL)
					continue;
				memtx_tx_snapshot_cleaner_add(ht, space, index,
							      link,
							      link->key_data,
							      false);
			}
			continue;
		}
		/*
		 * The index entry of a logical key may be stored at any
		 * position with that key, add a record for each one. The
		 * positions of one key share the link, the records at the other
		 * positions are duplicates.
		 */
		struct tuple *tuple = story->tuple;
		uint32_t mk_count =
			tuple_multikey_count(tuple, index->def->cmp_def);
		for (uint32_t i = 0; i < mk_count; i++) {
			if (tuple_key_is_excluded(tuple, key_def, (int)i))
				continue;
			struct memtx_story_link *link =
				memtx_tx_story_link_find(story, index, i);
			assert(link != NULL);
			if (link->in_index == NULL)
				continue;
			memtx_tx_snapshot_cleaner_add(ht, space, index, link, i,
						      link->key_data != i);
		}
	}
	/*
	 * With MVCC off (box.cfg.memtx_use_mvcc_engine = false), a memtx space
	 * read view may include a dirty (not committed to WAL) record. In order
	 * to prevent such records from being written to a snapshot, we sync WAL
	 * after creating a read view for a snapshot. The problem is it doesn't
	 * work for long (yielding) DDL operations (e. g. building a new index)
	 * because such operations yield before waiting on WAL. As a result, a
	 * dirty DDL record could make it to a snapshot even though it may fail
	 * eventually. To fix that, we keep track of all yielding DDL statements
	 * using the alter statements and exclude them from a read view using
	 * the memtx snapshot cleaner.
	 *
	 * This is not required in case the MVCC is on though.
	 */
	if (!memtx_tx_manager_use_mvcc_engine) {
		struct space_alter_stmt *alter_stmt;
		rlist_foreach_entry(alter_stmt, &space->alter_stmts, link) {
			struct memtx_tx_snapshot_cleaner_entry entry;
			entry.from.tuple = alter_stmt->new_tuple;
			entry.from.key_data = HINT_NONE;
			entry.to.tuple = alter_stmt->old_tuple;
			entry.to.key_data = HINT_NONE;
			/* Hint is not used if MVCC is off. */
			entry.hint = HINT_NONE;
			entry.is_duplicate = false;
			mh_snapshot_cleaner_put(ht, &entry, NULL, index);
		}
	}
	cleaner->ht = ht;
}

/** Look up @a entry in the records of @a cleaner. */
struct memtx_index_entry
memtx_tx_snapshot_clarify_slow(struct memtx_tx_snapshot_cleaner *cleaner,
			       struct memtx_index_entry entry)
{
	assert(cleaner->ht != NULL);

	struct mh_snapshot_cleaner_t *ht = cleaner->ht;
	/*
	 * With MVCC off there are no stories, and the only records are the
	 * ones of the running yielding alters of the space, see above: they
	 * hide a dirty _index row as a whole, so they are recorded by the
	 * tuple without key data, while the read view looks up an index
	 * entry.
	 */
	struct memtx_index_entry key = entry;
	if (!memtx_tx_manager_use_mvcc_engine)
		key.key_data = HINT_NONE;
	mh_int_t pos = mh_snapshot_cleaner_find(ht, &key, cleaner->index);
	if (pos == mh_end(ht))
		return entry;
	const struct memtx_tx_snapshot_cleaner_entry *cleaner_entry =
		mh_snapshot_cleaner_node(ht, pos);
	assert(memtx_tx_snapshot_cleaner_entry_equal(&cleaner_entry->from,
						     &key, cleaner->index));
	return cleaner_entry->to;
}

void
memtx_tx_snapshot_cleaner_destroy(struct memtx_tx_snapshot_cleaner *cleaner)
{
	if (cleaner->ht == NULL)
		return;
	/*
	 * With MVCC off the records are the ones of the alter statements of
	 * the space, which hold no key, see memtx_tx_snapshot_cleaner_create().
	 */
	if (memtx_tx_manager_use_mvcc_engine &&
	    cleaner->index->def->key_def->for_func_index) {
		mh_int_t i;
		mh_foreach(cleaner->ht, i) {
			const struct memtx_tx_snapshot_cleaner_entry *entry =
				mh_snapshot_cleaner_node(cleaner->ht, i);
			tuple_unref((struct tuple *)entry->from.key_data);
		}
	}
	mh_snapshot_cleaner_delete(cleaner->ht);
}

size_t
memtx_tx_snapshot_invisible_count_matching_until_slow(
	struct memtx_tx_snapshot_cleaner *cleaner, struct index_def *index_def,
	enum iterator_type type, const char *key, uint32_t part_count,
	struct tuple *until, hint_t until_hint)
{
	assert(cleaner->ht != NULL);

	struct key_def *cmp_def = index_def->cmp_def;

	/*
	 * The border is only valid if it's located at or after the first
	 * tuple in the index according to the iterator direction and key.
	 */
	assert(until == NULL ||
	       memtx_tx_tuple_matches(cmp_def, until, until_hint,
				      type == ITER_EQ ? ITER_GE :
				      type == ITER_REQ ? ITER_LE :
				      type, key, part_count));

	size_t res = 0;
	struct mh_snapshot_cleaner_t *ht = cleaner->ht;
	mh_int_t i;
	mh_foreach(ht, i) {
		const struct memtx_tx_snapshot_cleaner_entry *entry =
			mh_snapshot_cleaner_node(ht, i);
		if (entry->is_duplicate)
			continue;

		/* Only in-index tuples must exist in the snapshot. */
		struct tuple *keyed = cmp_def->for_func_index ?
				      (struct tuple *)entry->hint :
				      entry->from.tuple;
		int mk_idx = cmp_def->is_multikey ? (int)entry->hint :
			     MULTIKEY_NONE;
		assert(!tuple_key_is_excluded(keyed, cmp_def, mk_idx));
		(void)keyed;
		(void)mk_idx;

		/* Does not match with the key and border. */
		if (!memtx_tx_tuple_matches_until(cmp_def, entry->from.tuple,
						  entry->hint, type,
						  key, part_count,
						  until, until_hint))
			continue;

		/* Count the invisible tuple. */
		if (entry->to.tuple == NULL)
			res++;
	}
	return res;
}

void
memtx_tx_manager_init(void)
{
	rlist_create(&txm.read_view_txs);
	for (size_t i = 0; i < BOX_INDEX_MAX; i++) {
		size_t item_size =
			sizeof(struct memtx_story) +
			(i + 1) * sizeof(struct memtx_story_index_links);
		mempool_create(&txm.memtx_tx_story_pool[i],
			       cord_slab_cache(), item_size);
	}
	mempool_create(&txm.memtx_tx_story_link_pool, cord_slab_cache(),
		       sizeof(struct memtx_story_link));
	txm.history = mh_history_new();
	memtx_tx_mempool_create(&txm.point_hole_item_pool,
				sizeof(struct point_hole_item),
				MEMTX_TX_ALLOC_TRACKER);
	txm.point_holes = mh_point_holes_new();
	txm.story_link_storage = mh_story_link_storage_new();
	memtx_tx_mempool_create(&txm.inplace_gap_item_mempoool,
				sizeof(struct inplace_gap_item),
				MEMTX_TX_ALLOC_TRACKER);
	memtx_tx_mempool_create(&txm.nearby_gap_item_mempoool,
				sizeof(struct nearby_gap_item),
				MEMTX_TX_ALLOC_TRACKER);
	memtx_tx_mempool_create(&txm.count_gap_item_mempool,
				sizeof(struct count_gap_item),
				MEMTX_TX_ALLOC_TRACKER);
	memtx_tx_mempool_create(&txm.full_scan_gap_item_mempool,
				sizeof(struct full_scan_gap_item),
				MEMTX_TX_ALLOC_TRACKER);
	rlist_create(&txm.all_stories);
	txm.traverse_all_stories = &txm.all_stories;
	txm.must_do_gc_steps = 0;
	memset(&txm.story_stats, 0, sizeof(txm.story_stats));
}

void
memtx_tx_manager_free(void)
{
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns)
		memtx_tx_clear_txn_read_lists(txn);

	struct memtx_story *story, *tmp;
	rlist_foreach_entry_safe(story, &txm.all_stories, in_all_stories, tmp) {
		for (size_t i = 0; i < story->index_count; i++) {
			struct memtx_story_link *link;
			rlist_foreach_entry(link, &story->link[i].list, link) {
				link->in_index = NULL;
			}
		}
		memtx_tx_story_full_unlink_on_space_delete(story);
		memtx_tx_story_delete(story);
	}

	for (size_t i = 0; i < BOX_INDEX_MAX; i++)
		mempool_destroy(&txm.memtx_tx_story_pool[i]);
	mempool_destroy(&txm.memtx_tx_story_link_pool);
	assert(mh_size(txm.history) == 0);
	mh_history_delete(txm.history);
	assert(mh_size(txm.story_link_storage) == 0);
	mh_story_link_storage_delete(txm.story_link_storage);
	memtx_tx_mempool_destroy(&txm.point_hole_item_pool);
	assert(mh_size(txm.point_holes) == 0);
	mh_point_holes_delete(txm.point_holes);
	memtx_tx_mempool_destroy(&txm.inplace_gap_item_mempoool);
	memtx_tx_mempool_destroy(&txm.nearby_gap_item_mempoool);
	memtx_tx_mempool_destroy(&txm.count_gap_item_mempool);
	memtx_tx_mempool_destroy(&txm.full_scan_gap_item_mempool);
}
