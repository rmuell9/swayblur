//! A static blur for Wayland compositors that have none, sway first among them.
//!
//! The screen behind a window of this process is captured through
//! wlr-screencopy, shrunk, blurred, and handed back as RGB bytes for the
//! toolkit to paint behind the window. Where the compositor can blur by itself
//! through ext-background-effect-v1, `Effect` asks it to instead.
//!
//! Nothing here depends on a toolkit; the `swayblur_gtk` module paints the
//! result in GTK 4.

pub const blur = @import("blur.zig");
pub const box = @import("box.zig");
pub const capture = @import("capture.zig");
pub const scene = @import("scene.zig");
pub const sway = @import("sway.zig");
pub const wayland = @import("wayland/c.zig");
pub const Effect = @import("Effect.zig");
pub const Tracker = @import("Tracker.zig");

pub const Box = box.Box;

test {
    _ = blur;
    _ = box;
    _ = capture;
    _ = scene;
    _ = sway;
    _ = wayland;
    _ = Effect;
    _ = Tracker;
}
