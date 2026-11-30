/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdint.h>

/** Immutable HNSW settings passed through ann_config.algorithm. */
struct ann_hnsw_config {
	/** Maximum outgoing graph connections per node. */
	uint32_t connectivity;
	/** Construction traversal width. */
	uint32_t expansion_add;
	/** Default search traversal width. */
	uint32_t expansion_search;
};
