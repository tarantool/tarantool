/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "lib/ann/ann_vector.h"
#include "lib/core/mp_embedding.h"
#include "trivia/util.h"

/** Counting test owner with one deterministic allocation failure. */
struct owner {
	/** Total allocation attempts. */
	size_t calls;
	/** Attempt to fail, or zero. */
	size_t fail_at;
	/** Currently retained bytes. */
	size_t bytes;
	/** Number of outstanding allocations. */
	size_t blocks;
	/** Mismatched owner or size on free. */
	size_t bad_free;
};

static inline bool
owner_is_empty(const struct owner *owner)
{
	return owner->bytes == 0 && owner->blocks == 0 && owner->bad_free == 0;
}

/** Test block retaining owner identity at maximal C alignment. */
union block {
	/** Payload alignment. */
	max_align_t alignment;
	/** Owner and size expected at release. */
	struct {
		/** Allocation owner. */
		struct owner *owner;
		/** Requested allocation size. */
		size_t size;
	} value;
};

/** Record the owner and size for the matching free. */
static inline void *
owner_alloc(void *ctx, size_t size)
{
	struct owner *owner = (struct owner *)ctx;
	if (++owner->calls == owner->fail_at ||
	    size > SIZE_MAX - sizeof(union block))
		return NULL;
	union block *header =
		(union block *)realloc_with_free(NULL, sizeof(*header) + size);
	if (header == NULL)
		return NULL;
	header->value.owner = owner;
	header->value.size = size;
	owner->bytes += size;
	++owner->blocks;
	return header + 1;
}

/** Check that a block returns to the allocator that created it. */
static inline void
owner_free(void *ctx, void *ptr, size_t size)
{
	if (ptr == NULL)
		return;
	union block *header = (union block *)ptr - 1;
	struct owner *owner = (struct owner *)ctx;
	if (header->value.owner != owner || header->value.size != size)
		++owner->bad_free;
	owner->bytes -= header->value.size;
	--owner->blocks;
	free(header);
}

static inline struct ann_memory
owner_memory(struct owner *owner)
{
	struct ann_memory memory = {owner, owner_alloc, owner_free};
	return memory;
}

/** A vector and its packed coordinates share one allocation. */
struct test_vector {
	/** Descriptor shared with the backend. */
	struct ann_vector vector;
	/** Allocator that owns this block, or NULL for malloc. */
	const struct ann_memory *memory;
};

/** Return the descriptor and payload to their original allocator. */
static inline void
test_vector_destroy(struct ann_vector *vector)
{
	struct test_vector *v = (struct test_vector *)vector;
	const struct ann_memory *memory = v->memory;
	if (memory == NULL)
		free(v);
	else
		memory->free(memory->ctx, v, sizeof(*v) +
			     vector->dimension * sizeof(float));
}

/** Pack native test data in the format used by VECTOR. */
static inline struct ann_vector *
test_vector_new(const struct ann_memory *memory, const float *data,
		uint32_t dimension)
{
	size_t size = sizeof(struct test_vector) + dimension * sizeof(float);
	struct test_vector *v = (struct test_vector *)(memory == NULL ?
		xmalloc(size) : memory->alloc(memory->ctx, size));
	if (v == NULL)
		return NULL;
	v->memory = memory;
	for (uint32_t i = 0; i < dimension; ++i)
		embedding_f32le_store(v + 1, i, data[i]);
	ann_vector_create(&v->vector, v + 1, dimension, test_vector_destroy);
	return &v->vector;
}

/** Stack owner for testing the lifetime of external coordinates. */
struct borrowed_vector {
	/** Descriptor retained by the backend. */
	struct ann_vector vector;
	/** Number of times the last reference was released. */
	unsigned released;
};

static inline void
release_borrowed(struct ann_vector *vector)
{
	++((struct borrowed_vector *)vector)->released;
}

/** Let the backend retain coordinates after the caller drops its reference. */
static inline enum ann_status
prepare_insert(const struct ann_backend_ops *ops, struct ann_backend *backend,
	       uint64_t label, const float *data, uint32_t dimension,
	       struct ann_change **out)
{
	struct ann_vector *vector = test_vector_new(NULL, data, dimension);
	enum ann_status rc = ops->prepare_shared(backend, label, vector, out);
	ann_vector_unref(vector);
	return rc;
}

/** Apply one test vector and release the change after its decision. */
static inline enum ann_status
insert(const struct ann_backend_ops *ops, struct ann_backend *backend,
       uint64_t label, const float *vector)
{
	struct ann_change *change = NULL;
	enum ann_status status = prepare_insert(ops, backend, label,
						vector, 2, &change);
	if (status != ANN_OK)
		return status;
	status = ops->apply(change, NULL);
	if (status != ANN_OK)
		ops->rollback(change);
	ops->finish(change);
	return status;
}
