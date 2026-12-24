/* Live probe of the host.
 *
 * Finds the CPU, system RAM, GPUs and NPUs and, optionally, measures them.
 * Each platform's way of finding GPUs and NPUs is in its own accel_*.c; what
 * they report becomes devices and memory domains here. Only Windows measures
 * GPUs; elsewhere their speed is a guess. NPUs are never measured.
 *
 * Platform status: the Linux and Windows paths are built and tested. The
 * __APPLE__ branches compile but have not been run.
 */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "probe.h"

#include <stdio.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#elif defined(__APPLE__)
#include <sys/sysctl.h>
#include <sys/types.h>
#include <sys/utsname.h>
#else
#include <sys/utsname.h>
#endif

static const char *os_name(void)
{
#if defined(_WIN32)
    return "windows";
#elif defined(__APPLE__)
    return "macos";
#elif defined(__linux__)
    return "linux";
#else
    return "unknown";
#endif
}

static void arch_name(char *out, size_t n)
{
#if defined(_WIN32)
#if defined(_M_ARM64) || defined(__aarch64__)
    an_strlcpy(out, "arm64", n);
#else
    an_strlcpy(out, "x86_64", n);
#endif
#else
    struct utsname u;
    if (uname(&u) == 0) an_strlcpy(out, u.machine, n);
    else an_strlcpy(out, "unknown", n);
#endif
}

#if !defined(_WIN32) && !defined(__APPLE__)
static uint64_t meminfo_bytes(const char *entry)
{
    FILE *f = fopen("/proc/meminfo", "r");
    char line[256];
    uint64_t kb = 0;
    if (!f) return 0;
    while (kb == 0 && fgets(line, sizeof(line), f)) {
        unsigned long long v;
        if (sscanf(line, entry, &v) == 1) kb = (uint64_t)v;
    }
    fclose(f);
    return kb * 1024u;
}
#endif

static uint64_t total_ram_bytes(void)
{
#if defined(_WIN32)
    MEMORYSTATUSEX st;
    st.dwLength = sizeof(st);
    return GlobalMemoryStatusEx(&st) ? (uint64_t)st.ullTotalPhys : 0;
#elif defined(__APPLE__)
    uint64_t v = 0;
    size_t len = sizeof(v);
    return sysctlbyname("hw.memsize", &v, &len, NULL, 0) == 0 ? v : 0;
#else
    return meminfo_bytes("MemTotal: %llu kB");
#endif
}

uint64_t an_ram_available(void)
{
#if defined(_WIN32)
    MEMORYSTATUSEX st;
    st.dwLength = sizeof(st);
    return GlobalMemoryStatusEx(&st) ? (uint64_t)st.ullAvailPhys : 0;
#elif defined(__APPLE__)
    return 0;
#else
    return meminfo_bytes("MemAvailable: %llu kB");
#endif
}

static void cpu_name(char *out, size_t n)
{
    an_strlcpy(out, "CPU", n);
#if defined(__APPLE__)
    {
        char buf[128];
        size_t len = sizeof(buf);
        if (sysctlbyname("machdep.cpu.brand_string", buf, &len, NULL, 0) == 0) an_strlcpy(out, buf, n);
    }
#elif defined(__linux__)
    {
        FILE *f = fopen("/proc/cpuinfo", "r");
        char line[512];
        if (!f) return;
        while (fgets(line, sizeof(line), f)) {
            if (strncmp(line, "model name", 10) == 0 || strncmp(line, "Model", 5) == 0) {
                char *c = strchr(line, ':');
                if (!c) continue;
                c++;
                while (*c == ' ' || *c == '\t') c++;
                c[strcspn(c, "\r\n")] = '\0';
                if (*c) an_strlcpy(out, c, n);
                break;
            }
        }
        fclose(f);
    }
#elif defined(_WIN32)
    {
        WCHAR w[128];
        DWORD len = sizeof(w);
        char buf[4 * 128];
        if (RegGetValueW(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", L"ProcessorNameString",
                         RRF_RT_REG_SZ, NULL, w, &len) == ERROR_SUCCESS &&
            WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, (int)sizeof(buf), NULL, NULL) > 0) {
            char *p = buf + strspn(buf, " ");
            for (size_t k = strlen(p); k > 0 && p[k - 1] == ' '; k--) p[k - 1] = '\0';
            if (*p) an_strlcpy(out, p, n);
        }
    }
#endif
    out[an_utf8_valid_len(out, strlen(out))] = '\0'; /* no half character at the cut */
}

/* ---------- GPUs and NPUs ---------------------------------------------- */

/* Speeds the platform does not report. All are guesses, meant to be low.
 * The one GPU measured so far, integrated with 512 lanes, reached about 400
 * GFLOPS, or 0.8 per lane. No NPU has been measured. */
#define GUESS_GFLOPS_PER_LANE 0.5
#define GUESS_GPU_GFLOPS 100.0 /* when the number of lanes is unknown */
#define GUESS_VRAM_GBS 100.0
#define GUESS_NPU_GFLOPS 300.0

int an_system_add_accels(an_system *s, const an_accel *g, int n, int *from)
{
    int added = 0, n_gpu = 0, n_npu = 0;
    int order[4 * AN_MAX_DEVICES];
    if (n > 4 * AN_MAX_DEVICES) n = 4 * AN_MAX_DEVICES;
    /* GPUs before NPUs, each by location. The unknown ones go last, and stay
     * in the order the platform gave. */
    for (int i = 0; i < n; i++) {
        int at = i;
        for (; at > 0; at--) {
            const an_accel *p = &g[order[at - 1]];
            if (p->npu != g[i].npu ? !p->npu : p->location - 1 <= g[i].location - 1) break; /* 0 wraps to the largest */
            order[at] = order[at - 1];
        }
        order[at] = i;
    }
    for (int k = 0; k < n && s->n_devices < AN_MAX_DEVICES; k++) {
        const an_accel *a = &g[order[k]];
        int seen = 0, dom = 0;
        for (int q = 0; q < k; q++)
            if (a->location && g[order[q]].location == a->location) seen = 1;
        if (seen) continue;

        uint64_t limit;
        if (a->shares_ram) {
            an_mem_domain *ram = &s->domain[0];
            ram->bytes += a->own_bytes;
            limit = a->own_bytes + a->shared_bytes;
            if (limit > ram->bytes) limit = ram->bytes;
            if (limit == 0) continue;
        } else {
            if (a->own_bytes == 0 || s->n_domains >= AN_MAX_DOMAINS) continue;
            dom = s->n_domains++;
            an_mem_domain *vram = &s->domain[dom];
            memset(vram, 0, sizeof(*vram));
            if (dom == 1) an_strlcpy(vram->id, "vram", sizeof(vram->id));
            else snprintf(vram->id, sizeof(vram->id), "vram%d", dom - 1);
            vram->bytes = a->own_bytes;
            vram->bandwidth_gbs = GUESS_VRAM_GBS;
            limit = vram->bytes - vram->bytes / 10u; /* the desktop and other programs need some */
        }

        an_device *d = &s->dev[s->n_devices++];
        memset(d, 0, sizeof(*d));
        if (a->npu) snprintf(d->id, sizeof(d->id), "npu%d", n_npu++);
        else snprintf(d->id, sizeof(d->id), "gpu%d", n_gpu++);
        an_strlcpy(d->name, a->name[0] ? a->name : (a->npu ? "NPU" : "GPU"), sizeof(d->name));
        d->name[an_utf8_valid_len(d->name, strlen(d->name))] = '\0'; /* no half character at the cut */
        d->kind = a->npu ? AN_DEV_NPU : AN_DEV_GPU;
        d->domain = dom;
        d->mem_limit = limit;
        d->bandwidth_gbs = s->domain[dom].bandwidth_gbs;
        if (a->npu) {
            /* what every NPU can do; many can do more, but do not say so */
            d->bandwidth_gbs /= 2;
            d->compute_gflops = GUESS_NPU_GFLOPS;
            d->precisions = AN_PREC_INT8;
        } else {
            d->compute_gflops = a->lanes ? a->lanes * GUESS_GFLOPS_PER_LANE : GUESS_GPU_GFLOPS;
            d->precisions = AN_PREC_FP32 | AN_PREC_FP16 | AN_PREC_INT8 | AN_PREC_INT4; /* shaders can unpack them all */
            d->features = AN_FEAT_DYNAMIC_SHAPES;
        }
        if (from) from[added] = order[k];
        added++;
    }
    return added;
}

void an_system_set_measured(an_system *s, int dev, double read_gbs, double gflops)
{
    an_device *d = &s->dev[dev];
    an_mem_domain *m = &s->domain[d->domain];
    int alone = 1;
    for (int i = 0; i < s->n_devices; i++)
        if (i != dev && s->dev[i].domain == d->domain) alone = 0;
    if (!(read_gbs > 0) || !(gflops > 0)) return;
    d->bandwidth_gbs = read_gbs;
    d->compute_gflops = gflops;
    d->measured = 1;
    /* a shared bus carries at least what its fastest user got out of it */
    if (alone || read_gbs > m->bandwidth_gbs) m->bandwidth_gbs = read_gbs;
}

static int find_accels(uint64_t ram_bytes, an_accel *out, int max)
{
    int n = 0;
    (void)ram_bytes;
#if defined(_WIN32)
    n = an_windows_gpus(out, max);
    n += an_windows_npus(out + n, max - n);
#elif defined(__APPLE__)
    n = an_metal_gpus(out, max);
#elif defined(__linux__)
    n = an_vulkan_gpus(out, max);
    n += an_linux_npus("/sys", ram_bytes, out + n, max - n);
#else
    (void)out;
    (void)max;
#endif
    return n;
}

int an_probe_host(an_system *out, int with_bench, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    an_strlcpy(out->name, "host", sizeof(out->name));
    an_strlcpy(out->os, os_name(), sizeof(out->os));
    arch_name(out->arch, sizeof(out->arch));
    out->storage_gbs = 1.0; /* not measured yet */

    uint64_t ram = total_ram_bytes();
    if (ram == 0) {
        if (err && errlen) snprintf(err, errlen, "could not read total RAM on this platform");
        return -1;
    }
    int cores = an_online_cores();

    an_mem_domain *m = &out->domain[0];
    an_device *d = &out->dev[0];
    out->n_domains = 1;
    out->n_devices = 1;
    an_strlcpy(m->id, "ram", sizeof(m->id));
    m->bytes = ram;

    an_strlcpy(d->id, "cpu0", sizeof(d->id));
    cpu_name(d->name, sizeof(d->name));
    d->kind = AN_DEV_CPU;
    d->domain = 0;
    d->mem_limit = ram / 5u * 4u; /* leave a fifth of RAM for everything else */
    d->precisions = AN_PREC_FP32 | AN_PREC_FP16 | AN_PREC_INT8 | AN_PREC_INT4;
    d->features = AN_FEAT_DYNAMIC_SHAPES;

    if (with_bench) {
        size_t bytes = (size_t)(ram / 16u);
        if (bytes > 512u * 1024u * 1024u) bytes = 512u * 1024u * 1024u;
        m->bandwidth_gbs = an_bench_read_bandwidth_gbs(bytes, 0);
        d->compute_gflops = an_bench_kernel_gflops(0);
        d->measured = 1;
    }
    if (!(m->bandwidth_gbs > 0)) m->bandwidth_gbs = 10.0;       /* conservative guess */
    if (!(d->compute_gflops > 0)) d->compute_gflops = 5.0 * cores; /* conservative guess */
    d->bandwidth_gbs = m->bandwidth_gbs;

    an_accel found[2 * AN_MAX_DEVICES]; /* room for some listed twice */
    int from[AN_MAX_DEVICES];
    int added = an_system_add_accels(out, found, find_accels(ram, found, 2 * AN_MAX_DEVICES), from);
    for (int i = 0; with_bench && i < added; i++) {
        double read_gbs, gflops;
        if (!found[from[i]].npu && an_windows_gpu_bench(&found[from[i]], &read_gbs, &gflops) == 0)
            an_system_set_measured(out, 1 + i, read_gbs, gflops);
    }
    return an_system_validate(out, err, errlen);
}
