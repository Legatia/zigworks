/* GPUs and NPUs on Windows.
 *
 * GPUs come from DXGI, and Direct3D 12 says how they are built. NPUs come
 * from DXCore, whose C++ interfaces are declared by hand below: the header is
 * in the Windows SDK but not in the headers bundled with Zig. Every library
 * is loaded at run time, so the program starts on machines without them.
 *
 * Status: tested with one integrated GPU. No NPU has been seen yet; the
 * DXCore calls were checked by listing GPUs through them. */
#include "probe.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS

#include <windows.h>
#include <initguid.h> /* defines the interface ids here, so nothing extra has to be linked */
#include <d3d11.h>
#include <d3d12.h>
#include <d3dcommon.h>
#include <dxgi.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

typedef HRESULT(WINAPI *create_factory_fn)(REFIID, void **);
typedef HRESULT(WINAPI *create_device_fn)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);

/* The parts of d3dkmthk.h used here; that header comes with the driver kit only. */
typedef struct {
    LUID luid;
    UINT adapter;
} kmt_open;
typedef struct {
    UINT adapter;
    int type;
    void *data;
    UINT size;
} kmt_query;
typedef struct {
    UINT adapter;
} kmt_close;
typedef struct {
    UINT bus, device, function;
} kmt_address;
#define KMT_ADAPTER_ADDRESS 6
typedef LONG(WINAPI *kmt_open_fn)(kmt_open *);
typedef LONG(WINAPI *kmt_query_fn)(kmt_query *);
typedef LONG(WINAPI *kmt_close_fn)(kmt_close *);

typedef an_windows_any_fn any_fn;
#define sys_fn an_windows_fn

/* Only from the system folder, so a DLL left next to the program or in the
 * current folder is not picked up. The libraries stay loaded. */
any_fn an_windows_fn(const char *dll, const char *name)
{
    HMODULE m = LoadLibraryExA(dll, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    return m ? (any_fn)GetProcAddress(m, name) : NULL;
}

/* Where the adapter sits on the PCI bus, 0 if unknown. Windows can list one
 * GPU twice, for example with a virtual display or a remote session; model
 * numbers cannot tell that from two equal cards, the slot can. */
static uint64_t win_gpu_location(LUID luid)
{
    kmt_open_fn open_fn = (kmt_open_fn)sys_fn("gdi32.dll", "D3DKMTOpenAdapterFromLuid");
    kmt_query_fn query_fn = (kmt_query_fn)sys_fn("gdi32.dll", "D3DKMTQueryAdapterInfo");
    kmt_close_fn close_fn = (kmt_close_fn)sys_fn("gdi32.dll", "D3DKMTCloseAdapter");
    kmt_open o;
    kmt_address a = {0, 0, 0};
    if (!open_fn || !query_fn || !close_fn) return 0;
    o.luid = luid;
    o.adapter = 0;
    if (open_fn(&o) != 0) return 0;
    kmt_query q = {o.adapter, KMT_ADAPTER_ADDRESS, &a, sizeof(a)};
    LONG st = query_fn(&q);
    kmt_close c = {o.adapter};
    close_fn(&c);
    if (st != 0 || a.bus > 255 || a.device > 31 || a.function > 7) return 0; /* virtual ones report all ones */
    return an_pci_location(0, a.bus, a.device, a.function);
}

static uint64_t luid_to_u64(LUID l) { return (uint64_t)(uint32_t)l.HighPart << 32 | l.LowPart; }

/* "Microsoft Basic Render Driver" is the CPU. On a machine without a GPU, such
 * as a virtual one, Windows lists it without the flag that says so; its numbers
 * are always the same. */
static int is_cpu(const DXGI_ADAPTER_DESC1 *d)
{
    return (d->Flags & DXGI_ADAPTER_FLAG_SOFTWARE) || (d->VendorId == 0x1414 && d->DeviceId == 0x8c);
}

/* Reads the GPUs that can run Direct3D 12; anything else has no use here. */
int an_windows_gpus(an_accel *out, int max)
{
    create_factory_fn create_factory = (create_factory_fn)sys_fn("dxgi.dll", "CreateDXGIFactory1");
    create_device_fn create_device = (create_device_fn)sys_fn("d3d12.dll", "D3D12CreateDevice");
    IDXGIFactory1 *factory = NULL;
    IDXGIAdapter1 *ad = NULL;
    int n = 0;
    if (!create_factory || !create_device || FAILED(create_factory(&IID_IDXGIFactory1, (void **)&factory))) return 0;
    for (UINT i = 0; n < max && SUCCEEDED(IDXGIFactory1_EnumAdapters1(factory, i, &ad)); i++) {
        DXGI_ADAPTER_DESC1 desc;
        ID3D12Device *dev = NULL;
        D3D12_FEATURE_DATA_ARCHITECTURE arch;
        D3D12_FEATURE_DATA_D3D12_OPTIONS1 opt;
        memset(&arch, 0, sizeof(arch));
        memset(&opt, 0, sizeof(opt));
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(ad, &desc)) && !is_cpu(&desc) &&
            SUCCEEDED(create_device((IUnknown *)ad, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&dev)) &&
            SUCCEEDED(ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_ARCHITECTURE, &arch, sizeof(arch)))) {
            an_accel *g = &out[n++];
            memset(g, 0, sizeof(*g));
            desc.Description[sizeof(desc.Description) / sizeof(desc.Description[0]) - 1] = 0;
            if (!WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1, g->name, (int)sizeof(g->name), NULL, NULL))
                g->name[0] = '\0';
            g->shares_ram = arch.UMA != 0;
            g->own_bytes = (uint64_t)desc.DedicatedVideoMemory;
            if (arch.UMA) g->own_bytes += (uint64_t)desc.DedicatedSystemMemory; /* also set aside at boot */
            g->shared_bytes = (uint64_t)desc.SharedSystemMemory;
            if (SUCCEEDED(ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_D3D12_OPTIONS1, &opt, sizeof(opt))))
                g->lanes = opt.TotalLaneCount;
            g->location = win_gpu_location(desc.AdapterLuid);
            g->handle = luid_to_u64(desc.AdapterLuid);
        }
        if (dev) ID3D12Device_Release(dev);
        IDXGIAdapter1_Release(ad);
    }
    IDXGIFactory1_Release(factory);
    return n;
}

/* ---------- NPUs, through DXCore ---------------------------------------- */

typedef struct dxc_adapter dxc_adapter;
typedef struct dxc_list dxc_list;
typedef struct dxc_factory dxc_factory;

/* Only the first entries of each table are declared: as far as they are used. */
typedef struct {
    HRESULT(STDMETHODCALLTYPE *QueryInterface)(dxc_adapter *, REFIID, void **);
    ULONG(STDMETHODCALLTYPE *AddRef)(dxc_adapter *);
    ULONG(STDMETHODCALLTYPE *Release)(dxc_adapter *);
    bool(STDMETHODCALLTYPE *IsValid)(dxc_adapter *);
    bool(STDMETHODCALLTYPE *IsAttributeSupported)(dxc_adapter *, REFGUID);
    bool(STDMETHODCALLTYPE *IsPropertySupported)(dxc_adapter *, uint32_t);
    HRESULT(STDMETHODCALLTYPE *GetProperty)(dxc_adapter *, uint32_t, size_t, void *);
    HRESULT(STDMETHODCALLTYPE *GetPropertySize)(dxc_adapter *, uint32_t, size_t *);
} dxc_adapter_vtbl;
struct dxc_adapter {
    const dxc_adapter_vtbl *v;
};
typedef struct {
    HRESULT(STDMETHODCALLTYPE *QueryInterface)(dxc_list *, REFIID, void **);
    ULONG(STDMETHODCALLTYPE *AddRef)(dxc_list *);
    ULONG(STDMETHODCALLTYPE *Release)(dxc_list *);
    HRESULT(STDMETHODCALLTYPE *GetAdapter)(dxc_list *, uint32_t, REFIID, void **);
    uint32_t(STDMETHODCALLTYPE *GetAdapterCount)(dxc_list *);
} dxc_list_vtbl;
struct dxc_list {
    const dxc_list_vtbl *v;
};
typedef struct {
    HRESULT(STDMETHODCALLTYPE *QueryInterface)(dxc_factory *, REFIID, void **);
    ULONG(STDMETHODCALLTYPE *AddRef)(dxc_factory *);
    ULONG(STDMETHODCALLTYPE *Release)(dxc_factory *);
    HRESULT(STDMETHODCALLTYPE *CreateAdapterList)(dxc_factory *, uint32_t, const GUID *, REFIID, void **);
} dxc_factory_vtbl;
struct dxc_factory {
    const dxc_factory_vtbl *v;
};

enum { DXC_LUID = 0, DXC_DESCRIPTION = 2, DXC_OWN_MEM = 7, DXC_OWN_SYS_MEM = 8, DXC_SHARED_MEM = 9, DXC_HARDWARE = 11,
       DXC_INTEGRATED = 12 };

DEFINE_GUID(DXC_IID_FACTORY, 0x78ee5945, 0xc36e, 0x4b13, 0xa6, 0x69, 0x00, 0x5d, 0xd1, 0x1c, 0x0f, 0x06);
DEFINE_GUID(DXC_IID_LIST, 0x526c7776, 0x40e9, 0x459b, 0xb7, 0x11, 0xf3, 0x2a, 0xd7, 0x6d, 0xfc, 0x28);
DEFINE_GUID(DXC_IID_ADAPTER, 0xf0db4c7f, 0xfe5a, 0x42a2, 0xbd, 0x62, 0xf2, 0xa6, 0xcf, 0x6f, 0xc8, 0x3e);
DEFINE_GUID(DXC_D3D12_GRAPHICS, 0x0c9ece4d, 0x2f6e, 0x4f01, 0x8c, 0x96, 0xe8, 0x9e, 0x33, 0x1b, 0x47, 0xb1);
DEFINE_GUID(DXC_GENERIC_ML, 0xb71b0d41, 0x1088, 0x422f, 0xa2, 0x7c, 0x02, 0x50, 0xb7, 0xd3, 0xa9, 0x88);
DEFINE_GUID(DXC_TYPE_NPU, 0xd46140c4, 0xadd7, 0x451b, 0x9e, 0x56, 0x06, 0xfe, 0x8c, 0x3b, 0x58, 0xed);

static uint64_t dxc_u64(dxc_adapter *a, uint32_t prop)
{
    uint64_t v = 0;
    return SUCCEEDED(a->v->GetProperty(a, prop, sizeof(v), &v)) ? v : 0;
}

static int dxc_bool(dxc_adapter *a, uint32_t prop)
{
    bool v = false;
    return SUCCEEDED(a->v->GetProperty(a, prop, sizeof(v), &v)) && v;
}

/* Hardware with the given attribute and, if without is not NULL, lacking that one. */
static int dxc_enumerate(const GUID *with, const GUID *without, an_accel *out, int max)
{
    typedef HRESULT(WINAPI * create_fn)(REFIID, void **);
    create_fn create = (create_fn)sys_fn("dxcore.dll", "DXCoreCreateAdapterFactory");
    dxc_factory *factory = NULL;
    dxc_list *list = NULL;
    int n = 0;
    if (!create || FAILED(create(&DXC_IID_FACTORY, (void **)&factory))) return 0;
    if (SUCCEEDED(factory->v->CreateAdapterList(factory, 1, with, &DXC_IID_LIST, (void **)&list))) {
        uint32_t count = list->v->GetAdapterCount(list);
        for (uint32_t i = 0; i < count && n < max; i++) {
            dxc_adapter *a = NULL;
            LUID luid;
            if (FAILED(list->v->GetAdapter(list, i, &DXC_IID_ADAPTER, (void **)&a))) continue;
            if (dxc_bool(a, DXC_HARDWARE) && !(without && a->v->IsAttributeSupported(a, without))) {
                an_accel *g = &out[n++];
                memset(g, 0, sizeof(*g));
                g->npu = 1;
                size_t len = 0; /* the size has to be right: a buffer of any other is refused */
                if (SUCCEEDED(a->v->GetPropertySize(a, DXC_DESCRIPTION, &len)) && len > 0 && len <= sizeof(g->name) &&
                    FAILED(a->v->GetProperty(a, DXC_DESCRIPTION, len, g->name)))
                    g->name[0] = '\0';
                g->name[sizeof(g->name) - 1] = '\0';
                g->shares_ram = dxc_bool(a, DXC_INTEGRATED);
                g->own_bytes = dxc_u64(a, DXC_OWN_MEM);
                if (g->shares_ram) g->own_bytes += dxc_u64(a, DXC_OWN_SYS_MEM);
                g->shared_bytes = dxc_u64(a, DXC_SHARED_MEM);
                if (SUCCEEDED(a->v->GetProperty(a, DXC_LUID, sizeof(luid), &luid))) {
                    g->location = win_gpu_location(luid);
                    g->handle = luid_to_u64(luid);
                }
            }
            a->v->Release(a);
        }
        list->v->Release(list);
    }
    factory->v->Release(factory);
    return n;
}

int an_windows_dxcore_gpus(an_accel *out, int max) { return dxc_enumerate(&DXC_D3D12_GRAPHICS, NULL, out, max); }

int an_windows_npus(an_accel *out, int max)
{
    int n = dxc_enumerate(&DXC_TYPE_NPU, NULL, out, max);
    /* older versions of Windows 11 do not know that attribute: there an NPU is
     * what can do machine learning but not graphics */
    return n > 0 ? n : dxc_enumerate(&DXC_GENERIC_ML, &DXC_D3D12_GRAPHICS, out, max);
}

/* ---------- measuring a GPU, with Direct3D 11 compute shaders ------------ */

/* 8 multiply-adds of 4 floats, 512 times, for each of 64 threads in a group */
static const char SHADER_FLOPS[] =
    "RWStructuredBuffer<float4> o:register(u0);[numthreads(64,1,1)]void m(uint3 i:SV_DispatchThreadID){"
    "float4 a=i.x*1e-6,b=a+.1,c=a+.2,d=a+.3;[loop]for(int k=0;k<512;k++){"
    "a=mad(a,b,c);b=mad(b,c,d);c=mad(c,d,a);d=mad(d,a,b);a=mad(a,b,c);b=mad(b,c,d);c=mad(c,d,a);d=mad(d,a,b);}"
    "o[i.x&1023]=a+b+c+d;}";
#define FLOPS_PER_GROUP (64.0 * 512 * 8 * 4 * 2)

/* sums the whole buffer once, each thread stepping through it */
static const char SHADER_READ[] =
    "StructuredBuffer<float4> x:register(t0);RWStructuredBuffer<float4> o:register(u0);"
    "[numthreads(256,1,1)]void m(uint3 i:SV_DispatchThreadID){float4 s=0;"
    "[loop]for(uint k=0;k<%u;k++)s+=x[i.x+k*%uu];o[i.x&1023]=s;}";
#define READ_GROUPS 4096u

typedef struct {
    ID3D11Device *dev;
    ID3D11DeviceContext *ctx;
} d3d11;

typedef HRESULT(WINAPI *compile_fn)(LPCVOID, SIZE_T, LPCSTR, const void *, void *, LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **,
                                    ID3DBlob **);

static ID3D11ComputeShader *compile(d3d11 *g, const char *src)
{
    compile_fn fn = (compile_fn)sys_fn("d3dcompiler_47.dll", "D3DCompile");
    ID3DBlob *code = NULL, *msg = NULL;
    ID3D11ComputeShader *cs = NULL;
    if (fn && SUCCEEDED(fn(src, strlen(src), NULL, NULL, NULL, "m", "cs_5_0", 1u << 15, 0, &code, &msg)))
        ID3D11Device_CreateComputeShader(g->dev, ID3D10Blob_GetBufferPointer(code), ID3D10Blob_GetBufferSize(code), NULL, &cs);
    if (code) ID3D10Blob_Release(code);
    if (msg) ID3D10Blob_Release(msg);
    return cs;
}

/* Waits for a query's answer. A GPU that is reset or hangs never gives one. */
static int answer(d3d11 *g, ID3D11Query *q, void *data, UINT size)
{
    for (int ms = 0; ms < 5000; ms++) {
        HRESULT hr = ID3D11DeviceContext_GetData(g->ctx, (ID3D11Asynchronous *)q, data, size, 0);
        if (hr == S_OK) return 1;
        if (FAILED(hr)) return 0;
        Sleep(1);
    }
    return 0;
}

/* Seconds the GPU spent on one dispatch, by its own clock. <= 0 on failure. */
static double time_dispatch(d3d11 *g, UINT groups)
{
    D3D11_QUERY_DESC qd[3] = {{D3D11_QUERY_TIMESTAMP_DISJOINT, 0}, {D3D11_QUERY_TIMESTAMP, 0}, {D3D11_QUERY_TIMESTAMP, 0}};
    ID3D11Query *q[3] = {NULL, NULL, NULL};
    D3D11_QUERY_DATA_TIMESTAMP_DISJOINT clock;
    UINT64 t0 = 0, t1 = 0;
    double sec = 0.0;
    int ok = 1;
    memset(&clock, 0, sizeof(clock));
    for (int i = 0; i < 3; i++)
        if (FAILED(ID3D11Device_CreateQuery(g->dev, &qd[i], &q[i]))) ok = 0;
    if (ok) {
        ID3D11DeviceContext_Begin(g->ctx, (ID3D11Asynchronous *)q[0]);
        ID3D11DeviceContext_End(g->ctx, (ID3D11Asynchronous *)q[1]);
        ID3D11DeviceContext_Dispatch(g->ctx, groups, 1, 1);
        ID3D11DeviceContext_End(g->ctx, (ID3D11Asynchronous *)q[2]);
        ID3D11DeviceContext_End(g->ctx, (ID3D11Asynchronous *)q[0]);
        ID3D11DeviceContext_Flush(g->ctx);
        if (answer(g, q[0], &clock, sizeof(clock)) && answer(g, q[1], &t0, sizeof(t0)) && answer(g, q[2], &t1, sizeof(t1)) &&
            !clock.Disjoint && clock.Frequency > 0 && t1 > t0)
            sec = (double)(t1 - t0) / (double)clock.Frequency;
    }
    for (int i = 0; i < 3; i++)
        if (q[i]) ID3D11Query_Release(q[i]);
    return sec;
}

/* The fastest of several runs: a GPU takes a moment to leave its idle speed. */
static double fastest(d3d11 *g, UINT groups, double seconds)
{
    double best = 0.0, t0 = an_now_s();
    for (int i = 0; i < 200 && (i < 4 || an_now_s() - t0 < seconds); i++) {
        double t = time_dispatch(g, groups);
        if (t > 0 && (best <= 0 || t < best)) best = t;
    }
    return best;
}

static ID3D11Buffer *structured(d3d11 *g, UINT bytes, UINT bind)
{
    D3D11_BUFFER_DESC d;
    ID3D11Buffer *b = NULL;
    memset(&d, 0, sizeof(d));
    d.ByteWidth = bytes;
    d.Usage = D3D11_USAGE_DEFAULT;
    d.BindFlags = bind;
    d.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    d.StructureByteStride = 16;
    return SUCCEEDED(ID3D11Device_CreateBuffer(g->dev, &d, NULL, &b)) ? b : NULL;
}

static double measure_flops(d3d11 *g)
{
    ID3D11ComputeShader *cs = compile(g, SHADER_FLOPS);
    double t = 0.0;
    UINT groups = 64;
    if (!cs) return 0.0;
    ID3D11DeviceContext_CSSetShader(g->ctx, cs, NULL, 0);
    /* grow the job until it is long enough to time, far below the two seconds
     * after which Windows resets a GPU */
    while ((t = time_dispatch(g, groups)) > 0 && t < 0.015 && groups < 32768) groups *= 2;
    if (t > 0) t = fastest(g, groups, 0.2);
    ID3D11ComputeShader_Release(cs);
    return t > 0 ? groups * FLOPS_PER_GROUP / t / 1e9 : 0.0;
}

static double measure_read(d3d11 *g)
{
    char src[sizeof(SHADER_READ) + 32];
    ID3D11Buffer *buf = NULL;
    ID3D11ShaderResourceView *view = NULL;
    double t = 0.0;
    UINT bytes = 256u << 20; /* larger than any cache on the chip */
    while (bytes >= (64u << 20) && !(buf = structured(g, bytes, D3D11_BIND_SHADER_RESOURCE))) bytes /= 2;
    if (!buf) return 0.0;
    snprintf(src, sizeof(src), SHADER_READ, bytes / 16u / (READ_GROUPS * 256u), READ_GROUPS * 256u);
    ID3D11ComputeShader *cs = compile(g, src);
    if (cs && SUCCEEDED(ID3D11Device_CreateShaderResourceView(g->dev, (ID3D11Resource *)buf, NULL, &view))) {
        ID3D11DeviceContext_CSSetShader(g->ctx, cs, NULL, 0);
        ID3D11DeviceContext_CSSetShaderResources(g->ctx, 0, 1, &view);
        t = fastest(g, READ_GROUPS, 0.25);
        ID3D11ShaderResourceView_Release(view);
    }
    if (cs) ID3D11ComputeShader_Release(cs);
    ID3D11Buffer_Release(buf);
    return t > 0 ? (double)bytes / t / 1e9 : 0.0;
}

int an_windows_gpu_bench(const an_accel *a, double *read_gbs, double *gflops)
{
    create_factory_fn create_factory = (create_factory_fn)sys_fn("dxgi.dll", "CreateDXGIFactory1");
    PFN_D3D11_CREATE_DEVICE create = (PFN_D3D11_CREATE_DEVICE)sys_fn("d3d11.dll", "D3D11CreateDevice");
    IDXGIFactory1 *factory = NULL;
    IDXGIAdapter1 *ad = NULL;
    d3d11 g = {NULL, NULL};
    D3D_FEATURE_LEVEL want = D3D_FEATURE_LEVEL_11_0, got;
    *read_gbs = *gflops = 0.0;
    if (!create_factory || !create || FAILED(create_factory(&IID_IDXGIFactory1, (void **)&factory))) return -1;
    for (UINT i = 0; !g.dev && SUCCEEDED(IDXGIFactory1_EnumAdapters1(factory, i, &ad)); i++) {
        DXGI_ADAPTER_DESC1 desc;
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(ad, &desc)) && luid_to_u64(desc.AdapterLuid) == a->handle &&
            FAILED(create((IDXGIAdapter *)ad, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, &want, 1, D3D11_SDK_VERSION, &g.dev, &got, &g.ctx)))
            g.dev = NULL;
        IDXGIAdapter1_Release(ad);
    }
    IDXGIFactory1_Release(factory);
    if (!g.dev) return -1;
    ID3D11Buffer *out = structured(&g, 1024 * 16, D3D11_BIND_UNORDERED_ACCESS);
    ID3D11UnorderedAccessView *view = NULL;
    if (out && SUCCEEDED(ID3D11Device_CreateUnorderedAccessView(g.dev, (ID3D11Resource *)out, NULL, &view))) {
        ID3D11DeviceContext_CSSetUnorderedAccessViews(g.ctx, 0, 1, &view, NULL);
        *gflops = measure_flops(&g);
        *read_gbs = measure_read(&g);
        ID3D11UnorderedAccessView_Release(view);
    }
    if (out) ID3D11Buffer_Release(out);
    ID3D11DeviceContext_Release(g.ctx);
    ID3D11Device_Release(g.dev);
    return *read_gbs > 0 && *gflops > 0 ? 0 : -1;
}
#else
int an_windows_gpus(an_accel *out, int max)
{
    (void)out;
    (void)max;
    return 0;
}
int an_windows_npus(an_accel *out, int max) { return an_windows_gpus(out, max); }
int an_windows_dxcore_gpus(an_accel *out, int max) { return an_windows_gpus(out, max); }
int an_windows_gpu_bench(const an_accel *g, double *read_gbs, double *gflops)
{
    (void)g;
    *read_gbs = *gflops = 0.0;
    return -1;
}
#endif
