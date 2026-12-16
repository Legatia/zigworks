// harness-desk's macOS layer: the Cocoa app, its window and menu, and the
// WKWebView with its delegates. Every decision is made in Zig (main.zig):
// this file asks through the hdesk_on_* callbacks and does what it's told.
// Everything here runs on the main thread, except hdesk_post_main.
#pragma once

enum { HDESK_ALLOW = 0, HDESK_EXTERNAL = 1, HDESK_CANCEL = 2 };
enum { HDESK_FRAME_MAIN = 0, HDESK_FRAME_SUB = 1, HDESK_FRAME_NEW_WINDOW = 2 };
enum { HDESK_MEDIA_MIC = 0, HDESK_MEDIA_CAMERA = 1, HDESK_MEDIA_BOTH = 2 };
enum { HDESK_MENU_START = 0, HDESK_MENU_STOP = 1, HDESK_MENU_AUTOSTART = 2, HDESK_MENU_RELOAD = 3, HDESK_MENU_PROVIDER = 4 };

// Runs the app; returns only if it couldn't start. `user_agent` is added to
// the web view's user agent ("harness-desk/0.3.0").
int hdesk_run(const char *user_agent);
void hdesk_quit(void);

// The web view.
void hdesk_show_html(const char *html);
void hdesk_load(const char *url);
void hdesk_reload(void);
void hdesk_eval_js(const char *js);

// The Dock: the badge ("" clears it) and one bounce.
void hdesk_badge(const char *label);
// The badge as the Dock tile has it, into buf ("" when none).
void hdesk_badge_label(char *buf, int len);
void hdesk_attention(void);
// The window's appearance: 0 the system's, 1 bright, 2 dark. May be called
// before hdesk_run (the window starts with it) and at any time after.
void hdesk_theme(int theme);
// The talk key for the whole system: taken (on 1) or given back (on 0).
// mods: 1 control, 2 option, 4 shift, 8 command; code: 0 space, 1 to 19
// F1 to F19. Taking another key while one is held gives the held one
// back first. Returns 1 when that changed something; 0 when the key was
// not free or is held already, or there was none to give back. While it
// is taken, hdesk_on_talk is told when it goes down and when it is let go.
int hdesk_talk_key(int on, int mods, int code);
void hdesk_on_talk(int down);

// The system browser (or mail app) for a link that isn't the desk's.
void hdesk_open_external(const char *url);

// The menu: which items work, and Open at login's check mark
// (autostart_on: 1 on, 0 off, -1 not known).
void hdesk_menu_state(int start, int stop, int autostart_enabled, int autostart_on, int provider);

// The key, in a sheet of the app's own with a secure field (never in the
// page): `title` above it, `note` under it, [Save] and [Cancel]. Answers
// hdesk_on_key once: the bytes typed (copied out of the field, which is
// emptied; the copy is zeroed after the call), or NULL and -1 on Cancel.
void hdesk_ask_key(const char *title, const char *note);
// Test hooks only: the open key sheet filled with the test build's fake
// key and saved (1), or cancelled (0). Returns 1 when the sheet's field is
// an NSSecureTextField, 0 when no sheet is open, -1 in a build without
// test hooks (which does nothing).
int hdesk_test_key(int action);
// Test hooks only: a real mouse click, down and up, on the page element
// with this id (macOS: a system mouse event; Windows: the browser's own
// input, through its DevTools protocol; Linux: button events put to GTK).
// Does nothing in a build without test hooks.
void hdesk_test_click(const char *id);
// Test hooks only, Windows and Linux: the same with the mouse's other
// button, which would open the web view's own menu if it had one.
void hdesk_test_menu_click(const char *id);
// Test hooks only, macOS: closes the window as its red button does.
void hdesk_test_close(void);

// A sheet on the window with one OK button.
void hdesk_alert(const char *title, const char *text);

// Calls fn(arg) on the main thread, soon; safe from any thread.
void hdesk_post_main(void (*fn)(void *), void *arg);
// Calls fn(arg) on the main thread every `seconds`, also while a menu is open.
void hdesk_every(double seconds, void (*fn)(void *), void *arg);

// The window's frame on screen (x, y from the bottom left), and setting it.
void hdesk_window_frame(double *x, double *y, double *w, double *h);
void hdesk_set_window_frame(double x, double y, double w, double h);
// The visible part of the window's screen (without the menu bar and the
// Dock), and the smallest frame the window takes.
void hdesk_screen_frame(double *x, double *y, double *w, double *h);
void hdesk_min_frame(double *w, double *h);

// Exported by Zig.
void hdesk_on_ready(void);
void hdesk_on_message(const char *json, int main_frame, const char *proto, const char *host, int port);
// A navigation asked for: HDESK_ALLOW loads it here, HDESK_EXTERNAL has
// opened the system browser instead, HDESK_CANCEL drops it. `clicked`: 1
// when the person clicked a link, 0 for a script's own navigation or
// window.open (which then open nothing outside).
int hdesk_on_navigate_from(const char *url, int frame, int clicked);
// The same with every navigation counted as a click: for a layer that
// doesn't tell them apart yet.
int hdesk_on_navigate(const char *url, int frame);
void hdesk_on_response(const char *url, int status, int main_frame);
void hdesk_on_finish(const char *url);
void hdesk_on_failed(const char *url, int code);
int hdesk_on_media(const char *proto, const char *host, int port, int main_frame, int kind);
void hdesk_on_menu(int item);
void hdesk_on_key(const char *buf, int len);
void hdesk_on_crashed(void);
// Linux: whether the pages' process runs in WebKit's sandbox (it doesn't
// where bubblewrap can't make a user namespace). Called once, before the
// window is ready.
void hdesk_on_sandbox(int on);
// Windows and Linux: something the layer did on its own, for the test
// log ("alert desk", "file chooser", "menu kept shut").
void hdesk_on_native(const char *what);
// macOS: another start on this data folder asked for the window, and it
// was shown (Windows and Linux bring it to the front themselves)
void hdesk_on_reopen(void);
/* The window closed (the app goes on running, its page stays loaded). */
void hdesk_on_closed(void);
