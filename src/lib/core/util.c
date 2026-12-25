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
#include "trivia/util.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <limits.h>

#include <unicode/utf8.h>
#include <unicode/uchar.h>

#include "say.h"
#include "tweaks.h"

#ifdef ENABLE_ASAN
/** If true then LSAN will not be run on Tarantool exit. */
static bool lsan_is_turned_off = false;
#endif

/** Find a string in an array of strings.
 *
 * @param haystack  Array of strings. Either NULL
 *                  pointer terminated (for arrays of
 *                  unknown size) or of size hmax.
 * @param needle    string to look for
 * @param hmax      the index to use if nothing is found
 *                  also limits the size of the array
 * @return  string index or hmax if the string is not found.
 */
uint32_t
strindex(const char *const *haystack, const char *needle, uint32_t hmax)
{
	for (unsigned index = 0; index != hmax && haystack[index]; index++)
		if (strcasecmp(haystack[index], needle) == 0)
			return index;
	return hmax;
}

/**
 * Same as strindex(), but with a specified length of @a needle.
 * Used, when @a needle is not 0 terminated.
 */
uint32_t
strnindex(const char *const *haystack, const char *needle, uint32_t len,
	  uint32_t hmax)
{
	if (len == 0)
		return hmax;
	for (unsigned index = 0; index != hmax && haystack[index]; index++) {
		if (strncasecmp(haystack[index], needle, len) == 0 &&
		    strlen(haystack[index]) == len)
			return index;
	}
	return hmax;
}

void
close_all_xcpt(int fdc, ...)
{
	unsigned keep[fdc];
	va_list ap;
	struct rlimit nofile;

	va_start(ap, fdc);
	for (int j = 0; j < fdc; j++) {
		keep[j] = va_arg(ap, unsigned);
	}
	va_end(ap);

	if (getrlimit(RLIMIT_NOFILE, &nofile) != 0)
		nofile.rlim_cur = 10000;

	for (unsigned i = 3; i < nofile.rlim_cur; i++) {
		bool found = false;
		for (int j = 0; j < fdc; j++) {
			if (keep[j] == i) {
				found = true;
				break;
			}
		}
		if (!found)
			close(i);
	}
}

/** Allocate and fill an absolute path to a file. */
char *
abspath(const char *filename)
{
	if (filename[0] == '/')
		return xstrdup(filename);

	size_t cwd_size = PATH_MAX;
	char *abspath = xmalloc(cwd_size);
	while (getcwd(abspath, cwd_size) == NULL) {
		if (errno != ERANGE) {
			int saved_errno = errno;
			free(abspath);
			errno = saved_errno;
			return NULL;
		}
		if (cwd_size > SIZE_MAX / 2) {
			free(abspath);
			errno = ENAMETOOLONG;
			return NULL;
		}
		cwd_size *= 2;
		abspath = xrealloc(abspath, cwd_size);
	}

	size_t cwd_len = strlen(abspath);
	size_t filename_len = strlen(filename);
	if (cwd_len > SIZE_MAX - filename_len ||
	    cwd_len + filename_len > SIZE_MAX - 2) {
		free(abspath);
		errno = ENAMETOOLONG;
		return NULL;
	}
	size_t path_size = cwd_len + filename_len + 2;
	abspath = xrealloc(abspath, path_size);
	abspath[cwd_len] = '/';
	memcpy(abspath + cwd_len + 1, filename, filename_len + 1);
	return abspath;
}

/**
 * Make missing directories from @a path.
 * @a path has to be null-terminated.
 * @a path has to be mutable. It allows to avoid copying.
 * However it is guaranteed to be unmodified after execution.
 */
int
mkdirpath(char *path)
{
	char *path_sep = path;
	while (*path_sep == '/') {
		/* Don't create root */
		++path_sep;
	}
	while ((path_sep = strchr(path_sep, '/'))) {
		/* Recursively create path hierarchy */
		*path_sep = '\0';
		int rc = mkdir(path, 0777);
		*path_sep = '/';
		if (rc == -1 && errno != EEXIST)
			return -1;
		++path_sep;
	}
	return 0;
}

char *
int2str(long long int val)
{
	static __thread char buf[22];
	snprintf(buf, sizeof(buf), "%lld", val);
	return buf;
}

#ifndef HAVE_STRLCPY
size_t
strlcpy(char *dst, const char *src, size_t size)
{
	size_t src_len = strlen(src);
	if (size != 0) {
		size_t len = (src_len >= size) ? size - 1 : src_len;
		memcpy(dst, src, len);
		dst[len] = '\0';
	}
	return src_len;
}
#endif

#ifndef HAVE_STRLCAT
size_t
strlcat(char *dst, const char *src, size_t size)
{
	size_t src1_len = strlen(dst);
	size_t src2_len = strlen(src);

	if (src1_len >= size)
		return size + src2_len;

	size_t len = src2_len < size - src1_len ?
		     src2_len : size - src1_len - 1;

	memcpy(dst + src1_len, src, len);
	dst[src1_len + len] = '\0';
	return src1_len + src2_len;
}
#endif

/**
 * Maps a character code to an escaped string or NULL if the character
 * doesn't need to be escaped when encoded in JSON.
 */
const char *const json_char2escape[256] = {
	"\\u0000", "\\u0001", "\\u0002", "\\u0003",
	"\\u0004", "\\u0005", "\\u0006", "\\u0007",
	"\\b", "\\t", "\\n", "\\u000b",
	"\\f", "\\r", "\\u000e", "\\u000f",
	"\\u0010", "\\u0011", "\\u0012", "\\u0013",
	"\\u0014", "\\u0015", "\\u0016", "\\u0017",
	"\\u0018", "\\u0019", "\\u001a", "\\u001b",
	"\\u001c", "\\u001d", "\\u001e", "\\u001f",
	NULL, NULL, "\\\"", NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, "\\\\", NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, "\\u007f",
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
};

/**
 * Maps a character code to an escaped string or NULL if the character
 * doesn't need to be escaped when encoded for syslog according to RFC 3164.
 */
const char *const syslog_char2escape[256] = {
	"\\u0000", "\\u0001", "\\u0002", "\\u0003",
	"\\u0004", "\\u0005", "\\u0006", "\\u0007",
	"\\b", "\\t", "\\n", "\\u000b",
	"\\f", "\\r", "\\u000e", "\\u000f",
	"\\u0010", "\\u0011", "\\u0012", "\\u0013",
	"\\u0014", "\\u0015", "\\u0016", "\\u0017",
	"\\u0018", "\\u0019", "\\u001a", "\\u001b",
	"\\u001c", "\\u001d", "\\u001e", "\\u001f",
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
	NULL, NULL, NULL, NULL, NULL, NULL, NULL, "\\u007f",
	"\\u0080", "\\u0081", "\\u0082", "\\u0083",
	"\\u0084", "\\u0085", "\\u0086", "\\u0087",
	"\\u0088", "\\u0089", "\\u008a", "\\u008b",
	"\\u008c", "\\u008d", "\\u008e", "\\u008f",
	"\\u0090", "\\u0091", "\\u0092", "\\u0093",
	"\\u0094", "\\u0095", "\\u0096", "\\u0097",
	"\\u0098", "\\u0099", "\\u009a", "\\u009b",
	"\\u009c", "\\u009d", "\\u009e", "\\u009f",
	"\\u00a0", "\\u00a1", "\\u00a2", "\\u00a3",
	"\\u00a4", "\\u00a5", "\\u00a6", "\\u00a7",
	"\\u00a8", "\\u00a9", "\\u00aa", "\\u00ab",
	"\\u00ac", "\\u00ad", "\\u00ae", "\\u00af",
	"\\u00b0", "\\u00b1", "\\u00b2", "\\u00b3",
	"\\u00b4", "\\u00b5", "\\u00b6", "\\u00b7",
	"\\u00b8", "\\u00b9", "\\u00ba", "\\u00bb",
	"\\u00bc", "\\u00bd", "\\u00be", "\\u00bf",
	"\\u00c0", "\\u00c1", "\\u00c2", "\\u00c3",
	"\\u00c4", "\\u00c5", "\\u00c6", "\\u00c7",
	"\\u00c8", "\\u00c9", "\\u00ca", "\\u00cb",
	"\\u00cc", "\\u00cd", "\\u00ce", "\\u00cf",
	"\\u00d0", "\\u00d1", "\\u00d2", "\\u00d3",
	"\\u00d4", "\\u00d5", "\\u00d6", "\\u00d7",
	"\\u00d8", "\\u00d9", "\\u00da", "\\u00db",
	"\\u00dc", "\\u00dd", "\\u00de", "\\u00df",
	"\\u00e0", "\\u00e1", "\\u00e2", "\\u00e3",
	"\\u00e4", "\\u00e5", "\\u00e6", "\\u00e7",
	"\\u00e8", "\\u00e9", "\\u00ea", "\\u00eb",
	"\\u00ec", "\\u00ed", "\\u00ee", "\\u00ef",
	"\\u00f0", "\\u00f1", "\\u00f2", "\\u00f3",
	"\\u00f4", "\\u00f5", "\\u00f6", "\\u00f7",
	"\\u00f8", "\\u00f9", "\\u00fa", "\\u00fb",
	"\\u00fc", "\\u00fd", "\\u00fe", "\\u00ff"
};

/**
 * If set, json_encode_char() will also escape '/'.
 */
bool json_escape_forward_slash;
TWEAK_BOOL(json_escape_forward_slash);

typedef const char *
(*str_escape_char_f)(char c);

/**
 * Escape special characters in @a data to @a buf using custom escape rules,
 * defined in @a escape_func.
 */
static int
str_escape(char *buf, int size, const char *data, str_escape_char_f escape_func)
{
	int total = 0;
	int data_len = strlen(data);
	for (int i = 0; i < data_len; i++) {
		char c = data[i];
		const char *escstr = escape_func(c);
		if (escstr != NULL) {
			SNPRINT(total, snprintf, buf, size, "%s", escstr);
		} else {
			SNPRINT(total, snprintf, buf, size, "%c", c);
		}
	}
	return total;
}

int
json_escape(char *buf, int size, const char *data)
{
	return str_escape(buf, size, data, json_escape_char);
}

int
json_syslog_escape(char *buf, int size, const char *data)
{
	return str_escape(buf, size, data, json_syslog_escape_char);
}

/**
 * Escape special characters in @a buf in-place using custom escape rules,
 * defined in @a escape_func.
 */
static int
str_escape_inplace(char *buf, int size, str_escape_char_f escape_func)
{
	/* We need at least one byte for the null terminator later. */
	if (buf == NULL || size <= 0)
		return 0;

	int total = 0;
	int data_len = 0;

	/*
	 * Calculate the length of the string and the escaped string in on go.
	 * If the buffer is not large enough, we will "truncate" the input
	 * string, so the escaped string will fit into the buffer.
	 */
	for (char *p = buf; p < buf + size && *p != '\0'; p++) {
		char c = *p;
		const char *esc_str = escape_func(c);
		int esc_len = esc_str != NULL ? strlen(esc_str) : 1;

		if (total + esc_len >= size) {
			break;
		}

		total += esc_len;
		data_len++;
	}

	/* Write the null terminator. */
	assert(total + 1 <= size); /* Guaranteed by the loop above. */
	buf[total + 1] = '\0';

	/* Write the escaped string from the end to the beginning. */
	char *pw = buf + total;
	int written = 0;
	for (char *pr = buf + data_len - 1; pr >= buf; --pr) {
		char c = *pr;
		const char *esc_str = escape_func(c);

		if (esc_str != NULL) {
			int esc_len = strlen(esc_str);
			pw -= esc_len;
			assert(pw > pr - 1);
			memcpy(pw, esc_str, esc_len);
			written += esc_len;
		} else {
			pw--;
			assert(pw > pr - 1);
			*pw = c;
			written++;
		}
	}

	assert(pw <= buf);
	assert(written == total);
	return written;
}

int
json_escape_inplace(char *buf, int size)
{
	return str_escape_inplace(buf, size, json_escape_char);
}

int
syslog_escape_inplace(char *buf, int size)
{
	return str_escape_inplace(buf, size, syslog_escape_char);
}

int
json_syslog_escape_inplace(char *buf, int size)
{
	return str_escape_inplace(buf, size, json_syslog_escape_char);
}

const char *precision_fmts[] = {
	"%.0lg", "%.1lg", "%.2lg", "%.3lg", "%.4lg", "%.5lg", "%.6lg", "%.7lg",
	"%.8lg", "%.9lg", "%.10lg", "%.11lg", "%.12lg", "%.13lg", "%.14lg"
};

void
fpconv_check()
{
	char buf[8];

	snprintf(buf, sizeof(buf), "%g", 0.5);

	/* Failing this test might imply the platform has a buggy dtoa
	 * implementation or wide characters */
	assert(buf[0] == '0' && buf[2] == '5' && buf[3] == 0);

	/*
	 * Currently Tarantool doesn't support user locales (see main()).
	 * Just check that locale decimal point is '.'.
	 */
	assert(buf[1] == '.');
}

#define EXP2_53 9007199254740992.0      /* 2.0 ^ 53 */
#define EXP2_63 9223372036854775808.0   /* 2.0 ^ 63 */
#define EXP2_64 1.8446744073709552e+19  /* 2.0 ^ 64 */

int
double_compare_uint64(double lhs, uint64_t rhs, int k)
{
	assert(k==1 || k==-1);
	/*
	 * IEEE double represents 2^N precisely.
	 * The value below is 2^53.  If a double exceeds this threshold,
	 * there's no fractional part. Moreover, the "next" float is
	 * 2^53+2, i.e. there's not enough precision to encode even some
	 * "odd" integers.
	 * Note: ">=" is important, see next block.
	 */
	if (lhs >= EXP2_53) {
		/*
		 * The value below is 2^64.
		 * Note: UINT64_MAX is 2^64-1, hence ">="
		 */
		if (lhs >= EXP2_64)
			return k;
		/* Within [2^53, 2^64) double->uint64_t is lossless. */
		assert((double)(uint64_t)lhs == lhs);
		return k*COMPARE_RESULT((uint64_t)lhs, rhs);
	}
	/*
	 * According to the IEEE 754 the double format is the
	 * following:
	 * +------+----------+----------+
	 * | sign | exponent | fraction |
	 * +------+----------+----------+
	 *  1 bit    11 bits    52 bits
	 * If the exponent is 0x7FF, the value is a special one.
	 * Special value can be NaN, +inf and -inf.
	 * If the fraction == 0, the value is inf. Sign depends on
	 * the sign bit.
	 * If the first bit of the fraction is 1, the value is the
	 * quiet NaN, else the signaling NaN.
	 */
	if (!isnan(lhs)) {
		/*
		 * lhs is a number or inf.
		 * If RHS < 2^53, uint64_t->double is lossless.
		 * Otherwize the value may get rounded.	 It's
		 * unspecified whether it gets rounded up or down,
		 * i.e. the conversion may yield 2^53 for a
		 * RHS > 2^53. Since we've aready ensured that
		 * LHS < 2^53, the result is still correct even if
		 * rounding happens.
		 */
		assert(lhs < EXP2_53);
		assert(rhs > (uint64_t)EXP2_53 || (uint64_t)(double)rhs == rhs);
		return k*COMPARE_RESULT(lhs, (double)rhs);
	}
	/*
	 * Lhs is NaN. We assume all NaNs to be less than any
	 * number.
	 */
	return -k;
}

int
double_compare_nint64(double lhs, int64_t rhs, int k)
{
	assert(rhs < 0);
	assert(k==1 || k==-1);
	if (lhs <= -EXP2_53) {
		assert((int64_t)-EXP2_63 == INT64_MIN);
		if (lhs < -EXP2_63)
			return -k;
		assert((double)(int64_t)lhs == lhs);
		return k*COMPARE_RESULT((int64_t)lhs, rhs);
	}
	if (!isnan(lhs)) {
		assert(rhs < (int64_t)-EXP2_53 || (int64_t)(double)rhs == rhs);
		return k*COMPARE_RESULT(lhs, (double)rhs);
	}
	return -k;
}

void
thread_sleep(double sec)
{
	uint64_t ns = (uint64_t)(sec * 1000000000);
	assert(ns > 0);
	struct timespec req;
	struct timespec next;
	req.tv_sec = ns / 1000000000;
	req.tv_nsec = ns % 1000000000;
	assert(req.tv_nsec < 1000000000);
	int rc;
	while ((rc = nanosleep(&req, &next)) == -1 && errno == EINTR)
		req = next;
	assert(rc == 0);
	(void)rc;
}

/*
 * 32 4 kilobyte pages seems to be the limit for a single environment variable
 * or argv element set by the kernel. We use that to limit maximum buffer size
 * allocated for an env variable.
 */
#define MAX_ENV_VAR_SIZE 131072

char *
getenv_safe(const char *name, char *buf, size_t buf_size)
{
	assert(buf != NULL || buf_size == 0);
	assert(name != NULL);

	char *var = getenv(name);
	if (var == NULL)
		return NULL;
	if (buf == NULL)
		buf_size = MAX_ENV_VAR_SIZE;
	size_t var_len = strnlen(var, buf_size);
	if (var_len >= buf_size) {
		say_warn("Ignoring environment variable %s because its value "
			 "is too long (>= %zu)", name, buf_size);
		return NULL;
	}
	char *alloc_buf = NULL;
	if (buf == NULL) {
		alloc_buf = xmalloc(var_len + 1);
		buf = alloc_buf;
	}
	memcpy(buf, var, var_len + 1);
	/*
	 * The value could have changed during copying so we reset the
	 * terminating zero explicitly to avoid out-of-bounds access.
	 * The returned value may still be malformed, intentionally, for
	 * example, but there's nothing we can really do about it. The user must
	 * check that the returned value is valid for his use.
	 */
	buf[var_len] = '\0';
	return buf;
}

char *
strtolower(char *s)
{
	for (size_t i = 0; s[i] != '\0'; ++i)
		s[i] = (char)tolower(s[i]);
	return s;
}

char *
strtolowerdup(const char *s)
{
	size_t len = strlen(s);
	char *lowercase = xmalloc(len + 1);
	for (size_t i = 0; i < len; ++i)
		lowercase[i] = (char)tolower(s[i]);
	lowercase[len] = '\0';
	return lowercase;
}

char *
strtoupper(char *s)
{
	for (size_t i = 0; s[i] != '\0'; ++i)
		s[i] = (char)toupper(s[i]);
	return s;
}

char *
strtoupperdup(const char *s)
{
	size_t len = strlen(s);
	char *uppercase = xmalloc(len + 1);
	for (size_t i = 0; i < len; ++i)
		uppercase[i] = (char)toupper(s[i]);
	uppercase[len] = '\0';
	return uppercase;
}

#ifdef ENABLE_ASAN

/** The function is called by LSAN to check if it should report leaks. */
int
__lsan_is_turned_off(void)
{
	return lsan_is_turned_off ? 1 : 0;
}

void
lsan_turn_off(void)
{
	lsan_is_turned_off = true;
}

#endif
