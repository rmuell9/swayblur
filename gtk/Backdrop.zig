//! Two pictures of the blurred screen, one over the other, so a new blur fades
//! in over what is on screen instead of replacing it at once.
//!
//! Each picture keeps where it lies on sway's layout, and is placed against
//! where the window is now, so a window that moves only moves the pictures.

const std = @import("std");
const swayblur = @import("swayblur");
const c = @import("c.zig");

const Backdrop = @This();

const Allocator = std.mem.Allocator;
const Box = swayblur.Box;
const Blurred = swayblur.Tracker.Blurred;

pub const css_class = "swayblur-backdrop";
const fade_shortest_us = 100 * std.time.us_per_ms;
const fade_longest_us = 300 * std.time.us_per_ms;
// 60 frames a second at most, so a fast display does not redraw the window at its full rate.
const fade_step_us = 16 * std.time.us_per_ms;

const Layer = struct {
    picture: *c.Widget,
    /// In sway's layout coordinates.
    area: Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    width: usize = 0,
    height: usize = 0,
    bytes: std.ArrayList(u8) = .empty,

    fn create() Layer {
        const picture = c.gtk_picture_new();
        c.gtk_picture_set_content_fit(picture, c.content_fit_fill);
        c.gtk_widget_add_css_class(picture, css_class);
        return .{ .picture = picture };
    }

    fn fits(self: Layer, other: Layer) bool {
        return self.width == other.width and self.height == other.height and
            std.meta.eql(self.area, other.area);
    }

    fn take(self: *Layer, gpa: Allocator, area: Box, width: usize, height: usize, bytes: []const u8) bool {
        self.bytes.clearRetainingCapacity();
        self.bytes.appendSlice(gpa, bytes) catch return false;
        self.area = area;
        self.width = width;
        self.height = height;
        return true;
    }

    fn paint(self: Layer) void {
        const shared = c.g_bytes_new(self.bytes.items.ptr, self.bytes.items.len);
        defer c.g_bytes_unref(shared);

        const texture = c.gdk_memory_texture_new(
            @intCast(self.width),
            @intCast(self.height),
            c.memory_r8g8b8,
            shared,
            self.width * 3,
        );
        c.gtk_picture_set_paintable(self.picture, @ptrCast(texture));
        c.g_object_unref(texture);
        c.gtk_widget_set_size_request(self.picture, self.area.width, self.area.height);
    }
};

gpa: Allocator,
fresh: bool = false,
placed: bool = false,
/// Where the window is on sway's layout.
window: [2]i32 = .{ 0, 0 },
fixed: *c.Widget = undefined,
back: Layer = undefined,
front: Layer = undefined,
fading: c.guint = 0,
fade_start: i64 = 0,
fade_length: i64 = fade_shortest_us,
fade_stepped: i64 = 0,
progress: f64 = 1,
shown_at: i64 = 0,

pub fn widget(self: *Backdrop) *c.Widget {
    const fixed = c.gtk_fixed_new();
    self.back = .create();
    self.front = .create();
    c.gtk_fixed_put(fixed, self.back.picture, 0, 0);
    c.gtk_fixed_put(fixed, self.front.picture, 0, 0);
    c.gtk_widget_set_opacity(self.back.picture, 0);
    c.gtk_widget_set_can_target(fixed, c.FALSE);

    self.fixed = fixed;
    return fixed;
}

pub fn release(self: *Backdrop) void {
    self.stopFading();
    self.back.bytes.deinit(self.gpa);
    self.front.bytes.deinit(self.gpa);
}

/// Fades from what is on screen now to `blurred`, or swaps at once without `smooth`.
pub fn show(self: *Backdrop, blurred: Blurred, smooth: bool) void {
    const gpa = self.gpa;
    _ = self.follow(blurred.window);
    const now = c.g_get_monotonic_time();
    const since = now - self.shown_at;
    self.shown_at = now;

    if (smooth and self.front.width > 0) {
        if (self.progress < 1 and self.back.fits(self.front)) {
            mix(self.back.bytes.items, self.front.bytes.items, self.progress);
            self.back.area = self.front.area;
        } else if (!self.back.take(gpa, self.front.area, self.front.width, self.front.height, self.front.bytes.items)) {
            return self.swap(blurred);
        }
        self.back.paint();
        c.gtk_widget_set_opacity(self.back.picture, 1);

        if (!self.front.take(gpa, blurred.area, blurred.width, blurred.height, blurred.bytes)) return;
        self.front.paint();
        self.fade_length = std.math.clamp(since, fade_shortest_us, fade_longest_us);
        self.fade_start = now;
        self.fade_stepped = now;
        self.setProgress(0);
        if (self.fading == 0) self.fading = c.gtk_widget_add_tick_callback(self.front.picture, &onFade, self, null);
        return;
    }
    self.swap(blurred);
}

fn swap(self: *Backdrop, blurred: Blurred) void {
    self.stopFading();
    if (!self.front.take(self.gpa, blurred.area, blurred.width, blurred.height, blurred.bytes)) return;
    self.front.paint();
    self.setProgress(1);
}

fn setProgress(self: *Backdrop, progress: f64) void {
    self.progress = progress;
    c.gtk_widget_set_opacity(self.front.picture, progress);
    if (progress >= 1) c.gtk_widget_set_opacity(self.back.picture, 0);
}

fn stopFading(self: *Backdrop) void {
    if (self.fading != 0) c.gtk_widget_remove_tick_callback(self.front.picture, self.fading);
    self.fading = 0;
}

fn onFade(_: *c.Widget, _: *c.FrameClock, data: c.gpointer) callconv(.c) c.gboolean {
    const self: *Backdrop = @ptrCast(@alignCast(data.?));
    const now = c.g_get_monotonic_time();
    const elapsed = now - self.fade_start;
    if (elapsed < self.fade_length and now - self.fade_stepped < fade_step_us) return c.source_continue;

    self.fade_stepped = now;
    const progress = @min(1, @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(self.fade_length)));
    self.setProgress(progress);
    if (progress < 1) return c.source_continue;

    self.fading = 0;
    return c.source_remove;
}

fn mix(back: []u8, front: []const u8, progress: f64) void {
    const weight: f32 = @floatCast(progress);
    const lanes = std.simd.suggestVectorLength(f32) orelse 4;
    const Floats = @Vector(lanes, f32);
    const Bytes = @Vector(lanes, u8);
    const weights: Floats = @splat(weight);
    const half: Floats = @splat(0.5);

    // Several bytes at a time. A blend lies between two bytes, so it is never
    // below zero, and rounds as its whole part, plus one from a half up.
    var at: usize = 0;
    while (at + lanes <= back.len) : (at += lanes) {
        const from: Floats = @floatFromInt(@as(Bytes, back[at..][0..lanes].*));
        const to: Floats = @floatFromInt(@as(Bytes, front[at..][0..lanes].*));
        const blend = from + (to - from) * weights;
        const whole: Bytes = @intFromFloat(blend);
        const rest = blend - @as(Floats, @floatFromInt(whole));
        const up: Bytes = @intFromBool(rest >= half);
        back[at..][0..lanes].* = whole + up;
    }
    for (back[at..], front[at..]) |*into, toward| {
        const from: f32 = @floatFromInt(into.*);
        const to: f32 = @floatFromInt(toward);
        into.* = @intFromFloat(@round(from + (to - from) * weight));
    }
}

/// Takes the window to be at `window`, which `place` then puts the pictures
/// against; false when it was there already.
pub fn follow(self: *Backdrop, window: Box) bool {
    const at: [2]i32 = .{ window.x, window.y };
    if (std.meta.eql(at, self.window)) return false;
    self.window = at;
    return true;
}

/// `origin` is where the fixed sits on the window's surface.
pub fn place(self: *Backdrop, origin_x: f64, origin_y: f64) void {
    for ([_]*const Layer{ &self.back, &self.front }) |layer| {
        const at = self.offsetOf(layer.*);
        c.gtk_fixed_move(self.fixed, layer.picture, at[0] - origin_x, at[1] - origin_y);
    }
    self.placed = true;
}

fn offsetOf(self: *const Backdrop, layer: Layer) [2]f64 {
    return .{
        @floatFromInt(@as(i64, layer.area.x) - self.window[0]),
        @floatFromInt(@as(i64, layer.area.y) - self.window[1]),
    };
}

pub fn hide(self: *Backdrop) void {
    self.stopFading();
    c.gtk_widget_set_visible(self.fixed, c.FALSE);
}

const testing = std.testing;

test "a picture lies where its area is, against where the window is now" {
    var backdrop: Backdrop = .{ .gpa = testing.allocator };
    const layer: Layer = .{ .picture = undefined, .area = .{ .x = 1920, .y = 0, .width = 1600, .height = 900 } };

    try testing.expect(backdrop.follow(.{ .x = 2320, .y = 200, .width = 720, .height = 80 }));
    try testing.expectEqual([2]f64{ -400, -200 }, backdrop.offsetOf(layer));
    try testing.expect(backdrop.follow(.{ .x = 2330, .y = 190, .width = 720, .height = 120 }));
    try testing.expectEqual([2]f64{ -410, -190 }, backdrop.offsetOf(layer));
    try testing.expect(!backdrop.follow(.{ .x = 2330, .y = 190, .width = 720, .height = 80 }));
}

test "a mix moves each byte toward the newer picture by the fade's progress" {
    var back = [_]u8{ 0, 100, 255, 10 };
    const front = [_]u8{ 255, 100, 0, 11 };
    mix(&back, &front, 0.25);
    try testing.expectEqualSlices(u8, &.{ 64, 100, 191, 10 }, &back);
}

test "a mix rounds every byte as rounding each blend by itself does" {
    var random: std.Random.DefaultPrng = .init(0x313);
    var back: [1003]u8 = undefined;
    var front: [1003]u8 = undefined;
    var wanted: [1003]u8 = undefined;
    for (0..200) |round| {
        random.random().bytes(&back);
        random.random().bytes(&front);
        // Halves land exactly between two bytes at these.
        const progress: f64 = switch (round % 4) {
            0 => 0.5,
            1 => 0.25,
            else => random.random().float(f64),
        };
        const weight: f32 = @floatCast(progress);
        for (&wanted, back, front) |*into, from, to| {
            const start: f32 = @floatFromInt(from);
            const end: f32 = @floatFromInt(to);
            into.* = @intFromFloat(@round(start + (end - start) * weight));
        }
        mix(&back, &front, progress);
        try testing.expectEqualSlices(u8, &wanted, &back);
    }
}
