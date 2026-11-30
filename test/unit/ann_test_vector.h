/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "lib/ann/ann_vector.h"
#include "trivia/util.h"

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
