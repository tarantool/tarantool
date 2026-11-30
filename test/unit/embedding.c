/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "bit/bit.h"
#include "box/error.h"
#include "box/msgpack.h"
#include "box/port.h"
#include "box/sql/sqlInt.h"
#include "box/sql/mem.h"
#include "fiber.h"
#include "memory.h"
#include "lib/core/mp_embedding.h"
#include "lib/core/mp_extension_types.h"
#include "trivia/util.h"

#include <float.h>
#include <math.h>
#include <string.h>
#ifdef __SSE__
#include <xmmintrin.h>
#include <pmmintrin.h>
#endif

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"

static void
check_conversion(double input, uint32_t expected, const char *name)
{
	float value;
	ok(embedding_f32_from_double(input, &value) == 0 &&
	   load_u32(&value) == expected, "%s", name);
}

static void
test_conversion(void)
{
	header();
	plan(10);

	float value;
	ok(embedding_f32_from_double(INFINITY, &value) != 0, "reject infinity");
	ok(embedding_f32_from_double(NAN, &value) != 0, "reject NaN");
	ok(embedding_f32_from_double(DBL_MAX, &value) != 0,
	   "reject out-of-range double");
	ok(embedding_f32_from_double(nextafter((double)FLT_MAX, INFINITY),
				     &value) != 0, "reject just above FLT_MAX");
	ok(embedding_f32_from_double(nextafter(-(double)FLT_MAX, -INFINITY),
				     &value) != 0, "reject below -FLT_MAX");
	ok(embedding_f32_from_double(0, NULL) != 0, "reject missing output");

	check_conversion(1.5, 0x3fc00000, "finite conversion");
	check_conversion(-0.0, 0x80000000, "preserve negative zero");
	check_conversion(FLT_MAX, 0x7f7fffff, "accept maximum float32");
	check_conversion(-FLT_MAX, 0xff7fffff, "accept most negative float32");

	check_plan();
	footer();
}

static void
test_coordinates(void)
{
	header();
	plan(5);

	alignas(4) char raw[9] = {0};
	embedding_f32le_store(raw + 1, 0, 1);
	embedding_f32le_store(raw + 1, 1, -2);
	ok(memcmp(raw, "\0\0\0\x80\x3f\0\0\0\xc0", sizeof(raw)) == 0,
	   "little-endian stores at an unaligned address");
	alignas(4) const char packed[] = "\xff\x12\xde\x80\x3f\x01\0\0\0"
					 "\0\0\0\x80\x45\x23\xc1\x7f";
	const uint32_t expected[] = {0x3f80de12, 1, 0x80000000, 0x7fc12345};
	for (uint32_t i = 0; i < lengthof(expected); ++i) {
		float value = embedding_f32le_load(packed + 1, i);
		is(load_u32(&value), expected[i],
		   "unaligned coordinate %u preserves its bits", i);
	}

	check_plan();
	footer();
}

static void
test_validation(void)
{
	header();
	plan(8);

	char payload[(EMBEDDING_MAX_DIMENSION + 1) * sizeof(float)] = {0};
	is(mp_validate_embedding(payload, sizeof(float)), 0,
	   "accept one zero coordinate");
	ok(mp_validate_embedding(NULL, sizeof(float)) != 0,
	   "reject missing payload");
	ok(mp_validate_embedding(payload, 0) != 0, "reject empty embedding");
	ok(mp_validate_embedding(payload, 3) != 0, "reject partial coordinate");
	is(mp_validate_embedding(payload, sizeof(payload) - sizeof(float)), 0,
	   "accept maximum dimension");
	ok(mp_validate_embedding(payload, sizeof(payload)) != 0,
	   "reject oversized embedding");
	embedding_f32le_store(payload, 2, INFINITY);
	ok(mp_validate_embedding(payload, 3 * sizeof(float)) != 0,
	   "reject infinity in payload");
	embedding_f32le_store(payload, 2, NAN);
	ok(mp_validate_embedding(payload, 3 * sizeof(float)) != 0,
	   "reject NaN in payload");

	check_plan();
	footer();
}

static void
test_encode_decode(void)
{
	header();
	plan(6);

	static const char payload[] = "\0\0\x80\x3f\0\0\0\xc0";
	uint32_t len = sizeof(payload) - 1;
	char encoded[32];
	char *end = mp_encode_embedding(encoded, payload, 2);
	is(end - encoded, mp_sizeof_embedding(2), "encoded size");
	int8_t type;
	const char *cursor = encoded;
	ok(mp_decode_extl(&cursor, &type) == len && type == MP_EMBEDDING,
	   "wire extension and payload size");
	uint32_t dimension;
	cursor = encoded;
	const char *coordinates = mp_decode_embedding(&cursor, &dimension);
	ok(coordinates != NULL && dimension == 2 && cursor == end &&
	   memcmp(coordinates, payload, len) == 0, "decode payload");
	static const char nil[] = "\xc0";
	cursor = nil;
	ok(mp_decode_embedding(&cursor, &dimension) == NULL && cursor == nil,
	   "reject nil without consuming it");
	char *p = mp_encode_extl(encoded, MP_UUID, len);
	memcpy(p, payload, len);
	cursor = encoded;
	ok(mp_decode_embedding(&cursor, &dimension) == NULL &&
	   cursor == encoded, "reject another extension without consuming it");
	mp_encode_extl(encoded, MP_EMBEDDING, len);
	embedding_f32le_store(p, 0, INFINITY);
	cursor = encoded;
	ok(mp_decode_embedding(&cursor, &dimension) == NULL &&
	   cursor == encoded, "reject invalid payload without consuming it");

	check_plan();
	footer();
}

static void
test_msgpack_dispatch(void)
{
	header();
	plan(8);

	/* fixext16, type 9, with 1, -2, the smallest negative subnormal, 0. */
	static const char wire[] = "\xd8\x09\0\0\x80\x3f\0\0\0\xc0"
				   "\x01\0\0\x80\0\0\0\0";
	const char *end = wire + sizeof(wire) - 1;
	const char *cursor = wire;
	ok(mp_check(&cursor, end) == 0 && cursor == end,
	   "mp_check accepts the wire representation");
	static const char expected[] = "embedding([1, -2, -1.40129846e-45, 0])";
	int n = sizeof(expected) - 1;
#ifdef __SSE__
	unsigned int csr = _mm_getcsr();
	if (__builtin_cpu_supports("sse3"))
		_mm_setcsr(csr | _MM_DENORMALS_ZERO_ON);
#endif
	char buf[64];
	cursor = wire;
	ok(mp_snprint_recursion(buf, sizeof(buf), &cursor, 1) == n &&
	   strcmp(buf, expected) == 0 && cursor == end, "print embedding");
	cursor = wire;
	ok(mp_snprint_recursion(buf, 2, &cursor, 1) == n &&
	   strcmp(buf, "e") == 0 && cursor == end,
	   "truncated print reports full length");
	FILE *file = tmpfile();
	fail_unless(file != NULL);
	cursor = wire;
	ok(mp_fprint_recursion(file, &cursor, 1) == n && cursor == end,
	   "print embedding to stream");
	rewind(file);
	ok(fread(buf, 1, sizeof(buf), file) == (size_t)n &&
	   memcmp(buf, expected, n) == 0, "stream contains formatted text");
#ifdef __SSE__
	_mm_setcsr(csr);
#endif
	static const char invalid[] = "\xd6\x09\0\0\x80\x7f";
	cursor = invalid;
	ok(mp_check(&cursor, invalid + sizeof(invalid) - 1) != 0 &&
	   box_error_last() != NULL &&
	   box_error_code(box_error_last()) == ER_INVALID_MSGPACK,
	   "mp_check reports a non-finite embedding as invalid MessagePack");
	const char *payload = invalid + 2;
	cursor = payload;
	ok(mp_snprint_embedding(buf, sizeof(buf), &cursor, 4) == -1 &&
	   cursor == payload, "reject invalid payload");
	cursor = payload;
	ok(mp_fprint_embedding(file, &cursor, 4) == -1 && cursor == payload &&
	   ftell(file) == n, "reject invalid payload before writing");
	fclose(file);
	check_plan();
	footer();
}

static void
test_sql(void)
{
	header();
	plan(4);

	static const char wire[] = "\xd6\x09\0\0\x80\x3f";
	static const char mp_null[] = "\xc0";
	size_t region_svp = box_region_used();
	struct port port;
	port_c_create(&port);
	port_c_add_mp(&port, mp_null, mp_null + sizeof(mp_null) - 1);
	uint32_t count;
	struct Mem *mem = port_get_vdbemem(&port, &count);
	fail_unless(mem != NULL && count == 1);
	port_destroy(&port);

	const char *cursor = wire;
	int cmp;
	ok(mem_cmp_msgpack(mem, &cursor, &cmp, NULL) == -1 &&
	   box_error_last() != NULL &&
	   box_error_code(box_error_last()) == ER_SQL_EXECUTE,
	   "SQL comparison rejects an embedding");
	static const char custom[] = "\xd4\x29x";
	uint32_t len;
	ok(mem_from_mp_ephemeral(mem, custom, &len) == 0 && mem_is_bin(mem) &&
	   len == sizeof(custom) - 1 && mem->n == len &&
	   memcmp(mem->z, custom, len) == 0,
	   "SQL preserves the wire representation of a custom extension");
	cursor = custom;
	ok(mem_cmp_msgpack(mem, &cursor, &cmp, NULL) == 0 && cmp == 0 &&
	   cursor == custom + sizeof(custom) - 1,
	   "SQL compares a custom extension as binary");
	mem_destroy(mem);
	box_region_truncate(region_svp);

	port_c_create(&port);
	port_c_add_mp(&port, wire, wire + sizeof(wire) - 1);
	box_error_clear();
	ok(port_get_vdbemem(&port, &count) == NULL &&
	   box_error_last() != NULL &&
	   box_error_code(box_error_last()) == ER_SQL_EXECUTE,
	   "SQL rejects an embedding returned by a C function");
	port_destroy(&port);

	check_plan();
	footer();
}

int
main(void)
{
	plan(6);
	memory_init();
	fiber_init(fiber_c_invoke);
	msgpack_init();
	port_init();

	test_conversion();
	test_coordinates();
	test_validation();
	test_encode_decode();
	test_msgpack_dispatch();
	test_sql();

	port_free();
	fiber_free();
	memory_free();
	return check_plan();
}
