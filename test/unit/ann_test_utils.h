/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "lib/ann/ann_vector.h"
#include "trivia/util.h"

/** Counting test owner with one deterministic allocation failure. */
struct owner {
	/** Total allocation attempts. */
	size_t calls;
	/** Attempt to fail, or zero. */
	size_t fail_at;
	/** Currently retained bytes. */
	size_t bytes;
	/** Mismatched owner or size on free. */
	size_t bad_free;
};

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
	free(header);
}

static inline struct ann_memory
owner_memory(struct owner *owner)
{
	struct ann_memory memory = {owner, owner_alloc, owner_free};
	return memory;
}

static inline void *
test_vector_alloc(void *ctx, size_t size)
{
	(void)ctx;
	return xmalloc(size);
}

static inline void
test_vector_free(void *ctx, void *ptr, size_t size)
{
	(void)ctx;
	(void)size;
	free(ptr);
}

/** Let the backend retain coordinates after the caller drops its reference. */
static inline enum ann_status
prepare_insert(const struct ann_backend_ops *ops, struct ann_backend *backend,
	       uint64_t label, const float *data, uint32_t dimension,
	       struct ann_change **out)
{
	struct ann_memory memory = {NULL, test_vector_alloc, test_vector_free};
	struct ann_vector *vector = ann_vector_new(&memory, data, dimension);
	if (vector == NULL) {
		*out = NULL;
		return ANN_OUT_OF_MEMORY;
	}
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
