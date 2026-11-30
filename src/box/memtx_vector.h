/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

struct index;
struct index_def;
struct memtx_engine;
struct port;

/** Server resource policy, independent of any particular embedding model. */
enum { MEMTX_VECTOR_MAX_DIMENSION = 4096 };

/** Create one empty secondary index for an embedding field. */
struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def);

/** Select and prepare a bounded batch of neighbor tuples. */
int
memtx_vector_index_select(struct index *index, const char *key,
			  uint32_t limit, bool pagination, struct port *port);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
