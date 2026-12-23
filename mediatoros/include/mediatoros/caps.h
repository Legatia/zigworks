/* mediatoros/caps.h - capability schema.
 *
 * Everything above this layer reasons about capabilities, never about brand
 * names. A system is a set of memory domains and a set of devices; each
 * device draws weights and bandwidth from exactly one domain.
 *
 *   - A laptop SoC has one domain (system RAM) shared by CPU, iGPU and NPU.
 *   - A desktop has two: system RAM (CPU) and VRAM (discrete GPU).
 *
 * Sharing a domain is what makes two devices interfere with each other, so
 * the scheduler needs it spelled out.
 */
#ifndef MEDIATOROS_CAPS_H
#define MEDIATOROS_CAPS_H

#include "mediatoros/json.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AN_MAX_DEVICES 8
#define AN_MAX_DOMAINS 4

typedef enum { AN_DEV_CPU = 0, AN_DEV_GPU = 1, AN_DEV_NPU = 2 } an_dev_kind;

/* weight precisions a device can execute */
enum {
    AN_PREC_FP32 = 1u << 0,
    AN_PREC_FP16 = 1u << 1,
    AN_PREC_INT8 = 1u << 2,
    AN_PREC_INT4 = 1u << 3
};

enum {
    /* device accepts graphs whose shapes change between calls; many NPUs do not */
    AN_FEAT_DYNAMIC_SHAPES = 1u << 0
};

typedef struct {
    char id[16];
    uint64_t bytes;        /* capacity usable for weights and KV caches */
    double bandwidth_gbs;  /* total sustained bandwidth of the domain, GB/s */
} an_mem_domain;

typedef struct {
    char id[16];
    char name[64];
    an_dev_kind kind;
    int domain;            /* index into an_system.domain */
    uint64_t mem_limit;    /* most bytes this device can map from its domain */
    double bandwidth_gbs;  /* most bandwidth this device can draw, GB/s */
    double compute_gflops; /* sustained dense throughput, fp32-equivalent */
    uint32_t precisions;   /* AN_PREC_* mask */
    uint32_t features;     /* AN_FEAT_* mask */
    double power_active_w; /* 0 = unknown */
    double power_idle_w;
    int measured;          /* 1 = from a live probe, 0 = synthetic or nameplate */
} an_device;

struct an_cost_book; /* cost.h */

typedef struct {
    char name[48];
    char os[24];
    char arch[16];
    double storage_gbs;    /* sequential read speed used for model loading */
    int n_domains;
    an_mem_domain domain[AN_MAX_DOMAINS];
    int n_devices;
    an_device dev[AN_MAX_DEVICES];
    const struct an_cost_book *costs; /* measured step times, or NULL; not part of the JSON form */
} an_system;

const char *an_dev_kind_name(an_dev_kind k);

/* 0 if the description is internally consistent, otherwise -1 and a message. */
int an_system_validate(const an_system *s, char *err, size_t errlen);
/* 1 if every device says how much power it draws, so energies mean something. */
int an_system_knows_power(const an_system *s);
void an_system_to_json(const an_system *s, an_sb *sb);
int an_system_from_json(const an_json *j, an_system *out, char *err, size_t errlen);
int an_system_find_device(const an_system *s, const char *id);

/* Built-in synthetic profiles. The numbers are round placeholders chosen to
 * be the right order of magnitude for a class of machine; they are not
 * measurements of any product. A live probe replaces them on real hardware. */
int an_profile_count(void);
const char *an_profile_name(int i);
const char *an_profile_json(int i);
int an_profile_get(const char *name, an_system *out, char *err, size_t errlen);

/* Live probe of the machine this process runs on. Finds the CPU, system RAM,
 * GPUs, and on Windows and Linux NPUs; the CPU is always device 0 and RAM
 * domain 0. with_bench also measures the CPU's bandwidth and compute, and on
 * Windows the GPUs' (about two seconds). Other speeds are low guesses, and
 * "measured" stays 0 for those devices. */
int an_probe_host(an_system *out, int with_bench, char *err, size_t errlen);

/* Microbenchmarks (bench.c). threads <= 0 means one per online core. */
double an_bench_read_bandwidth_gbs(size_t bytes, int threads);
double an_bench_kernel_gflops(int threads);
/* Speed of reading a 256 MB file in dir from the drive itself, in GB/s. Makes
 * that file and removes it. 0 and a message if it cannot. */
double an_bench_storage_gbs(const char *dir, char *err, size_t errlen);
int an_online_cores(void);
double an_now_s(void); /* monotonic seconds */
uint64_t an_ram_available(void); /* bytes programs could still use without anything being swapped out; 0 = unknown, as on macOS */

#ifdef __cplusplus
}
#endif
#endif
