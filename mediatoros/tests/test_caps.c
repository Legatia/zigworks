#if !defined(_WIN32)
#define _DEFAULT_SOURCE 1 /* mkdtemp */
#endif
#include "../src/probe.h"
#include "mediatoros/plan.h"
#include "t.h"

#include <stdlib.h>
#if !defined(_WIN32)
#include <unistd.h>
#endif

static int load(const char *json, an_system *s, char *err, size_t errlen)
{
    an_jdoc *d = an_json_parse(json, strlen(json), err, errlen);
    if (!d) return -1;
    int rc = an_system_from_json(an_jdoc_root(d), s, err, errlen);
    an_jdoc_free(d);
    return rc;
}

#define DOM "\"domains\":[{\"id\":\"ram\",\"gib\":8,\"bandwidth_gbs\":20}]"
#define DEV(extra) "\"devices\":[{\"id\":\"cpu0\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":10," \
                   "\"compute_gflops\":5,\"precisions\":[\"fp32\"]" extra "}]"

#define MIB(n) ((uint64_t)(n) << 20)
#define GIB(n) ((uint64_t)(n) << 30)

/* a probed machine before its GPUs are added: 32 GiB of RAM and a CPU */
static void plain_host(an_system *s)
{
    char err[200];
    CHECK(load("{\"domains\":[{\"id\":\"ram\",\"gib\":32,\"bandwidth_gbs\":40}],\"devices\":[{\"id\":\"cpu0\",\"kind\":\"cpu\","
               "\"domain\":\"ram\",\"mem_limit_gib\":25,\"bandwidth_gbs\":40,\"compute_gflops\":100,"
               "\"precisions\":[\"fp32\",\"int4\"],\"features\":[\"dynamic_shapes\"]}]}", s, err, sizeof(err)) == 0);
}

static int valid(const an_system *s)
{
    char err[200];
    int ok = an_system_validate(s, err, sizeof(err)) == 0;
    if (!ok) fprintf(stderr, "invalid: %s\n", err);
    return ok;
}

/* What the probe makes of GPUs we do not have. */
static void test_add_accels(void)
{
    /*                            name          shares own       shared    lanes  slot */
    const an_accel inside = {"integrated", 1, MIB(128), GIB(16), 512, 0x10, 0, 0};
    const an_accel card = {"card", 0, GIB(24), GIB(16), 16384, 0x100, 0, 0};
    an_system s;
    an_accel g[12];

    /* integrated: same bus as the CPU, and the RAM set aside for it counts */
    plain_host(&s);
    CHECK(an_system_add_accels(&s, &inside, 1, NULL) == 1 && valid(&s));
    CHECK(s.n_domains == 1 && s.n_devices == 2);
    CHECK(s.domain[0].bytes == GIB(32) + MIB(128) && s.dev[0].mem_limit == GIB(25));
    CHECK(strcmp(s.dev[1].id, "gpu0") == 0 && strcmp(s.dev[1].name, "integrated") == 0);
    CHECK(s.dev[1].kind == AN_DEV_GPU && s.dev[1].domain == 0 && s.dev[1].measured == 0);
    CHECK(s.dev[1].mem_limit == GIB(16) + MIB(128) && s.dev[1].bandwidth_gbs == 40);
    CHECK(s.dev[1].compute_gflops > 100 && (s.dev[1].features & AN_FEAT_DYNAMIC_SHAPES));

    /* a card: memory of its own, and none of the RAM it could borrow */
    plain_host(&s);
    CHECK(an_system_add_accels(&s, &card, 1, NULL) == 1 && valid(&s));
    CHECK(s.n_domains == 2 && s.n_devices == 2 && s.dev[1].domain == 1);
    CHECK(strcmp(s.domain[1].id, "vram") == 0 && s.domain[1].bytes == GIB(24) && s.domain[0].bytes == GIB(32));
    CHECK(s.dev[1].mem_limit < GIB(24) && s.dev[1].mem_limit > GIB(20));
    CHECK(s.dev[1].bandwidth_gbs == s.domain[1].bandwidth_gbs);

    /* a laptop with both, listed in either order */
    for (int flip = 0; flip < 2; flip++) {
        g[flip] = inside;
        g[1 - flip] = card;
        plain_host(&s);
        CHECK(an_system_add_accels(&s, g, 2, NULL) == 2 && valid(&s));
        /* the names go by slot, whichever order the platform lists them in */
        int in = an_system_find_device(&s, "gpu0"), ca = an_system_find_device(&s, "gpu1");
        CHECK(s.n_domains == 2 && s.dev[in].domain == 0 && s.dev[ca].domain == 1);
        CHECK(s.dev[ca].compute_gflops > s.dev[in].compute_gflops);
        /* and the planner puts a model that fits the card on the card */
        an_model m;
        an_placement pl[AN_MAX_DEVICES * AN_MAX_DEVICES];
        an_plan_opts o = {1, AN_OBJ_LATENCY, 0};
        CHECK(an_model_builtin("chat-8b-q4", &m) == 0);
        CHECK(an_plan(&s, &m, 800, 200, &o, pl, AN_MAX_DEVICES * AN_MAX_DEVICES) > 0 && pl[0].decode_dev == ca);
    }

    /* most of the RAM set aside for the GPU at boot: the CPU keeps its share */
    g[0] = inside;
    g[0].own_bytes = GIB(96);
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 1, NULL) == 1 && valid(&s));
    CHECK(s.n_domains == 1 && s.domain[0].bytes == GIB(128));
    CHECK(s.dev[1].mem_limit == GIB(112) && s.dev[0].mem_limit == GIB(25));

    /* two equal cards are two GPUs; one card listed twice is one */
    g[0] = g[1] = card;
    g[1].location = 0x200;
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 2, NULL) == 2 && valid(&s));
    CHECK(s.n_domains == 3 && strcmp(s.domain[2].id, "vram1") == 0 && s.dev[1].domain != s.dev[2].domain);
    g[1].location = g[0].location;
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 2, NULL) == 1 && valid(&s) && s.n_domains == 2);
    g[0] = g[1] = inside;
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 2, NULL) == 1 && s.domain[0].bytes == GIB(32) + MIB(128)); /* nor is its RAM counted twice */
    g[0] = g[1] = card;
    g[0].location = g[1].location = 0; /* unknown is not "the same" */
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 2, NULL) == 2 && valid(&s));

    /* odd answers from a driver still give a valid description */
    g[0] = card;
    g[0].own_bytes = 0; /* no memory: left out */
    g[1] = inside;
    g[1].own_bytes = g[1].shared_bytes = 0;
    g[2] = inside;
    g[2].location = 0x20;
    g[2].shared_bytes = GIB(500); /* more than there is */
    g[2].lanes = 0;
    g[2].name[0] = '\0';
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 3, NULL) == 1 && valid(&s) && s.n_domains == 1);
    CHECK(strcmp(s.dev[1].id, "gpu0") == 0 && s.dev[1].mem_limit == s.domain[0].bytes);
    CHECK(s.dev[1].name[0] != '\0' && s.dev[1].compute_gflops > 0);
    CHECK(an_system_add_accels(&s, g, 0, NULL) == 0);

    /* more than the tables hold, of either kind */
    for (int kind = 0; kind < 2; kind++) {
        for (int i = 0; i < 12; i++) {
            g[i] = kind ? card : inside;
            g[i].location = (uint64_t)(i + 1);
        }
        plain_host(&s);
        CHECK(an_system_add_accels(&s, g, 12, NULL) == (kind ? AN_MAX_DOMAINS : AN_MAX_DEVICES) - 1 && valid(&s));
    }

    /* a long name is cut between characters, not inside one */
    g[0] = card;
    g[0].name[0] = 'x';
    for (int i = 0; i < 100; i++) memcpy(g[0].name + 1 + 2 * i, "\xC3\xA9", 3);
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 1, NULL) == 1);
    CHECK(strlen(s.dev[1].name) == 63 && an_utf8_valid_len(s.dev[1].name, 63) == 63);
    g[0].name[0] = 'x', g[0].name[1] = 'y';
    for (int i = 0; i < 100; i++) memcpy(g[0].name + 2 + 2 * i, "\xC3\xA9", 3);
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 1, NULL) == 1);
    CHECK(strlen(s.dev[1].name) == 62 && an_utf8_valid_len(s.dev[1].name, 62) == 62);
}

static void test_npus(void)
{
    const an_accel gpu = {"graphics", 1, MIB(128), GIB(16), 512, 0x10, 0, 0};
    const an_accel npu = {"neural", 1, 0, GIB(16), 0, 0x58, 1, 0};
    const an_accel later = {"far", 1, 0, GIB(4), 0, 0x200, 0, 0}, nowhere = {"lost", 1, 0, GIB(4), 0, 0, 0, 0};
    an_accel g[6] = {npu, nowhere, later, gpu, npu, nowhere};
    an_system s;
    int from[AN_MAX_DEVICES];
    plain_host(&s);
    CHECK(an_system_add_accels(&s, g, 6, from) == 5 && valid(&s) && s.n_devices == 6);
    /* GPUs by slot, those without one last, then the NPU, which is listed once */
    static const char *const ID[] = {"cpu0", "gpu0", "gpu1", "gpu2", "gpu3", "npu0"};
    static const int FROM[] = {3, 2, 1, 5, 0};
    for (int i = 0; i < 6; i++) CHECK(strcmp(s.dev[i].id, ID[i]) == 0);
    for (int i = 0; i < 5; i++) CHECK(from[i] == FROM[i] && strcmp(s.dev[1 + i].name, g[FROM[i]].name) == 0);
    /* an NPU promises no more than it is known to do */
    const an_device *d = &s.dev[5];
    CHECK(d->kind == AN_DEV_NPU && d->precisions == AN_PREC_INT8 && d->features == 0 && d->measured == 0);
    CHECK(d->domain == 0 && d->mem_limit == GIB(16) && d->bandwidth_gbs == 20 && d->compute_gflops > 0);

    /* Linux: the kernel's list, here a copy with some odd entries */
#if !defined(_WIN32)
    char root[] = "/tmp/mediatoros-test-XXXXXX", cmd[2000];
    an_accel out[8];
    CHECK(mkdtemp(root) != NULL);
    snprintf(cmd, sizeof(cmd),
             "cd %s && mkdir -p class/accel bus && for d in 0000:00:0b.0 0001:c5:00.1 fdab0000.npu 0000:41:00.0 0000:42:00.0; do "
             "mkdir -p dev/$d; done && for d in intel_vpu amdxdna rocket habanalabs; do mkdir -p drv/$d; done && "
             "ln -s ../../drv/intel_vpu dev/0000:00:0b.0/driver && ln -s ../../drv/amdxdna dev/0001:c5:00.1/driver && "
             "ln -s ../../drv/rocket dev/fdab0000.npu/driver && ln -s ../../drv/habanalabs dev/0000:41:00.0/driver && "
             "i=0; for d in 0000:00:0b.0 0000:41:00.0 0001:c5:00.1 0000:42:00.0 fdab0000.npu; do "
             "mkdir class/accel/accel$i && ln -s ../../../dev/$d class/accel/accel$i/device && i=$((i+2)); done", root);
    CHECK(system(cmd) == 0);
    CHECK(an_linux_npus(root, GIB(32), out, 8) == 3); /* not the card, nor the one without a driver */
    CHECK(strcmp(out[0].name, "NPU (intel_vpu)") == 0 && out[0].location == an_pci_location(0, 0, 0x0b, 0));
    CHECK(strcmp(out[1].name, "NPU (amdxdna)") == 0 && out[1].location == an_pci_location(1, 0xc5, 0, 1));
    CHECK(strcmp(out[2].name, "NPU (rocket)") == 0 && out[2].location == 0); /* not on a PCI bus */
    for (int i = 0; i < 3; i++) CHECK(out[i].npu && out[i].shares_ram && out[i].own_bytes == 0 && out[i].shared_bytes == GIB(16));
    CHECK(an_linux_npus(root, GIB(32), out, 2) == 2);
    CHECK(an_linux_npus("/nonexistent", GIB(32), out, 8) == 0);
    snprintf(cmd, sizeof(cmd), "rm -rf %s", root);
    CHECK(system(cmd) == 0);
#endif
}

/* Different ways to ask about the same GPUs have to agree. */
static void test_platform_lists(void)
{
    an_accel a[8], b[8], c[8];
    int na = an_windows_gpus(a, 8), nb = an_windows_dxcore_gpus(b, 8), nc = an_vulkan_gpus(c, 8);
    int npus = an_windows_npus(b + nb, 8 - nb), compared = 0;
    printf("caps: GPUs seen by Windows %d, by DXCore %d, by Vulkan %d; NPUs %d\n", na, nb, nc, npus);
    for (int i = 0; i < na; i++) {
        for (int k = 0; k < nb; k++) {
            if (b[k].handle != a[i].handle) continue;
            compared++;
            CHECK(strcmp(a[i].name, b[k].name) == 0 && a[i].location == b[k].location);
            CHECK(a[i].own_bytes == b[k].own_bytes && a[i].shared_bytes == b[k].shared_bytes);
            CHECK(a[i].shares_ram == b[k].shares_ram);
        }
        for (int k = 0; k < nc; k++) {
            /* not every driver tells Vulkan the slot */
            if (c[k].location ? c[k].location != a[i].location : strcmp(a[i].name, c[k].name) != 0) continue;
            compared++;
            CHECK(strcmp(a[i].name, c[k].name) == 0 && a[i].shares_ram == c[k].shares_ram);
            double here = (double)(c[k].own_bytes + c[k].shared_bytes), there = (double)(a[i].own_bytes + a[i].shared_bytes);
            CHECK(here > there / 2 && here < there * 2);
        }
    }
    printf("caps: %d pairs compared\n", compared);
#if defined(_WIN32)
    if (an_windows_fn("dxcore.dll", "DXCoreCreateAdapterFactory")) CHECK(nb == na && compared >= na);
#endif
    for (int i = 0; i < nc; i++) CHECK(c[i].name[0] && c[i].own_bytes + c[i].shared_bytes > 0 && !strstr(c[i].name, "llvmpipe"));
}

static void test_set_measured(void)
{
    const an_accel g[2] = {{"inside", 1, 0, GIB(16), 512, 0x10, 0, 0}, {"card", 0, GIB(24), 0, 16384, 0x100, 0, 0}};
    an_system s;
    plain_host(&s); /* RAM and CPU at 40 */
    CHECK(an_system_add_accels(&s, g, 2, NULL) == 2);
    an_system_set_measured(&s, 1, 30, 400); /* slower than the CPU: the bus keeps its speed */
    CHECK(s.dev[1].bandwidth_gbs == 30 && s.dev[1].compute_gflops == 400 && s.dev[1].measured && s.domain[0].bandwidth_gbs == 40);
    an_system_set_measured(&s, 1, 50, 400); /* faster: the bus can do that much, the CPU still cannot */
    CHECK(s.domain[0].bandwidth_gbs == 50 && s.dev[0].bandwidth_gbs == 40 && valid(&s));
    an_system_set_measured(&s, 2, 80, 9000); /* memory of its own: below the guess counts too */
    CHECK(s.domain[1].bandwidth_gbs == 80 && s.dev[2].bandwidth_gbs == 80 && valid(&s));
    an_system_set_measured(&s, 2, 0, 9000); /* no answer changes nothing */
    CHECK(s.domain[1].bandwidth_gbs == 80);
}

static void test_storage(void)
{
    char err[200] = "";
    CHECK(an_bench_storage_gbs("no/such/folder", err, sizeof(err)) == 0 && strstr(err, "no/such/folder"));
}

int main(void)
{
    char err[200];
    an_system s;

    /* every built-in profile loads, validates and survives a round trip */
    CHECK(an_profile_count() >= 4);
    for (int i = 0; i < an_profile_count(); i++) {
        an_system a, b;
        an_sb j1, j2;
        CHECK(an_profile_get(an_profile_name(i), &a, err, sizeof(err)) == 0);
        CHECK(an_system_validate(&a, err, sizeof(err)) == 0);
        an_sb_init(&j1);
        an_sb_init(&j2);
        an_system_to_json(&a, &j1);
        CHECK(j1.buf && load(j1.buf, &b, err, sizeof(err)) == 0);
        an_system_to_json(&b, &j2);
        CHECK(j1.buf && j2.buf && strcmp(j1.buf, j2.buf) == 0);
        an_sb_free(&j1);
        an_sb_free(&j2);
    }
    CHECK(an_profile_get("no-such-machine", &s, err, sizeof(err)) != 0);

    /* spot-check one profile against what the file says */
    CHECK(an_profile_get("laptop-unified", &s, err, sizeof(err)) == 0);
    CHECK(s.n_domains == 1 && s.n_devices == 3);
    CHECK(s.domain[0].bytes == (uint64_t)32 << 30);
    int npu = an_system_find_device(&s, "npu0"), gpu = an_system_find_device(&s, "gpu0");
    CHECK(npu >= 0 && gpu >= 0 && an_system_find_device(&s, "nope") == -1);
    CHECK(s.dev[npu].kind == AN_DEV_NPU && !(s.dev[npu].features & AN_FEAT_DYNAMIC_SHAPES));
    CHECK(s.dev[gpu].features & AN_FEAT_DYNAMIC_SHAPES);
    CHECK(!(s.dev[npu].precisions & AN_PREC_FP32) && (s.dev[npu].precisions & AN_PREC_INT4));
    CHECK(s.dev[npu].domain == s.dev[gpu].domain);

    CHECK(an_profile_get("desktop-dgpu", &s, err, sizeof(err)) == 0);
    CHECK(s.n_domains == 2 && s.dev[0].domain != s.dev[1].domain);

    /* a minimal valid description; mem_limit defaults to the whole domain */
    CHECK(load("{" DOM "," DEV("") "}", &s, err, sizeof(err)) == 0);
    CHECK(s.dev[0].mem_limit == s.domain[0].bytes && s.storage_gbs == 1.0);

    /* inconsistent descriptions are rejected */
    CHECK(load("{" DOM "}", &s, err, sizeof(err)) != 0);                                  /* no devices */
    CHECK(load("{" DEV("") "}", &s, err, sizeof(err)) != 0);                              /* no domains */
    CHECK(load("{" DOM "," DEV(",\"mem_limit_gib\":9") "}", &s, err, sizeof(err)) != 0);  /* larger than domain */
    CHECK(load("{\"domains\":[{\"id\":\"ram\",\"gib\":8,\"bandwidth_gbs\":5}]," DEV("") "}", &s, err, sizeof(err)) != 0);
    CHECK(load("{\"storage_gbs\":0," DOM "," DEV("") "}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":[{\"id\":\"x\",\"kind\":\"tpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,"
               "\"compute_gflops\":1,\"precisions\":[\"fp32\"]}]}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":[{\"id\":\"x\",\"kind\":\"cpu\",\"domain\":\"vram\",\"bandwidth_gbs\":1,"
               "\"compute_gflops\":1,\"precisions\":[\"fp32\"]}]}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":[{\"id\":\"x\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,"
               "\"compute_gflops\":1,\"precisions\":[]}]}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":[{\"id\":\"x\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,"
               "\"compute_gflops\":1,\"precisions\":[\"fp64\"]}]}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":[{\"id\":\"x\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,"
               "\"compute_gflops\":0,\"precisions\":[\"fp32\"]}]}", &s, err, sizeof(err)) != 0);
    CHECK(load("{" DOM ",\"devices\":["
               "{\"id\":\"x\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,\"compute_gflops\":1,\"precisions\":[\"fp32\"]},"
               "{\"id\":\"x\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":1,\"compute_gflops\":1,\"precisions\":[\"fp32\"]}"
               "]}", &s, err, sizeof(err)) != 0);                                           /* duplicate id */
    CHECK(load("[1,2,3]", &s, err, sizeof(err)) != 0);

    /* live probe of this machine */
    CHECK(an_online_cores() >= 1);
    CHECK(an_probe_host(&s, 0, err, sizeof(err)) == 0);
    CHECK(s.n_devices >= 1 && s.dev[0].kind == AN_DEV_CPU && s.dev[0].domain == 0 && s.dev[0].measured == 0);
    CHECK(s.domain[0].bytes > (uint64_t)64 << 20 && s.dev[0].mem_limit < s.domain[0].bytes);
    CHECK(strcmp(s.domain[0].id, "ram") == 0);
    for (int i = 1; i < s.n_devices; i++) {
        /* whatever GPUs there are, if any: this cannot say how many to expect */
        CHECK((s.dev[i].kind == AN_DEV_GPU || s.dev[i].kind == AN_DEV_NPU) && s.dev[i].measured == 0);
        CHECK(strcmp(s.dev[i].name, "Microsoft Basic Render Driver") != 0); /* that one is the CPU */
        printf("caps: found %s, \"%s\", %.1f GiB of %s\n", s.dev[i].id, s.dev[i].name,
               (double)s.dev[i].mem_limit / (double)GIB(1), s.domain[s.dev[i].domain].id);
    }
    { /* asking again gives the same answer, and it survives a round trip */
        an_system again, back;
        an_sb a, b;
        an_sb_init(&a);
        an_sb_init(&b);
        CHECK(an_probe_host(&again, 0, err, sizeof(err)) == 0);
        an_system_to_json(&s, &a);
        an_system_to_json(&again, &b);
        CHECK(a.buf && b.buf && strcmp(a.buf, b.buf) == 0);
        CHECK(load(a.buf, &back, err, sizeof(err)) == 0);
        an_sb_clear(&b);
        an_system_to_json(&back, &b);
        CHECK(strcmp(a.buf, b.buf) == 0);
        an_sb_free(&a);
        an_sb_free(&b);
    }
    test_add_accels();
    test_npus();
    test_platform_lists();
    test_set_measured();
    test_storage();

    /* microbenchmarks return something physical */
    double t0 = an_now_s();
    double bw = an_bench_read_bandwidth_gbs((size_t)32 << 20, 1);
    double gf = an_bench_kernel_gflops(1);
    double t1 = an_now_s();
    CHECK(bw > 0.05 && bw < 2000.0);
    CHECK(gf > 0.01 && gf < 5000.0);
    CHECK(t1 > t0);
    return t_report("caps");
}
