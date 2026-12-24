#include "mediatoros/caps.h"

#include <stdio.h>
#include <string.h>

#define GIB (1024.0 * 1024.0 * 1024.0)

static int fail(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "", b ? b : "");
    return -1;
}

const char *an_dev_kind_name(an_dev_kind k)
{
    switch (k) {
    case AN_DEV_CPU: return "cpu";
    case AN_DEV_GPU: return "gpu";
    case AN_DEV_NPU: return "npu";
    }
    return "unknown";
}

static const struct { const char *name; uint32_t bit; } PRECS[] = {
    {"fp32", AN_PREC_FP32}, {"fp16", AN_PREC_FP16}, {"int8", AN_PREC_INT8}, {"int4", AN_PREC_INT4}};
static const struct { const char *name; uint32_t bit; } FEATS[] = {
    {"dynamic_shapes", AN_FEAT_DYNAMIC_SHAPES}};

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

int an_system_find_device(const an_system *s, const char *id)
{
    if (!s || !id) return -1;
    for (int i = 0; i < s->n_devices; i++)
        if (strcmp(s->dev[i].id, id) == 0) return i;
    return -1;
}

int an_system_validate(const an_system *s, char *err, size_t errlen)
{
    if (!s) return fail(err, errlen, "no system%s%s", NULL, NULL);
    if (s->n_domains < 1 || s->n_domains > AN_MAX_DOMAINS)
        return fail(err, errlen, "domain count out of range%s%s", NULL, NULL);
    if (s->n_devices < 1 || s->n_devices > AN_MAX_DEVICES)
        return fail(err, errlen, "device count out of range%s%s", NULL, NULL);
    if (!(s->storage_gbs > 0))
        return fail(err, errlen, "storage_gbs must be positive%s%s", NULL, NULL);
    for (int i = 0; i < s->n_domains; i++) {
        const an_mem_domain *d = &s->domain[i];
        if (!d->id[0]) return fail(err, errlen, "domain with empty id%s%s", NULL, NULL);
        if (d->bytes == 0) return fail(err, errlen, "domain %s: bytes must be positive%s", d->id, NULL);
        if (!(d->bandwidth_gbs > 0))
            return fail(err, errlen, "domain %s: bandwidth_gbs must be positive%s", d->id, NULL);
        for (int k = 0; k < i; k++)
            if (strcmp(s->domain[k].id, d->id) == 0)
                return fail(err, errlen, "duplicate domain id %s%s", d->id, NULL);
    }
    for (int i = 0; i < s->n_devices; i++) {
        const an_device *d = &s->dev[i];
        if (!d->id[0]) return fail(err, errlen, "device with empty id%s%s", NULL, NULL);
        for (int k = 0; k < i; k++)
            if (strcmp(s->dev[k].id, d->id) == 0)
                return fail(err, errlen, "duplicate device id %s%s", d->id, NULL);
        if (d->kind != AN_DEV_CPU && d->kind != AN_DEV_GPU && d->kind != AN_DEV_NPU)
            return fail(err, errlen, "device %s: bad kind%s", d->id, NULL);
        if (d->domain < 0 || d->domain >= s->n_domains)
            return fail(err, errlen, "device %s: domain index out of range%s", d->id, NULL);
        const an_mem_domain *m = &s->domain[d->domain];
        if (d->mem_limit == 0 || d->mem_limit > m->bytes)
            return fail(err, errlen, "device %s: mem_limit must be in (0, bytes of domain %s]", d->id, m->id);
        if (!(d->bandwidth_gbs > 0) || d->bandwidth_gbs > m->bandwidth_gbs)
            return fail(err, errlen, "device %s: bandwidth_gbs must be in (0, bandwidth of domain %s]", d->id,
                        m->id);
        if (!(d->compute_gflops > 0))
            return fail(err, errlen, "device %s: compute_gflops must be positive%s", d->id, NULL);
        if (d->precisions == 0)
            return fail(err, errlen, "device %s: no supported precision%s", d->id, NULL);
        if (!(d->power_active_w >= 0) || !(d->power_idle_w >= 0))
            return fail(err, errlen, "device %s: power must not be negative%s", d->id, NULL);
    }
    return 0;
}

int an_system_knows_power(const an_system *s)
{
    for (int i = 0; i < s->n_devices; i++)
        if (!(s->dev[i].power_active_w > 0)) return 0;
    return 1;
}

void an_system_to_json(const an_system *s, an_sb *sb)
{
    an_sb_puts(sb, "{\"name\":");
    an_sb_json_str(sb, s->name);
    an_sb_puts(sb, ",\"os\":");
    an_sb_json_str(sb, s->os);
    an_sb_puts(sb, ",\"arch\":");
    an_sb_json_str(sb, s->arch);
    an_sb_puts(sb, ",\"storage_gbs\":");
    an_sb_json_num(sb, s->storage_gbs);
    an_sb_puts(sb, ",\"domains\":[");
    for (int i = 0; i < s->n_domains; i++) {
        const an_mem_domain *d = &s->domain[i];
        if (i) an_sb_puts(sb, ",");
        an_sb_puts(sb, "{\"id\":");
        an_sb_json_str(sb, d->id);
        an_sb_puts(sb, ",\"bytes\":");
        an_sb_json_num(sb, (double)d->bytes);
        an_sb_puts(sb, ",\"bandwidth_gbs\":");
        an_sb_json_num(sb, d->bandwidth_gbs);
        an_sb_puts(sb, "}");
    }
    an_sb_puts(sb, "],\"devices\":[");
    for (int i = 0; i < s->n_devices; i++) {
        const an_device *d = &s->dev[i];
        if (i) an_sb_puts(sb, ",");
        an_sb_puts(sb, "{\"id\":");
        an_sb_json_str(sb, d->id);
        an_sb_puts(sb, ",\"name\":");
        an_sb_json_str(sb, d->name);
        an_sb_puts(sb, ",\"kind\":");
        an_sb_json_str(sb, an_dev_kind_name(d->kind));
        an_sb_puts(sb, ",\"domain\":");
        an_sb_json_str(sb, s->domain[d->domain].id);
        an_sb_puts(sb, ",\"mem_limit\":");
        an_sb_json_num(sb, (double)d->mem_limit);
        an_sb_puts(sb, ",\"bandwidth_gbs\":");
        an_sb_json_num(sb, d->bandwidth_gbs);
        an_sb_puts(sb, ",\"compute_gflops\":");
        an_sb_json_num(sb, d->compute_gflops);
        an_sb_puts(sb, ",\"precisions\":[");
        int first = 1;
        for (size_t k = 0; k < COUNT(PRECS); k++)
            if (d->precisions & PRECS[k].bit) {
                if (!first) an_sb_puts(sb, ",");
                an_sb_json_str(sb, PRECS[k].name);
                first = 0;
            }
        an_sb_puts(sb, "],\"features\":[");
        first = 1;
        for (size_t k = 0; k < COUNT(FEATS); k++)
            if (d->features & FEATS[k].bit) {
                if (!first) an_sb_puts(sb, ",");
                an_sb_json_str(sb, FEATS[k].name);
                first = 0;
            }
        an_sb_puts(sb, "],\"power_active_w\":");
        an_sb_json_num(sb, d->power_active_w);
        an_sb_puts(sb, ",\"power_idle_w\":");
        an_sb_json_num(sb, d->power_idle_w);
        an_sb_puts(sb, ",\"measured\":");
        an_sb_puts(sb, d->measured ? "true" : "false");
        an_sb_puts(sb, "}");
    }
    an_sb_puts(sb, "]}");
}

/* Reads a byte count given either as "<key>" in bytes or "<key_gib>" in GiB. */
static int read_bytes(const an_json *o, const char *key, const char *key_gib, uint64_t *out)
{
    const an_json *v = an_json_get(o, key);
    double x;
    if (v && v->type == AN_J_NUM) x = v->u.num;
    else {
        v = an_json_get(o, key_gib);
        if (!v || v->type != AN_J_NUM) return 0;
        x = v->u.num * GIB;
    }
    if (!(x >= 1.0) || x > 9.0e18) return 0;
    *out = (uint64_t)x;
    return 1;
}

static int read_mask(const an_json *arr, int is_prec, uint32_t *out)
{
    *out = 0;
    if (!arr) return 1; /* absent = empty */
    if (arr->type != AN_J_ARR) return 0;
    for (size_t i = 0; i < arr->u.arr.n; i++) {
        const char *s = an_json_str(arr->u.arr.items[i], NULL);
        int found = 0;
        if (!s) return 0;
        if (is_prec) {
            for (size_t k = 0; k < COUNT(PRECS); k++)
                if (strcmp(s, PRECS[k].name) == 0) {
                    *out |= PRECS[k].bit;
                    found = 1;
                }
        } else {
            for (size_t k = 0; k < COUNT(FEATS); k++)
                if (strcmp(s, FEATS[k].name) == 0) {
                    *out |= FEATS[k].bit;
                    found = 1;
                }
        }
        if (!found) return 0;
    }
    return 1;
}

int an_system_from_json(const an_json *j, an_system *out, char *err, size_t errlen)
{
    if (!j || j->type != AN_J_OBJ) return fail(err, errlen, "system must be an object%s%s", NULL, NULL);
    memset(out, 0, sizeof(*out));
    an_strlcpy(out->name, an_json_str(an_json_get(j, "name"), "unnamed"), sizeof(out->name));
    an_strlcpy(out->os, an_json_str(an_json_get(j, "os"), "any"), sizeof(out->os));
    an_strlcpy(out->arch, an_json_str(an_json_get(j, "arch"), "any"), sizeof(out->arch));
    out->storage_gbs = an_json_num(an_json_get(j, "storage_gbs"), 1.0);

    const an_json *doms = an_json_get(j, "domains");
    const an_json *devs = an_json_get(j, "devices");
    if (!doms || doms->type != AN_J_ARR || doms->u.arr.n < 1 || doms->u.arr.n > AN_MAX_DOMAINS)
        return fail(err, errlen, "\"domains\" must be an array of 1..%s entries%s", "4", NULL);
    if (!devs || devs->type != AN_J_ARR || devs->u.arr.n < 1 || devs->u.arr.n > AN_MAX_DEVICES)
        return fail(err, errlen, "\"devices\" must be an array of 1..%s entries%s", "8", NULL);

    out->n_domains = (int)doms->u.arr.n;
    for (int i = 0; i < out->n_domains; i++) {
        const an_json *o = doms->u.arr.items[i];
        an_mem_domain *d = &out->domain[i];
        const char *id = an_json_str(an_json_get(o, "id"), NULL);
        if (!o || o->type != AN_J_OBJ || !id) return fail(err, errlen, "domain needs an id%s%s", NULL, NULL);
        if (an_strlcpy(d->id, id, sizeof(d->id))) return fail(err, errlen, "domain id too long: %s%s", id, NULL);
        if (!read_bytes(o, "bytes", "gib", &d->bytes))
            return fail(err, errlen, "domain %s: needs \"bytes\" or \"gib\"%s", id, NULL);
        d->bandwidth_gbs = an_json_num(an_json_get(o, "bandwidth_gbs"), 0.0);
    }

    out->n_devices = (int)devs->u.arr.n;
    for (int i = 0; i < out->n_devices; i++) {
        const an_json *o = devs->u.arr.items[i];
        an_device *d = &out->dev[i];
        const char *id = an_json_str(an_json_get(o, "id"), NULL);
        if (!o || o->type != AN_J_OBJ || !id) return fail(err, errlen, "device needs an id%s%s", NULL, NULL);
        if (an_strlcpy(d->id, id, sizeof(d->id))) return fail(err, errlen, "device id too long: %s%s", id, NULL);
        an_strlcpy(d->name, an_json_str(an_json_get(o, "name"), id), sizeof(d->name));

        const char *kind = an_json_str(an_json_get(o, "kind"), "");
        if (strcmp(kind, "cpu") == 0) d->kind = AN_DEV_CPU;
        else if (strcmp(kind, "gpu") == 0) d->kind = AN_DEV_GPU;
        else if (strcmp(kind, "npu") == 0) d->kind = AN_DEV_NPU;
        else return fail(err, errlen, "device %s: kind must be cpu, gpu or npu%s", id, NULL);

        const char *dom = an_json_str(an_json_get(o, "domain"), NULL);
        d->domain = -1;
        for (int k = 0; dom && k < out->n_domains; k++)
            if (strcmp(out->domain[k].id, dom) == 0) d->domain = k;
        if (d->domain < 0) return fail(err, errlen, "device %s: unknown domain %s", id, dom ? dom : "(none)");

        if (!read_bytes(o, "mem_limit", "mem_limit_gib", &d->mem_limit))
            d->mem_limit = out->domain[d->domain].bytes;
        d->bandwidth_gbs = an_json_num(an_json_get(o, "bandwidth_gbs"), 0.0);
        d->compute_gflops = an_json_num(an_json_get(o, "compute_gflops"), 0.0);
        if (!read_mask(an_json_get(o, "precisions"), 1, &d->precisions))
            return fail(err, errlen, "device %s: bad \"precisions\"%s", id, NULL);
        if (!read_mask(an_json_get(o, "features"), 0, &d->features))
            return fail(err, errlen, "device %s: bad \"features\"%s", id, NULL);
        d->power_active_w = an_json_num(an_json_get(o, "power_active_w"), 0.0);
        d->power_idle_w = an_json_num(an_json_get(o, "power_idle_w"), 0.0);
        d->measured = an_json_bool(an_json_get(o, "measured"), 0);
    }
    return an_system_validate(out, err, errlen);
}

/* ---------- built-in synthetic profiles ------------------------------ */

static const char *const PROFILE_NAMES[] = {"laptop-unified", "desktop-dgpu", "soc-unified-large", "sbc-npu"};

static const char *const PROFILE_JSON[] = {
    /* thin-and-light laptop: CPU, integrated GPU and NPU on one memory bus */
    "{\"name\":\"laptop-unified\",\"storage_gbs\":2.0,"
    "\"domains\":[{\"id\":\"ram\",\"gib\":32,\"bandwidth_gbs\":80}],"
    "\"devices\":["
    "{\"id\":\"cpu0\",\"name\":\"synthetic 8-core CPU\",\"kind\":\"cpu\",\"domain\":\"ram\",\"mem_limit_gib\":24,"
    "\"bandwidth_gbs\":60,\"compute_gflops\":300,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":28,\"power_idle_w\":2},"
    "{\"id\":\"gpu0\",\"name\":\"synthetic integrated GPU\",\"kind\":\"gpu\",\"domain\":\"ram\",\"mem_limit_gib\":16,"
    "\"bandwidth_gbs\":70,\"compute_gflops\":3000,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":25,\"power_idle_w\":1},"
    "{\"id\":\"npu0\",\"name\":\"synthetic NPU\",\"kind\":\"npu\",\"domain\":\"ram\",\"mem_limit_gib\":8,"
    "\"bandwidth_gbs\":40,\"compute_gflops\":4000,\"precisions\":[\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[],\"power_active_w\":6,\"power_idle_w\":0.3}]}",

    /* desktop: CPU on system RAM, discrete GPU with its own VRAM */
    "{\"name\":\"desktop-dgpu\",\"storage_gbs\":3.0,"
    "\"domains\":[{\"id\":\"ram\",\"gib\":64,\"bandwidth_gbs\":80},{\"id\":\"vram\",\"gib\":24,\"bandwidth_gbs\":900}],"
    "\"devices\":["
    "{\"id\":\"cpu0\",\"name\":\"synthetic 16-core CPU\",\"kind\":\"cpu\",\"domain\":\"ram\",\"mem_limit_gib\":48,"
    "\"bandwidth_gbs\":70,\"compute_gflops\":600,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":120,\"power_idle_w\":10},"
    "{\"id\":\"gpu0\",\"name\":\"synthetic discrete GPU\",\"kind\":\"gpu\",\"domain\":\"vram\",\"mem_limit_gib\":24,"
    "\"bandwidth_gbs\":900,\"compute_gflops\":40000,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":350,\"power_idle_w\":20}]}",

    /* large unified-memory SoC: fast shared memory, strong GPU, small NPU */
    "{\"name\":\"soc-unified-large\",\"storage_gbs\":3.0,"
    "\"domains\":[{\"id\":\"ram\",\"gib\":64,\"bandwidth_gbs\":400}],"
    "\"devices\":["
    "{\"id\":\"cpu0\",\"name\":\"synthetic 12-core CPU\",\"kind\":\"cpu\",\"domain\":\"ram\",\"mem_limit_gib\":48,"
    "\"bandwidth_gbs\":200,\"compute_gflops\":800,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":30,\"power_idle_w\":1},"
    "{\"id\":\"gpu0\",\"name\":\"synthetic SoC GPU\",\"kind\":\"gpu\",\"domain\":\"ram\",\"mem_limit_gib\":48,"
    "\"bandwidth_gbs\":380,\"compute_gflops\":8000,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":45,\"power_idle_w\":1},"
    "{\"id\":\"npu0\",\"name\":\"synthetic NPU\",\"kind\":\"npu\",\"domain\":\"ram\",\"mem_limit_gib\":16,"
    "\"bandwidth_gbs\":60,\"compute_gflops\":6000,\"precisions\":[\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[],\"power_active_w\":8,\"power_idle_w\":0.2}]}",

    /* single-board computer: slow memory, small int8-only NPU */
    "{\"name\":\"sbc-npu\",\"storage_gbs\":0.3,"
    "\"domains\":[{\"id\":\"ram\",\"gib\":8,\"bandwidth_gbs\":20}],"
    "\"devices\":["
    "{\"id\":\"cpu0\",\"name\":\"synthetic 4-core ARM CPU\",\"kind\":\"cpu\",\"domain\":\"ram\",\"mem_limit_gib\":6,"
    "\"bandwidth_gbs\":15,\"compute_gflops\":30,\"precisions\":[\"fp32\",\"fp16\",\"int8\",\"int4\"],"
    "\"features\":[\"dynamic_shapes\"],\"power_active_w\":8,\"power_idle_w\":1.5},"
    "{\"id\":\"npu0\",\"name\":\"synthetic NPU\",\"kind\":\"npu\",\"domain\":\"ram\",\"mem_limit_gib\":4,"
    "\"bandwidth_gbs\":12,\"compute_gflops\":300,\"precisions\":[\"int8\"],"
    "\"features\":[],\"power_active_w\":3,\"power_idle_w\":0.2}]}"};

int an_profile_count(void) { return (int)COUNT(PROFILE_NAMES); }

const char *an_profile_name(int i) { return (i >= 0 && i < an_profile_count()) ? PROFILE_NAMES[i] : NULL; }

const char *an_profile_json(int i) { return (i >= 0 && i < an_profile_count()) ? PROFILE_JSON[i] : NULL; }

int an_profile_get(const char *name, an_system *out, char *err, size_t errlen)
{
    for (int i = 0; name && i < an_profile_count(); i++) {
        if (strcmp(name, PROFILE_NAMES[i]) != 0) continue;
        an_jdoc *doc = an_json_parse(PROFILE_JSON[i], strlen(PROFILE_JSON[i]), err, errlen);
        if (!doc) return -1;
        int rc = an_system_from_json(an_jdoc_root(doc), out, err, errlen);
        an_jdoc_free(doc);
        return rc;
    }
    return fail(err, errlen, "unknown profile %s%s", name ? name : "(null)", NULL);
}
