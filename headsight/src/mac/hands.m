// headsight's hands on macOS. See hands.h.
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "capture.h"
#include "hands.h"

// ---- permissions (none of these prompts) ----

int hs_ax_trusted(void) {
    @autoreleasepool {
        NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @NO};
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
    }
}

int hs_post_access(void) { return CGPreflightPostEventAccess() ? 1 : 0; }

int hs_screen_preflight(void) { return CGPreflightScreenCaptureAccess() ? 1 : 0; }

int hs_listen_access(void) { return CGPreflightListenEventAccess() ? 1 : 0; }

// In HIToolbox, and no longer in the SDK's headers (Technical Note TN2150).
extern Boolean IsSecureEventInputEnabled(void);

int hs_secure_input(void) { return IsSecureEventInputEnabled() ? 1 : 0; }

// ---- the display and the window server's list ----

int hs_main_display(double *scale, int *w_px, int *h_px) {
    CGDirectDisplayID d = CGMainDisplayID();
    CGRect b = CGDisplayBounds(d);
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
    if (!m || b.size.width <= 0 || b.size.height <= 0) {
        if (m) CGDisplayModeRelease(m);
        return HS_FAIL;
    }
    size_t pw = CGDisplayModeGetPixelWidth(m), ph = CGDisplayModeGetPixelHeight(m);
    CGDisplayModeRelease(m);
    *scale = pw > 0 ? (double)pw / b.size.width : 1.0;
    *w_px = (int)pw;
    *h_px = (int)ph;
    return HS_OK;
}

static int frame_of(NSDictionary *info, CGRect *r) {
    CFDictionaryRef bd = (__bridge CFDictionaryRef)info[(id)kCGWindowBounds];
    return bd && CGRectMakeWithDictionaryRepresentation(bd, r);
}

int hs_cg_windows(hs_cgwin_cb cb, void *ctx) {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        if (!list) return HS_FAIL;
        NSArray *infos = CFBridgingRelease(list);
        for (NSDictionary *info in infos) {
            CGRect r;
            if (!frame_of(info, &r)) continue;
            cb(ctx, [info[(id)kCGWindowNumber] unsignedIntValue], [info[(id)kCGWindowOwnerPID] intValue], [info[(id)kCGWindowLayer] intValue],
               r.origin.x, r.origin.y, r.size.width, r.size.height);
        }
        return HS_OK;
    }
}

int hs_cg_window(uint32_t wid, int *pid, double *x, double *y, double *w, double *h) {
    @autoreleasepool {
        const void *ids[1] = { (const void *)(uintptr_t)wid };
        CFArrayRef want = CFArrayCreate(NULL, ids, 1, NULL);
        NSArray *infos = CFBridgingRelease(CGWindowListCreateDescriptionFromArray(want));
        CFRelease(want);
        NSDictionary *info = infos.firstObject;
        CGRect r;
        if (!info || [info[(id)kCGWindowNumber] unsignedIntValue] != wid || !frame_of(info, &r)) return HS_NOT_FOUND;
        *pid = [info[(id)kCGWindowOwnerPID] intValue];
        *x = r.origin.x; *y = r.origin.y; *w = r.size.width; *h = r.size.height;
        return HS_OK;
    }
}

int hs_apps(hs_app_cb cb, void *ctx) {
    @autoreleasepool {
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        pid_t front = ws.frontmostApplication.processIdentifier;
        for (NSRunningApplication *a in ws.runningApplications) {
            if (a.activationPolicy == NSApplicationActivationPolicyProhibited) continue;
            NSString *name = a.localizedName ?: @"";
            cb(ctx, a.processIdentifier, name.UTF8String, a.processIdentifier == front, a.hidden ? 1 : 0,
               a.activationPolicy == NSApplicationActivationPolicyRegular ? 1 : 0);
        }
        return HS_OK;
    }
}

// ---- Accessibility ----

static int is_error_value(CFTypeRef v) {
    return v && CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType((AXValueRef)v) == kAXValueAXErrorType;
}

static NSString *as_string(CFTypeRef v) {
    return (v && CFGetTypeID(v) == CFStringGetTypeID()) ? (__bridge NSString *)v : nil;
}

static int tri(CFTypeRef v) {
    if (!v || is_error_value(v)) return -1;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) return CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) return [(__bridge NSNumber *)v intValue] != 0;
    return -1;
}

enum { A_ROLE, A_SUBROLE, A_TITLE, A_DESC, A_VALUE, A_POS, A_SIZE, A_ENABLED, A_FOCUSED, A_SELECTED, A_EXPANDED, A_MINIMIZED, A_CHILDREN, A_LABEL, A_COUNT };

static CFArrayRef attribute_names(void) {
    static CFArrayRef names = NULL;
    if (!names) {
        CFStringRef n[A_COUNT] = { kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                   kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute,
                                   kAXExpandedAttribute, kAXMinimizedAttribute, kAXChildrenAttribute, kAXTitleUIElementAttribute };
        names = CFArrayCreate(NULL, (const void **)n, A_COUNT, &kCFTypeArrayCallBacks);
    }
    return names;
}

typedef struct {
    hs_ax_cb cb;
    void *ctx;
    int left, stopped, with_menubar;
} walk_t;

static NSString *label_of(CFTypeRef v) {
    if (!v || CFGetTypeID(v) != AXUIElementGetTypeID()) return nil;
    CFTypeRef t = NULL;
    NSString *s = nil;
    if (AXUIElementCopyAttributeValue((AXUIElementRef)v, kAXValueAttribute, &t) == kAXErrorSuccess) s = as_string(t) ? [as_string(t) copy] : nil;
    if (t) CFRelease(t);
    t = NULL;
    if (!s.length && AXUIElementCopyAttributeValue((AXUIElementRef)v, kAXTitleAttribute, &t) == kAXErrorSuccess) s = as_string(t) ? [as_string(t) copy] : nil;
    if (t) CFRelease(t);
    return s;
}

// Returns the AXError of the first question to `el`.
static AXError visit(walk_t *w, AXUIElementRef el, int depth) {
    if (w->stopped || w->left <= 0 || depth > 60) return kAXErrorSuccess;
    CFArrayRef vals = NULL;
    AXError e = AXUIElementCopyMultipleAttributeValues(el, attribute_names(), 0, &vals);
    if (e != kAXErrorSuccess || !vals || CFArrayGetCount(vals) < A_COUNT) {
        if (vals) CFRelease(vals);
        return e != kAXErrorSuccess ? e : kAXErrorFailure;
    }
    CFArrayRef children = NULL;
    @autoreleasepool {
        CFTypeRef v[A_COUNT];
        for (int i = 0; i < A_COUNT; i++) {
            v[i] = CFArrayGetValueAtIndex(vals, i);
            if (is_error_value(v[i]) || v[i] == kCFNull) v[i] = NULL;
        }
        NSString *role = as_string(v[A_ROLE]) ?: @"";
        // only the frontmost app's menu bar is on screen
        if (depth == 2 && !w->with_menubar && [role isEqualToString:(__bridge NSString *)kAXMenuBarRole]) {
            CFRelease(vals);
            return kAXErrorSuccess;
        }
        NSString *subrole = as_string(v[A_SUBROLE]) ?: @"";
        hs_ax_raw r = {0};
        r.role = role.UTF8String;
        r.subrole = subrole.UTF8String;
        r.title = (as_string(v[A_TITLE]) ?: @"").UTF8String;
        r.desc = (as_string(v[A_DESC]) ?: @"").UTF8String;
        // a secure field's value is never passed on
        BOOL secure = [subrole isEqualToString:(__bridge NSString *)kAXSecureTextFieldSubrole];
        r.value = (!secure && as_string(v[A_VALUE])) ? as_string(v[A_VALUE]).UTF8String : NULL;
        if (!secure && v[A_VALUE] && (CFGetTypeID(v[A_VALUE]) == CFNumberGetTypeID() || CFGetTypeID(v[A_VALUE]) == CFBooleanGetTypeID())) {
            r.has_value_num = 1;
            r.value_num = [(__bridge NSNumber *)v[A_VALUE] doubleValue];
        }
        NSString *label = label_of(v[A_LABEL]);
        r.label = (label ?: @"").UTF8String;
        CGPoint p;
        CGSize s;
        if (v[A_POS] && v[A_SIZE] && CFGetTypeID(v[A_POS]) == AXValueGetTypeID() && CFGetTypeID(v[A_SIZE]) == AXValueGetTypeID() &&
            AXValueGetValue((AXValueRef)v[A_POS], kAXValueCGPointType, &p) && AXValueGetValue((AXValueRef)v[A_SIZE], kAXValueCGSizeType, &s)) {
            r.has_frame = 1;
            r.x = p.x; r.y = p.y; r.w = s.width; r.h = s.height;
        }
        r.enabled = tri(v[A_ENABLED]);
        r.focused = tri(v[A_FOCUSED]);
        r.selected = tri(v[A_SELECTED]);
        r.expanded = tri(v[A_EXPANDED]);
        r.minimized = tri(v[A_MINIMIZED]);
        r.depth = depth;
        r.handle = (void *)CFRetain(el);
        w->left--;
        if (w->cb(w->ctx, &r)) w->stopped = 1;
        if (v[A_CHILDREN] && CFGetTypeID(v[A_CHILDREN]) == CFArrayGetTypeID()) children = CFRetain(v[A_CHILDREN]);
    }
    CFRelease(vals);
    if (children) {
        CFIndex n = CFArrayGetCount(children);
        for (CFIndex i = 0; i < n && !w->stopped && w->left > 0; i++) {
            CFTypeRef c = CFArrayGetValueAtIndex(children, i);
            if (c && CFGetTypeID(c) == AXUIElementGetTypeID()) visit(w, (AXUIElementRef)c, depth + 1);
        }
        CFRelease(children);
    }
    return kAXErrorSuccess;
}

int hs_ax_walk(int pid, int max, int with_menubar, hs_ax_cb cb, void *ctx) {
    @autoreleasepool {
        AXUIElementRef sys = AXUIElementCreateSystemWide();
        AXUIElementSetMessagingTimeout(sys, 1.5f);
        CFRelease(sys);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        if (!app) return HS_FAIL;
        // Chromium and Electron describe their pages only when asked to.
        AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
        walk_t w = { .cb = cb, .ctx = ctx, .left = max, .stopped = 0, .with_menubar = with_menubar };
        AXError e = visit(&w, app, 1);
        CFRelease(app);
        if (e == kAXErrorSuccess) return HS_OK;
        if (e == kAXErrorAPIDisabled) return HS_PERMISSION;
        return e == kAXErrorCannotComplete ? HS_TIMEOUT : HS_FAIL;
    }
}

void hs_ax_release(void *handle) {
    if (handle) CFRelease((CFTypeRef)handle);
}

int hs_ax_can_press(void *handle) {
    CFArrayRef names = NULL;
    if (AXUIElementCopyActionNames((AXUIElementRef)handle, &names) != kAXErrorSuccess || !names) return 0;
    int found = CFArrayContainsValue(names, CFRangeMake(0, CFArrayGetCount(names)), kAXPressAction) ? 1 : 0;
    CFRelease(names);
    return found;
}

int hs_ax_press(void *handle) {
    return AXUIElementPerformAction((AXUIElementRef)handle, kAXPressAction) == kAXErrorSuccess ? HS_OK : HS_FAIL;
}

int hs_ax_value_settable(void *handle) {
    Boolean b = false;
    if (AXUIElementIsAttributeSettable((AXUIElementRef)handle, kAXValueAttribute, &b) != kAXErrorSuccess) return 0;
    return b ? 1 : 0;
}

int hs_ax_set_value(void *handle, const char *utf8) {
    CFStringRef s = CFStringCreateWithCString(NULL, utf8, kCFStringEncodingUTF8);
    if (!s) return HS_FAIL;
    AXError e = AXUIElementSetAttributeValue((AXUIElementRef)handle, kAXValueAttribute, s);
    CFRelease(s);
    return e == kAXErrorSuccess ? HS_OK : HS_FAIL;
}

int hs_ax_value(void *handle, char *buf, int len) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue((AXUIElementRef)handle, kAXValueAttribute, &v) != kAXErrorSuccess || !v) return HS_FAIL;
    int rc = HS_FAIL;
    if (CFGetTypeID(v) == CFStringGetTypeID() && CFStringGetCString((CFStringRef)v, buf, len, kCFStringEncodingUTF8)) rc = HS_OK;
    CFRelease(v);
    return rc;
}

int hs_ax_windows(int pid, hs_axwin_cb cb, void *ctx) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return HS_FAIL;
    CFTypeRef wins = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins);
    CFRelease(app);
    if (e != kAXErrorSuccess || !wins) return e == kAXErrorAPIDisabled ? HS_PERMISSION : HS_FAIL;
    if (CFGetTypeID(wins) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(wins); i++) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(wins, i);
            CFTypeRef pv = NULL, sv = NULL;
            CGPoint p = {0};
            CGSize s = {0};
            if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, &pv) == kAXErrorSuccess && pv) AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &p);
            if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, &sv) == kAXErrorSuccess && sv) AXValueGetValue((AXValueRef)sv, kAXValueCGSizeType, &s);
            if (pv) CFRelease(pv);
            if (sv) CFRelease(sv);
            cb(ctx, (void *)CFRetain(win), p.x, p.y, s.width, s.height);
        }
    }
    CFRelease(wins);
    return HS_OK;
}

int hs_ax_raise(int pid, void *window) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return HS_FAIL;
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
    CFRelease(app);
    AXUIElementRef win = (AXUIElementRef)window;
    AXUIElementSetAttributeValue(win, kAXMinimizedAttribute, kCFBooleanFalse);
    AXError e = AXUIElementPerformAction(win, kAXRaiseAction);
    AXUIElementSetAttributeValue(win, kAXMainAttribute, kCFBooleanTrue);
    return e == kAXErrorSuccess ? HS_OK : HS_FAIL;
}

// ---- the keyboard layout ----

int hs_key_for_char(uint32_t ch, uint16_t *code, int *shift) {
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    if (!data) {
        // an input method without its own layout: the layout it types with
        if (src) CFRelease(src);
        src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    }
    if (!data) {
        if (src) CFRelease(src);
        return HS_FAIL;
    }
    const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
    int rc = HS_NOT_FOUND;
    for (int mod = 0; mod < 2 && rc != HS_OK; mod++) {
        for (UInt16 k = 0; k < 0x41 && rc != HS_OK; k++) { // the main block: not the keypad or function keys
            UInt32 dead = 0;
            UniChar out[4];
            UniCharCount n = 0;
            OSStatus st = UCKeyTranslate(layout, k, kUCKeyActionDown, mod ? ((shiftKey >> 8) & 0xFF) : 0, LMGetKbdType(),
                                         kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, out);
            if (st == noErr && n == 1 && out[0] == ch) {
                *code = k;
                *shift = mod;
                rc = HS_OK;
            }
        }
    }
    CFRelease(src);
    return rc;
}

// ---- input ----

// On every event headsight posts ("hsguard1"), so that the guard can tell
// them from the owner's own.
#define HS_MARK 0x6873677561726431LL

// HEADSIGHT_TEST_UNMARKED leaves the mark off, for the test that the guard
// hears an event without it (scripts/smoke.sh, on a CI machine). All it can
// do is make the guard take headsight's input for the owner's.
static void post(CGEventRef e) {
    if (!e) return;
    static int unmarked = -1;
    if (unmarked < 0) unmarked = getenv("HEADSIGHT_TEST_UNMARKED") != NULL;
    if (!unmarked) CGEventSetIntegerValueField(e, kCGEventSourceUserData, HS_MARK);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static void pause_ms(int ms) { usleep((useconds_t)ms * 1000); }

int hs_post_move(double x, double y) {
    CGEventRef e = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(x, y), kCGMouseButtonLeft);
    if (!e) return HS_FAIL;
    post(e);
    return HS_OK;
}

int hs_post_click(double x, double y, int button, int count) {
    CGEventType down = kCGEventLeftMouseDown, up = kCGEventLeftMouseUp;
    CGMouseButton b = kCGMouseButtonLeft;
    if (button == 1) { down = kCGEventRightMouseDown; up = kCGEventRightMouseUp; b = kCGMouseButtonRight; }
    if (button == 2) { down = kCGEventOtherMouseDown; up = kCGEventOtherMouseUp; b = kCGMouseButtonCenter; }
    CGPoint p = CGPointMake(x, y);
    if (hs_post_move(x, y) != HS_OK) return HS_FAIL;
    pause_ms(10);
    for (int i = 1; i <= count; i++) {
        CGEventRef d = CGEventCreateMouseEvent(NULL, down, p, b);
        CGEventRef u = CGEventCreateMouseEvent(NULL, up, p, b);
        if (!d || !u) {
            if (d) CFRelease(d);
            if (u) CFRelease(u);
            return HS_FAIL;
        }
        CGEventSetIntegerValueField(d, kCGMouseEventClickState, i);
        CGEventSetIntegerValueField(u, kCGMouseEventClickState, i);
        post(d);
        pause_ms(10);
        post(u);
        pause_ms(10);
    }
    return HS_OK;
}

int hs_post_scroll(int steps) {
    int n = steps < 0 ? -steps : steps;
    for (int i = 0; i < n; i++) {
        CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, steps > 0 ? -1 : 1);
        if (!e) return HS_FAIL;
        post(e);
        pause_ms(10);
    }
    return HS_OK;
}

static const struct { int bit; CGKeyCode code; CGEventFlags flag; } modifier_keys[] = {
    { 8, 0x37, kCGEventFlagMaskCommand },
    { 2, 0x3B, kCGEventFlagMaskControl },
    { 4, 0x3A, kCGEventFlagMaskAlternate },
    { 1, 0x38, kCGEventFlagMaskShift },
};

static CGEventFlags modifier_flag(uint16_t code) {
    switch (code) {
    case 0x37: case 0x36: return kCGEventFlagMaskCommand;
    case 0x3B: case 0x3E: return kCGEventFlagMaskControl;
    case 0x3A: case 0x3D: return kCGEventFlagMaskAlternate;
    case 0x38: case 0x3C: return kCGEventFlagMaskShift;
    case 0x39: return kCGEventFlagMaskAlphaShift;
    default: return 0;
    }
}

// What a real keyboard adds: arrows are on the keypad and behind fn, the
// function and navigation keys behind fn.
static CGEventFlags key_flags(uint16_t code) {
    if (code >= 0x7B && code <= 0x7E) return kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn;
    switch (code) {
    case 0x72: case 0x73: case 0x74: case 0x75: case 0x77: case 0x79:
    case 0x7A: case 0x78: case 0x63: case 0x76: case 0x60: case 0x61: case 0x62: case 0x64: case 0x65: case 0x6D: case 0x67: case 0x6F:
    case 0x69: case 0x6B: case 0x71: case 0x6A: case 0x40: case 0x4F: case 0x50: case 0x5A:
        return kCGEventFlagMaskSecondaryFn;
    default: return 0;
    }
}

static int key_event(CGEventSourceRef src, uint16_t code, bool down, CGEventFlags flags, int flags_changed) {
    CGEventRef e = CGEventCreateKeyboardEvent(src, code, down);
    if (!e) return HS_FAIL;
    if (flags_changed) CGEventSetType(e, kCGEventFlagsChanged);
    CGEventSetFlags(e, flags);
    post(e);
    return HS_OK;
}

int hs_post_chord(uint16_t code, int mods) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventFlags f = 0;
    int rc = HS_OK;
    const int n = (int)(sizeof modifier_keys / sizeof modifier_keys[0]);
    for (int i = 0; i < n; i++) {
        if (!(mods & modifier_keys[i].bit)) continue;
        f |= modifier_keys[i].flag;
        if (key_event(src, modifier_keys[i].code, true, f, 1) != HS_OK) rc = HS_FAIL;
    }
    CGEventFlags own = modifier_flag(code);
    if (own) {
        // a modifier pressed as the key itself
        if (key_event(src, code, true, f | own, 1) != HS_OK) rc = HS_FAIL;
        if (key_event(src, code, false, f, 1) != HS_OK) rc = HS_FAIL;
    } else {
        if (key_event(src, code, true, f | key_flags(code), 0) != HS_OK) rc = HS_FAIL;
        if (key_event(src, code, false, f | key_flags(code), 0) != HS_OK) rc = HS_FAIL;
    }
    // let go of everything, also when something above failed
    for (int i = n - 1; i >= 0; i--) {
        if (!(mods & modifier_keys[i].bit)) continue;
        f &= ~modifier_keys[i].flag;
        if (key_event(src, modifier_keys[i].code, false, f, 1) != HS_OK) rc = HS_FAIL;
    }
    if (src) CFRelease(src);
    pause_ms(5);
    return rc;
}

int hs_post_unicode(const uint16_t *units, int len) {
    CGEventRef d = CGEventCreateKeyboardEvent(NULL, 0, true);
    CGEventRef u = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (!d || !u) {
        if (d) CFRelease(d);
        if (u) CFRelease(u);
        return HS_FAIL;
    }
    CGEventSetFlags(d, 0);
    CGEventSetFlags(u, 0);
    CGEventKeyboardSetUnicodeString(d, (UniCharCount)len, units);
    CGEventKeyboardSetUnicodeString(u, (UniCharCount)len, units);
    post(d);
    post(u);
    pause_ms(5);
    return HS_OK;
}

// ---- the guard ----

static struct {
    hs_guard_cb cb;
    void *ctx;
    CFMachPortRef tap;
    volatile int done, lost;
} guard;

static int64_t guard_ms(void) { return (int64_t)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000ULL); }

// Listen only: whatever this returns, the event goes on unchanged.
static CGEventRef guard_heard(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *info) {
    (void)proxy;
    (void)info;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(guard.tap, true);
        if (!CGEventTapIsEnabled(guard.tap)) {
            guard.lost = 1;
            guard.cb(guard.ctx, HS_GUARD_LOST, guard_ms());
        }
        return e;
    }
    if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == HS_MARK) return e; // headsight's own
    int what;
    switch (type) {
    case kCGEventKeyDown:
        if (CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat) != 0) return e; // a held key is one press
        // the only look at which key it is
        what = CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode) == kVK_Escape ? HS_GUARD_ESCAPE : HS_GUARD_KEY;
        break;
    case kCGEventLeftMouseDown:
    case kCGEventRightMouseDown:
    case kCGEventOtherMouseDown:
    case kCGEventScrollWheel:
        what = HS_GUARD_MOUSE;
        break;
    default:
        return e;
    }
    guard.cb(guard.ctx, what, guard_ms());
    return e;
}

// Standard input ending is how the program that started the guard ends it,
// also when that program dies.
static void *guard_stdin(void *arg) {
    (void)arg;
    char buf[256];
    for (;;) {
        ssize_t n = read(0, buf, sizeof buf);
        if (n == 0 || (n < 0 && errno != EINTR)) break;
    }
    guard.done = 1;
    return NULL;
}

void hs_guard_stop(void) { guard.done = 1; }

int hs_guard_run(hs_guard_cb cb, void *ctx) {
    // Asked first: opening the tap without the permission makes macOS show a prompt.
    if (!CGPreflightListenEventAccess()) return HS_PERMISSION;
    guard.cb = cb;
    guard.ctx = ctx;
    guard.done = 0;
    guard.lost = 0;
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventRightMouseDown) |
                       CGEventMaskBit(kCGEventOtherMouseDown) | CGEventMaskBit(kCGEventScrollWheel);
    guard.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, mask, guard_heard, NULL);
    if (!guard.tap) return HS_FAIL;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, guard.tap, 0);
    if (!src) {
        CFRelease(guard.tap);
        guard.tap = NULL;
        return HS_FAIL;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopDefaultMode);
    CGEventTapEnable(guard.tap, true);
    pthread_t t;
    if (pthread_create(&t, NULL, guard_stdin, NULL) == 0) pthread_detach(t);
    cb(ctx, HS_GUARD_READY, guard_ms());
    int secure = 0;
    while (!guard.done && !guard.lost) {
        // while a password field has the keyboard, no listener is passed a key
        int now = IsSecureEventInputEnabled() ? 1 : 0;
        if (now != secure) {
            secure = now;
            cb(ctx, now ? HS_GUARD_SECURE_ON : HS_GUARD_SECURE_OFF, guard_ms());
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
    }
    CGEventTapEnable(guard.tap, false);
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, kCFRunLoopDefaultMode);
    CFRelease(src);
    CFRelease(guard.tap);
    guard.tap = NULL;
    return guard.lost ? HS_FAIL : HS_OK;
}
