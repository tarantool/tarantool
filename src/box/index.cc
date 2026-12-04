/*
 * Copyright 2010-2016, Tarantool AUTHORS, please see AUTHORS file.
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
#include "index.h"
#include "index_def.h"
#include "tuple.h"
#include "say.h"
#include "schema.h"
#include "user_def.h"
#include "space.h"
#include "iproto_constants.h"
#include "txn.h"
#include "rmean.h"
#include "info/info.h"
#include "memtx_tx.h"
#include "memtx_vector.h"
#include "box.h"
#include "base64.h"
#include "scoped_guard.h"
#include "memory.h"
#include "mp_extension_types.h"

struct rlist box_on_select = RLIST_HEAD_INITIALIZER(box_on_select);

/* {{{ Utilities. **********************************************/

struct error *
BuildUnsupportedIndexFeature(const char *file, unsigned line,
			     struct index_def *index_def, const char *what)
{
	return BuildClientError(
			file, line, ER_UNSUPPORTED_INDEX_FEATURE,
			index_def->name, index_type_strs[index_def->type],
			index_def->space_name, index_def->engine_name, what);
}

/**
 * Add key as the last error payload field with name "key". The key
 * is MsgPack array without array prefix. The size of the array
 * is given by part_count.
 */
static void
error_set_key(struct error *error, const char *key, uint32_t part_count)
{
	const char *key_end = key;
	for (uint32_t i = 0; i < part_count; i++)
		mp_next(&key_end);
	size_t region_svp = region_used(&fiber()->gc);
	size_t key_buf_size = key_end - key + mp_sizeof_array(part_count);
	char *key_buf = (char *)xregion_alloc(&fiber()->gc, key_buf_size);
	char *key_pos = (char *)mp_encode_array(key_buf, part_count);
	memcpy(key_pos, key, key_end - key);
	error_set_mp(error, "key", key_buf, key_buf_size);
	region_truncate(&fiber()->gc, region_svp);
}

void
error_set_index(struct error *error, const struct index_def *index_def)
{
	error_set_str(error, "index", index_def->name);
	error_set_uint(error, "index_id", index_def->iid);
	error_set_str(error, "space", index_def->space_name);
	error_set_uint(error, "space_id", index_def->space_id);
}

int
iterator_validate(struct index_def *index_def, enum iterator_type type,
		  const char *key, uint32_t part_count)
{
	static_assert(iterator_type_MAX < 32, "Too big for bit logic");
	static uint32_t supported_types[index_type_MAX] = {
		/* [HASH] = */ (1U << ITER_ALL) |
			(1U << ITER_EQ) | (1U << ITER_GT),
		/* [TREE] = */ (1U << ITER_ALL) |
			(1U << ITER_EQ) | (1U << ITER_REQ) |
			(1U << ITER_LT) | (1U << ITER_LE) |
			(1U << ITER_GT) | (1U << ITER_GE) |
			(1U << ITER_NP) | (1U << ITER_PP),
		/* [BITSET] = */ (1U << ITER_ALL) | (1U << ITER_EQ) |
			(1U << ITER_BITS_ALL_SET) | (1U << ITER_BITS_ANY_SET) |
			(1U << ITER_BITS_ALL_NOT_SET),
		/* [RTREE] = */ (1U << ITER_ALL) | (1U << ITER_EQ) |
			(1U << ITER_LT) | (1U << ITER_LE) |
			(1U << ITER_GT) | (1U << ITER_GE) |
			(1U << ITER_OVERLAPS) | (1U << ITER_NEIGHBOR),
		/* VECTOR count() uses ITER_ALL with an empty key. */
		/* [VECTOR] = */ (1U << ITER_NEIGHBOR) | (1U << ITER_ALL),
	};
	if (((1U << type) & supported_types[index_def->type]) == 0) {
		diag_set(UnsupportedIndexFeature, index_def,
			 "requested iterator type");
		return -1;
	}
	if ((type == ITER_NP || type == ITER_PP) && part_count > 0 &&
	    part_count <= index_def->key_def->part_count &&
	    index_def->key_def->parts[part_count - 1].coll != NULL) {
		diag_set(UnsupportedIndexFeature, index_def,
			 "requested iterator type along with collation");
		return -1;
	}

	const char *key_begin = key;
	assert(key != NULL || part_count == 0);
	if (part_count == 0) {
		/*
		 * Zero key parts are allowed:
		 * - for TREE index, all iterator types,
		 * - ITER_ALL iterator type, all index types
		 * - ITER_GT iterator in HASH index (legacy)
		 */
		if (index_def->type == TREE || type == ITER_ALL ||
		    (index_def->type == HASH && type == ITER_GT))
			return 0;
		/* Fall through. */
	}

	if (index_def->type == RTREE) {
		unsigned d = index_def->opts.dimension;
		if (part_count != 1 && part_count != d && part_count != d * 2) {
			diag_set(ClientError, ER_KEY_PART_COUNT, d  * 2,
				 part_count);
			goto error;
		}
		if (part_count == 1) {
			if (key_part_validate(FIELD_TYPE_ARRAY, NULL, key, 0,
					      false))
				goto error;
			uint32_t array_size = mp_decode_array(&key);
			if (array_size != d && array_size != d * 2) {
				diag_set(ClientError, ER_RTREE_RECT, "Key", d,
					 d * 2);
				goto error;
			}
			for (uint32_t part = 0; part < array_size; part++) {
				if (key_part_validate(FIELD_TYPE_NUMBER, NULL,
						      key, part, false))
					goto error;
				mp_next(&key);
			}
		} else {
			for (uint32_t part = 0; part < part_count; part++) {
				if (key_part_validate(FIELD_TYPE_NUMBER, NULL,
						      key, part, false))
					goto error;
				mp_next(&key);
			}
		}
	} else if (index_def->type == VECTOR) {
		if (part_count != 1) {
			diag_set(ClientError, ER_EXACT_MATCH, 1, part_count);
			return -1;
		}
		uint32_t dimension;
		if (mp_typeof(*key) == MP_ARRAY) {
			dimension = mp_decode_array(&key);
		} else {
			int8_t ext_type = 0;
			uint32_t bytes = mp_typeof(*key) == MP_EXT ?
					 mp_decode_extl(&key, &ext_type) : 0;
			if (ext_type != MP_EMBEDDING) {
				diag_set(ClientError, ER_KEY_PART_TYPE, 0,
					 "array or embedding");
				return -1;
			}
			if (bytes % sizeof(float) != 0) {
				diag_set(IllegalParams, "Invalid embedding "
					 "size");
				return -1;
			}
			dimension = bytes / sizeof(float);
		}
		if (dimension != index_def->opts.dimension) {
			diag_set(IllegalParams, "VECTOR index expects %u "
				 "coordinates, got %u",
				 index_def->opts.dimension, dimension);
			return -1;
		}
	} else {
		if (part_count > index_def->key_def->part_count) {
			diag_set(ClientError, ER_KEY_PART_COUNT,
				 index_def->key_def->part_count, part_count);
			goto error;
		}

		/* Partial keys are allowed only for TREE index type. */
		if (index_def->type != TREE && part_count < index_def->key_def->part_count) {
			diag_set(ClientError, ER_PARTIAL_KEY,
				 index_type_strs[index_def->type],
				 index_def->key_def->part_count,
				 part_count);
			goto error;
		}
		const char *key_end;
		if (key_validate_parts(index_def->key_def, key,
				       part_count, true, &key_end) != 0)
			goto error;
	}
	return 0;
error:
	error_set_index(diag_last_error(diag_get()), index_def);
	error_set_key(diag_last_error(diag_get()), key_begin, part_count);
	return -1;
}

int
exact_key_validate(struct index_def *index_def, const char *key,
		   uint32_t part_count)
{
	assert(key != NULL || part_count == 0);
	struct key_def *key_def = index_def->key_def;
	if (!index_def->opts.is_unique) {
		diag_set(ClientError, ER_MORE_THAN_ONE_TUPLE);
		error_set_index(diag_last_error(diag_get()), index_def);
		return -1;
	}
	if (key_def->part_count != part_count) {
		diag_set(ClientError, ER_EXACT_MATCH, key_def->part_count,
			 part_count);
		goto error;
	}
	const char *key_end;
	if (key_validate_parts(key_def, key, part_count, false, &key_end) != 0)
		goto error;
	return 0;
error:
	error_set_key(diag_last_error(diag_get()), key, part_count);
	error_set_index(diag_last_error(diag_get()), index_def);
	return -1;
}

static int
range_validate(struct index_def *index_def,
	       const char *begin_key, uint32_t begin_part_count,
	       const char *end_key, uint32_t end_part_count)
{
	if (iterator_validate(index_def, ITER_GE,
			      begin_key, begin_part_count) != 0)
		return -1;

	if (iterator_validate(index_def, ITER_LT,
			      end_key, end_part_count) != 0)
		return -1;

	int cmp = key_compare(begin_key, begin_part_count, HINT_NONE,
			      end_key, end_part_count, HINT_NONE,
			      index_def->key_def);
	if (cmp > 0 || (cmp == 0 &&
			begin_part_count != 0 && end_part_count != 0 &&
			begin_part_count >= end_part_count)) {
		diag_set(IllegalParams, "begin_key must be < end_key");
		return -1;
	}
	return 0;
}

int
quantile_validate(struct index_def *index_def, double level,
		  const char *begin_key, uint32_t begin_part_count,
		  const char *end_key, uint32_t end_part_count)
{
	if (index_def->type != TREE) {
		diag_set(UnsupportedIndexFeature, index_def, "quantile()");
		return -1;
	}
	if (range_validate(index_def, begin_key, begin_part_count,
			   end_key, end_part_count) != 0)
		return -1;
	if (level <= 0 || level >= 1) {
		diag_set(IllegalParams, "level must be > 0 and < 1");
		return -1;
	}
	return 0;
}

int
delete_range_validate(struct index_def *index_def,
		      const char *begin_key, uint32_t begin_part_count,
		      const char *end_key, uint32_t end_part_count)
{
	if (index_def->type != TREE) {
		diag_set(UnsupportedIndexFeature, index_def, "delete_range()");
		return -1;
	}
	if (range_validate(index_def, begin_key, begin_part_count,
			   end_key, end_part_count) != 0)
		return -1;
	return 0;
}

bool
prepare_start_prefix_iterator(enum iterator_type *type, const char **key,
			      uint32_t part_count, struct key_def *cmp_def,
			      struct region *region)
{
	assert(part_count > 0);
	assert(*type == ITER_NP || *type == ITER_PP);
	*type = (*type == ITER_NP) ? ITER_GT : ITER_LT;

	/* PP with ASC and NP with DESC works exactly as LT and GT. */
	bool part_order = cmp_def->parts[part_count - 1].sort_order;
	if ((*type == ITER_LT) == (part_order == SORT_ORDER_ASC))
		return true;

	/* Find the last part of given key. */
	const char *c = *key;
	for (uint32_t i = 1; i < part_count; i++)
		mp_next(&c);
	/* If the last part is not a string the iterator degrades to GT/LT. */
	if (mp_typeof(*c) != MP_STR)
		return true;

	uint32_t str_size = mp_decode_strl(&c);
	/* Any string logically starts with empty string; iteration is over. */
	if (str_size == 0)
		return false;
	size_t prefix_size = c - *key;
	size_t total_size = prefix_size + str_size;

	unsigned char *p = (unsigned char *)xregion_alloc(region, total_size);
	memcpy(p, *key, total_size);

	/* Increase the key to the least greater value. */
	unsigned char *str = p + prefix_size;
	for (uint32_t i = str_size - 1; ; i--) {
		if (str[i] != UCHAR_MAX) {
			str[i]++;
			break;
		} else if (i == 0) {
			/* If prefix consists of CHAR_MAX, there's no next. */
			return false;
		}
		str[i] = 0;
	}

	/* With increased key we can continue the GE/LE search. */
	*type = (*type == ITER_GT) ? ITER_GE : ITER_LE;
	*key = (char *)p;
	return true;
}

int
index_check_dup(struct index *index, struct tuple *old_tuple,
		struct tuple *new_tuple, struct tuple *dup_tuple,
		enum dup_replace_mode mode)
{
	if (dup_tuple == NULL) {
		if (mode == DUP_REPLACE) {
			assert(old_tuple != NULL);
			/*
			 * dup_replace_mode is DUP_REPLACE, and
			 * a tuple with the same key is not found.
			 */
			diag_set(ClientError, ER_CANT_UPDATE_PRIMARY_KEY,
				 index->def->space_name, index->def->space_id,
				 old_tuple, new_tuple, NULL);
			goto fail;
		}
	} else { /* dup_tuple != NULL */
		if (dup_tuple != old_tuple &&
		    (old_tuple != NULL || mode == DUP_INSERT)) {
			/*
			 * There is a duplicate of new_tuple,
			 * and it's not old_tuple: we can't
			 * possibly delete more than one tuple
			 * at once.
			 */
			diag_set(ClientError, ER_TUPLE_FOUND,
				 index->def->name, index->def->space_name,
				 tuple_str(dup_tuple), tuple_str(new_tuple),
				 dup_tuple, new_tuple);
			goto fail;
		}
	}
	return 0;
fail:
	txn_set_flags(in_txn(), TXN_STMT_ROLLBACK);
	return -1;
}

char *
box_tuple_extract_key(box_tuple_t *tuple, uint32_t space_id, uint32_t index_id,
		      uint32_t *key_size)
{
	struct space *space = space_cache_find(space_id);
	if (space == NULL)
		return NULL;
	struct index *index = index_find(space, index_id);
	if (index == NULL)
		return NULL;
	return tuple_extract_key(tuple, index->def->key_def,
				 MULTIKEY_NONE, key_size);
}

static int
check_index(uint32_t space_id, uint32_t index_id,
	    struct space **space, struct index **index)
{
	*space = space_cache_find(space_id);
	if (*space == NULL)
		return -1;
	if (access_check_space(*space, PRIV_R) != 0)
		return -1;
	*index = index_find(*space, index_id);
	if (*index == NULL)
		return -1;
	return 0;
}

int
box_iterator_position_from_tuple(const char *tuple, const char *tuple_end,
				 struct key_def *cmp_def,
				 const char **packed_pos,
				 const char **packed_pos_end)
{
	if (cmp_def->for_func_index) {
		diag_set(ClientError, ER_UNSUPPORTED, "Functional index",
			 "position by tuple");
		return -1;
	}
	if (cmp_def->is_multikey) {
		diag_set(ClientError, ER_UNSUPPORTED, "Multikey index",
			 "position by tuple");
		return -1;
	}
	if (tuple_validate_key_parts_raw(cmp_def, tuple) != 0) {
		diag_set(ClientError, ER_ITERATOR_POSITION);
		return -1;
	}
	uint32_t key_size;
	const char *key = tuple_extract_key_raw(tuple, tuple_end, cmp_def,
						MULTIKEY_NONE, &key_size);
	if (key == NULL) {
		diag_set(ClientError, ER_ITERATOR_POSITION);
		return -1;
	}
	const char *key_end = key + key_size;
	uint32_t buf_size = iterator_position_pack_bufsize(key, key_end);
	char *buf = (char *)xregion_alloc(&fiber()->gc, buf_size);
	iterator_position_pack(key, key_end, buf, buf_size,
			       packed_pos, packed_pos_end);
	return 0;
}

int
box_index_tuple_position(uint32_t space_id, uint32_t index_id,
			 const char *tuple, const char *tuple_end,
			 const char **packed_pos, const char **packed_pos_end)
{
	struct space *space = space_cache_find(space_id);
	if (space == NULL)
		return -1;
	struct index *index = index_find(space, index_id);
	if (index == NULL)
		return -1;
	if (index->def->type == VECTOR) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index",
			 "tuple positions");
		return -1;
	}
	return box_iterator_position_from_tuple(tuple, tuple_end,
						index->def->cmp_def,
						packed_pos, packed_pos_end);
}

/* }}} */

/* {{{ Public API */

ssize_t
box_index_len(uint32_t space_id, uint32_t index_id)
{
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	/* No tx management, len() doesn't work in vinyl anyway. */
	return index_size(index);
}

ssize_t
box_index_bsize(uint32_t space_id, uint32_t index_id)
{
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	/* No tx management for statistics. */
	return index_bsize(index);
}

int
box_index_quantile(uint32_t space_id, uint32_t index_id, double level,
		   const char *begin_key, const char *begin_key_end,
		   const char *end_key, const char *end_key_end,
		   const char **quantile_key, const char **quantile_key_end)
{
	mp_tuple_assert(begin_key, begin_key_end);
	mp_tuple_assert(end_key, end_key_end);
	assert(quantile_key != NULL);
	assert(quantile_key_end != NULL);

	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;

	uint32_t begin_part_count = mp_decode_array(&begin_key);
	uint32_t end_part_count = mp_decode_array(&end_key);
	if (quantile_validate(index->def, level, begin_key, begin_part_count,
			      end_key, end_part_count) != 0)
		return -1;

	uint32_t quantile_key_size;
	if (index_quantile(index, level, begin_key, begin_part_count,
			   end_key, end_part_count,
			   quantile_key, &quantile_key_size) != 0)
		return -1;

	*quantile_key_end = *quantile_key != NULL ?
			    *quantile_key + quantile_key_size : NULL;
	return 0;
}

int
box_index_random(uint32_t space_id, uint32_t index_id, uint32_t rnd,
		box_tuple_t **result)
{
	assert(result != NULL);
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	/* No tx management, random() is for approximation anyway. */
	if (index_random(index, rnd, result) != 0)
		return -1;
	if (*result != NULL)
		tuple_bless(*result);
	return 0;
}

int
box_index_get(uint32_t space_id, uint32_t index_id, const char *key,
	      const char *key_end, box_tuple_t **result)
{
	assert(key != NULL && key_end != NULL && result != NULL);
	mp_tuple_assert(key, key_end);
	if (box_check_slice() != 0)
		return -1;
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	const char *key_array = key;
	uint32_t part_count = mp_decode_array(&key);
	if (exact_key_validate(index->def, key, part_count) != 0)
		return -1;
	box_run_on_select(space, index, ITER_EQ, key_array);
	/* Start transaction in the engine. */
	struct txn *txn;
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &txn, &svp) != 0)
		return -1;
	int rc = index_get(index, key, part_count, result);
	txn_end_ro_stmt(txn, &svp);
	if (rc != 0)
		return -1;
	/* Count statistics. */
	rmean_collect(rmean_box, IPROTO_SELECT, 1);
	if (*result != NULL)
		tuple_bless(*result);
	return 0;
}

int
box_index_min(uint32_t space_id, uint32_t index_id, const char *key,
	      const char *key_end, box_tuple_t **result)
{
	assert(key != NULL && key_end != NULL && result != NULL);
	mp_tuple_assert(key, key_end);
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	if (index->def->type != TREE) {
		/* Show nice error messages in Lua. */
		diag_set(UnsupportedIndexFeature, index->def, "min()");
		return -1;
	}
	const char *key_array = key;
	uint32_t part_count = mp_decode_array(&key);
	if (iterator_validate(index->def, ITER_GE, key, part_count))
		return -1;
	box_run_on_select(space, index, ITER_GE, key_array);
	/* Start transaction in the engine. */
	struct txn *txn;
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &txn, &svp) != 0)
		return -1;
	int rc = index_min(index, key, part_count, result);
	txn_end_ro_stmt(txn, &svp);
	if (rc != 0)
		return -1;
	if (*result != NULL)
		tuple_bless(*result);
	return 0;
}

int
box_index_max(uint32_t space_id, uint32_t index_id, const char *key,
	      const char *key_end, box_tuple_t **result)
{
	mp_tuple_assert(key, key_end);
	assert(result != NULL);
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	if (index->def->type != TREE) {
		/* Show nice error messages in Lua. */
		diag_set(UnsupportedIndexFeature, index->def, "max()");
		return -1;
	}
	const char *key_array = key;
	uint32_t part_count = mp_decode_array(&key);
	if (iterator_validate(index->def, ITER_LE, key, part_count))
		return -1;
	box_run_on_select(space, index, ITER_LE, key_array);
	/* Start transaction in the engine. */
	struct txn *txn;
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &txn, &svp) != 0)
		return -1;
	int rc = index_max(index, key, part_count, result);
	txn_end_ro_stmt(txn, &svp);
	if (rc != 0)
		return -1;
	if (*result != NULL)
		tuple_bless(*result);
	return 0;
}

ssize_t
box_index_count(uint32_t space_id, uint32_t index_id, int type,
		const char *key, const char *key_end)
{
	assert(key != NULL && key_end != NULL);
	mp_tuple_assert(key, key_end);
	if (type < 0 || type >= iterator_type_MAX) {
		diag_set(IllegalParams, "Invalid iterator type");
		return -1;
	}
	enum iterator_type itype = (enum iterator_type) type;
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	uint32_t part_count = mp_decode_array(&key);
	if (iterator_validate(index->def, itype, key, part_count))
		return -1;
	/* Start transaction in the engine. */
	struct txn *txn;
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &txn, &svp) != 0)
		return -1;
	ssize_t count = index_count(index, itype, key, part_count);
	txn_end_ro_stmt(txn, &svp);
	if (count < 0)
		return -1;
	return count;
}

/* }}} */

/* {{{ Iterators ************************************************/

box_iterator_t *
box_index_iterator_with_offset(uint32_t space_id, uint32_t index_id, int type,
			       const char *key, const char *key_end,
			       const char *packed_pos,
			       const char *packed_pos_end, uint32_t offset)
{
	assert(key != NULL && key_end != NULL);
	mp_tuple_assert(key, key_end);
	if (type < 0 || type >= iterator_type_MAX) {
		diag_set(IllegalParams, "Invalid iterator type");
		return NULL;
	}
	enum iterator_type itype = (enum iterator_type) type;
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return NULL;
	const char *key_array = key;
	assert(mp_typeof(*key) == MP_ARRAY); /* checked by Lua */
	uint32_t part_count = mp_decode_array(&key);
	if (iterator_validate(index->def, itype, key, part_count))
		return NULL;
	const char *pos, *pos_end;
	char *pos_buf = NULL;
	uint32_t pos_buf_size = 0;
	uint32_t region_svp = region_used(&fiber()->gc);
	auto pos_guard =
		make_scoped_guard([&pos_buf, &pos_buf_size, region_svp] {
			region_truncate(&fiber()->gc, region_svp);
			if (pos_buf != NULL)
				runtime_memory_free(pos_buf, pos_buf_size);
		});
	if (box_iterator_position_unpack(packed_pos, packed_pos_end,
					 index->def, key, part_count,
					 type, &pos, &pos_end) != 0)
		return NULL;
	if (pos != NULL) {
		pos_buf_size = pos_end - pos;
		pos_buf = (char *)xruntime_memory_alloc(pos_buf_size);
		memcpy(pos_buf, pos, pos_buf_size);
		pos = pos_buf;
		pos_end = pos_buf + pos_buf_size;
	}
	box_run_on_select(space, index, itype, key_array);
	struct txn *txn;
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &txn, &svp) != 0)
		return NULL;
	struct iterator *it = index_create_iterator_with_offset(
		index, itype, key, part_count, pos, offset);
	txn_end_ro_stmt(txn, &svp);
	if (it == NULL)
		return NULL;
	it->pos_buf = pos_buf;
	it->pos_buf_size = pos_buf_size;
	pos_guard.is_active = false;
	region_truncate(&fiber()->gc, region_svp);
	rmean_collect(rmean_box, IPROTO_SELECT, 1);
	return it;
}

box_iterator_t *
box_index_iterator(uint32_t space_id, uint32_t index_id, int type,
		   const char *key, const char *key_end)
{
	return box_index_iterator_with_offset(space_id, index_id, type, key,
					      key_end, NULL, NULL, 0);
}

int
box_iterator_next(box_iterator_t *itr, box_tuple_t **result)
{
	assert(result != NULL);
	if (box_check_slice() != 0)
		return -1;
	struct space *space = index_weak_ref_get_space(&itr->index_ref);
	if (space == NULL) {
		*result = NULL;
		return 0;
	}
	if (iterator_next(itr, result) != 0)
		return -1;
	if (*result != NULL)
		tuple_bless(*result);
	return 0;
}

void
box_iterator_free(box_iterator_t *it)
{
	iterator_delete(it);
}

/* }}} */

/* {{{ Other index functions */

int
box_index_info(uint32_t space_id, uint32_t index_id, struct info_handler *info)
{
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	index_info(index, info);
	return 0;
}

int
box_index_stat(uint32_t space_id, uint32_t index_id,
	       struct info_handler *info)
{
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	index_stat(index, info);
	return 0;
}

int
box_index_rebuild(uint32_t space_id, uint32_t index_id)
{
	struct space *space = space_cache_find(space_id);
	if (space == NULL || access_check_space(space, PRIV_W) != 0)
		return -1;
	struct index *index = index_find(space, index_id);
	if (index == NULL)
		return -1;
	if (index->def->type != VECTOR) {
		diag_set(ClientError, ER_UNSUPPORTED,
			 index_type_strs[index->def->type], "rebuild()");
		return -1;
	}
	if (in_txn() != NULL) {
		diag_set(ClientError, ER_ACTIVE_TRANSACTION);
		return -1;
	}
	return memtx_vector_index_rebuild(index);
}

int
box_index_compact(uint32_t space_id, uint32_t index_id)
{
	struct space *space;
	struct index *index;
	if (check_index(space_id, index_id, &space, &index) != 0)
		return -1;
	index_compact(index);
	return 0;
}

/* }}} */

/* {{{ Internal API */

void
iterator_create(struct iterator *it, struct index *index)
{
	index_weak_ref_create(&it->index_ref, index);
	it->next_internal = NULL;
	it->next = NULL;
	it->free = NULL;
	it->pos_buf = NULL;
	it->pos_buf_size = 0;
}

int
iterator_next(struct iterator *it, struct tuple **ret)
{
	assert(it->next != NULL);
	if (!index_weak_ref_check(&it->index_ref)) {
		*ret = NULL;
		return 0;
	}
	return it->next(it, ret);
}

int
iterator_next_internal(struct iterator *it, struct tuple **ret)
{
	assert(it->next_internal != NULL);
	if (!index_weak_ref_check(&it->index_ref)) {
		*ret = NULL;
		return 0;
	}
	return it->next_internal(it, ret);
}

int
iterator_position(struct iterator *it, const char **pos, uint32_t *size)
{
	assert(it->position != NULL);
	assert(pos != NULL);
	assert(size != NULL);
	if (!index_weak_ref_check(&it->index_ref)) {
		*pos = NULL;
		*size = 0;
		return 0;
	}
	return it->position(it, pos, size);
}

#define ITERATOR_POS_B64_OPTS (BASE64_NOPAD | BASE64_NOWRAP)

size_t
iterator_position_pack_bufsize(const char *pos, const char *pos_end)
{
	assert(pos != NULL);
	return base64_encode_bufsize(pos_end - pos, ITERATOR_POS_B64_OPTS);
}

void
iterator_position_pack(const char *pos, const char *pos_end,
		       char *buf, size_t buf_size,
		       const char **packed_pos, const char **packed_pos_end)
{
	assert(pos != NULL);
	assert(pos_end != NULL);
	assert(buf != NULL);
	assert(buf_size >= iterator_position_pack_bufsize(pos, pos_end));
	int encoded_size = base64_encode(pos, pos_end - pos, buf, buf_size,
					 ITERATOR_POS_B64_OPTS);
	*packed_pos = buf;
	*packed_pos_end = buf + encoded_size;
}

#undef ITERATOR_POS_B64_OPTS

size_t
iterator_position_unpack_bufsize(const char *packed_pos,
				 const char *packed_pos_end)
{
	assert(packed_pos != NULL);
	assert(packed_pos_end != NULL);
	assert(packed_pos < packed_pos_end);
	return base64_decode_bufsize(packed_pos_end - packed_pos);
}

int
iterator_position_unpack(const char *packed_pos, const char *packed_pos_end,
			 char *buf, size_t buf_size, const char **pos,
			 const char **pos_end)
{
	assert(packed_pos != NULL);
	assert(packed_pos_end != NULL);
	assert(buf != NULL);
	assert(pos != NULL);
	assert(pos_end != NULL);
	assert(packed_pos_end > packed_pos);
	assert(buf_size >=
	       iterator_position_unpack_bufsize(packed_pos, packed_pos_end));

	*pos = NULL;
	*pos_end = NULL;
	int decoded_size = base64_decode(packed_pos,
					 packed_pos_end - packed_pos,
					 buf, buf_size);
	const char *decoded_pos = buf;
	const char *decoded_pos_end = buf + decoded_size;
	const char *decoded_pos_check = decoded_pos;
	if (mp_check(&decoded_pos_check, decoded_pos_end) != 0)
		goto fail;
	if (decoded_pos_check != decoded_pos_end)
		goto fail;
	if (mp_typeof(*decoded_pos) != MP_ARRAY)
		goto fail;
	*pos = decoded_pos;
	*pos_end = decoded_pos_end;
	return 0;
fail:
	diag_set(ClientError, ER_ITERATOR_POSITION);
	return -1;
}

int
iterator_position_validate(const char *pos, uint32_t pos_part_count,
			   const char *key, uint32_t key_part_count,
			   struct index_def *index_def,
			   enum iterator_type type)
{
	int cmp;
	/* Position must be compatible with the index. */
	if (index_def->cmp_def->part_count != pos_part_count)
		goto fail;
	const char *pos_end;
	if (key_validate_parts(index_def->cmp_def, pos, pos_part_count, true,
			       &pos_end) != 0)
		goto fail;
	/*
	 * Position must meet the search criteria.
	 * This check makes sense only for TREE index.
	 */
	if (index_def->type == TREE) {
		cmp = key_compare(pos, pos_part_count, HINT_NONE,
				  key, key_part_count, HINT_NONE,
				  index_def->cmp_def);
		if (iterator_direction(type) * cmp < 0)
			goto fail;
		if ((type == ITER_EQ || type == ITER_REQ) && cmp != 0)
			goto fail;
	}
	return 0;
fail:
	diag_set(ClientError, ER_ITERATOR_POSITION);
	return -1;
}

void
iterator_delete(struct iterator *it)
{
	if (it->pos_buf != NULL) {
		runtime_memory_free(it->pos_buf, it->pos_buf_size);
		it->pos_buf = NULL;
		it->pos_buf_size = 0;
	}
	assert(it->free != NULL);
	it->free(it);
}

void
index_create(struct index *index, struct engine *engine,
	     const struct index_vtab *vtab, struct index_def *def)
{
	def = index_def_dup(def);
	index->vtab = vtab;
	index->engine = engine;
	index->def = def;
	index->refs = 1;
	index->space_cache_version = space_cache_version;
	/* Unusable until set to proper value during space creation. */
	index->dense_id = UINT32_MAX;
	rlist_create(&index->read_gaps);
}

void
index_delete(struct index *index)
{
	assert(index->refs == 0);
	assert(rlist_empty(&index->read_gaps));
	/*
	 * Free index_def after destroying the index as
	 * engine might still need it, e.g. to check if
	 * the index is primary or secondary.
	 */
	struct index_def *def = index->def;
	index->vtab->destroy(index);
	index_def_delete(def);
}

void
index_read_view_create(struct index_read_view *rv,
		       const struct index_read_view_vtab *vtab,
		       struct index_def *def)
{
	rv->vtab = vtab;
	rv->def = index_def_dup(def);
	rv->space = NULL;
}

void
index_read_view_delete(struct index_read_view *rv)
{
	struct index_def *def = rv->def;
	rv->vtab->free(rv);
	index_def_delete(def);
}

#ifndef NDEBUG

int
index_inject_oom(void)
{
	struct errinj *e = errinj(ERRINJ_INDEX_OOM, ERRINJ_BOOL);
	ERROR_INJECT_COUNTDOWN(ERRINJ_INDEX_OOM_COUNTDOWN, e->bparam = true);
	if (e->bparam && !txn_has_flag(in_txn(), TXN_STMT_ROLLBACK)) {
		diag_set(OutOfMemory, 0,
			 "errinj", "errinj");
		return -1;
	}
	return 0;
}

#endif /** ifndef NDEBUG */

/* }}} */

/* {{{ Virtual method stubs */

void
generic_index_commit_create(struct index *, int64_t)
{
}

void
generic_index_abort_create(struct index *)
{
}

void
generic_index_commit_modify(struct index *, int64_t)
{
}

void
generic_index_commit_drop(struct index *, int64_t)
{
}

void
generic_index_update_def(struct index *)
{
}

bool generic_index_depends_on_pk(struct index *)
{
	return false;
}

bool
generic_index_def_change_requires_rebuild(struct index *,
					  const struct index_def *)
{
	return true;
}

ssize_t
generic_index_size(struct index *index)
{
	diag_set(UnsupportedIndexFeature, index->def, "size()");
	return -1;
}

ssize_t
generic_index_bsize(struct index *)
{
	return 0;
}

int
generic_index_quantile(struct index *index, double level,
		       const char *begin_key, uint32_t begin_part_count,
		       const char *end_key, uint32_t end_part_count,
		       const char **quantile_key, uint32_t *quantile_key_size)
{
	(void)level;
	(void)begin_key;
	(void)begin_part_count;
	(void)end_key;
	(void)end_part_count;
	(void)quantile_key;
	(void)quantile_key_size;
	diag_set(UnsupportedIndexFeature, index->def, "quantile()");
	return -1;
}

int
generic_index_read_view_quantile(
	struct index_read_view *rv, double level, const char *begin_key,
	uint32_t begin_part_count, const char *end_key, uint32_t end_part_count,
	const char **quantile_key, uint32_t *quantile_key_size)
{
	(void)level;
	(void)begin_key;
	(void)begin_part_count;
	(void)end_key;
	(void)end_part_count;
	(void)quantile_key;
	(void)quantile_key_size;
	diag_set(UnsupportedIndexFeature, rv->def, "quantile()");
	return -1;
}

int
generic_index_min(struct index *index, const char *key,
		  uint32_t part_count, struct tuple **result)
{
	struct iterator *it = index_create_iterator(index, ITER_EQ,
						    key, part_count);
	if (it == NULL)
		return -1;
	int rc = iterator_next(it, result);
	iterator_delete(it);
	return rc;
}

int
generic_index_max(struct index *index, const char *key,
		  uint32_t part_count, struct tuple **result)
{
	struct iterator *it = index_create_iterator(index, ITER_REQ,
						    key, part_count);
	if (it == NULL)
		return -1;
	int rc = iterator_next(it, result);
	iterator_delete(it);
	return rc;
}

int
generic_index_random(struct index *index, uint32_t rnd, struct tuple **result)
{
	(void)rnd;
	(void)result;
	diag_set(UnsupportedIndexFeature, index->def, "random()");
	return -1;
}

ssize_t
generic_index_count(struct index *index, enum iterator_type type,
		    const char *key, uint32_t part_count)
{
	struct iterator *it = index_create_iterator(index, type,
						    key, part_count);
	if (it == NULL)
		return -1;
	int rc = 0;
	size_t count = 0;
	struct tuple *tuple = NULL;
	while ((rc = iterator_next(it, &tuple)) == 0 && tuple != NULL) {
		rc = box_check_slice();
		if (rc != 0)
			break;
		++count;
	}
	iterator_delete(it);
	if (rc < 0)
		return rc;
	return count;
}

ssize_t
generic_index_read_view_count(struct index_read_view *rv,
			      enum iterator_type type, const char *key,
			      uint32_t part_count)
{
	struct index_read_view_iterator it;
	if (index_read_view_create_iterator(rv, type, key,
					    part_count, &it) != 0)
		return -1;
	int rc = 0;
	size_t count = 0;
	struct read_view_tuple tuple;
	while ((rc = index_read_view_iterator_next_raw(&it, &tuple)) == 0 &&
	       tuple.data != NULL) {
		rc = box_check_slice();
		if (rc != 0)
			break;
		++count;
	}
	index_read_view_iterator_destroy(&it);
	if (rc < 0)
		return rc;
	return count;
}

int
generic_index_get(struct index *index, const char *key,
		  uint32_t part_count, struct tuple **result)
{
	(void)key;
	(void)part_count;
	(void)result;
	diag_set(UnsupportedIndexFeature, index->def, "get()");
	return -1;
}

struct iterator *
generic_index_create_iterator(struct index *base, enum iterator_type type,
			      const char *key, uint32_t part_count,
			      const char *pos)
{
	(void)type;
	(void)key;
	(void)part_count;
	(void)pos;
	diag_set(UnsupportedIndexFeature, base->def, "iterator");
	return NULL;
}


struct iterator *
generic_index_create_iterator_with_offset(struct index *base,
					  enum iterator_type type,
					  const char *key, uint32_t part_count,
					  const char *pos, uint32_t offset)
{
	/* Create a reguar iterator. */
	struct iterator *it = index_create_iterator_after(
		base, type, key, part_count, pos);
	if (it == NULL)
		return NULL;

	/* Skip the required amount of tuples. */
	for (size_t i = 0; i < offset; i++) {
		if (box_check_slice() != 0)
			goto fail;
		struct tuple *skipped_tuple;
		if (iterator_next(it, &skipped_tuple) != 0)
			goto fail;
		if (skipped_tuple == NULL)
			return it;
	}
	return it;
fail:
	iterator_delete(it);
	return NULL;
}

int
generic_index_read_view_create_iterator_with_offset(
	struct index_read_view *rv, enum iterator_type type,
	const char *key, uint32_t part_count,
	const char *pos, uint32_t offset,
	struct index_read_view_iterator *it)
{
	if (index_read_view_create_iterator_after(rv, type, key, part_count,
						  pos, it) != 0)
		return -1;

	/* Skip the required amount of tuples. */
	for (size_t i = 0; i < offset; i++) {
		if (box_check_slice() != 0)
			goto fail;
		struct read_view_tuple skipped_tuple;
		if (index_read_view_iterator_next_raw(it, &skipped_tuple) != 0)
			goto fail;
		if (skipped_tuple.data == NULL)
			return 0;
	}
	return 0;
fail:
	index_read_view_iterator_destroy(it);
	return -1;
}

int
generic_index_create_arrow_stream(struct index *index,
				  uint32_t field_count, const uint32_t *fields,
				  const char *key, uint32_t part_count,
				  const struct arrow_options *options,
				  struct ArrowArrayStream *stream)
{
	(void)field_count;
	(void)fields;
	(void)key;
	(void)part_count;
	(void)options;
	(void)stream;
	diag_set(UnsupportedIndexFeature, index->def, "arrow stream");
	return -1;
}

int
generic_index_read_view_create_arrow_stream(
	struct index_read_view *rv,
	uint32_t field_count, const uint32_t *fields,
	const char *key, uint32_t part_count,
	const struct arrow_options *options,
	struct ArrowArrayStream *stream)
{
	(void)field_count;
	(void)fields;
	(void)key;
	(void)part_count;
	(void)options;
	(void)stream;
	diag_set(UnsupportedIndexFeature, rv->def, "arrow stream in read view");
	return -1;
}

struct index_read_view *
generic_index_create_read_view(struct index *index)
{
	diag_set(UnsupportedIndexFeature, index->def, "consistent read view");
	return NULL;
}

void
generic_index_info(struct index *index, struct info_handler *handler)
{
	(void)index;
	info_begin(handler);
	info_end(handler);
}

void
generic_index_stat(struct index *index, struct info_handler *handler)
{
	(void)index;
	info_begin(handler);
	info_end(handler);
}

void
generic_index_compact(struct index *index)
{
	(void)index;
}

void
generic_index_reset_stat(struct index *index)
{
	(void)index;
}

int
exhausted_iterator_next(struct iterator *it, struct tuple **ret)
{
	(void)it;
	*ret = NULL;
	return 0;
}

int
exhausted_index_read_view_iterator_next_raw(struct index_read_view_iterator *it,
					    struct read_view_tuple *result)
{
	(void)it;
	*result = read_view_tuple_none();
	return 0;
}

int
generic_iterator_position(struct iterator *it, const char **pos,
			  uint32_t *size)
{
	(void)pos;
	(void)size;
	struct index *index = index_weak_ref_get_index_checked(&it->index_ref);
	diag_set(UnsupportedIndexFeature, index->def, "pagination");
	return -1;
}

int
generic_index_read_view_iterator_position(struct index_read_view_iterator *it,
					  const char **pos, uint32_t *size)
{
	(void)it;
	(void)pos;
	(void)size;
	diag_set(UnsupportedIndexFeature, it->base.index->def, "pagination");
	return -1;
}

void
generic_index_read_view_iterator_destroy(struct index_read_view_iterator *it)
{
	TRASH(it);
}

/* }}} */
