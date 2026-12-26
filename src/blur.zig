const std = @import("std");

const Allocator = std.mem.Allocator;

pub const box_width = 13;
pub const passes = 3;

const reach = box_width / 2;

const Rgb = @Vector(3, f32);

pub const Frame = struct {
    pixels: []const u8,
    width: usize,
    height: usize,
    stride: usize,
    swapped: bool = false,
    inverted: bool = false,
    quarters: u2 = 0,
    flipped: bool = false,
};

pub const Image = struct {
    width: usize,
    height: usize,
    values: []f32,

    pub fn deinit(self: Image, gpa: Allocator) void {
        gpa.free(self.values);
    }
};

const Axis = struct {
    length: usize,
    blocks: usize,
    run: usize,
    descending: bool,

    fn of(length: usize, step: usize, descending: bool) Axis {
        return .{
            .length = length,
            .blocks = @max(length / step, 1),
            .run = @min(step, length),
            .descending = descending,
        };
    }

    fn start(self: Axis, block: usize) usize {
        return if (self.descending) self.length - (block + 1) * self.run else block * self.run;
    }

    fn blockOf(self: Axis, at: usize) ?usize {
        const position = if (self.descending) self.length - 1 - at else at;
        const found = position / self.run;
        return if (found < self.blocks) found else null;
    }
};

pub fn shrink(gpa: Allocator, frame: Frame, factor: usize) Allocator.Error!Image {
    return shrinkAround(gpa, frame, factor, null);
}

/// Like shrink, but leaves the blocks in `skip` zero without reading them.
pub fn shrinkAround(gpa: Allocator, frame: Frame, factor: usize, skip: ?Span) Allocator.Error!Image {
    const step = @max(factor, 1);
    const turned = frame.quarters % 2 == 1;

    const columns: Axis = .of(frame.width, step, switch (frame.quarters) {
        0 => frame.flipped,
        1 => false,
        2 => !frame.flipped,
        3 => true,
    });
    const rows: Axis = .of(frame.height, step, frame.inverted != switch (frame.quarters) {
        0 => false,
        1 => !frame.flipped,
        2 => true,
        3 => frame.flipped,
    });

    const across = if (turned) rows.blocks else columns.blocks;
    const down = if (turned) columns.blocks else rows.blocks;
    const values = try gpa.alloc(f32, across * down * 3);
    @memset(values, 0);

    const column_step = if (turned) across * 3 else 3;
    const row_step = if (turned) 3 else across * 3;
    const red_shift: u5 = if (frame.swapped) 0 else 16;
    const blue_shift: u5 = if (frame.swapped) 16 else 0;

    for (0..frame.height) |at| {
        const block_row = rows.blockOf(at) orelse continue;
        const line: []align(1) const u32 = std.mem.bytesAsSlice(
            u32,
            frame.pixels[at * frame.stride ..][0 .. frame.width * 4],
        );

        for (0..columns.blocks) |block_column| {
            if (skip) |hole| {
                const x = if (turned) block_row else block_column;
                const y = if (turned) block_column else block_row;
                if (hole.holds(x, y)) continue;
            }
            var red: u32 = 0;
            var green: u32 = 0;
            var blue: u32 = 0;
            for (line[columns.start(block_column)..][0..columns.run]) |value| {
                red += (value >> red_shift) & 0xff;
                green += (value >> 8) & 0xff;
                blue += (value >> blue_shift) & 0xff;
            }

            const target = values[block_row * row_step + block_column * column_step ..][0..3];
            target[0] += @floatFromInt(red);
            target[1] += @floatFromInt(green);
            target[2] += @floatFromInt(blue);
        }
    }

    const count: f32 = @floatFromInt(columns.run * rows.run);
    for (values) |*value| value.* /= count;
    return .{ .width = across, .height = down, .values = values };
}

pub fn blur(gpa: Allocator, image: Image) Allocator.Error!void {
    if (image.width == 0 or image.height == 0) return;

    const row_len = image.width * 3;
    const padded = try gpa.alloc(f32, row_len + box_width * 3);
    defer gpa.free(padded);
    const running = try gpa.alloc(f32, row_len);
    defer gpa.free(running);
    const spare = try gpa.alloc(f32, image.values.len);
    defer gpa.free(spare);

    var source = image.values;
    var target = spare;
    for (0..passes) |_| {
        for (0..image.height) |row| horizontal(source[row * row_len ..][0..row_len], padded);
        vertical(source, target, running, row_len, image.height);
        std.mem.swap([]f32, &source, &target);
    }
    if (source.ptr != image.values.ptr) @memcpy(image.values, source);
}

fn horizontal(line: []f32, padded: []f32) void {
    const last = line.len / 3 - 1;
    for (0..padded.len / 3) |at| {
        const from = @min(at -| reach, last);
        padded[at * 3 ..][0..3].* = line[from * 3 ..][0..3].*;
    }

    var sum: Rgb = @splat(0);
    for (0..box_width) |at| sum += pixel(padded, at);

    for (0..last + 1) |at| {
        line[at * 3 ..][0..3].* = sum / @as(Rgb, @splat(box_width));
        sum += pixel(padded, at + box_width) - pixel(padded, at);
    }
}

fn pixel(values: []const f32, at: usize) Rgb {
    return values[at * 3 ..][0..3].*;
}

fn vertical(source: []const f32, target: []f32, running: []f32, row_len: usize, height: usize) void {
    const last = height - 1;

    @memset(running, 0);
    for (0..box_width) |at| {
        const from = @min(at -| reach, last);
        for (running, source[from * row_len ..][0..row_len]) |*sum, value| sum.* += value;
    }

    for (0..height) |row| {
        const entering = source[@min(row + reach + 1, last) * row_len ..][0..row_len];
        const leaving = source[(row -| reach) * row_len ..][0..row_len];
        const out = target[row * row_len ..][0..row_len];

        for (out, running, entering, leaving) |*value, *sum, in, gone| {
            value.* = sum.* / box_width;
            sum.* += in - gone;
        }
    }
}

pub fn pack(image: Image, out: []u8) void {
    for (out, image.values) |*byte, value| byte.* = @intFromFloat(std.math.clamp(@round(value), 0, 255));
}

pub const spread = passes * reach;

pub const Span = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,

    fn clipped(self: Span, width: usize, height: usize) Span {
        return self.within(.{ .x = 0, .y = 0, .width = width, .height = height });
    }

    fn within(self: Span, other: Span) Span {
        const x = @max(self.x, other.x);
        const y = @max(self.y, other.y);
        return .{
            .x = x,
            .y = y,
            .width = @min(self.x + self.width, other.x + other.width) -| x,
            .height = @min(self.y + self.height, other.y + other.height) -| y,
        };
    }

    fn holds(self: Span, x: usize, y: usize) bool {
        return x >= self.x and x < self.x + self.width and y >= self.y and y < self.y + self.height;
    }
};

pub fn crop(gpa: Allocator, image: Image, span: Span) Allocator.Error!Image {
    const area = span.clipped(image.width, image.height);
    const values = try gpa.alloc(f32, area.width * area.height * 3);
    for (0..area.height) |row| {
        const from = image.values[((area.y + row) * image.width + area.x) * 3 ..][0 .. area.width * 3];
        @memcpy(values[row * area.width * 3 ..][0 .. area.width * 3], from);
    }
    return .{ .width = area.width, .height = area.height, .values = values };
}

pub const Hole = enum { known, unknown };

const fade_rate = 0.2;
const fade_level = 24.0;

const Edge = struct {
    shift: []f32,
    level: []f32,
    present: bool = false,
};

/// Copies `current`, which sits at `at` in `reference`, into `reference` outside `hole`.
/// Inside `hole`, which `current` cannot see, the reference follows the change along its edges.
pub fn mend(gpa: Allocator, reference: Image, current: Image, at: [2]usize, hole: Span, kind: Hole) Allocator.Error!bool {
    const seen = (Span{ .x = at[0], .y = at[1], .width = current.width, .height = current.height })
        .clipped(reference.width, reference.height);
    const inner = hole.within(seen);

    if (inner.width > 0 and inner.height > 0) {
        const across = inner.width * 3;
        const down = inner.height * 3;
        const storage = try gpa.alloc(f32, 2 * (2 * across + 2 * down) + @max(across, down) + box_width * 3);
        defer gpa.free(storage);

        var rest = storage;
        var edges: [4]Edge = undefined;
        for (&edges, [_]usize{ across, across, down, down }) |*edge, len| {
            edge.* = .{ .shift = rest[0..len], .level = rest[len..][0..len] };
            rest = rest[2 * len ..];
        }
        const padded = rest;

        if (inner.y > seen.y) sample(reference, current, seen, &edges[0], inner.x, inner.y - 1, 1, 0, padded);
        if (inner.y + inner.height < seen.y + seen.height)
            sample(reference, current, seen, &edges[1], inner.x, inner.y + inner.height, 1, 0, padded);
        if (inner.x > seen.x) sample(reference, current, seen, &edges[2], inner.x - 1, inner.y, 0, 1, padded);
        if (inner.x + inner.width < seen.x + seen.width)
            sample(reference, current, seen, &edges[3], inner.x + inner.width, inner.y, 0, 1, padded);

        fill(reference, inner, &edges, kind);
    }

    var changed = false;
    for (0..seen.height) |row| {
        for (0..seen.width) |column| {
            const x = seen.x + column;
            const y = seen.y + row;
            if (inner.holds(x, y)) continue;
            const target = reference.values[(y * reference.width + x) * 3 ..][0..3];
            const source = current.values[(row * current.width + column) * 3 ..][0..3];
            const old: Rgb = target.*;
            const new: Rgb = source.*;
            if (@reduce(.Max, @abs(new - old)) > 0.01) changed = true;
            target.* = new;
        }
    }
    return changed;
}

fn sample(
    reference: Image,
    current: Image,
    seen: Span,
    edge: *Edge,
    x: usize,
    y: usize,
    dx: usize,
    dy: usize,
    padded: []f32,
) void {
    for (0..edge.shift.len / 3) |step| {
        const rx = x + step * dx;
        const ry = y + step * dy;
        const old = pixel(reference.values, ry * reference.width + rx);
        const new = pixel(current.values, (ry - seen.y) * current.width + (rx - seen.x));
        edge.shift[step * 3 ..][0..3].* = new - old;
        edge.level[step * 3 ..][0..3].* = new;
    }
    const room = padded[0 .. edge.shift.len + box_width * 3];
    for (0..2) |_| {
        horizontal(edge.shift, room);
        horizontal(edge.level, room);
    }
    edge.present = true;
}

fn fill(reference: Image, inner: Span, edges: *const [4]Edge, kind: Hole) void {
    var change: f32 = 0;
    var counted: usize = 0;
    for (edges) |edge| {
        if (!edge.present) continue;
        for (edge.shift) |value| change += @abs(value);
        counted += edge.shift.len;
    }
    if (counted == 0) return;

    const fade: f32 = switch (kind) {
        .known => fade_rate * @min(change / @as(f32, @floatFromInt(counted)) / fade_level, 1),
        .unknown => 1,
    };

    for (0..inner.height) |row| {
        for (0..inner.width) |column| {
            const near = [4]f32{
                @floatFromInt(row + 1),
                @floatFromInt(inner.height - row),
                @floatFromInt(column + 1),
                @floatFromInt(inner.width - column),
            };
            const along = [4]usize{ column, column, row, row };

            var weights: f32 = 0;
            var shift: Rgb = @splat(0);
            var level: Rgb = @splat(0);
            for (edges, near, along) |edge, distance, step| {
                if (!edge.present) continue;
                const weight = 1 / (distance * distance);
                weights += weight;
                shift += pixel(edge.shift, step) * @as(Rgb, @splat(weight));
                level += pixel(edge.level, step) * @as(Rgb, @splat(weight));
            }

            const target = reference.values[((inner.y + row) * reference.width + inner.x + column) * 3 ..][0..3];
            const scale: Rgb = @splat(1 / weights);
            const moved = @as(Rgb, target.*) + shift * scale;
            target.* = moved + (level * scale - moved) * @as(Rgb, @splat(fade));
        }
    }
}

const testing = std.testing;

fn filled(pixels: []u32, value: u32) []const u8 {
    @memset(pixels, value);
    return std.mem.sliceAsBytes(pixels);
}

test "a flat image stays flat through the shrink and the blur" {
    var pixels: [32 * 24]u32 = undefined;
    const frame: Frame = .{
        .pixels = filled(&pixels, 0x00406080),
        .width = 32,
        .height = 24,
        .stride = 32 * 4,
    };

    const image = try shrink(testing.allocator, frame, 4);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(8, image.width);
    try testing.expectEqual(6, image.height);

    try blur(testing.allocator, image);

    var packed_bytes: [8 * 6 * 3]u8 = undefined;
    pack(image, &packed_bytes);
    var at: usize = 0;
    while (at < packed_bytes.len) : (at += 3) {
        try testing.expectEqualSlices(u8, &.{ 0x40, 0x60, 0x80 }, packed_bytes[at..][0..3]);
    }
}

test "a shrink averages each block" {
    var pixels: [4 * 2]u32 = .{
        0x00ff0000, 0x00000000, 0x00ff00ff, 0x00ff00ff,
        0x00000000, 0x00ff0000, 0x00000000, 0x00000000,
    };
    const frame: Frame = .{ .pixels = std.mem.sliceAsBytes(&pixels), .width = 4, .height = 2, .stride = 16 };

    const image = try shrink(testing.allocator, frame, 2);
    defer image.deinit(testing.allocator);

    try testing.expectEqual(2, image.width);
    try testing.expectEqual(1, image.height);
    try testing.expectEqualSlices(f32, &.{ 127.5, 0, 0, 127.5, 0, 127.5 }, image.values);
}

test "a swapped frame has red in the low byte" {
    var pixels: [1]u32 = .{0x00112233};
    const frame: Frame = .{
        .pixels = std.mem.sliceAsBytes(&pixels),
        .width = 1,
        .height = 1,
        .stride = 4,
        .swapped = true,
    };

    const image = try shrink(testing.allocator, frame, 4);
    defer image.deinit(testing.allocator);

    try testing.expectEqualSlices(f32, &.{ 0x33, 0x22, 0x11 }, image.values);
}

test "a single bright pixel keeps its sum and spreads symmetrically" {
    const side = 64;
    const values = try testing.allocator.alloc(f32, side * side * 3);
    const image: Image = .{ .width = side, .height = side, .values = values };
    defer image.deinit(testing.allocator);
    @memset(values, 0);

    const center = side / 2;
    values[(center * side + center) * 3] = 255;

    try blur(testing.allocator, image);

    const red = struct {
        fn at(all: []const f32, x: usize, y: usize) f32 {
            return all[(y * side + x) * 3];
        }
    }.at;

    var sum: f32 = 0;
    for (0..side) |y| {
        for (0..side) |x| sum += red(values, x, y);
    }
    try testing.expectApproxEqAbs(255, sum, 0.01);

    for (1..spread + 1) |distance| {
        const right = red(values, center + distance, center);
        try testing.expectApproxEqAbs(right, red(values, center - distance, center), 1e-5);
        try testing.expectApproxEqAbs(right, red(values, center, center + distance), 1e-5);
        try testing.expectApproxEqAbs(right, red(values, center, center - distance), 1e-5);
        try testing.expect(right > 0);
    }
    try testing.expectApproxEqAbs(0, red(values, center + spread + 1, center), 1e-4);
    try testing.expectEqual(0, values[(center * side + center) * 3 + 1]);
}

fn exactly(gpa: Allocator, image: Image) Allocator.Error![]f64 {
    const values = try gpa.alloc(f64, image.values.len);
    errdefer gpa.free(values);
    for (values, image.values) |*out, value| out.* = value;

    const line = try gpa.alloc(f64, @max(image.width, image.height));
    defer gpa.free(line);

    for (0..passes) |_| {
        for (0..image.height) |y| {
            for (0..3) |channel| average(values, line[0..image.width], y * image.width * 3 + channel, 3);
        }
        for (0..image.width) |x| {
            for (0..3) |channel| average(values, line[0..image.height], x * 3 + channel, image.width * 3);
        }
    }
    return values;
}

fn average(values: []f64, line: []f64, first: usize, stride: usize) void {
    const last: isize = @intCast(line.len - 1);
    for (line, 0..) |*out, at| {
        var sum: f64 = 0;
        for (0..box_width) |offset| {
            const index = std.math.clamp(@as(isize, @intCast(at + offset)) - reach, 0, last);
            sum += values[first + @as(usize, @intCast(index)) * stride];
        }
        out.* = sum / box_width;
    }
    for (line, 0..) |value, at| values[first + at * stride] = value;
}

test "the blur gives what a plain box filter with repeated edges gives" {
    var random: std.Random.DefaultPrng = .init(0x5d3c);
    const sizes = [_][2]usize{ .{ 1, 1 }, .{ 1, 9 }, .{ 9, 1 }, .{ 7, 5 }, .{ 31, 17 }, .{ 64, 3 } };

    for (sizes) |size| {
        const values = try testing.allocator.alloc(f32, size[0] * size[1] * 3);
        const image: Image = .{ .width = size[0], .height = size[1], .values = values };
        defer image.deinit(testing.allocator);
        for (values) |*value| value.* = random.random().float(f32) * 255;

        const wanted = try exactly(testing.allocator, image);
        defer testing.allocator.free(wanted);

        try blur(testing.allocator, image);
        for (values, wanted) |value, exact| try testing.expectApproxEqAbs(exact, value, 1e-3);
    }
}

fn flat(gpa: Allocator, width: usize, height: usize, value: f32) Allocator.Error!Image {
    const values = try gpa.alloc(f32, width * height * 3);
    @memset(values, value);
    return .{ .width = width, .height = height, .values = values };
}

test "mending a hole follows the change along its edges, and leaves it alone when nothing changed" {
    const gpa = testing.allocator;
    const hole: Span = .{ .x = 8, .y = 6, .width = 10, .height = 5 };
    const corner: Span = .{ .x = 4, .y = 2, .width = 10, .height = 5 };
    const cases = [_]struct { at: [2]usize, hole: Span, now: f32, changed: bool, inside: f32 }{
        .{ .at = .{ 0, 0 }, .hole = hole, .now = 100, .changed = false, .inside = 50 },
        .{ .at = .{ 0, 0 }, .hole = hole, .now = 110, .changed = true, .inside = 60 + 50 * fade_rate * 10 / fade_level },
        .{ .at = .{ 4, 2 }, .hole = corner, .now = 130, .changed = true, .inside = 80 + 50 * fade_rate },
        .{ .at = .{ 4, 2 }, .hole = .{ .x = 0, .y = 0, .width = 40, .height = 30 }, .now = 130, .changed = false, .inside = 50 },
    };

    for (cases) |case| {
        const reference = try flat(gpa, 32, 24, 100);
        defer reference.deinit(gpa);
        for (0..case.hole.height) |row| {
            for (0..case.hole.width) |column| {
                const x = case.hole.x + column;
                const y = case.hole.y + row;
                if (x < 32 and y < 24) reference.values[(y * 32 + x) * 3 ..][0..3].* = @splat(50);
            }
        }
        const current = try flat(gpa, 20, 14, case.now);
        defer current.deinit(gpa);

        try testing.expectEqual(case.changed, try mend(gpa, reference, current, case.at, case.hole, .known));

        const middle = ((case.hole.y + 2) * 32 + case.hole.x + 3) * 3;
        try testing.expectApproxEqAbs(case.inside, reference.values[middle], 1e-3);
        const outside = ((case.at[1] + 13) * 32 + case.at[0] + 19) * 3;
        if (case.hole.width < 32) try testing.expectApproxEqAbs(case.now, reference.values[outside], 1e-3);
    }
}

test "an unknown hole is filled from its edges, nearer edges weighing more" {
    const gpa = testing.allocator;
    const reference = try flat(gpa, 24, 1, 0);
    defer reference.deinit(gpa);
    const current = try flat(gpa, 24, 1, 0);
    defer current.deinit(gpa);
    for (12..24) |x| current.values[x * 3 ..][0..3].* = @splat(200);

    _ = try mend(gpa, reference, current, .{ 0, 0 }, .{ .x = 2, .y = 0, .width = 20, .height = 1 }, .unknown);

    const red = struct {
        fn at(image: Image, x: usize) f32 {
            return image.values[x * 3];
        }
    }.at;
    try testing.expect(red(reference, 3) < 20);
    try testing.expect(red(reference, 20) > 180);
    for (3..21) |x| try testing.expect(red(reference, x) <= red(reference, x + 1));
}

test "a shrink around a hole reads every block but those in it" {
    var pixels: [12 * 8]u32 = undefined;
    for (&pixels, 0..) |*value, at| value.* = @intCast(at * 0x010203);
    const frame: Frame = .{ .pixels = std.mem.sliceAsBytes(&pixels), .width = 12, .height = 8, .stride = 48 };

    const whole = try shrink(testing.allocator, frame, 2);
    defer whole.deinit(testing.allocator);
    const hole: Span = .{ .x = 1, .y = 1, .width = 3, .height = 2 };
    const around = try shrinkAround(testing.allocator, frame, 2, hole);
    defer around.deinit(testing.allocator);

    for (0..whole.height) |y| {
        for (0..whole.width) |x| {
            const at = (y * whole.width + x) * 3;
            const wanted = if (hole.holds(x, y)) @as([3]f32, @splat(0)) else whole.values[at..][0..3].*;
            try testing.expectEqualSlices(f32, &wanted, around.values[at..][0..3]);
        }
    }
}
