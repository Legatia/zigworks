// headsight's hands on macOS: Accessibility (names and actions), the window
// server's list, the keyboard layout and posted input. Plain C, used from
// src/hands/sys.zig. Nothing here asks macOS for a permission prompt.
#pragma once
#include <stdint.h>

int hs_ax_trusted(void);   // 1: Accessibility is on for the calling app (never prompts)
int hs_post_access(void);  // 1: may post input events (never prompts)
int hs_screen_preflight(void); // 1: Screen Recording is on (never prompts)
int hs_listen_access(void);    // 1: Input Monitoring is on (never prompts)
int hs_secure_input(void);     // 1: a password field has the keyboard (secure event input)

// The main display: pixels per point and its size in pixels. No permission needed.
int hs_main_display(double *scale, int *w_px, int *h_px);

// On-screen windows, front to back, in points. No permission needed.
typedef void (*hs_cgwin_cb)(void *ctx, uint32_t id, int pid, int layer, double x, double y, double w, double h);
int hs_cg_windows(hs_cgwin_cb cb, void *ctx);
// One window, on screen or not: its app's pid and frame. HS_NOT_FOUND if there is none.
int hs_cg_window(uint32_t wid, int *pid, double *x, double *y, double *w, double *h);

// Running apps with a user interface: pid, name, frontmost, hidden, regular (has a Dock icon).
typedef void (*hs_app_cb)(void *ctx, int pid, const char *name, int front, int hidden, int regular);
int hs_apps(hs_app_cb cb, void *ctx);

// One thing as the walk finds it. Strings live until the callback returns.
// Tri-state flags: -1 not said, 0 no, 1 yes.
typedef struct {
    const char *role, *subrole, *title, *desc, *value, *label;
    int has_value_num;
    double value_num;
    int has_frame;
    double x, y, w, h;
    int enabled, focused, selected, expanded, minimized;
    int depth;
    void *handle; // retained AXUIElementRef; release with hs_ax_release
} hs_ax_raw;
typedef int (*hs_ax_cb)(void *ctx, const hs_ax_raw *n); // return 1 to stop

// Walks one app depth first: the app (depth 1), its windows and menu bars
// (2), and so on. At most `max` things. HS_OK, HS_TIMEOUT if the app does
// not answer, HS_FAIL.
int hs_ax_walk(int pid, int max, int with_menubar, hs_ax_cb cb, void *ctx);
void hs_ax_release(void *handle);
int hs_ax_can_press(void *handle);                 // 1: it has AXPress
int hs_ax_press(void *handle);                     // HS_OK or HS_FAIL
int hs_ax_value_settable(void *handle);            // 1: AXValue can be set
int hs_ax_set_value(void *handle, const char *utf8);
int hs_ax_value(void *handle, char *buf, int len); // the string value, HS_OK or HS_FAIL

// An app's windows (handles to release), with their frames in points.
typedef void (*hs_axwin_cb)(void *ctx, void *handle, double x, double y, double w, double h);
int hs_ax_windows(int pid, hs_axwin_cb cb, void *ctx);
// Makes the app frontmost, and the window un-minimised, raised and main.
int hs_ax_raise(int pid, void *window);

// The key that types `ch` on the current keyboard layout, without or with Shift.
int hs_key_for_char(uint32_t ch, uint16_t *code, int *shift);

// Input, in points. mods: 1 shift, 2 control, 4 option, 8 command.
int hs_post_move(double x, double y);
int hs_post_click(double x, double y, int button, int count); // button 0 left, 1 right, 2 middle
int hs_post_scroll(int steps);  // positive: down
int hs_post_chord(uint16_t code, int mods);
int hs_post_unicode(const uint16_t *units, int len);

// The guard: listens to the keyboard and the mouse without changing or
// keeping anything, and tells `cb` what the person at the Mac does. What
// the hs_post_ functions above send is marked and not told. Returns when
// standard input ends or hs_guard_stop is called (HS_OK), or when macOS
// turns the listening off for good (HS_FAIL, after HS_GUARD_LOST).
// HS_PERMISSION without Input Monitoring, before anything is opened: it
// never makes macOS show a prompt. `ms` is a clock that only goes forward.
enum { HS_GUARD_READY, HS_GUARD_KEY, HS_GUARD_ESCAPE, HS_GUARD_MOUSE, HS_GUARD_SECURE_ON, HS_GUARD_SECURE_OFF, HS_GUARD_LOST };
typedef void (*hs_guard_cb)(void *ctx, int what, int64_t ms);
int hs_guard_run(hs_guard_cb cb, void *ctx);
void hs_guard_stop(void);
