# swayblur

A static blur for Wayland compositors that have no blur of their own, sway
first among them, taken out of _sysdeck_ so other programs can share it.

The screen behind a window of this process is captured through
`wlr-screencopy`, shrunk, blurred, and painted behind the window. It keeps up
with the screen: a narrow band around the window is captured again a few times
a second, and less often while nothing changes. What sits right behind the
window cannot be seen while the window covers it, so changes there are guessed
from the colors along its edges. Where the compositor can blur by itself
through `ext-background-effect-v1`, it is asked to instead.

## Modules

`swayblur` needs only libc and `libwayland-client`:

| | |
|---|---|
| `blur` | shrink, box blur and mend, on plain RGB values |
| `capture` | `wlr-screencopy` on a Wayland connection of its own |
| `sway` | the IPC queries for outputs, the tree, and a process's window |
| `Tracker` | follows the window and hands back blurred RGB bytes, on a worker |
| `Effect` | asks the compositor for its blur, given a `wl_display` and `wl_surface` |

`swayblur_gtk` paints it in GTK 4:

| | |
|---|---|
| `Static` | the backdrop behind a panel: worker, cross-fades, refresh backoff |
| `Compositor` | `Effect` on GTK's own Wayland connection |

## Use

```sh
zig fetch --save git+https://github.com/rmuell9/swayblur
```

```zig
// build.zig
const swayblur = b.dependency("swayblur", .{ .target = target, .optimize = optimize });
exe_module.addImport("swayblur_gtk", swayblur.module("swayblur_gtk"));
```

```zig
const swayblur_gtk = @import("swayblur_gtk");
const Static = swayblur_gtk.Static;

// At startup, when the setting is on:
const source: ?Static.Source = .of(gpa, io, environ_map, settings.static_blur, .{
    .identity = .{ .app_id = "myapp" },
    .setting = "static_blur",
});

// Building the window, once `panel` (a GtkOverlay) exists, before realizing:
compositor.open();
if (source) |found| if (!compositor.blurred()) {
    backdrop = Static.create(found, panel, .{ .context = self, .call = &onDropped });
};

// After realizing:
compositor.attach(gtk_native_get_surface(window));
if (compositor.path() == .gtk) loadCss(".panel { backdrop-filter: blur(16px); }");

// From the surface's "layout" signal:
compositor.shape(panel_area, radius);
if (backdrop) |found| found.layout(height);

// Closing:
if (backdrop) |found| found.destroy();
compositor.close();
```

The panel stays all but invisible until the first blur is placed, since that
capture must not see the window. If the blur cannot start, the panel is shown
plain and `onDropped` is called, so the tint over the backdrop can be made
opaque again; `active()` says whether the backdrop is still up. A window that
hides instead of closing calls `conceal` and `reveal`.

The window's sway `app_id` goes in `identity`: another window of the same
program that is about to close would darken the capture, so the first capture
waits for it to go. `staying_mark` names a mark that keeps such a window open.

## Tests

`zig build test`. The GTK tests need a display and skip without one.
