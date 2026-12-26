//! The static blur painted in GTK 4: `Static` keeps a blurred copy of the
//! screen behind a panel, and `Compositor` asks a compositor that can blur to
//! do it instead. A host opens `Compositor` first and creates `Static` only
//! when the compositor does not blur.

pub const Backdrop = @import("Backdrop.zig");
pub const Compositor = @import("Compositor.zig");
pub const Static = @import("Static.zig");

test {
    _ = Backdrop;
    _ = Compositor;
    _ = Static;
    _ = @import("runner.zig");
}
