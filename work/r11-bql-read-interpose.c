#define _DARWIN_C_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>

typedef int (*transfer_read_fn)(void*, uint32_t, uint32_t, const void*, void*);
typedef void (*bql_fn)(void);
extern int rutabaga_resource_transfer_read(void*, uint32_t, uint32_t, const void*, void*) __attribute__((weak_import));

static transfer_read_fn real_transfer_read;
static bql_fn bql_unlock_fn;
static bql_fn bql_lock_fn;
static int enabled;
static int initialized;

__attribute__((constructor)) static void r11_loaded(void) {
    if (getenv("REKINDLE_R11_BQL_READ_INTERPOSE"))
        fprintf(stderr, "r11-bql-read-interpose loaded\n");
}

static void init_once(void) {
    if (initialized) return;
    initialized = 1;
    const char* e = getenv("REKINDLE_R11_BQL_READ_INTERPOSE");
    enabled = e && e[0] == '1';
    real_transfer_read = (transfer_read_fn)dlsym(RTLD_NEXT, "rutabaga_resource_transfer_read");
    bql_unlock_fn = (bql_fn)dlsym(RTLD_DEFAULT, "bql_unlock");
    bql_lock_fn = (bql_fn)dlsym(RTLD_DEFAULT, "bql_lock_impl");
    if (enabled) {
        fprintf(stderr, "r11-bql-read-interpose enabled real=%p unlock=%p lock=%p\n",
                (void*)real_transfer_read, (void*)bql_unlock_fn, (void*)bql_lock_fn);
    }
}

static int r11_transfer_read(void* rutabaga, uint32_t ctx_id,
                             uint32_t resource_id, const void* transfer,
                             void* iovecs) {
    init_once();
    if (!real_transfer_read) {
        real_transfer_read = (transfer_read_fn)dlsym(RTLD_NEXT, "rutabaga_resource_transfer_read");
    }
    if (enabled && bql_unlock_fn && bql_lock_fn) bql_unlock_fn();
    int result = real_transfer_read(rutabaga, ctx_id, resource_id, transfer, iovecs);
    if (enabled && bql_unlock_fn && bql_lock_fn) bql_lock_fn();
    return result;
}

/* dyld only applies symbol interposition reliably when the tuple is placed in
 * __DATA,__interpose; exporting a same-named symbol is insufficient for calls
 * from a dlopen'ed Rust FFI image. */
struct r11_interpose_pair { const void* replacement; const void* original; };
__attribute__((used, section("__DATA,__interpose")))
static const struct r11_interpose_pair r11_pair = {
    (const void*)r11_transfer_read,
    (const void*)rutabaga_resource_transfer_read,
};
