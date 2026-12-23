/* GPUs through Vulkan: how they are found on Linux.
 *
 * Only what is needed to list devices is declared here, so there is nothing
 * to install to build this, and the library is loaded at run time, so the
 * program starts on machines without it. Also built on Windows, where the
 * tests compare it with what Windows itself reports.
 *
 * Status: tested with one integrated GPU (on Windows) and with a software
 * driver on Linux, which must be left out. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#endif

#include "probe.h"

#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define VKCALL __stdcall
typedef void(VKCALL *vk_fn)(void);
#define LOAD(name) (vk_fn) an_windows_fn("vulkan-1.dll", name)
#elif defined(__linux__)
#include <dlfcn.h>
#define VKCALL
typedef void (*vk_fn)(void);
#endif

#if defined(_WIN32) || defined(__linux__)

typedef struct vk_instance_t *vk_instance;
typedef struct vk_phys_t *vk_phys;

typedef struct {
    int32_t type; /* 0 */
    const void *next;
    const char *app;
    uint32_t app_version;
    const char *engine;
    uint32_t engine_version, api_version;
} vk_app_info;

typedef struct {
    int32_t type; /* 1 */
    const void *next;
    uint32_t flags;
    const vk_app_info *app;
    uint32_t n_layers;
    const char *const *layers;
    uint32_t n_ext;
    const char *const *ext;
} vk_instance_info;

typedef struct {
    int32_t type; /* 1000059001 */
    void *next;
    struct {
        uint32_t api, driver, vendor, device;
        int32_t type;
        char name[256];
        uint8_t cache_id[16];
        uint64_t limits[63]; /* not used here */
        uint32_t sparse[5];
    } p;
} vk_props2;

typedef struct {
    int32_t type; /* 1000212000 */
    void *next;
    uint32_t domain, bus, device, function;
} vk_pci;

typedef struct {
    uint32_t n_types;
    struct {
        uint32_t flags, heap;
    } types[32];
    uint32_t n_heaps;
    struct {
        uint64_t size;
        uint32_t flags; /* 1 = the device's own memory */
    } heaps[16];
} vk_mem;

_Static_assert(sizeof(((vk_props2 *)0)->p) == 824 && sizeof(vk_mem) == 520, "layouts are fixed by the Vulkan headers");

enum { VK_INTEGRATED = 1, VK_DISCRETE = 2, VK_VIRTUAL = 3 }; /* 4 is a driver that runs on the CPU */

typedef vk_fn(VKCALL *vk_get_fn)(vk_instance, const char *);
typedef int32_t(VKCALL *vk_create_fn)(const vk_instance_info *, const void *, vk_instance *);
typedef void(VKCALL *vk_destroy_fn)(vk_instance, const void *);
typedef int32_t(VKCALL *vk_list_fn)(vk_instance, uint32_t *, vk_phys *);
typedef void(VKCALL *vk_props_fn)(vk_phys, vk_props2 *);
typedef void(VKCALL *vk_mem_fn)(vk_phys, vk_mem *);

static vk_get_fn vulkan_entry(void)
{
#if defined(_WIN32)
    return (vk_get_fn)LOAD("vkGetInstanceProcAddr");
#else
    /* never closed: drivers do not all survive being unloaded */
    void *lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    vk_get_fn fn = NULL;
    void *sym = lib ? dlsym(lib, "vkGetInstanceProcAddr") : NULL;
    memcpy(&fn, &sym, sizeof(fn)); /* C has no cast from an object pointer to a function */
    return fn;
#endif
}

int an_vulkan_gpus(an_accel *out, int max)
{
    vk_get_fn get = vulkan_entry();
    vk_create_fn create = get ? (vk_create_fn)get(NULL, "vkCreateInstance") : NULL;
    vk_app_info app = {0, NULL, "mediatoros", 0, NULL, 0, (1u << 22) | (1u << 12)}; /* 1.1 */
    vk_instance_info info = {1, NULL, 0, &app, 0, NULL, 0, NULL};
    vk_instance inst = NULL;
    vk_phys phys[32];
    uint32_t count = 32;
    int n = 0;
    if (!create || create(&info, NULL, &inst) != 0 || !inst) return 0;
    vk_destroy_fn destroy = (vk_destroy_fn)get(inst, "vkDestroyInstance");
    vk_list_fn list = (vk_list_fn)get(inst, "vkEnumeratePhysicalDevices");
    vk_props_fn props = (vk_props_fn)get(inst, "vkGetPhysicalDeviceProperties2");
    vk_mem_fn memory = (vk_mem_fn)get(inst, "vkGetPhysicalDeviceMemoryProperties");
    if (!list || !props || !memory || list(inst, &count, phys) < 0) count = 0;
    for (uint32_t i = 0; i < count && n < max; i++) {
        vk_pci pci = {1000212000, NULL, UINT32_MAX, 0, 0, 0}; /* a driver that cannot say leaves it alone */
        vk_props2 pr;
        vk_mem mem;
        uint64_t own = 0, all = 0;
        memset(&pr, 0, sizeof(pr));
        memset(&mem, 0, sizeof(mem));
        pr.type = 1000059001;
        pr.next = &pci;
        props(phys[i], &pr);
        memory(phys[i], &mem);
        if (pr.p.type != VK_INTEGRATED && pr.p.type != VK_DISCRETE && pr.p.type != VK_VIRTUAL) continue;
        for (uint32_t h = 0; h < mem.n_heaps && h < 16; h++) {
            if (mem.heaps[h].size > UINT64_MAX - all) continue;
            all += mem.heaps[h].size;
            /* the largest: a small second one is a window onto the same memory */
            if ((mem.heaps[h].flags & 1u) && mem.heaps[h].size > own) own = mem.heaps[h].size;
        }
        an_accel *g = &out[n++];
        memset(g, 0, sizeof(*g));
        pr.p.name[sizeof(pr.p.name) - 1] = '\0';
        an_strlcpy(g->name, pr.p.name, sizeof(g->name));
        g->shares_ram = pr.p.type == VK_INTEGRATED;
        /* for an integrated GPU the heaps are all RAM; what part of it the OS
         * already leaves out of its total is not known here */
        g->own_bytes = g->shares_ram ? 0 : own;
        g->shared_bytes = g->shares_ram ? all : all - own;
        if (pci.domain != UINT32_MAX) g->location = an_pci_location(pci.domain, pci.bus, pci.device, pci.function);
    }
    if (destroy) destroy(inst, NULL);
    return n;
}
#else
int an_vulkan_gpus(an_accel *out, int max)
{
    (void)out;
    (void)max;
    return 0;
}
#endif
