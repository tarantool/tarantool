/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "ann_backend.h"

#include <assert.h>

#if defined(__cplusplus)
extern "C" {
#endif

/** Immutable coordinates shared by tuple versions and backend generations. */
struct ann_vector {
	/** References in the storage layer and backend generations. */
	uint32_t refs;
	/** Number of coordinates. */
	uint32_t dimension;
	/** Packed little-endian float32 coordinates, possibly unaligned. */
	const void *data;
	/** Release the enclosing object after the last reference. */
	void (*destroy)(struct ann_vector *vector);
};

/** The caller owns one reference and keeps data immutable until destroy. */
static inline void
ann_vector_create(struct ann_vector *vector, const void *data,
		  uint32_t dimension, void (*destroy)(struct ann_vector *))
{
	vector->refs = 1;
	vector->dimension = dimension;
	vector->data = data;
	vector->destroy = destroy;
}

/** Retain coordinates without allocation while already holding a reference. */
static inline void
ann_vector_ref(struct ann_vector *vector)
{
	assert(vector->refs > 0 && vector->refs < UINT32_MAX);
	++vector->refs;
}

/** Release a reference and destroy the owner on the last one. */
static inline void
ann_vector_unref(struct ann_vector *vector)
{
	if (vector == NULL)
		return;
	assert(vector->refs > 0);
	if (--vector->refs == 0)
		vector->destroy(vector);
}

#if defined(__cplusplus)
} /* extern "C" */
#endif
