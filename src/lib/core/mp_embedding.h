/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if defined(__cplusplus)
extern "C" {
#endif

enum { EMBEDDING_MAX_DIMENSION = 4096 };

/**
 * Convert a double to float32. Return -1 if out is NULL or the value
 * is non-finite or outside the finite float32 range.
 */
int
embedding_f32_from_double(double value, float *out);

/** Read an unaligned little-endian float32 coordinate. */
static inline float
embedding_f32le_load(const void *data, uint32_t index)
{
	const char *src = (const char *)data + (size_t)index * sizeof(uint32_t);
	uint32_t bits;
	memcpy(&bits, src, sizeof(bits));
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
	bits = __builtin_bswap32(bits);
#endif
	float value;
	memcpy(&value, &bits, sizeof(value));
	return value;
}

/** Write a little-endian float32 coordinate. */
void
embedding_f32le_store(void *data, uint32_t index, float value);

/** Read a coordinate as a double, preserving subnormals even with DAZ. */
double
embedding_f32le_load_double(const void *data, uint32_t index);

/** Round and store a double coordinate, returning -1 for invalid input. */
int
embedding_f32le_store_double(void *data, uint32_t index, double value);

/** Validate an MP_EMBEDDING payload independently of an index metric. */
int
mp_validate_embedding(const char *data, uint32_t len);

/** Return the encoded size including the extension header. */
uint32_t
mp_sizeof_embedding(uint32_t dimension);

/** Encode validated little-endian coordinates as MP_EMBEDDING. */
char *
mp_encode_embedding(char *data, const char *coordinates, uint32_t dimension);

/** Decode an extension, returning its coordinates or NULL on invalid data. */
const char *
mp_decode_embedding(const char **data, uint32_t *dimension);

/** Print a valid payload and advance data. Return -1 on error. */
int
mp_snprint_embedding(char *buf, int size, const char **data, uint32_t len);

/** Print a valid payload to a stream and advance data. Return -1 on error. */
int
mp_fprint_embedding(FILE *file, const char **data, uint32_t len);

#if defined(__cplusplus)
}
#endif
