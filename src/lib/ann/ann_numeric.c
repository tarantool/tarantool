/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_numeric.h"

#include "mp_embedding.h"
#include "trivia/util.h"
#include <math.h>
#if defined(__SSE2__)
#include <xmmintrin.h>
#endif

enum ann_status
ann_search_control_poll(struct ann_search_control *control)
{
	if (control == NULL || control->work_limit == 0 ||
	    (control->deadline_ns != 0 && control->now_ns == NULL))
		return ANN_INVALID;
	if (control->deadline_ns != 0 &&
	    control->now_ns(control->ctx) >= control->deadline_ns)
		return ANN_TIMEOUT;
	if (control->should_stop != NULL &&
	    control->should_stop(control->ctx))
		return ANN_STOPPED;
	return ANN_OK;
}

/**
 * Limit a nonempty block to the remaining budget and the maximum number
 * of coordinates between deadline and cancellation checks. Callers charge
 * only the coordinates actually visited, including an invalid coordinate.
 */
static inline enum ann_status
ann_search_control_block(struct ann_search_control *control, uint32_t *count)
{
	enum ann_status status = ann_search_control_poll(control);
	if (status != ANN_OK)
		return status;
	if (control->work_done >= control->work_limit)
		return ANN_WORK_LIMIT;
	uint64_t remaining = control->work_limit - control->work_done;
	*count = MIN(*count, 32);
	*count = (uint32_t)MIN(*count, remaining);
	return ANN_OK;
}

enum ann_status
ann_search_control_step(struct ann_search_control *control)
{
	uint32_t count = 1;
	enum ann_status status = ann_search_control_block(control, &count);
	if (status == ANN_OK)
		++control->work_done;
	return status;
}

static inline float
ann_coordinate_load(const void *data, bool packed, uint32_t index)
{
	if (packed || ANN_COORDINATES_NATIVE_LE)
		return embedding_f32le_load(data, index);
	return ((const float *)data)[index];
}

/**
 * Every coordinate must be finite. Cosine also requires a nonzero norm,
 * which is equivalent to finding at least one nonzero magnitude.
 */
static enum ann_status
ann_vector_validate(const void *data, bool packed, uint32_t dimension,
		    enum ann_metric metric, struct ann_search_control *control)
{
	if (data == NULL || dimension == 0 || (unsigned)metric > ANN_IP)
		return ANN_INVALID;
	uint32_t nonzero = 0;
	uint32_t i = 0;
	while (i < dimension) {
		uint32_t count = dimension - i;
		if (control != NULL) {
			enum ann_status status =
				ann_search_control_block(control, &count);
			if (status != ANN_OK)
				return status;
		}
		uint32_t begin = i;
		uint32_t end = begin + count;
		for (; i < end; ++i) {
			float x = ann_coordinate_load(data, packed, i);
			uint32_t magnitude = embedding_f32_magnitude(x);
			if (magnitude >= UINT32_C(0x7f800000)) {
				if (control != NULL)
					control->work_done += i - begin + 1;
				return ANN_INVALID;
			}
			nonzero |= magnitude;
		}
		if (control != NULL)
			control->work_done += count;
	}
	if (control != NULL) {
		enum ann_status status = ann_search_control_poll(control);
		if (status != ANN_OK)
			return status;
	}
	return metric == ANN_COSINE && nonzero == 0 ? ANN_INVALID : ANN_OK;
}

enum ann_status
ann_vector_validate_f32(const float *vector, uint32_t dimension,
			enum ann_metric metric)
{
	return ann_vector_validate(vector, false, dimension, metric, NULL);
}

enum ann_status
ann_query_validate(const float *query, uint32_t dimension,
		   enum ann_metric metric, struct ann_search_control *control)
{
	if (control == NULL)
		return ANN_INVALID;
	return ann_vector_validate(query, false, dimension, metric, control);
}

enum ann_status
ann_vector_validate_le(const void *data, uint32_t dimension,
		       enum ann_metric metric)
{
	return ann_vector_validate(data, true, dimension, metric, NULL);
}

/** The native conversion is exact unless denormal inputs are flushed. */
static inline bool
ann_f32_native_widen(void)
{
#if defined(__SSE2__)
	/* MXCSR bit 6 enables denormals-are-zero. */
	return (_mm_getcsr() & (1U << 6)) == 0;
#else
	return false;
#endif
}

/** Partial sums carried across work-budget boundaries. */
struct ann_distance_accum {
	/** Squared L2 distance or dot product, depending on the metric. */
	double sum;
	/** Squared cosine query norm. */
	double query_norm2;
	/** Squared cosine candidate norm. */
	double vector_norm2;
};

/** Return the first invalid coordinate, or end if the block is valid. */
static ALWAYS_INLINE uint32_t
ann_distance_reduce(const void *query, bool query_le, const void *vector,
		    bool vector_le, uint32_t i, uint32_t end,
		    enum ann_metric metric, bool validated, bool native_widen,
		    struct ann_distance_accum *acc)
{
	for (; i < end; ++i) {
		float q32 = ann_coordinate_load(query, query_le, i);
		float x32 = ann_coordinate_load(vector, vector_le, i);
		if (!validated &&
		    (embedding_f32_magnitude(q32) >= UINT32_C(0x7f800000) ||
		     embedding_f32_magnitude(x32) >= UINT32_C(0x7f800000)))
			return i;
		double q = native_widen ? q32 : embedding_f32_to_double(q32);
		double x = native_widen ? x32 : embedding_f32_to_double(x32);
		if (metric == ANN_L2) {
			double delta = q - x;
			acc->sum += delta * delta;
		} else {
			acc->sum += q * x;
			if (metric == ANN_COSINE) {
				acc->query_norm2 += q * q;
				acc->vector_norm2 += x * x;
			}
		}
	}
	return end;
}

/** Share the same reduction order and control policy in both entry points. */
static ALWAYS_INLINE enum ann_status
ann_distance_impl(const void *query, bool query_le, const void *vector,
		  bool vector_le, uint32_t dimension, enum ann_metric metric,
		  struct ann_search_control *control, double *out,
		  bool validated)
{
	if (out == NULL || query == NULL || vector == NULL || dimension == 0 ||
	    (unsigned)metric > ANN_IP)
		return ANN_INVALID;
	struct ann_distance_accum acc = {0};
	uint32_t i = 0;
	while (i < dimension) {
		uint32_t count = dimension - i;
		if (control != NULL) {
			enum ann_status status =
				ann_search_control_block(control, &count);
			if (status != ANN_OK)
				return status;
		}
		bool native_widen = ann_f32_native_widen();
		uint32_t begin = i;
		uint32_t end = begin + count;
		if (native_widen)
			i = ann_distance_reduce(query, query_le, vector,
						vector_le, i, end, metric,
						validated, true, &acc);
		else
			i = ann_distance_reduce(query, query_le, vector,
						vector_le, i, end, metric,
						validated, false, &acc);
		if (i != end) {
			if (control != NULL)
				control->work_done += i - begin + 1;
			return ANN_INVALID;
		}
		if (control != NULL)
			control->work_done += count;
	}
	if (control != NULL) {
		enum ann_status status = ann_search_control_poll(control);
		if (status != ANN_OK)
			return status;
	}
	if (metric == ANN_L2) {
		*out = acc.sum;
	} else if (metric == ANN_IP) {
		*out = 1 - acc.sum;
	} else {
		if (acc.query_norm2 == 0 || acc.vector_norm2 == 0)
			return ANN_INVALID;
		double norm = sqrt(acc.query_norm2 * acc.vector_norm2);
		double similarity = acc.sum / norm;
		if (similarity > 1)
			similarity = 1;
		if (similarity < -1)
			similarity = -1;
		*out = 1 - similarity;
	}
	return isfinite(*out) ? ANN_OK : ANN_INVALID;
}

enum ann_status
ann_distance_raw(const void *query, bool query_le, const void *vector,
		 bool vector_le, uint32_t dimension, enum ann_metric metric,
		 struct ann_search_control *control, double *out)
{
	return ann_distance_impl(query, query_le, vector, vector_le, dimension,
				 metric, control, out, false);
}

enum ann_status
ann_distance_cosine_validated(const void *query, bool query_le,
			      const void *vector, bool vector_le,
			      uint32_t dimension,
			      struct ann_search_control *control, double *out)
{
	return ann_distance_impl(query, query_le, vector, vector_le, dimension,
				 ANN_COSINE, control, out, true);
}
