/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "mp_embedding.h"

#include <assert.h>
#include <float.h>
#include <math.h>
#include <string.h>
#include "msgpuck.h"
#include "mp_extension_types.h"
#include "trivia/util.h"

static_assert(sizeof(float) == sizeof(uint32_t) && FLT_RADIX == 2 &&
	      FLT_MANT_DIG == 24 && FLT_MAX_EXP == 128,
	      "IEEE 754 binary32 required");

int
embedding_f32_from_double(double value, float *out)
{
	if (out == NULL || !isfinite(value) || fabs(value) > FLT_MAX)
		return -1;
	/*
	 * If identical inputs must produce the same bytes across rounding and
	 * flush-to-zero modes, this conversion needs explicit rounding.
	 */
	*out = (float)value;
	return 0;
}

void
embedding_f32le_store(void *data, uint32_t index, float value)
{
	uint32_t bits;
	memcpy(&bits, &value, sizeof(bits));
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
	bits = __builtin_bswap32(bits);
#endif
	char *dst = (char *)data + (size_t)index * sizeof(bits);
	memcpy(dst, &bits, sizeof(bits));
}

int
embedding_f32le_store_double(void *data, uint32_t index, double value)
{
	float coordinate;
	if (embedding_f32_from_double(value, &coordinate) != 0)
		return -1;
	embedding_f32le_store(data, index, coordinate);
	return 0;
}

int
mp_validate_embedding(const char *data, uint32_t len)
{
	if (data == NULL || len == 0 || len % 4 != 0 ||
	    len / 4 > EMBEDDING_MAX_DIMENSION)
		return -1;
	for (uint32_t i = 0; i < len / 4; ++i) {
		if (!isfinite(embedding_f32le_load(data, i)))
			return -1;
	}
	return 0;
}

uint32_t
mp_sizeof_embedding(uint32_t dimension)
{
	return mp_sizeof_ext(dimension * 4);
}

char *
mp_encode_embedding(char *data, const char *coordinates, uint32_t dimension)
{
	assert(mp_validate_embedding(coordinates, dimension * 4) == 0);
	return mp_encode_ext(data, MP_EMBEDDING, coordinates, dimension * 4);
}

const char *
mp_decode_embedding(const char **data, uint32_t *dimension)
{
	if (mp_typeof(**data) != MP_EXT)
		return NULL;
	const char *p = *data;
	int8_t type;
	uint32_t len = mp_decode_extl(&p, &type);
	if (type != MP_EMBEDDING || mp_validate_embedding(p, len) != 0)
		return NULL;
	*dimension = len / 4;
	*data = p + len;
	return p;
}

double
embedding_f32le_load_double(const void *data, uint32_t index)
{
	float value = embedding_f32le_load(data, index);
	uint32_t bits;
	memcpy(&bits, &value, sizeof(bits));
	uint32_t magnitude = bits & UINT32_C(0x7fffffff);
	if (magnitude >= (1U << 23))
		return value;
	double absolute = (double)magnitude / 0x1p149;
	return bits >> 31 ? -absolute : absolute;
}

int
mp_snprint_embedding(char *buf, int size, const char **data, uint32_t len)
{
	if (mp_validate_embedding(*data, len) != 0)
		return -1;
	int total = 0;
	SNPRINT(total, snprintf, buf, size, "embedding([");
	for (uint32_t i = 0; i < len / 4; ++i) {
		SNPRINT(total, snprintf, buf, size, "%s%.9g",
			i == 0 ? "" : ", ",
			embedding_f32le_load_double(*data, i));
	}
	SNPRINT(total, snprintf, buf, size, "])");
	*data += len;
	return total;
}

int
mp_fprint_embedding(FILE *file, const char **data, uint32_t len)
{
	if (mp_validate_embedding(*data, len) != 0)
		return -1;
	int total = fprintf(file, "embedding([");
	if (total < 0)
		return -1;
	for (uint32_t i = 0; i < len / 4; ++i) {
		int n = fprintf(file, "%s%.9g", i == 0 ? "" : ", ",
				embedding_f32le_load_double(*data, i));
		if (n < 0)
			return -1;
		total += n;
	}
	int n = fprintf(file, "])");
	if (n < 0)
		return -1;
	*data += len;
	return total + n;
}
