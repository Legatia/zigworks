# headdesk: X11 apps and GPU buffers

2026-12-06. Two gaps from headdesk's Limits: "No X11 apps (no Xwayland)" and
"No GPU buffers (linux-dmabuf): an app that can't draw into shared memory
shows nothing". Choices made without asking are marked **Call**, each with
why and what it costs if it is wrong.

## X11 apps

### What an agent sees

```
$ headdesk start x --x11 -- xterm
started x pid=812 size=1280x800 x11=:1
$ headdesk windows x
window 1 toplevel at=0,0 size=1280x800 keyboard app=XTerm x11 title="tobias@vm: ~"
```

Every X window that an app maps is a headdesk window with its own number:
`windows`, `shot --window`, `click --window`, `focus`, `close`, `wait`,
`hash`, `log`, freeze and step, record and replay treat it as they treat a
Wayland window. Menus and tooltips (X override-redirect windows) are
popups with the app's main window as parent.

- **Call: rootless Xwayland with a window manager inside headdesk (option
  a), not one window holding the whole X screen (option b).** Why: with (b)
  every X app is one picture; `windows` cannot list them, `close` cannot
  close one, a menu is not a window, and titles are lost. Cost if wrong:
  about 1500 lines of X11 protocol in Zig that headdesk must keep, and an
  app that wants window-manager features not built here (moving and
  resizing by the WM, iconifying, `_NET_WM_STATE` requests) does not get
  them.

### How

headdesk starts `Xwayland -rootless -shm -wm FD -displayfd FD -auth FILE
-nolisten tcp -nolisten local -noreset`, with `WAYLAND_SOCKET` set to one
end of a socket pair whose other end is added to the server as a client.
The `-wm` socket is headdesk's own X connection, the window manager (XWM),
read in the same poll loop as everything else. No libxcb: requests,
replies and events are built and parsed in `src/x11.zig`.

- Xwayland makes a `wl_surface` for each mapped X window and tells the
  XWM which, by a serial: `xwayland_shell_v1.get_xwayland_surface` plus
  `set_serial` on the Wayland side, a `WL_SURFACE_SERIAL` client message on
  the X side. When both have arrived the XWM makes the headdesk window.
  Older Xwayland sends `WL_SURFACE_ID` (the surface's object id); that is
  taken too.
- **Call: `xwayland_shell_v1` is announced to Xwayland's connection only.**
  The protocol says so: any other client could claim to be an X window.
  Cost if wrong: none.
- The XWM selects SubstructureRedirect on the root, so X apps ask it before
  mapping and configuring their top-level windows. It reads `WM_NAME` and
  `_NET_WM_NAME` (title), `WM_CLASS` (shown as `app=`), `WM_TRANSIENT_FOR`,
  `WM_NORMAL_HINTS`, `WM_HINTS`, `WM_PROTOCOLS` and `_NET_WM_WINDOW_TYPE`,
  and sets `WM_STATE`, `_NET_ACTIVE_WINDOW`, `_NET_SUPPORTED` and
  `_NET_SUPPORTING_WM_CHECK`. Every request is sent without waiting;
  replies are matched to requests by sequence number. **Call: the XWM never
  blocks on X.** Why: Xwayland itself waits on the Wayland side at times,
  and a desktop that waited on Xwayland at the same moment would hang.
  Cost if wrong: none; it is more bookkeeping.
- **Call: placement as for Wayland windows.** A top-level X window with no
  `WM_TRANSIENT_FOR`, not a dialog and not of fixed size fills the desktop
  (and is told it is maximized); a dialog, a transient window or one whose
  minimum and maximum size are the same keeps its size and is centred.
  Override-redirect windows stay where the app put them. Why: an agent
  learns one rule. Cost if wrong: an app that wants a small window (xeyes)
  is stretched; it is told the size, so it draws at that size.
- **Call: X windows have no frame (no reparenting) and border width 0.**
  The surface sits where the X window's inside is, so a point on the
  desktop is the same point on the X root window. Cost if wrong: apps that
  look for a frame window (rare) do not find one.
- **Call: X stacking follows headdesk's.** When a window comes to the front
  (a click, `focus`, a new window), the XWM raises it in X too and gives it
  X's input focus. Xwayland decides which X window gets a click from X's
  own stacking, so until X has done the raise (a round trip on the XWM's
  connection), events for Xwayland's Wayland connection are held back.
  Why: a click on the window shown on top must reach that window, and a
  click is a move and a press in the same instant. Cost if wrong: a click
  waits for one round trip to Xwayland (well under a millisecond on an idle
  machine; at most 500 ms, then sent anyway).
- `close` sends `WM_DELETE_WINDOW` when the window lists it in
  `WM_PROTOCOLS`, else ends the app's connection (`KillClient`), as window
  managers do.
- **Call: `-shm`.** Xwayland hands pictures over in shared memory, never
  through the GPU path (glamor). Why: headdesk reads shared memory; with a
  GPU in the machine Xwayland would otherwise try GPU buffers. Cost if
  wrong: X apps that use OpenGL render in software, which headdesk's apps do
  anyway.

### Starting it

- **Call: X is started on request, with `start --x11` or `exec --x11`, not
  for every desktop and not guessed.** Why: Xwayland costs a process and
  memory, most apps speak Wayland, and nothing tells whether a program
  needs X before it fails. `exec --x11` on a desktop without X starts it
  first. Every program started after X is up gets `DISPLAY` and
  `XAUTHORITY`, also the Wayland ones (they ignore it; GTK and Qt keep
  using Wayland because `GDK_BACKEND` and `QT_QPA_PLATFORM` say so). Cost
  if wrong: an agent that forgets `--x11` sees the app fail with "can't
  open display"; the README's agent line names the flag.
- `start` answers once Xwayland has said its display number (it waits up to
  10 s); `status` has a line `x11 display=:N pid=P windows=K`, or `x11
  failed ...` with Xwayland's reason in `output`.
- **Call: the display number is Xwayland's choice (`-displayfd`), and only
  its socket file in `/tmp/.X11-unix` is used, guarded by a cookie.**
  `-nolisten local` turns off the abstract socket, which every process in
  the same network namespace could reach whatever its user and which a box
  with the network on shares with the host. The cookie (16 random bytes) is
  in `XAUTHORITY`, a file in the desktop's own directory, which only the
  owner can read. Why: an X server lets any client read every key and
  window of every other; it must be this desktop's apps only. Cost if
  wrong: a program that ignores `XAUTHORITY` cannot connect.
- **Call: in a box, Xwayland runs inside the box.** Its socket is in the
  box's own `/tmp`, so the box's apps reach it and nothing outside does.
  When X is started with the desktop it is the box's first program: the box
  lives while X does. Cost if wrong: an app in the box that was meant to
  end the box when it ends no longer does (`kill` still ends everything).

### What does not reach X apps

- **The frame clock.** Freezing stops X windows changing on the desktop
  (Xwayland waits for frame callbacks before it hands over a new picture),
  and steps let pictures through, but X events carry the X server's own
  time, not headdesk's frame clock. An X app's animation runs on while
  frozen and jumps when stepped.
- **The clipboard between X and Wayland apps**, and drag and drop between
  them. X apps share a clipboard among themselves (Xwayland does that).
- **Window-manager requests**: an app cannot move or resize its window by
  the WM (`_NET_WM_MOVERESIZE`), iconify, or go full screen by
  `_NET_WM_STATE`; it can still configure its own window, which the XWM
  allows for dialogs.
- **Names (AT-SPI)** come from the app and work under X as under Wayland
  for toolkits that describe themselves (GTK 3 through at-spi2-atk). With
  `DISPLAY` set the accessibility bus's socket is named after the display
  (`at-spi/bus_1`); `tree` looks for either name. Apps that do not speak
  AT-SPI under X (xterm, xeyes, Athena widgets) are pixels only.

## linux-dmabuf

What is possible with no GPU: a dma-buf is a file descriptor for memory
that a driver owns. When that memory can be mapped by the CPU and its
pixels are in plain rows (the LINEAR layout), headdesk can read it as it
reads shared memory. Buffers from udmabuf (memory made into a dma-buf),
vgem, and GPU drivers asked for LINEAR can be mapped; buffers in a tiled or
compressed layout cannot be read without the GPU that made them.

- **Call: offer `zwp_linux_dmabuf_v1` version 3, with ARGB8888, XRGB8888,
  ABGR8888 and XBGR8888, each with the LINEAR modifier only.** Version 4
  would have to name the GPU device clients should use, and there is none.
  Apps that allocate through a GPU driver see that only LINEAR is taken and
  allocate that. Cost if wrong: a driver that cannot render to LINEAR
  falls back to shared memory or shows nothing, as before.
- A buffer is mapped when it is made, and read on each commit between
  `DMA_BUF_IOCTL_SYNC` start and end, so that a driver's caches are right.
- **Call: what cannot be read is refused at once, with a reason.** More
  than one plane, a modifier other than LINEAR, an unknown format, a
  descriptor that cannot be mapped, or rows that do not fit the mapping:
  the client gets `failed` (it can fall back to shared memory), and
  `status` lists `refused dmabuf: REASON` once per reason. Why: "shows
  nothing" was the old failure; an agent should see why. Cost if wrong:
  none known.
- Not built: dma-buf feedback (version 4), several planes (YUV video),
  explicit sync, and reading tiled layouts.

### Testing it

The test client makes a dma-buf with `/dev/udmabuf` when the kernel has it
and the user may open it (`--udmabuf`), and the smoke test compares its
picture with the same picture in shared memory. Without udmabuf (CI
runners) it sends a memfd through the dma-buf path instead (`--dmabuf`),
which exercises everything but the kernel's dma-buf code; a tiled
modifier (`--dmabuf-tiled`) checks the refusal.

## Tests

- Unit: the X11 wire format (requests, the setup reply, events, padding),
  the Xauthority file, the placement rule, the XWM fed a recorded
  conversation, the dmabuf checks, and the server announcing
  `xwayland_shell_v1` to Xwayland's connection only.
- The test client gets an X mode (`--x11`): the same blue window, red
  button, green menu (an override-redirect window) and key log as its
  Wayland mode, spoken in X11 by `src/x11.zig`. The smoke test runs it
  through Xwayland when `Xwayland` is installed and skips that part
  cleanly when it is not; CI installs `xwayland`.
- By hand, in the Ubuntu 24.04 VM: xterm, xeyes, xclock and
  gtk3-widget-factory under X, with their results in the README's Apps
  tried.
