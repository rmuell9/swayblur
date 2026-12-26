//! The compositor's own blur, through ext-background-effect-v1, asked for on
//! GTK's Wayland connection. GTK 4.23.3 and later ask for it themselves from
//! CSS `backdrop-filter`, which `path == .gtk` tells the host to load.

const std = @import("std");
const swayblur = @import("swayblur");
const Static = @import("Static.zig");
const c = @import("c.zig");

const Compositor = @This();

const Effect = swayblur.Effect;
const log = std.log.scoped(.swayblur);

pub const Path = Effect.Path;
pub const Rect = Effect.Rect;

effect: Effect = .{},

pub fn open(self: *Compositor) void {
    const display = Static.waylandDisplay() orelse {
        log.debug("the display is not a Wayland one, so there is no blur", .{});
        return;
    };
    const wl_display = c.gdk_wayland_display_get_wl_display(display) orelse return;
    self.effect.open(wl_display, .{
        .major = c.gtk_get_major_version(),
        .minor = c.gtk_get_minor_version(),
        .patch = c.gtk_get_micro_version(),
    });
}

/// After the window is realized: `surface` is its GdkSurface.
pub fn attach(self: *Compositor, surface: anytype) void {
    if (self.effect.path != .own) return;
    self.effect.attach(c.gdk_wayland_surface_get_wl_surface(@ptrCast(surface)));
}

/// Blurs `area`, any rectangle with integer x, y, width and height, with rounded corners.
pub fn shape(self: *Compositor, area: anytype, radius: c_int) void {
    self.effect.shape(.{ .x = area.x, .y = area.y, .width = area.width, .height = area.height }, radius);
}

pub fn path(self: Compositor) Path {
    return self.effect.path;
}

/// The compositor blurs, one way or the other, so the static blur is not needed.
pub fn blurred(self: Compositor) bool {
    return self.effect.blurred();
}

pub fn close(self: *Compositor) void {
    self.effect.close();
}
