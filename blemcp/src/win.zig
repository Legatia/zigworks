//! Windows' own Bluetooth (the Windows Runtime's Windows.Devices.Bluetooth)
//! as a Backend. Windows names a device by its hardware address.
//!
//! The Windows Runtime is COM: every call here goes through an interface's
//! table of functions by its place in it. The places and the interface ids
//! are those of the Windows SDK's headers (10.0.22621), named beside each.
//! combase.dll is loaded when the radio starts, so the program still starts
//! where there is none. Every wait has a time limit: an operation is asked
//! for its state until it is done or its time is up.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const radio = @import("backend.zig");

const HRESULT = i32;
const Obj = *anyopaque;
const HSTRING = ?*anyopaque;
const W = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Guid = extern struct {
    d1: u32,
    d2: u16,
    d3: u16,
    d4: [8]u8,

    /// "00002a19-0000-1000-8000-00805f9b34fb", either case.
    pub fn parse(text: []const u8) ?Guid {
        if (text.len != 36 or text[8] != '-' or text[13] != '-' or text[18] != '-' or text[23] != '-') return null;
        var g: Guid = undefined;
        g.d1 = std.fmt.parseInt(u32, text[0..8], 16) catch return null;
        g.d2 = std.fmt.parseInt(u16, text[9..13], 16) catch return null;
        g.d3 = std.fmt.parseInt(u16, text[14..18], 16) catch return null;
        const tail = text[19..23] ++ text[24..36];
        for (&g.d4, 0..) |*b, i| b.* = std.fmt.parseInt(u8, tail[i * 2 ..][0..2], 16) catch return null;
        return g;
    }

    fn of(comptime text: []const u8) Guid {
        return comptime parse(text) orelse @compileError("not an id: " ++ text);
    }

    pub fn eql(a: Guid, b: Guid) bool {
        return a.d1 == b.d1 and a.d2 == b.d2 and a.d3 == b.d3 and std.mem.eql(u8, &a.d4, &b.d4);
    }
};

// ---- the system's functions ----

const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
extern "kernel32" fn AcquireSRWLockExclusive(l: *SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(l: *SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(lib: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// combase.dll's, found when the radio starts.
const Com = struct {
    RoInitialize: *const fn (kind: u32) callconv(.winapi) HRESULT,
    RoGetActivationFactory: *const fn (class: HSTRING, iid: *const Guid, out: *?Obj) callconv(.winapi) HRESULT,
    RoActivateInstance: *const fn (class: HSTRING, out: *?Obj) callconv(.winapi) HRESULT,
    WindowsCreateString: *const fn (text: [*]const u16, len: u32, out: *HSTRING) callconv(.winapi) HRESULT,
    WindowsDeleteString: *const fn (s: HSTRING) callconv(.winapi) HRESULT,
    WindowsGetStringRawBuffer: *const fn (s: HSTRING, len: ?*u32) callconv(.winapi) ?[*]const u16,

    fn load() ?Com {
        const lib = LoadLibraryW(W("combase.dll")) orelse return null;
        var c: Com = undefined;
        inline for (@typeInfo(Com).@"struct".field_names) |name| {
            @field(c, name) = @ptrCast(GetProcAddress(lib, name) orelse return null);
        }
        return c;
    }
};

// ---- COM, by place in the table ----

/// The function at place `slot` of the interface `obj` points to.
fn method(obj: Obj, comptime slot: usize, comptime Fn: type) *const Fn {
    const table: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
    return @ptrCast(table.*[slot]);
}

// IUnknown: QueryInterface 0, AddRef 1, Release 2.
// IInspectable adds GetIids 3, GetRuntimeClassName 4, GetTrustLevel 5:
// a Windows Runtime interface's own first function is at 6.
const first = 6;

fn release(obj: ?Obj) void {
    const o = obj orelse return;
    _ = method(o, 2, fn (Obj) callconv(.winapi) u32)(o);
}

fn retain(obj: Obj) void {
    _ = method(obj, 1, fn (Obj) callconv(.winapi) u32)(obj);
}

/// The interface `iid` of `obj`; the caller releases it.
fn query(obj: Obj, iid: *const Guid) ?Obj {
    var out: ?Obj = null;
    if (method(obj, 0, fn (Obj, *const Guid, *?Obj) callconv(.winapi) HRESULT)(obj, iid, &out) < 0) return null;
    return out;
}

const iid_unknown = Guid.of("00000000-0000-0000-c000-000000000046");
const iid_agile = Guid.of("94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90");
// asyncinfo.h: IAsyncInfo. get_Id 6, get_Status 7, get_ErrorCode 8, Cancel 9, Close 10.
const iid_async_info = Guid.of("00000036-0000-0000-c000-000000000046");
// windows.foundation.h: IClosable. Close 6.
const iid_closable = Guid.of("30d5a829-7fa4-4026-83bb-d75bae4ea99e");
// windows.devices.bluetooth.advertisement.h: IBluetoothLEAdvertisementWatcher.
// get_Status 10, put_ScanningMode 12, Start 17, Stop 18, add_Received 19, remove_Received 20.
const iid_watcher = Guid.of("a6ac336f-f3d3-4297-8d6c-c81ea6623f40");
// ITypedEventHandler<BluetoothLEAdvertisementWatcher*, BluetoothLEAdvertisementReceivedEventArgs*>.
const iid_received_handler = Guid.of("90eb4eca-d465-5ea0-a61c-033c8c5ecef2");
// IBluetoothLEAdvertisementReceivedEventArgs (what the handler is given):
// get_RawSignalStrengthInDBm 6, get_BluetoothAddress 7, get_Advertisement 10.
// IBluetoothLEAdvertisement: get_LocalName 8.
// windows.devices.bluetooth.h: IBluetoothLEDeviceStatics. FromBluetoothAddressAsync 7.
const iid_device_statics = Guid.of("c8cf1a19-f0b6-4bf0-8689-41303de2d9f4");
// IBluetoothLEDevice (what that gives): get_ConnectionStatus 9.
// IBluetoothLEDevice3: GetGattServicesWithCacheModeAsync 9.
const iid_device3 = Guid.of("aee9e493-44ac-40dc-af33-b2c13c01ca46");
// windows.devices.bluetooth.genericattributeprofile.h:
// IGattDeviceServicesResult: get_Status 6, get_Services 8.
// IGattDeviceService3: GetCharacteristicsWithCacheModeAsync 12.
const iid_service3 = Guid.of("b293a950-0c53-437c-a9b3-5c3210c6e569");
// IGattCharacteristicsResult: get_Status 6, get_Characteristics 8.
// IGattCharacteristic (a characteristic's own): get_CharacteristicProperties 7,
// get_Uuid 11, ReadValueWithCacheModeAsync 15, WriteValueWithOptionAsync 17,
// WriteClientCharacteristicConfigurationDescriptorAsync 19, add_ValueChanged 20,
// remove_ValueChanged 21.
// ITypedEventHandler<GattCharacteristic*, GattValueChangedEventArgs*>.
const iid_value_handler = Guid.of("c1f420f6-6292-5760-a2c9-9ddf98683cfc");
// IGattReadResult: get_Status 6, get_Value 7.
// IGattValueChangedEventArgs: get_CharacteristicValue 6.
// windows.storage.streams.h: IBuffer. get_Length 7, put_Length 8.
// IBufferFactory: Create 6.
const iid_buffer_factory = Guid.of("71af914d-c10f-484b-bc50-14bc623b3a27");
// robuffer.h: IBufferByteAccess (IUnknown, not IInspectable). Buffer 3.
const iid_byte_access = Guid.of("905a0fef-bc53-11df-8c49-001e4fc686da");
// IVectorView<T>: GetAt 6, get_Size 7.
// IAsyncOperation<T>: GetResults 8.

const uncached: i32 = 1; // BluetoothCacheMode.Uncached: ask the device, not Windows' memory of it
const gatt_ok: i32 = 0; // GattCommunicationStatus.Success; 1 is Unreachable
const prop_write_no_response: u32 = 0x04; // GattCharacteristicProperties
const prop_write: u32 = 0x08;
const prop_notify: u32 = 0x10;
const prop_indicate: u32 = 0x20;

const find_ms = 10_000;
const connect_ms = 20_000;
const call_ms = 10_000;

/// Waits for the operation `op` to end; error.NoAnswer when it has not
/// within `ms` (it is then told to stop).
fn finish(op: Obj, ms: u32) !void {
    const info = query(op, &iid_async_info) orelse return error.Failed;
    defer release(info);
    const until = GetTickCount64() + ms;
    while (true) {
        var status: i32 = 0;
        if (method(info, 7, fn (Obj, *i32) callconv(.winapi) HRESULT)(info, &status) < 0) return error.Failed;
        switch (status) {
            0 => {},
            1 => return,
            else => return error.Failed,
        }
        if (GetTickCount64() > until) {
            _ = method(info, 9, fn (Obj) callconv(.winapi) HRESULT)(info);
            return error.NoAnswer;
        }
        Sleep(5);
    }
}

/// What the finished operation `op` gives, when that is an object.
fn resultObj(op: Obj) !Obj {
    var out: ?Obj = null;
    if (method(op, 8, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(op, &out) < 0) return error.Failed;
    return out orelse error.NotInRange;
}

/// What the finished operation `op` gives, when that is a status.
fn resultStatus(op: Obj) !i32 {
    var out: i32 = 0;
    if (method(op, 8, fn (Obj, *i32) callconv(.winapi) HRESULT)(op, &out) < 0) return error.Failed;
    return out;
}

fn vectorSize(v: Obj) u32 {
    var n: u32 = 0;
    _ = method(v, 7, fn (Obj, *u32) callconv(.winapi) HRESULT)(v, &n);
    return n;
}

fn vectorAt(v: Obj, i: u32) ?Obj {
    var out: ?Obj = null;
    if (method(v, 6, fn (Obj, u32, *?Obj) callconv(.winapi) HRESULT)(v, i, &out) < 0) return null;
    return out;
}

/// The bytes of the buffer `buf`, copied into `out`; null when they do
/// not fit.
fn bufferBytes(buf: Obj, out: []u8) ?[]u8 {
    var len: u32 = 0;
    if (method(buf, 7, fn (Obj, *u32) callconv(.winapi) HRESULT)(buf, &len) < 0) return null;
    if (len > out.len) return null;
    if (len == 0) return out[0..0];
    const access = query(buf, &iid_byte_access) orelse return null;
    defer release(access);
    var ptr: ?[*]u8 = null;
    if (method(access, 3, fn (Obj, *?[*]u8) callconv(.winapi) HRESULT)(access, &ptr) < 0) return null;
    @memcpy(out[0..len], (ptr orelse return null)[0..len]);
    return out[0..len];
}

fn close(obj: Obj) void {
    const c = query(obj, &iid_closable) orelse return;
    defer release(c);
    _ = method(c, 6, fn (Obj) callconv(.winapi) HRESULT)(c);
}

// ---- an event handler: a COM object of this program's own ----

/// What Windows calls when an event fires. It is this program's object:
/// counted, and freed by whoever made it once Windows has let go of it.
const Handler = extern struct {
    table: *const Table = &the_table,
    refs: std.atomic.Value(u32) = .init(1),
    iid: *const Guid,
    ctx: *anyopaque,
    invoke: *const fn (ctx: *anyopaque, sender: ?Obj, args: ?Obj) callconv(.c) void,

    const Table = extern struct {
        QueryInterface: *const fn (*Handler, *const Guid, *?Obj) callconv(.winapi) HRESULT,
        AddRef: *const fn (*Handler) callconv(.winapi) u32,
        Release: *const fn (*Handler) callconv(.winapi) u32,
        Invoke: *const fn (*Handler, ?Obj, ?Obj) callconv(.winapi) HRESULT,
    };
    const the_table: Table = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = releaseRef, .Invoke = invokeIt };

    const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));

    fn queryInterface(h: *Handler, iid: *const Guid, out: *?Obj) callconv(.winapi) HRESULT {
        // itself, as the handler it is, and as an object any thread may call
        if (iid.eql(iid_unknown) or iid.eql(iid_agile) or iid.eql(h.iid.*)) {
            _ = h.refs.fetchAdd(1, .monotonic);
            out.* = h;
            return 0;
        }
        out.* = null;
        return E_NOINTERFACE;
    }
    fn addRef(h: *Handler) callconv(.winapi) u32 {
        return h.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn releaseRef(h: *Handler) callconv(.winapi) u32 {
        return h.refs.fetchSub(1, .acq_rel) - 1;
    }
    fn invokeIt(h: *Handler, sender: ?Obj, args: ?Obj) callconv(.winapi) HRESULT {
        h.invoke(h.ctx, sender, args);
        return 0;
    }
};

// ---- the radio ----

const Char = struct { uuid: Guid, obj: Obj, props: u32 };

const Watch = struct {
    win: *Win,
    uuid: Guid,
    char: Obj,
    handler: Handler,
    token: i64 = 0,
    bytes: [512]u8 = undefined,
    len: u16 = 0,
    seq: u64 = 0,
    dropped: bool = false,
};

const Dev = struct {
    /// As the file has it: lower case.
    address: []u8,
    number: u64,
    name: [248]u8 = undefined,
    name_len: u8 = 0,
    rssi: i32 = 0,
    /// When an advertisement of it last came (0: never).
    heard_ms: u64 = 0,
    /// Connected: Windows' object for it, its services and characteristics.
    device: ?Obj = null,
    services: std.ArrayList(Obj) = .empty,
    chars: std.ArrayList(Char) = .empty,
    watches: std.ArrayList(*Watch) = .empty,
    used_ms: u64 = 0,
};

/// "c4:7c:8d:12:34:56" as the number Windows uses.
pub fn addressNumber(text: []const u8) ?u64 {
    if (text.len != 17) return null;
    var n: u64 = 0;
    for (0..6) |i| {
        if (i > 0 and text[i * 3 - 1] != ':') return null;
        n = (n << 8) | (std.fmt.parseInt(u8, text[i * 3 ..][0..2], 16) catch return null);
    }
    return n;
}

pub fn addressText(buf: *[17]u8, n: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        @as(u8, @truncate(n >> 40)), @as(u8, @truncate(n >> 32)), @as(u8, @truncate(n >> 24)),
        @as(u8, @truncate(n >> 16)), @as(u8, @truncate(n >> 8)),  @as(u8, @truncate(n)),
    }) catch unreachable;
}

pub const Win = struct {
    gpa: Allocator,
    com: Com,
    /// What the handlers and `seen` and `latest` look at.
    state: SRWLOCK = .{},
    /// One call to a device at a time.
    busy: SRWLOCK = .{},
    devs: []Dev,
    all: bool,
    heard: std.ArrayList(Dev) = .empty,
    /// Watches taken off a device's list where they could not be freed
    /// (under `state`); freed by whoever next holds `busy`.
    dead: std.ArrayList(*Watch) = .empty,
    watcher: ?Obj = null,
    received: Handler,
    received_token: i64 = 0,
    device_statics: ?Obj = null,
    buffer_factory: ?Obj = null,
    stopping: std.atomic.Value(bool) = .init(false),
    keeper: ?std.Thread = null,
    idle_ms: u32 = 5000,

    /// `why` is filled when Bluetooth can't be used.
    pub fn start(gpa: Allocator, addresses: []const []const u8, all: bool, why: *[200]u8) !*Win {
        @memset(why, 0);
        const com = Com.load() orelse {
            say(why, "this Windows has no Windows Runtime (Windows 10 or later is needed)", .{});
            return error.NoBluetooth;
        };
        const w = try gpa.create(Win);
        w.* = .{ .gpa = gpa, .com = com, .devs = &.{}, .all = all, .received = .{ .iid = &iid_received_handler, .ctx = w, .invoke = onReceived } };
        errdefer w.stop();
        w.devs = try listed(gpa, addresses);
        // many threads, none of them with a window: 1 is RO_INIT_MULTITHREADED
        _ = com.RoInitialize(1);
        w.device_statics = w.factory(W("Windows.Devices.Bluetooth.BluetoothLEDevice"), &iid_device_statics);
        w.buffer_factory = w.factory(W("Windows.Storage.Streams.Buffer"), &iid_buffer_factory);
        const made = w.activate(W("Windows.Devices.Bluetooth.Advertisement.BluetoothLEAdvertisementWatcher"));
        defer release(made);
        const watcher = if (made) |m| query(m, &iid_watcher) else null;
        if (w.device_statics == null or w.buffer_factory == null or watcher == null) {
            release(watcher);
            say(why, "this Windows does not offer Bluetooth Low Energy to programs", .{});
            return error.NoBluetooth;
        }
        w.watcher = watcher;
        const wt = watcher.?;
        // 1 is BluetoothLEScanningMode.Active: a device is asked for its name
        _ = method(wt, 12, fn (Obj, i32) callconv(.winapi) HRESULT)(wt, 1);
        if (method(wt, 19, fn (Obj, *Handler, *i64) callconv(.winapi) HRESULT)(wt, &w.received, &w.received_token) < 0) {
            say(why, "Windows would not say what it hears over Bluetooth", .{});
            return error.NoBluetooth;
        }
        const started = method(wt, 17, fn (Obj) callconv(.winapi) HRESULT)(wt);
        // 4 is BluetoothLEAdvertisementWatcherStatus.Aborted: no radio, or it is off
        var status: i32 = 0;
        var waited: u32 = 0;
        while (waited < 500) : (waited += 50) {
            Sleep(50);
            _ = method(wt, 10, fn (Obj, *i32) callconv(.winapi) HRESULT)(wt, &status);
            if (status == 4) break;
        }
        if (started < 0 or status == 4) {
            say(why, "Bluetooth is off, this machine has no Bluetooth radio, or programs may not use radios here (Settings, Privacy & security, Radios)", .{});
            return error.NoBluetooth;
        }
        w.keeper = try std.Thread.spawn(.{}, keep, .{w});
        return w;
    }

    fn listed(gpa: Allocator, addresses: []const []const u8) ![]Dev {
        const devs = try gpa.alloc(Dev, addresses.len);
        var made: usize = 0;
        errdefer {
            for (devs[0..made]) |d| gpa.free(d.address);
            gpa.free(devs);
        }
        for (addresses) |ad| {
            const low = try std.ascii.allocLowerString(gpa, ad);
            // an address that is no hardware address is never heard
            devs[made] = .{ .address = low, .number = addressNumber(low) orelse 0 };
            made += 1;
        }
        return devs;
    }

    fn say(why: *[200]u8, comptime fmt: []const u8, args: anytype) void {
        _ = std.fmt.bufPrint(why[0 .. why.len - 1], fmt, args) catch {
            const n = @min(fmt.len, why.len - 1);
            @memcpy(why[0..n], fmt[0..n]);
        };
    }

    fn hstring(w: *Win, text: [:0]const u16) HSTRING {
        var s: HSTRING = null;
        _ = w.com.WindowsCreateString(text.ptr, @intCast(text.len), &s);
        return s;
    }

    fn factory(w: *Win, class: [:0]const u16, iid: *const Guid) ?Obj {
        const name = w.hstring(class);
        defer _ = w.com.WindowsDeleteString(name);
        var out: ?Obj = null;
        if (w.com.RoGetActivationFactory(name, iid, &out) < 0) return null;
        return out;
    }

    fn activate(w: *Win, class: [:0]const u16) ?Obj {
        const name = w.hstring(class);
        defer _ = w.com.WindowsDeleteString(name);
        var out: ?Obj = null;
        if (w.com.RoActivateInstance(name, &out) < 0) return null;
        return out;
    }

    pub fn stop(w: *Win) void {
        w.stopping.store(true, .release);
        if (w.keeper) |th| th.join();
        if (w.watcher) |wt| {
            _ = method(wt, 18, fn (Obj) callconv(.winapi) HRESULT)(wt);
            if (w.received_token != 0) _ = method(wt, 20, fn (Obj, i64) callconv(.winapi) HRESULT)(wt, w.received_token);
            release(wt);
        }
        for (w.devs) |*d| {
            w.release_device(d, false);
            d.services.deinit(w.gpa);
            d.chars.deinit(w.gpa);
            d.watches.deinit(w.gpa);
            w.gpa.free(d.address);
        }
        w.gpa.free(w.devs);
        w.bury();
        w.dead.deinit(w.gpa);
        for (w.heard.items) |*d| w.gpa.free(d.address);
        w.heard.deinit(w.gpa);
        release(w.device_statics);
        release(w.buffer_factory);
        // Windows may still hold the handler for a moment after it was taken
        // off: this object goes only when nothing counts it any more
        var waited: u32 = 0;
        while (w.received.refs.load(.acquire) > 1 and waited < 1000) : (waited += 10) Sleep(10);
        if (w.received.refs.load(.acquire) <= 1) w.gpa.destroy(w);
    }

    pub fn backend(w: *Win) radio.Backend {
        return .{ .ctx = w, .seenFn = seenFn, .readFn = readFn, .writeFn = writeFn, .watchFn = watchFn, .latestFn = latestFn, .unwatchFn = unwatchFn };
    }

    pub const Heard = struct { id: [40]u8, name: [248]u8, rssi: i32, age_s: f64 };

    /// The `i`th device heard so far (with `all`); null past the end.
    pub fn nth(w: *Win, i: usize) ?Heard {
        AcquireSRWLockExclusive(&w.state);
        defer ReleaseSRWLockExclusive(&w.state);
        if (i >= w.heard.items.len) return null;
        const d = &w.heard.items[i];
        var hd: Heard = .{ .id = @splat(0), .name = @splat(0), .rssi = d.rssi, .age_s = @as(f64, @floatFromInt(GetTickCount64() - d.heard_ms)) / 1000.0 };
        @memcpy(hd.id[0..d.address.len], d.address);
        @memcpy(hd.name[0..d.name_len], d.name[0..d.name_len]);
        return hd;
    }

    /// An advertisement came. One from a device the file does not list is
    /// dropped before anything of it is kept (but for `discover`).
    fn onReceived(ctx: *anyopaque, _: ?Obj, args_in: ?Obj) callconv(.c) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const args = args_in orelse return;
        var number: u64 = 0;
        if (method(args, 7, fn (Obj, *u64) callconv(.winapi) HRESULT)(args, &number) < 0) return;
        var rssi: i16 = 0;
        _ = method(args, 6, fn (Obj, *i16) callconv(.winapi) HRESULT)(args, &rssi);
        AcquireSRWLockExclusive(&w.state);
        defer ReleaseSRWLockExclusive(&w.state);
        const d: *Dev = for (w.devs) |*x| {
            if (x.number == number and number != 0) break x;
        } else blk: {
            if (!w.all) return;
            for (w.heard.items) |*x| if (x.number == number) break :blk x;
            var text: [17]u8 = undefined;
            const owned = w.gpa.dupe(u8, addressText(&text, number)) catch return;
            w.heard.append(w.gpa, .{ .address = owned, .number = number }) catch {
                w.gpa.free(owned);
                return;
            };
            break :blk &w.heard.items[w.heard.items.len - 1];
        };
        d.rssi = rssi;
        d.heard_ms = GetTickCount64();
        // its name, when this advertisement carries one
        var adv: ?Obj = null;
        if (method(args, 10, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(args, &adv) < 0) return;
        const a = adv orelse return;
        defer release(a);
        var name: HSTRING = null;
        if (method(a, 8, fn (Obj, *HSTRING) callconv(.winapi) HRESULT)(a, &name) < 0) return;
        defer _ = w.com.WindowsDeleteString(name);
        var len: u32 = 0;
        const raw = w.com.WindowsGetStringRawBuffer(name, &len) orelse return;
        if (len == 0) return;
        const n = std.unicode.utf16LeToUtf8(d.name[0 .. d.name.len - 1], raw[0..@min(len, 80)]) catch return;
        d.name_len = @intCast(n);
    }

    /// A watched characteristic sent a value.
    fn onValue(ctx: *anyopaque, _: ?Obj, args_in: ?Obj) callconv(.c) void {
        const watch: *Watch = @ptrCast(@alignCast(ctx));
        const args = args_in orelse return;
        var buf: ?Obj = null;
        if (method(args, 6, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(args, &buf) < 0) return;
        const b = buf orelse return;
        defer release(b);
        var bytes: [512]u8 = undefined;
        const got = bufferBytes(b, &bytes) orelse return;
        AcquireSRWLockExclusive(&watch.win.state);
        defer ReleaseSRWLockExclusive(&watch.win.state);
        if (watch.dropped) return;
        watch.len = @intCast(got.len);
        @memcpy(watch.bytes[0..got.len], got);
        watch.seq += 1;
    }

    /// Every half second: a device nobody has called for a while is let go
    /// of, so that other things can connect and it advertises again; a
    /// watched device stays, and one whose connection dropped has its
    /// watches ended.
    fn keep(w: *Win) void {
        _ = w.com.RoInitialize(1);
        var slept: u32 = 0;
        while (!w.stopping.load(.acquire)) {
            Sleep(50);
            slept += 50;
            if (slept < 500) continue;
            slept = 0;
            AcquireSRWLockExclusive(&w.busy);
            defer ReleaseSRWLockExclusive(&w.busy);
            w.bury();
            for (w.devs) |*d| {
                const dev = d.device orelse continue;
                // 0 is BluetoothConnectionStatus.Disconnected
                var status: i32 = 1;
                _ = method(dev, 9, fn (Obj, *i32) callconv(.winapi) HRESULT)(dev, &status);
                var watches: usize = 0;
                {
                    AcquireSRWLockExclusive(&w.state);
                    defer ReleaseSRWLockExclusive(&w.state);
                    watches = d.watches.items.len;
                }
                if (status == 0 and watches > 0) {
                    w.release_device(d, true);
                } else if (watches == 0 and GetTickCount64() - d.used_ms > w.idle_ms) {
                    w.release_device(d, false);
                }
            }
        }
    }

    /// Frees the watches on `dead`. With `busy` held, or when nothing else runs.
    fn bury(w: *Win) void {
        while (true) {
            var x: ?*Watch = null;
            {
                AcquireSRWLockExclusive(&w.state);
                defer ReleaseSRWLockExclusive(&w.state);
                x = w.dead.pop();
            }
            w.endWatch(x orelse return);
        }
    }

    /// Lets go of a device: its watches end, and Windows may disconnect.
    /// With `busy` held, or when nothing else runs. `keep_dropped`: the
    /// watches stay listed, as dropped, until `latest` has said so once.
    fn release_device(w: *Win, d: *Dev, keep_dropped: bool) void {
        // marked and copied under the lock; Windows is told after it, since
        // taking a handler off may wait for a call of it that is under way,
        // and that call waits for the lock
        var all: std.ArrayList(*Watch) = .empty;
        defer all.deinit(w.gpa);
        {
            AcquireSRWLockExclusive(&w.state);
            defer ReleaseSRWLockExclusive(&w.state);
            for (d.watches.items) |x| x.dropped = true;
            // no memory for the copy: they stay listed, dropped and silent
            if (all.appendSlice(w.gpa, d.watches.items)) |_| {
                if (!keep_dropped) d.watches.clearRetainingCapacity();
            } else |_| {}
        }
        // one that `latest` takes off meanwhile goes to `dead`, which only a
        // holder of `busy` frees: it is still there to be unhooked
        for (all.items) |x| w.unhook(x);
        if (!keep_dropped) for (all.items) |x| w.endWatch(x);
        for (d.chars.items) |c| release(c.obj);
        d.chars.clearRetainingCapacity();
        for (d.services.items) |s| {
            close(s);
            release(s);
        }
        d.services.clearRetainingCapacity();
        if (d.device) |dev| {
            close(dev);
            release(dev);
        }
        d.device = null;
    }

    /// Takes a watch's handler off its characteristic.
    fn unhook(w: *Win, x: *Watch) void {
        _ = w;
        if (x.token == 0) return;
        _ = method(x.char, 21, fn (Obj, i64) callconv(.winapi) HRESULT)(x.char, x.token);
        x.token = 0;
    }

    /// Frees a watch that is off every list.
    fn endWatch(w: *Win, x: *Watch) void {
        w.unhook(x);
        release(x.char);
        var waited: u32 = 0;
        while (x.handler.refs.load(.acquire) > 1 and waited < 1000) : (waited += 10) Sleep(10);
        // still counted by Windows after a second: left, not freed under it
        if (x.handler.refs.load(.acquire) <= 1) w.gpa.destroy(x);
    }

    fn find(w: *Win, address: []const u8) ?*Dev {
        for (w.devs) |*d| if (std.mem.eql(u8, d.address, address)) return d;
        return null;
    }

    fn seenFn(ctx: *anyopaque, address: []const u8) radio.Seen {
        const w: *Win = @ptrCast(@alignCast(ctx));
        AcquireSRWLockExclusive(&w.state);
        defer ReleaseSRWLockExclusive(&w.state);
        const d = w.find(address) orelse return .{ .presence = .not_seen };
        const name = d.name[0..d.name_len];
        // a connected device is here; it does not advertise meanwhile
        if (d.device != null) return .{ .presence = if (d.heard_ms != 0) radio.presenceOf(d.rssi, 0) else .in_range, .name = name };
        if (d.heard_ms == 0) return .{ .presence = .not_seen, .name = name };
        const age = @as(f64, @floatFromInt(GetTickCount64() - d.heard_ms)) / 1000.0;
        return .{ .presence = radio.presenceOf(d.rssi, age), .name = name };
    }

    /// The device connected and its characteristics known; the one called
    /// `uuid`. With `busy` held.
    fn reach(w: *Win, d: *Dev, uuid: []const u8) !Char {
        const want = Guid.parse(uuid) orelse return error.NoSuchCharacteristic;
        _ = w.com.RoInitialize(1);
        d.used_ms = GetTickCount64();
        if (d.device == null) {
            if (d.number == 0) return error.NotInRange;
            errdefer w.release_device(d, false);
            const statics = w.device_statics.?;
            var op: ?Obj = null;
            if (method(statics, 7, fn (Obj, u64, *?Obj) callconv(.winapi) HRESULT)(statics, d.number, &op) < 0) return error.NotInRange;
            defer release(op);
            // Windows failing to look (no radio, say) is the device not being there
            finish(op.?, find_ms) catch |e| return if (e == error.NoAnswer) e else error.NotInRange;
            // nothing at that address that Windows knows: null
            const dev = try resultObj(op.?);
            {
                AcquireSRWLockExclusive(&w.state);
                defer ReleaseSRWLockExclusive(&w.state);
                d.device = dev;
            }
            const dev3 = query(dev, &iid_device3) orelse return error.Failed;
            defer release(dev3);
            var sop: ?Obj = null;
            if (method(dev3, 9, fn (Obj, i32, *?Obj) callconv(.winapi) HRESULT)(dev3, uncached, &sop) < 0) return error.NotInRange;
            defer release(sop);
            // this is the connecting
            try finish(sop.?, connect_ms);
            const sres = try resultObj(sop.?);
            defer release(sres);
            var status: i32 = 1;
            _ = method(sres, 6, fn (Obj, *i32) callconv(.winapi) HRESULT)(sres, &status);
            if (status != gatt_ok) return error.NotInRange;
            var services: ?Obj = null;
            if (method(sres, 8, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(sres, &services) < 0) return error.Failed;
            defer release(services);
            const sv = services orelse return error.Failed;
            for (0..vectorSize(sv)) |i| {
                const service = vectorAt(sv, @intCast(i)) orelse continue;
                d.services.append(w.gpa, service) catch {
                    release(service);
                    return error.OutOfMemory;
                };
                const service3 = query(service, &iid_service3) orelse continue;
                defer release(service3);
                var cop: ?Obj = null;
                if (method(service3, 12, fn (Obj, i32, *?Obj) callconv(.winapi) HRESULT)(service3, uncached, &cop) < 0) continue;
                defer release(cop);
                // a service Windows keeps to itself answers with a status, or not at all
                finish(cop.?, call_ms) catch continue;
                const cres = resultObj(cop.?) catch continue;
                defer release(cres);
                var cstatus: i32 = 1;
                _ = method(cres, 6, fn (Obj, *i32) callconv(.winapi) HRESULT)(cres, &cstatus);
                if (cstatus != gatt_ok) continue;
                var chars: ?Obj = null;
                if (method(cres, 8, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(cres, &chars) < 0) continue;
                defer release(chars);
                const cv = chars orelse continue;
                for (0..vectorSize(cv)) |j| {
                    const ch = vectorAt(cv, @intCast(j)) orelse continue;
                    var c: Char = .{ .uuid = undefined, .obj = ch, .props = 0 };
                    if (method(ch, 11, fn (Obj, *Guid) callconv(.winapi) HRESULT)(ch, &c.uuid) < 0) {
                        release(ch);
                        continue;
                    }
                    _ = method(ch, 7, fn (Obj, *u32) callconv(.winapi) HRESULT)(ch, &c.props);
                    d.chars.append(w.gpa, c) catch {
                        release(ch);
                        return error.OutOfMemory;
                    };
                }
            }
        }
        for (d.chars.items) |c| if (c.uuid.eql(want)) return c;
        return error.NoSuchCharacteristic;
    }

    /// What a status that is not Success is: 1, the device did not answer.
    fn gone(w: *Win, d: *Dev, status: i32) anyerror {
        if (status == 1) {
            w.release_device(d, true);
            return error.NotInRange;
        }
        return error.Failed;
    }

    fn readFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror![]u8 {
        const w: *Win = @ptrCast(@alignCast(ctx));
        AcquireSRWLockExclusive(&w.busy);
        defer ReleaseSRWLockExclusive(&w.busy);
        const d = w.find(address) orelse return error.NotInRange;
        const c = try w.reach(d, uuid);
        var op: ?Obj = null;
        if (method(c.obj, 15, fn (Obj, i32, *?Obj) callconv(.winapi) HRESULT)(c.obj, uncached, &op) < 0) return error.Failed;
        defer release(op);
        try finish(op.?, call_ms);
        const res = try resultObj(op.?);
        defer release(res);
        d.used_ms = GetTickCount64();
        var status: i32 = 1;
        _ = method(res, 6, fn (Obj, *i32) callconv(.winapi) HRESULT)(res, &status);
        if (status != gatt_ok) return w.gone(d, status);
        var buf: ?Obj = null;
        if (method(res, 7, fn (Obj, *?Obj) callconv(.winapi) HRESULT)(res, &buf) < 0) return error.Failed;
        defer release(buf);
        var bytes: [512]u8 = undefined;
        const got = bufferBytes(buf orelse return a.alloc(u8, 0), &bytes) orelse return error.TooLong;
        return a.dupe(u8, got);
    }

    fn writeFn(ctx: *anyopaque, address: []const u8, uuid: []const u8, bytes: []const u8) anyerror!void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        if (bytes.len > 512) return error.TooLong;
        AcquireSRWLockExclusive(&w.busy);
        defer ReleaseSRWLockExclusive(&w.busy);
        const d = w.find(address) orelse return error.NotInRange;
        const c = try w.reach(d, uuid);
        const fac = w.buffer_factory.?;
        var buf: ?Obj = null;
        if (method(fac, 6, fn (Obj, u32, *?Obj) callconv(.winapi) HRESULT)(fac, @intCast(@max(bytes.len, 1)), &buf) < 0) return error.Failed;
        defer release(buf);
        const b = buf orelse return error.Failed;
        if (bytes.len > 0) {
            const access = query(b, &iid_byte_access) orelse return error.Failed;
            defer release(access);
            var ptr: ?[*]u8 = null;
            if (method(access, 3, fn (Obj, *?[*]u8) callconv(.winapi) HRESULT)(access, &ptr) < 0) return error.Failed;
            @memcpy((ptr orelse return error.Failed)[0..bytes.len], bytes);
        }
        if (method(b, 8, fn (Obj, u32) callconv(.winapi) HRESULT)(b, @intCast(bytes.len)) < 0) return error.Failed;
        // 0 is GattWriteOption.WriteWithResponse; 1 where the device takes only the other
        const option: i32 = if (c.props & prop_write == 0 and c.props & prop_write_no_response != 0) 1 else 0;
        var op: ?Obj = null;
        if (method(c.obj, 17, fn (Obj, Obj, i32, *?Obj) callconv(.winapi) HRESULT)(c.obj, b, option, &op) < 0) return error.Failed;
        defer release(op);
        try finish(op.?, call_ms);
        d.used_ms = GetTickCount64();
        const status = try resultStatus(op.?);
        if (status != gatt_ok) return w.gone(d, status);
    }

    /// Tells the device what to send for a characteristic: 0 nothing,
    /// 1 notifications, 2 indications.
    fn configure(c: Char, value: i32, ms: u32) !i32 {
        var op: ?Obj = null;
        if (method(c.obj, 19, fn (Obj, i32, *?Obj) callconv(.winapi) HRESULT)(c.obj, value, &op) < 0) return error.Failed;
        defer release(op);
        try finish(op.?, ms);
        return resultStatus(op.?);
    }

    fn watchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) anyerror!void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        AcquireSRWLockExclusive(&w.busy);
        defer ReleaseSRWLockExclusive(&w.busy);
        const d = w.find(address) orelse return error.NotInRange;
        const c = try w.reach(d, uuid);
        if (c.props & (prop_notify | prop_indicate) == 0) return error.NotOffered;
        // watching twice is not an error
        for (d.watches.items) |x| if (x.uuid.eql(c.uuid) and !x.dropped) return;
        const x = try w.gpa.create(Watch);
        x.* = .{ .win = w, .uuid = c.uuid, .char = c.obj, .handler = .{ .iid = &iid_value_handler, .ctx = x, .invoke = onValue } };
        retain(c.obj);
        var listed_it = false;
        errdefer if (!listed_it) w.endWatch(x);
        // heard before it is asked for: a value may come ahead of the answer
        if (method(c.obj, 20, fn (Obj, *Handler, *i64) callconv(.winapi) HRESULT)(c.obj, &x.handler, &x.token) < 0) return error.Failed;
        const status = try configure(c, if (c.props & prop_notify != 0) 1 else 2, call_ms);
        if (status != gatt_ok) {
            w.endWatch(x);
            listed_it = true;
            return w.gone(d, status);
        }
        {
            AcquireSRWLockExclusive(&w.state);
            defer ReleaseSRWLockExclusive(&w.state);
            // one that dropped and was not asked after: replaced
            var i: usize = 0;
            while (i < d.watches.items.len) {
                if (d.watches.items[i].uuid.eql(c.uuid)) {
                    w.dead.append(w.gpa, d.watches.swapRemove(i)) catch {};
                } else i += 1;
            }
            try d.watches.append(w.gpa, x);
            listed_it = true;
        }
        d.used_ms = GetTickCount64();
    }

    fn latestFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror!?radio.Latest {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const want = Guid.parse(uuid) orelse return error.NotWatched;
        AcquireSRWLockExclusive(&w.state);
        defer ReleaseSRWLockExclusive(&w.state);
        const d = w.find(address) orelse return error.NotInRange;
        for (d.watches.items, 0..) |x, i| {
            if (!x.uuid.eql(want)) continue;
            if (x.dropped) {
                // said once; after that it is not watched
                w.dead.append(w.gpa, d.watches.swapRemove(i)) catch {};
                return error.NotInRange;
            }
            if (x.seq == 0) return null;
            return .{ .bytes = try a.dupe(u8, x.bytes[0..x.len]), .seq = x.seq };
        }
        return error.NotWatched;
    }

    fn unwatchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const want = Guid.parse(uuid) orelse return;
        AcquireSRWLockExclusive(&w.busy);
        defer ReleaseSRWLockExclusive(&w.busy);
        const d = w.find(address) orelse return;
        var taken: ?*Watch = null;
        {
            AcquireSRWLockExclusive(&w.state);
            defer ReleaseSRWLockExclusive(&w.state);
            for (d.watches.items, 0..) |x, i| if (x.uuid.eql(want)) {
                taken = x;
                _ = d.watches.swapRemove(i);
                break;
            };
        }
        const x = taken orelse return;
        d.used_ms = GetTickCount64();
        // the device is told to stop sending, where it is still there
        if (!x.dropped and d.device != null) _ = configure(.{ .uuid = x.uuid, .obj = x.char, .props = 0 }, 0, 3000) catch 0;
        w.endWatch(x);
    }
};

// ---- tests: what needs no radio ----

const t = std.testing;

test "an_address_is_the_number_windows_uses_and_back" {
    try t.expectEqual(@as(?u64, 0xc47c8d123456), addressNumber("c4:7c:8d:12:34:56"));
    try t.expectEqual(@as(?u64, 0xC47C8D123456), addressNumber("C4:7C:8D:12:34:56"));
    try t.expectEqual(@as(?u64, null), addressNumber("c4:7c:8d:12:34"));
    try t.expectEqual(@as(?u64, null), addressNumber("c4-7c-8d-12-34-56"));
    // a Mac's identifier is no hardware address
    try t.expectEqual(@as(?u64, null), addressNumber("7e1f0c52-0000-0000-0000-00000000"));
    var buf: [17]u8 = undefined;
    try t.expectEqualStrings("c4:7c:8d:12:34:56", addressText(&buf, 0xc47c8d123456));
    try t.expectEqualStrings("00:00:00:00:00:01", addressText(&buf, 1));
}

test "an_id_reads_as_windows_lays_it_out" {
    const g = Guid.parse("00002A19-0000-1000-8000-00805f9b34fb").?;
    try t.expectEqual(@as(u32, 0x2a19), g.d1);
    try t.expectEqual(@as(u16, 0), g.d2);
    try t.expectEqual(@as(u16, 0x1000), g.d3);
    try t.expectEqualSlices(u8, &.{ 0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b, 0x34, 0xfb }, &g.d4);
    try t.expect(g.eql(Guid.parse("00002a19-0000-1000-8000-00805f9b34fb").?));
    try t.expect(!g.eql(Guid.parse("00002a37-0000-1000-8000-00805f9b34fb").?));
    try t.expect(Guid.parse("2a19") == null);
    try t.expect(Guid.parse("00002a19+0000-1000-8000-00805f9b34fb") == null);
    try t.expectEqual(@as(usize, 16), @sizeOf(Guid));
}

/// A radio that was not started: what the tests below call Windows with.
fn unstarted(gpa: Allocator, addresses: []const []const u8) !?*Win {
    if (builtin.os.tag != .windows) return null;
    const com = Com.load() orelse return null;
    _ = com.RoInitialize(1);
    const w = try gpa.create(Win);
    w.* = .{ .gpa = gpa, .com = com, .devs = &.{}, .all = false, .received = .{ .iid = &iid_received_handler, .ctx = w, .invoke = Win.onReceived } };
    errdefer w.stop();
    w.devs = try Win.listed(gpa, addresses);
    w.device_statics = w.factory(W("Windows.Devices.Bluetooth.BluetoothLEDevice"), &iid_device_statics);
    w.buffer_factory = w.factory(W("Windows.Storage.Streams.Buffer"), &iid_buffer_factory);
    return w;
}

test "a_buffer_of_windows_carries_the_bytes_put_in_it" {
    // Windows itself, no radio: the buffer a write is handed over in
    const w = try unstarted(t.allocator, &.{}) orelse return error.SkipZigTest;
    defer w.stop();
    const fac = w.buffer_factory orelse return error.SkipZigTest;
    var buf: ?Obj = null;
    try t.expect(method(fac, 6, fn (Obj, u32, *?Obj) callconv(.winapi) HRESULT)(fac, 20, &buf) >= 0);
    defer release(buf);
    const b = buf.?;
    var none: [4]u8 = undefined;
    try t.expectEqual(@as(usize, 0), bufferBytes(b, &none).?.len);
    const access = query(b, &iid_byte_access).?;
    defer release(access);
    var ptr: ?[*]u8 = null;
    try t.expect(method(access, 3, fn (Obj, *?[*]u8) callconv(.winapi) HRESULT)(access, &ptr) >= 0);
    @memcpy(ptr.?[0..5], "\x01\x02\x03\x04\x05");
    try t.expect(method(b, 8, fn (Obj, u32) callconv(.winapi) HRESULT)(b, 5) >= 0);
    var got: [20]u8 = undefined;
    try t.expectEqualSlices(u8, "\x01\x02\x03\x04\x05", bufferBytes(b, &got).?);
    // more than there is room for: said, not cut
    try t.expect(bufferBytes(b, &none) == null);
    // it is no closable thing, and asking is harmless
    close(b);
}

test "a_device_windows_does_not_know_is_not_in_range_and_nothing_is_kept" {
    // Windows itself: the operation is waited for and gives no device,
    // with a radio or without one
    const w = try unstarted(t.allocator, &.{"02:00:00:00:00:01"}) orelse return error.SkipZigTest;
    defer w.stop();
    if (w.device_statics == null) return error.SkipZigTest;
    const r = w.backend();
    try t.expectEqual(radio.Presence.not_seen, r.seen("02:00:00:00:00:01").presence);
    const began = GetTickCount64();
    // (a Windows that never answers the question is cut off: also no device)
    if (r.read(t.allocator, "02:00:00:00:00:01", "00002a19-0000-1000-8000-00805f9b34fb")) |bytes| {
        t.allocator.free(bytes);
        return error.ReadADeviceThatIsNotThere;
    } else |e| try t.expect(e == error.NotInRange or e == error.NoAnswer);
    if (r.write("02:00:00:00:00:01", "00002a19-0000-1000-8000-00805f9b34fb", "\x01")) |_| {
        return error.WroteToADeviceThatIsNotThere;
    } else |e| try t.expect(e == error.NotInRange or e == error.NoAnswer);
    if (r.watch("02:00:00:00:00:01", "00002a19-0000-1000-8000-00805f9b34fb")) |_| {
        return error.WatchedADeviceThatIsNotThere;
    } else |e| try t.expect(e == error.NotInRange or e == error.NoAnswer);
    try t.expect(GetTickCount64() - began < 3 * (find_ms + 1000));
    try t.expect(w.devs[0].device == null);
    try t.expectError(error.NotWatched, r.latest(t.allocator, "02:00:00:00:00:01", "00002a19-0000-1000-8000-00805f9b34fb"));
    r.unwatch("02:00:00:00:00:01", "00002a19-0000-1000-8000-00805f9b34fb");
    // a device the file does not list is not asked after at all
    try t.expectError(error.NotInRange, r.read(t.allocator, "02:00:00:00:00:02", "00002a19-0000-1000-8000-00805f9b34fb"));
}

test "a_handler_answers_as_itself_and_as_nothing_else" {
    const Seen = struct {
        var calls: u32 = 0;
        fn got(_: *anyopaque, _: ?Obj, _: ?Obj) callconv(.c) void {
            calls += 1;
        }
    };
    var dummy: u8 = 0;
    var h: Handler = .{ .iid = &iid_value_handler, .ctx = &dummy, .invoke = Seen.got };
    const obj: Obj = &h;
    // called as Windows calls it: through the table, by place
    const as_value = query(obj, &iid_value_handler).?;
    try t.expect(as_value == obj);
    try t.expect(query(obj, &iid_unknown) != null);
    try t.expect(query(obj, &iid_agile) != null);
    try t.expect(query(obj, &iid_received_handler) == null);
    try t.expectEqual(@as(u32, 4), h.refs.load(.acquire));
    release(obj);
    release(obj);
    release(obj);
    try t.expectEqual(@as(u32, 1), h.refs.load(.acquire));
    try t.expectEqual(@as(HRESULT, 0), method(obj, 3, fn (Obj, ?Obj, ?Obj) callconv(.winapi) HRESULT)(obj, null, null));
    try t.expectEqual(@as(u32, 1), Seen.calls);
}
