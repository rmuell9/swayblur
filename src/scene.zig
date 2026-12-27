//! What lies behind a window, put together from what can be seen of it: the
//! windows under it, each captured by itself, and the ground (wallpaper and
//! whatever else is not a window), learned wherever it shows.
//!
//! Everything here is in blocks of the shrunk screen, and in layout
//! coordinates measured from the output's corner.

const std = @import("std");
const builtin = @import("builtin");
const blur = @import("blur.zig");
const box = @import("box.zig");

const Allocator = std.mem.Allocator;
const Span = blur.Span;

const checked = builtin.mode == .debug;

// A block whose ground differs by more than this, in any channel, has changed.
const stale_level = 24.0;
// The most pixels a side of a block reads in a window captured at a high scale.
const sample_side = 8;

/// A window under the one whose background is made, bottom first.
pub const Layer = struct {
    /// The container, borders and title included.
    rect: box.Box,
    /// Where the window's content is: what `frame` holds.
    content: box.Box,
    /// The window as captured, upright; null when it could not be.
    frame: ?blur.Frame,
};

/// The size of a block, in layout coordinates.
pub const Grid = struct {
    block: [2]f64,

    fn bounds(self: Grid, x: usize, y: usize) [4]f64 {
        const left = @as(f64, @floatFromInt(x)) * self.block[0];
        const top = @as(f64, @floatFromInt(y)) * self.block[1];
        return .{ left, top, left + self.block[0], top + self.block[1] };
    }

    fn meets(self: Grid, x: usize, y: usize, rect: box.Box) bool {
        const left, const top, const right, const bottom = self.bounds(x, y);
        return left < f(rect.x + rect.width) and right > f(rect.x) and
            top < f(rect.y + rect.height) and bottom > f(rect.y);
    }

    fn centerIn(self: Grid, x: usize, y: usize, rect: box.Box) bool {
        const left, const top, const right, const bottom = self.bounds(x, y);
        const middle_x = (left + right) / 2;
        const middle_y = (top + bottom) / 2;
        return middle_x >= f(rect.x) and middle_x < f(rect.x + rect.width) and
            middle_y >= f(rect.y) and middle_y < f(rect.y + rect.height);
    }
};

fn f(value: i32) f64 {
    return @floatFromInt(value);
}

/// The ground of one output: what shows where no window is, the same under
/// each of its workspaces.
pub const Ground = struct {
    values: []f32,
    known: []bool,

    pub fn init(gpa: Allocator, width: usize, height: usize) Allocator.Error!Ground {
        const values = try gpa.alloc(f32, width * height * 3);
        errdefer gpa.free(values);
        const known = try gpa.alloc(bool, width * height);
        @memset(known, false);
        return .{ .values = values, .known = known };
    }

    pub fn clone(self: Ground, gpa: Allocator) Allocator.Error!Ground {
        const values = try gpa.dupe(f32, self.values);
        errdefer gpa.free(values);
        return .{ .values = values, .known = try gpa.dupe(bool, self.known) };
    }

    pub fn deinit(self: Ground, gpa: Allocator) void {
        gpa.free(self.values);
        gpa.free(self.known);
    }

    pub fn forgetAll(self: Ground) void {
        @memset(self.known, false);
    }
};

/// How the ground that could be seen compared with what was known of it.
pub const Seen = struct {
    compared: usize = 0,
    differing: usize = 0,

    /// Whether so much of the ground changed that the rest of it, out of
    /// sight, has surely changed too: a new wallpaper.
    pub fn replaced(self: Seen) bool {
        return self.compared >= 48 and self.differing * 3 >= self.compared;
    }
};

/// Learns the ground from `image` within `span`, where no window is and,
/// unless `hole` is null, outside `hole`, which the window hides.
pub fn learn(ground: Ground, image: blur.Image, span: Span, hole: ?Span, grid: Grid, windows: []const box.Box) Seen {
    @setRuntimeSafety(checked);
    var seen: Seen = .{};
    for (span.y..span.y + span.height) |y| {
        next: for (span.x..span.x + span.width) |x| {
            if (hole) |hidden| if (hidden.holds(x, y)) continue;
            for (windows) |rect| if (grid.meets(x, y, rect)) continue :next;

            const at = y * image.width + x;
            const now = image.values[at * 3 ..][0..3];
            const was = ground.values[at * 3 ..][0..3];
            if (ground.known[at]) {
                seen.compared += 1;
                for (now, was) |after, before| {
                    if (@abs(after - before) > stale_level) {
                        seen.differing += 1;
                        break;
                    }
                }
            }
            @memcpy(was, now);
            ground.known[at] = true;
        }
    }
    return seen;
}

/// What filling a hole found.
pub const Filled = struct {
    /// The blocks that changed, if any did.
    changed: ?Span = null,
    /// Blocks that only the ground could fill, and of those, the ones whose ground is unknown.
    bare: usize = 0,
    unknown: usize = 0,
};

/// Fills `hole` in `image` with what lies there: the topmost of `layers`
/// whose container covers a block, or the ground where none does. A block
/// whose window could not be captured, or whose ground is unknown, is left
/// as it was.
pub fn fill(image: blur.Image, hole: Span, grid: Grid, layers: []const Layer, ground: ?Ground) Filled {
    @setRuntimeSafety(checked);
    var filled: Filled = .{};
    var left: usize = std.math.maxInt(usize);
    var top: usize = std.math.maxInt(usize);
    var right: usize = 0;
    var bottom: usize = 0;

    for (hole.y..hole.y + hole.height) |y| {
        for (hole.x..hole.x + hole.width) |x| {
            const at = y * image.width + x;
            const target = image.values[at * 3 ..][0..3];
            var value: [3]f32 = undefined;

            const covering = blk: {
                var index = layers.len;
                while (index > 0) {
                    index -= 1;
                    if (grid.centerIn(x, y, layers[index].rect)) break :blk &layers[index];
                }
                break :blk null;
            };
            if (covering) |layer| {
                const frame = layer.frame orelse continue;
                value = sample(frame, layer.content, grid.bounds(x, y));
            } else {
                filled.bare += 1;
                const found = ground orelse {
                    filled.unknown += 1;
                    continue;
                };
                if (!found.known[at]) {
                    filled.unknown += 1;
                    continue;
                }
                value = found.values[at * 3 ..][0..3].*;
            }

            if (std.mem.eql(f32, target, &value)) continue;
            @memcpy(target, &value);
            left = @min(left, x);
            top = @min(top, y);
            right = @max(right, x + 1);
            bottom = @max(bottom, y + 1);
        }
    }
    if (right > left) filled.changed = .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    return filled;
}

/// The mean colour of `frame`, which shows `content`, over the block within
/// `bounds`; a block outside the content, over a border or title, takes the
/// content's nearest pixel.
fn sample(frame: blur.Frame, content: box.Box, bounds: [4]f64) [3]f32 {
    @setRuntimeSafety(checked);
    const scale_x = @as(f64, @floatFromInt(frame.width)) / @max(f(content.width), 1);
    const scale_y = @as(f64, @floatFromInt(frame.height)) / @max(f(content.height), 1);
    const width: f64 = @floatFromInt(frame.width);
    const height: f64 = @floatFromInt(frame.height);

    var x0 = std.math.clamp(@floor((bounds[0] - f(content.x)) * scale_x), 0, width - 1);
    var y0 = std.math.clamp(@floor((bounds[1] - f(content.y)) * scale_y), 0, height - 1);
    const x1 = std.math.clamp(@ceil((bounds[2] - f(content.x)) * scale_x), x0 + 1, width);
    const y1 = std.math.clamp(@ceil((bounds[3] - f(content.y)) * scale_y), y0 + 1, height);
    x0 = @min(x0, x1 - 1);
    y0 = @min(y0, y1 - 1);

    const left: usize = @intFromFloat(x0);
    const top: usize = @intFromFloat(y0);
    const right: usize = @intFromFloat(x1);
    const bottom: usize = @intFromFloat(y1);
    const step_x = @max((right - left) / sample_side, 1);
    const step_y = @max((bottom - top) / sample_side, 1);

    const red_shift: u5 = if (frame.swapped) 0 else 16;
    const blue_shift: u5 = if (frame.swapped) 16 else 0;
    var red: u32 = 0;
    var green: u32 = 0;
    var blue: u32 = 0;
    var count: u32 = 0;
    var y = top;
    while (y < bottom) : (y += step_y) {
        const line: []align(1) const u32 = std.mem.bytesAsSlice(u32, frame.pixels[y * frame.stride ..][0 .. frame.width * 4]);
        var x = left;
        while (x < right) : (x += step_x) {
            const value = line[x];
            red += (value >> red_shift) & 0xff;
            green += (value >> 8) & 0xff;
            blue += (value >> blue_shift) & 0xff;
            count += 1;
        }
    }
    const total: f32 = @floatFromInt(count);
    return .{ @as(f32, @floatFromInt(red)) / total, @as(f32, @floatFromInt(green)) / total, @as(f32, @floatFromInt(blue)) / total };
}

const testing = std.testing;

fn solid(gpa: Allocator, width: usize, height: usize, rgb: u32) ![]u8 {
    const pixels = try gpa.alloc(u8, width * height * 4);
    const words: []align(1) u32 = std.mem.bytesAsSlice(u32, pixels);
    @memset(words, rgb);
    return pixels;
}

test "a hole is filled with the topmost window over each block, and the ground where none is" {
    const gpa = testing.allocator;
    const values = try gpa.alloc(f32, 10 * 10 * 3);
    defer gpa.free(values);
    @memset(values, 7);
    const image: blur.Image = .{ .width = 10, .height = 10, .values = values };
    const grid: Grid = .{ .block = .{ 4, 4 } };

    const red = try solid(gpa, 16, 16, 0xff0000);
    defer gpa.free(red);
    const blue = try solid(gpa, 8, 8, 0x0000ff);
    defer gpa.free(blue);
    const layers = [_]Layer{
        .{ .rect = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .content = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .frame = .{ .pixels = red, .width = 16, .height = 16, .stride = 64 } },
        .{ .rect = .{ .x = 8, .y = 8, .width = 8, .height = 8 }, .content = .{ .x = 8, .y = 8, .width = 8, .height = 8 }, .frame = .{ .pixels = blue, .width = 8, .height = 8, .stride = 32 } },
    };

    const ground = try Ground.init(gpa, 10, 10);
    defer ground.deinit(gpa);
    @memset(ground.values, 100);
    ground.known[5 * 10 + 5] = true;

    const hole: Span = .{ .x = 0, .y = 0, .width = 6, .height = 6 };
    const filled = fill(image, hole, grid, &layers, ground);

    // Block (0,0) is under the red window only, block (3,3) under the blue one on top.
    try testing.expectEqualSlices(f32, &.{ 255, 0, 0 }, values[0..3]);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 255 }, values[(3 * 10 + 3) * 3 ..][0..3]);
    // Block (5,5) has no window over it and a known ground; block (4,5) an unknown one.
    try testing.expectEqualSlices(f32, &.{ 100, 100, 100 }, values[(5 * 10 + 5) * 3 ..][0..3]);
    try testing.expectEqualSlices(f32, &.{ 7, 7, 7 }, values[(5 * 10 + 4) * 3 ..][0..3]);
    try testing.expectEqual(20, filled.bare);
    try testing.expectEqual(19, filled.unknown);
    try testing.expectEqual(Span{ .x = 0, .y = 0, .width = 6, .height = 6 }, filled.changed.?);

    // Nothing changed, nothing to blur again.
    try testing.expectEqual(null, fill(image, hole, grid, &layers, ground).changed);
}

test "a window that could not be captured leaves its blocks as they were, and hides what is under it" {
    const gpa = testing.allocator;
    const values = try gpa.alloc(f32, 4 * 4 * 3);
    defer gpa.free(values);
    @memset(values, 7);
    const image: blur.Image = .{ .width = 4, .height = 4, .values = values };
    const red = try solid(gpa, 16, 16, 0xff0000);
    defer gpa.free(red);
    const layers = [_]Layer{
        .{ .rect = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .content = .{ .x = 0, .y = 0, .width = 16, .height = 16 }, .frame = .{ .pixels = red, .width = 16, .height = 16, .stride = 64 } },
        .{ .rect = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .content = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .frame = null },
    };
    const filled = fill(image, .{ .x = 0, .y = 0, .width = 4, .height = 4 }, .{ .block = .{ 4, 4 } }, &layers, null);
    try testing.expectEqualSlices(f32, &.{ 7, 7, 7 }, values[0..3]);
    try testing.expectEqualSlices(f32, &.{ 255, 0, 0 }, values[(3 * 4 + 3) * 3 ..][0..3]);
    try testing.expectEqual(0, filled.bare);
}

test "a window captured at twice the scale is averaged over each block, and its title takes the nearest content" {
    const gpa = testing.allocator;
    // 4x4 layout pixels shown at scale 2: the left half black, the right half white.
    const pixels = try gpa.alloc(u8, 8 * 8 * 4);
    defer gpa.free(pixels);
    const words: []align(1) u32 = std.mem.bytesAsSlice(u32, pixels);
    for (0..8) |y| for (0..8) |x| {
        words[y * 8 + x] = if (x < 4) 0 else 0xffffff;
    };
    const frame: blur.Frame = .{ .pixels = pixels, .width = 8, .height = 8, .stride = 32 };
    const content: box.Box = .{ .x = 0, .y = 2, .width = 4, .height = 4 };
    const whole = sample(frame, content, .{ 0, 2, 4, 6 });
    try testing.expectApproxEqAbs(127.5, whole[0], 0.01);
    // Above the content, over the title: the top row of the content.
    const title = sample(frame, content, .{ 0, 0, 2, 2 });
    try testing.expectEqual(0, title[1]);
}

test "the ground is learned where no window is and the window does not hide, and a new wallpaper is told" {
    const gpa = testing.allocator;
    const values = try gpa.alloc(f32, 20 * 20 * 3);
    defer gpa.free(values);
    @memset(values, 50);
    const image: blur.Image = .{ .width = 20, .height = 20, .values = values };
    const grid: Grid = .{ .block = .{ 1, 1 } };
    const ground = try Ground.init(gpa, 20, 20);
    defer ground.deinit(gpa);

    const whole: Span = .{ .x = 0, .y = 0, .width = 20, .height = 20 };
    const hole: Span = .{ .x = 5, .y = 5, .width = 4, .height = 4 };
    const window: box.Box = .{ .x = 0, .y = 0, .width = 2, .height = 20 };
    const first = learn(ground, image, whole, hole, grid, &.{window});
    try testing.expectEqual(0, first.compared);
    try testing.expect(!ground.known[0]);
    try testing.expect(!ground.known[6 * 20 + 6]);
    try testing.expect(ground.known[3 * 20 + 3]);

    // The same wallpaper again.
    try testing.expect(!learn(ground, image, whole, hole, grid, &.{window}).replaced());
    // Another one.
    @memset(values, 200);
    const second = learn(ground, image, whole, hole, grid, &.{window});
    try testing.expect(second.replaced());
    try testing.expectEqual(200, ground.values[(3 * 20 + 3) * 3]);
}
