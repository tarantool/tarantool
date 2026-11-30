/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "ann_backend.h"

#if defined(__cplusplus)
extern "C" {
#endif

/** Validate an already canonical float32 vector. */
enum ann_status
ann_vector_validate_f32(const float *vector, uint32_t dimension,
			enum ann_metric metric);

/**
 * Validate a query with a required control. Each inspected coordinate costs
 * one work unit. Check the deadline and cancellation before returning success.
 */
enum ann_status
ann_query_validate(const float *query, uint32_t dimension,
		   enum ann_metric metric, struct ann_search_control *control);

/** Validate a packed little-endian vector without allocating or copying. */
enum ann_status
ann_vector_validate_le(const void *data, uint32_t dimension,
		       enum ann_metric metric);

/**
 * Accumulate distance in double precision: squared Euclidean distance,
 * one minus cosine similarity, or one minus the inner product.
 * Either input can be packed little-endian and unaligned. An optional
 * control charges one work unit per coordinate pair.
 */
enum ann_status
ann_distance_raw(const void *query, bool query_le, const void *vector,
		 bool vector_le, uint32_t dimension, enum ann_metric metric,
		 struct ann_search_control *control, double *out);

/** Native float32 and packed coordinates have the same byte order. */
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#define ANN_COORDINATES_NATIVE_LE 1
#else
#define ANN_COORDINATES_NATIVE_LE 0
#endif

/** Cosine distance for coordinates already validated for that metric. */
enum ann_status
ann_distance_cosine_validated(const void *query, bool query_le,
			      const void *vector, bool vector_le,
			      uint32_t dimension,
			      struct ann_search_control *control, double *out);

#if defined(__cplusplus)
} /* extern "C" */
#endif
