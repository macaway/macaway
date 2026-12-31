/* Allocator for the memory shared with the VM ("the pool"). From weaselway/wulkand. */
#ifndef WK_POOL_H
#define WK_POOL_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

struct wk_block {
   atomic_int refs;
   uint64_t offset; /* in the pool */
   uint64_t size;   /* a multiple of the page size */
   uint8_t *ptr;    /* page aligned, so the driver can import it */
};

void wk_pool_init(void *base, uint64_t size);

/* Returns zeroed memory with one reference, or NULL if the pool is full. */
struct wk_block *wk_pool_alloc(uint64_t size);
struct wk_block *wk_block_ref(struct wk_block *block);
void wk_block_unref(struct wk_block *block); /* NULL is fine */

/* The bytes in use, and the end of the highest block so far: memory above it was never used. */
void wk_pool_usage(uint64_t *used, uint64_t *high_water);

#endif
