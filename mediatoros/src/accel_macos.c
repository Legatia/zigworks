/* GPUs on macOS, through Metal. Metal is an Objective-C library; the few
 * messages needed are sent through the Objective-C runtime, so this stays C.
 *
 * Status: compiles. It has never been run: no Mac was at hand. */
#include "probe.h"

#include <string.h>

#if defined(__APPLE__)
#include <dlfcn.h>

typedef void *id_t_;
typedef void *sel_t_;

static void load(void *lib, const char *name, void *fn, size_t size)
{
    void *sym = lib ? dlsym(lib, name) : NULL;
    memcpy(fn, &sym, size); /* C has no cast from an object pointer to a function */
}
#define LOAD(lib, name, fn) load(lib, name, &(fn), sizeof(fn))

int an_metal_gpus(an_accel *out, int max)
{
    void *objc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOW);
    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_NOW);
    /* the runtime has one entry point, called with the types of each message */
    id_t_ (*send_id)(id_t_, sel_t_);
    id_t_ (*send_at)(id_t_, sel_t_, unsigned long);
    uint64_t (*send_u64)(id_t_, sel_t_);
    signed char (*send_bool)(id_t_, sel_t_);
    const char *(*send_str)(id_t_, sel_t_);
    void (*send_void)(id_t_, sel_t_);
    sel_t_ (*sel)(const char *);
    void *(*pool_push)(void);
    void (*pool_pop)(void *);
    id_t_ (*copy_all)(void);
    int n = 0;
    LOAD(objc, "objc_msgSend", send_id);
    LOAD(objc, "objc_msgSend", send_at);
    LOAD(objc, "objc_msgSend", send_u64);
    LOAD(objc, "objc_msgSend", send_bool);
    LOAD(objc, "objc_msgSend", send_str);
    LOAD(objc, "objc_msgSend", send_void);
    LOAD(objc, "sel_registerName", sel);
    LOAD(objc, "objc_autoreleasePoolPush", pool_push);
    LOAD(objc, "objc_autoreleasePoolPop", pool_pop);
    LOAD(metal, "MTLCopyAllDevices", copy_all);
    if (!send_id || !sel || !pool_push || !pool_pop || !copy_all) return 0;
    void *pool = pool_push();
    id_t_ all = copy_all();
    unsigned long count = all ? (unsigned long)send_u64(all, sel("count")) : 0;
    for (unsigned long i = 0; i < count && n < max; i++) {
        id_t_ dev = send_at(all, sel("objectAtIndex:"), i);
        id_t_ name = send_id(dev, sel("name"));
        const char *utf8 = name ? send_str(name, sel("UTF8String")) : NULL;
        uint64_t bytes = send_u64(dev, sel("recommendedMaxWorkingSetSize"));
        an_accel *g = &out[n++];
        memset(g, 0, sizeof(*g));
        an_strlcpy(g->name, utf8 ? utf8 : "GPU", sizeof(g->name));
        g->shares_ram = send_bool(dev, sel("hasUnifiedMemory")) != 0;
        g->own_bytes = g->shares_ram ? 0 : bytes;
        g->shared_bytes = g->shares_ram ? bytes : 0;
        g->location = send_u64(dev, sel("registryID"));
    }
    if (all) send_void(all, sel("release"));
    pool_pop(pool);
    return n;
}
#else
int an_metal_gpus(an_accel *out, int max)
{
    (void)out;
    (void)max;
    return 0;
}
#endif
