/* NPUs on Linux: the kernel lists them under /sys/class/accel.
 *
 * That folder also holds accelerator cards with memory of their own. How much
 * is not in there, so only drivers known to work out of system RAM are
 * listed; anything else is left out instead of being described wrongly.
 *
 * Status: tested with a made-up folder tree. No real NPU has been seen yet. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#endif

#include "probe.h"

#include <stdio.h>
#include <string.h>

#if defined(_WIN32)
int an_linux_npus(const char *sysfs, uint64_t ram_bytes, an_accel *out, int max)
{
    (void)sysfs;
    (void)ram_bytes;
    (void)out;
    (void)max;
    return 0;
}
#else
#include <unistd.h>

static const char *const SHARES_RAM[] = {"intel_vpu", "amdxdna", "rocket", "ethosu"};

/* The last component of what a link points to. */
static int link_name(const char *path, char *out, size_t outlen)
{
    char buf[1024];
    ssize_t n = readlink(path, buf, sizeof(buf) - 1);
    if (n <= 0) return -1;
    buf[n] = '\0';
    const char *base = strrchr(buf, '/');
    return an_strlcpy(out, base ? base + 1 : buf, outlen) == 0 ? 0 : -1;
}

int an_linux_npus(const char *sysfs, uint64_t ram_bytes, an_accel *out, int max)
{
    int n = 0;
    for (int i = 0; i < 64 && n < max; i++) { /* the kernel numbers them from 0; a gap is possible */
        char path[512], driver[64], device[128];
        unsigned dom, bus, dev, fn;
        int known = 0;
        snprintf(path, sizeof(path), "%s/class/accel/accel%d/device/driver", sysfs, i);
        if (link_name(path, driver, sizeof(driver)) != 0) continue;
        for (size_t k = 0; k < sizeof(SHARES_RAM) / sizeof(SHARES_RAM[0]); k++)
            if (strcmp(driver, SHARES_RAM[k]) == 0) known = 1;
        if (!known) continue;
        an_accel *g = &out[n++];
        memset(g, 0, sizeof(*g));
        g->npu = 1;
        g->shares_ram = 1;
        g->shared_bytes = ram_bytes / 2u; /* the usual limit for a device; drivers do not state one */
        snprintf(g->name, sizeof(g->name), "NPU (%s)", driver);
        snprintf(path, sizeof(path), "%s/class/accel/accel%d/device", sysfs, i);
        if (link_name(path, device, sizeof(device)) == 0 && sscanf(device, "%x:%x:%x.%x", &dom, &bus, &dev, &fn) == 4)
            g->location = an_pci_location(dom, bus, dev, fn);
    }
    return n;
}
#endif
