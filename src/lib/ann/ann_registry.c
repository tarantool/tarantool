/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_backend.h"

#include <string.h>

#ifdef ENABLE_ANN_FLAT
extern const struct ann_backend_ops ann_flat_ops;
#endif
extern const struct ann_backend_ops ann_usearch_ops;

const struct ann_backend_ops *
ann_backend_find(const char *name)
{
	if (name == NULL)
		return NULL;
#ifdef ENABLE_ANN_FLAT
	if (strcmp(name, ann_flat_ops.name) == 0)
		return &ann_flat_ops;
#endif
	if (strcmp(name, ann_usearch_ops.name) == 0)
		return &ann_usearch_ops;
	return NULL;
}
