/* Internal: what a platform has to find out about its GPUs and NPUs, and the
 * shared step that turns it into devices and memory domains. Kept apart from
 * the platform calls so the tests can describe machines we do not have. */
#ifndef MEDIATOROS_PROBE_H
#define MEDIATOROS_PROBE_H

#include "mediatoros/caps.h"

#if defined(_WIN32)
/* A function from a DLL in the system folder, NULL if there is none. */
typedef void (*an_windows_any_fn)(void);
an_windows_any_fn an_windows_fn(const char *dll, const char *name);
#endif

/* Never 0, which means unknown: nothing we look for sits in slot 0:0.0. */
static inline uint64_t an_pci_location(uint32_t domain, uint32_t bus, uint32_t dev, uint32_t fn)
{
    return (uint64_t)domain << 16 | bus << 8 | dev << 3 | fn;
}

typedef struct {
    char name[388];        /* UTF-8; shortened to fit an_device.name */
    int shares_ram;        /* works out of system RAM (integrated) instead of memory of its own */
    uint64_t own_bytes;    /* its own memory; with shares_ram, RAM set aside for it at boot,
                              which the OS leaves out of the total it reports */
    uint64_t shared_bytes; /* most ordinary RAM the OS lets it use */
    unsigned lanes;        /* SIMD lanes on the whole chip, 0 = unknown */
    uint64_t location;     /* same value = same physical device, 0 = unknown */
    int npu;               /* 1 for an NPU, 0 for a GPU */
    uint64_t handle;       /* how the platform finds it again */
} an_accel;

/* Adds accelerators to a system whose domain 0 is system RAM with a bandwidth
 * set, ordered by location so their ids do not depend on the order they were
 * found in. Leaves out one that was listed before, one without memory, and
 * those the tables have no room for. Returns how many were added; from[k] (if
 * from is not NULL) is the index in g of the one that became the k-th. */
int an_system_add_accels(an_system *s, const an_accel *g, int n, int *from);

/* Replaces a device's guessed speed with a measured one. */
void an_system_set_measured(an_system *s, int dev, double read_gbs, double gflops);

/* Per platform; each returns how many entries it filled. ram_bytes is the size
 * of system RAM. an_vulkan_gpus is what Linux uses, and is built on Windows
 * too so the tests can compare it with what Windows itself says. */
int an_windows_gpus(an_accel *out, int max);
int an_windows_npus(an_accel *out, int max);
int an_windows_dxcore_gpus(an_accel *out, int max); /* only for the tests: shows that listing NPUs works */
int an_vulkan_gpus(an_accel *out, int max);
int an_linux_npus(const char *sysfs, uint64_t ram_bytes, an_accel *out, int max);
int an_metal_gpus(an_accel *out, int max);

/* Measures a GPU from an_windows_gpus: reading its memory, and fp32
 * multiply-adds. Takes about half a second. Returns 0, or -1 if it cannot. */
int an_windows_gpu_bench(const an_accel *g, double *read_gbs, double *gflops);

#endif
