const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

// The loops over every pixel keep their checks only in debug builds: in a
// safe release build the checks cost more than the work they guard.
const checked = builtin.mode == .debug;

/// The blur is `passes` box filters `box_width` wide, run across and then
/// down, which comes close to a gaussian.
pub const box_width = 13;
pub const passes = 3;

const reach = box_width / 2;

const Rgb = @Vector(3, f32);

/// Captured pixels as the compositor laid them out: 32 bits each, with the
/// output's transform still to be undone.
pub const Frame = struct {
    pixels: []const u8,
    width: usize,
    height: usize,
    stride: usize,
    /// Red sits in the low byte instead of the third.
    swapped: bool = false,
    /// Rows run bottom to top.
    inverted: bool = false,
    /// Quarter turns of the output, as `wl_output.transform` gives them.
    quarters: u2 = 0,
    /// The output is mirrored, as the flipped transforms are.
    flipped: bool = false,
};

/// An upright image as RGB triples of floats, row by row.
pub const Image = struct {
    width: usize,
    height: usize,
    values: []f32,

    pub fn deinit(self: Image, gpa: Allocator) void {
        gpa.free(self.values);
    }

    /// All of the image.
    pub fn span(self: Image) Span {
        return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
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

    /// The pixels, from the first to past the last, of blocks `from` up to `to`.
    fn cover(self: Axis, from: usize, to: usize) [2]usize {
        return if (self.descending)
            .{ self.length - to * self.run, self.length - from * self.run }
        else
            .{ from * self.run, to * self.run };
    }
};

/// Turns `frame` upright and averages each block of `factor` by `factor` pixels into one.
pub fn shrink(gpa: Allocator, frame: Frame, factor: usize) Allocator.Error!Image {
    return shrinkAround(gpa, frame, factor, null);
}

/// Like shrink, but leaves the blocks in `skip` zero without reading them.
///
/// Each row of blocks is summed in two steps: the pixels of each column over
/// the block's rows, a pass that runs along the frame's lines, then those
/// column sums across each block. The sums are whole numbers, so the averages
/// come out as when every pixel is added to its block one by one.
pub fn shrinkAround(gpa: Allocator, frame: Frame, factor: usize, skip: ?Span) Allocator.Error!Image {
    @setRuntimeSafety(checked);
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
    errdefer gpa.free(values);
    @memset(values, 0);

    // One channel after another, each column's sum over the rows of a block.
    const sums = try gpa.alloc(u32, frame.width * 3);
    defer gpa.free(sums);
    const sum: ColumnSums = .{
        .high = sums[0..frame.width],
        .green = sums[frame.width..][0..frame.width],
        .low = sums[2 * frame.width ..][0..frame.width],
    };
    // Red is the third byte of a pixel, or the first in a swapped frame.
    const reds = if (frame.swapped) sum.low else sum.high;
    const blues = if (frame.swapped) sum.high else sum.low;

    const column_step = if (turned) across * 3 else 3;
    const row_step = if (turned) 3 else across * 3;
    // The pixel columns of every block, which lie side by side.
    const used = columns.cover(0, columns.blocks);

    for (0..rows.blocks) |block_row| {
        const hole = holeOf(skip, turned, block_row, columns.blocks);
        const hidden = if (hole[0] < hole[1]) columns.cover(hole[0], hole[1]) else [2]usize{ used[1], used[1] };
        const parts = [2][2]usize{ .{ used[0], hidden[0] }, .{ hidden[1], used[1] } };

        const top = rows.start(block_row);
        var summed: usize = 0;
        while (summed < rows.run) {
            const count = @min(rows.run - summed, rows_per_sum);
            for (top + summed..top + summed + count, 0..) |at, nth| {
                const line: []align(1) const u32 = std.mem.bytesAsSlice(
                    u32,
                    frame.pixels[at * frame.stride ..][0 .. frame.width * 4],
                );
                for (parts) |part| {
                    if (nth == 0) sum.set(line, part) else sum.add(line, part);
                }
            }
            summed += count;

            // The blocks lie side by side from the first used column, the
            // last of them first when the columns run backwards.
            const skipped = if (columns.descending)
                [2]usize{ columns.blocks - hole[1], columns.blocks - hole[0] }
            else
                hole;
            for ([_][2]usize{ .{ 0, skipped[0] }, .{ skipped[1], columns.blocks } }) |nths| {
                for (nths[0]..nths[1]) |nth| {
                    const block_column = if (columns.descending) columns.blocks - 1 - nth else nth;
                    const first = used[0] + nth * columns.run;
                    var red: u64 = 0;
                    var green: u64 = 0;
                    var blue: u64 = 0;
                    for (first..first + columns.run) |column| {
                        red += reds[column];
                        green += sum.green[column];
                        blue += blues[column];
                    }

                    const target = values[block_row * row_step + block_column * column_step ..][0..3];
                    target[0] += @floatFromInt(red);
                    target[1] += @floatFromInt(green);
                    target[2] += @floatFromInt(blue);
                }
            }
        }
    }

    divide(values, @floatFromInt(columns.run * rows.run));
    return .{ .width = across, .height = down, .values = values };
}

/// Rows added into the column sums at a time: at 255 a row they cannot overflow.
const rows_per_sum = std.math.maxInt(u32) / 255;

/// The sums of each column of pixels over rows, a channel at a time: `high`
/// for the third byte of each pixel, `low` for the first.
const ColumnSums = struct {
    high: []u32,
    green: []u32,
    low: []u32,

    const lanes = std.simd.suggestVectorLength(u32) orelse 4;
    const Lane = @Vector(lanes, u32);

    /// Starts the sums of the columns within `part` at `line`.
    fn set(self: ColumnSums, line: []align(1) const u32, part: [2]usize) void {
        self.sum(line, part, false);
    }

    /// Adds `line` to the sums of the columns within `part`.
    fn add(self: ColumnSums, line: []align(1) const u32, part: [2]usize) void {
        self.sum(line, part, true);
    }

    inline fn sum(self: ColumnSums, line: []align(1) const u32, part: [2]usize, comptime adding: bool) void {
        @setRuntimeSafety(checked);
        const from, const to = part;
        const byte: Lane = @splat(0xff);

        var at = from;
        while (at + lanes <= to) : (at += lanes) {
            const value: Lane = line[at..][0..lanes].*;
            const high = (value >> @splat(16)) & byte;
            const green = (value >> @splat(8)) & byte;
            const low = value & byte;
            const highs = self.high[at..][0..lanes];
            const greens = self.green[at..][0..lanes];
            const lows = self.low[at..][0..lanes];
            if (adding) {
                highs.* = @as(Lane, highs.*) + high;
                greens.* = @as(Lane, greens.*) + green;
                lows.* = @as(Lane, lows.*) + low;
            } else {
                highs.* = high;
                greens.* = green;
                lows.* = low;
            }
        }
        for (line[at..to], self.high[at..to], self.green[at..to], self.low[at..to]) |value, *high, *green, *low| {
            if (adding) {
                high.* += (value >> 16) & 0xff;
                green.* += (value >> 8) & 0xff;
                low.* += value & 0xff;
            } else {
                high.* = (value >> 16) & 0xff;
                green.* = (value >> 8) & 0xff;
                low.* = value & 0xff;
            }
        }
    }
};

/// The block columns, from the first to past the last, that `skip` holds in
/// `block_row`; empty when it holds none there.
fn holeOf(skip: ?Span, turned: bool, block_row: usize, blocks: usize) [2]usize {
    const hole = skip orelse return .{ 0, 0 };
    // On a turned output a frame's rows run across the image and its columns down.
    const row_from, const row_span, const column_from, const column_span = if (turned)
        .{ hole.x, hole.width, hole.y, hole.height }
    else
        .{ hole.y, hole.height, hole.x, hole.width };
    if (block_row < row_from or block_row >= row_from + row_span) return .{ 0, 0 };
    const from = @min(column_from, blocks);
    return .{ from, @max(@min(column_from + column_span, blocks), from) };
}

/// Blurs `image` in place; at its edges the edge pixels repeat.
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

/// Blurs again the part of `image` that a change within `changed` reaches,
/// into `out`, which holds all of `image` blurred and packed, and returns that
/// part. What lies farther away cannot have changed, so it is left alone.
pub fn blurArea(gpa: Allocator, image: Image, changed: Span, out: []u8) Allocator.Error!Span {
    const whole = image.span();
    const reached = changed.grown(spread).within(whole);
    // A pixel at the edge of `reached` reads up to `spread` beyond it, where
    // the blur of the cropped part matches the whole one; at the image's own
    // edges both repeat the edge.
    if (reached.width == 0 or reached.height == 0) return reached;
    const read = reached.grown(spread).within(whole);

    const part = try crop(gpa, image, read);
    defer part.deinit(gpa);
    try blur(gpa, part);
    packInto(part, .{ reached.x - read.x, reached.y - read.y }, reached, out, image.width);
    return reached;
}

/// Packs the part of `image` that starts at `from` into `out`, an image
/// `out_width` wide, at `into`.
fn packInto(image: Image, from: [2]usize, into: Span, out: []u8, out_width: usize) void {
    @setRuntimeSafety(checked);
    for (0..into.height) |row| {
        const source = image.values[((from[1] + row) * image.width + from[0]) * 3 ..][0 .. into.width * 3];
        const target = out[((into.y + row) * out_width + into.x) * 3 ..][0 .. into.width * 3];
        toBytes(source, target);
    }
}

fn toByte(value: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(value), 0, 255));
}

/// `toByte` of each of `values`, several at a time. Clamped first, a value
/// rounds as its whole part, plus one when the rest is a half or more.
fn toBytes(values: []const f32, out: []u8) void {
    @setRuntimeSafety(checked);
    const lowest: Floats = @splat(0);
    const highest: Floats = @splat(255);
    const half: Floats = @splat(0.5);
    var at: usize = 0;
    while (at + float_lanes <= values.len) : (at += float_lanes) {
        const value: Floats = values[at..][0..float_lanes].*;
        const clamped = @max(lowest, @min(value, highest));
        const whole: @Vector(float_lanes, i32) = @intFromFloat(clamped);
        const rest = clamped - @as(Floats, @floatFromInt(whole));
        const up: @Vector(float_lanes, i32) = @intFromBool(rest >= half);
        const bytes: @Vector(float_lanes, u8) = @intCast(whole + up);
        out[at..][0..float_lanes].* = bytes;
    }
    for (values[at..], out[at..]) |value, *byte| byte.* = toByte(value);
}

fn horizontal(line: []f32, padded: []f32) void {
    @setRuntimeSafety(checked);
    const last = line.len / 3 - 1;
    // The line, with its first pixel repeated before it and its last after.
    for (0..reach) |at| padded[at * 3 ..][0..3].* = line[0..3].*;
    @memcpy(padded[reach * 3 ..][0..line.len], line);
    for (reach + last + 1..padded.len / 3) |at| padded[at * 3 ..][0..3].* = line[last * 3 ..][0..3].*;

    // Each channel keeps a running sum of its own, as a vector of three would;
    // the sums become averages afterwards, several at a time.
    var red: f32 = 0;
    var green: f32 = 0;
    var blue: f32 = 0;
    for (0..box_width) |at| {
        red += padded[at * 3];
        green += padded[at * 3 + 1];
        blue += padded[at * 3 + 2];
    }

    for (0..last + 1) |at| {
        line[at * 3 ..][0..3].* = .{ red, green, blue };
        const entering = padded[(at + box_width) * 3 ..][0..3];
        const leaving = padded[at * 3 ..][0..3];
        red += entering[0] - leaving[0];
        green += entering[1] - leaving[1];
        blue += entering[2] - leaving[2];
    }
    toAverages(line);
}

const float_lanes = std.simd.suggestVectorLength(f32) orelse 4;
const Floats = @Vector(float_lanes, f32);
const widths: Floats = @splat(box_width);

/// Turns each sum in `sums` into the average over the box.
fn toAverages(sums: []f32) void {
    divide(sums, box_width);
}

/// Divides each of `values` by `divisor`, several at a time.
fn divide(values: []f32, divisor: f32) void {
    @setRuntimeSafety(checked);
    const divisors: Floats = @splat(divisor);
    var at: usize = 0;
    while (at + float_lanes <= values.len) : (at += float_lanes) {
        const chunk = values[at..][0..float_lanes];
        chunk.* = @as(Floats, chunk.*) / divisors;
    }
    for (values[at..]) |*value| value.* /= divisor;
}

fn pixel(values: []const f32, at: usize) Rgb {
    return values[at * 3 ..][0..3].*;
}

fn vertical(source: []const f32, target: []f32, running: []f32, row_len: usize, height: usize) void {
    @setRuntimeSafety(checked);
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

        var at: usize = 0;
        while (at + float_lanes <= row_len) : (at += float_lanes) {
            const sum = running[at..][0..float_lanes];
            out[at..][0..float_lanes].* = @as(Floats, sum.*) / widths;
            sum.* = @as(Floats, sum.*) + (@as(Floats, entering[at..][0..float_lanes].*) - @as(Floats, leaving[at..][0..float_lanes].*));
        }
        for (out[at..], running[at..], entering[at..], leaving[at..]) |*value, *sum, in, gone| {
            value.* = sum.* / box_width;
            sum.* += in - gone;
        }
    }
}

/// Packs all of `image` into `out` as 8-bit RGB.
pub fn pack(image: Image, out: []u8) void {
    toBytes(image.values, out);
}

/// How far, in blocks, a change reaches through the blur.
pub const spread = passes * reach;

/// A rectangle of blocks of a shrunk image.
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

    pub fn holds(self: Span, x: usize, y: usize) bool {
        return x >= self.x and x < self.x + self.width and y >= self.y and y < self.y + self.height;
    }

    fn grown(self: Span, by: usize) Span {
        const x = self.x -| by;
        const y = self.y -| by;
        return .{ .x = x, .y = y, .width = self.x + self.width + by - x, .height = self.y + self.height + by - y };
    }

    /// The smallest span holding both; an empty one adds nothing.
    pub fn unite(self: Span, other: Span) Span {
        if (other.width == 0 or other.height == 0) return self;
        if (self.width == 0 or self.height == 0) return other;
        const x = @min(self.x, other.x);
        const y = @min(self.y, other.y);
        return .{
            .x = x,
            .y = y,
            .width = @max(self.x + self.width, other.x + other.width) - x,
            .height = @max(self.y + self.height, other.y + other.height) - y,
        };
    }
};

/// A copy of the part of `image` within `area`.
pub fn crop(gpa: Allocator, image: Image, wanted: Span) Allocator.Error!Image {
    @setRuntimeSafety(checked);
    const area = wanted.clipped(image.width, image.height);
    const values = try gpa.alloc(f32, area.width * area.height * 3);
    for (0..area.height) |row| {
        const from = image.values[((area.y + row) * image.width + area.x) * 3 ..][0 .. area.width * 3];
        @memcpy(values[row * area.width * 3 ..][0 .. area.width * 3], from);
    }
    return .{ .width = area.width, .height = area.height, .values = values };
}

/// Whether the reference already held what lies in a hole, so that only the
/// change along its edges is followed, or not, so that it is filled from them.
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
/// Returns the part of `reference` that changed, if any did.
pub fn mend(gpa: Allocator, reference: Image, current: Image, at: [2]usize, hole: Span, kind: Hole) Allocator.Error!?Span {
    @setRuntimeSafety(checked);
    const seen = (Span{ .x = at[0], .y = at[1], .width = current.width, .height = current.height })
        .clipped(reference.width, reference.height);
    const inner = hole.within(seen);
    var changed: Span = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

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

        if (fill(reference, inner, &edges, kind)) changed = inner;
    }

    var low: [2]usize = .{ std.math.maxInt(usize), std.math.maxInt(usize) };
    var high: [2]usize = .{ 0, 0 };
    for (0..seen.height) |row| {
        const y = seen.y + row;
        // The columns of the hole are passed over, not looked at one by one.
        const hidden: [2]usize = if (inner.width > 0 and y >= inner.y and y < inner.y + inner.height)
            .{ inner.x - seen.x, inner.x + inner.width - seen.x }
        else
            .{ seen.width, seen.width };
        for ([_][2]usize{ .{ 0, hidden[0] }, .{ hidden[1], seen.width } }) |part| {
            for (part[0]..part[1]) |column| {
                const x = seen.x + column;
                const target = reference.values[(y * reference.width + x) * 3 ..][0..3];
                const source = current.values[(row * current.width + column) * 3 ..][0..3];
                const old: Rgb = target.*;
                const new: Rgb = source.*;
                if (@reduce(.Max, @abs(new - old)) > 0.01) {
                    low = .{ @min(low[0], x), @min(low[1], y) };
                    high = .{ @max(high[0], x), @max(high[1], y) };
                }
                target.* = new;
            }
        }
    }
    if (low[0] <= high[0]) changed = changed.unite(.{
        .x = low[0],
        .y = low[1],
        .width = high[0] + 1 - low[0],
        .height = high[1] + 1 - low[1],
    });
    return if (changed.width > 0 and changed.height > 0) changed else null;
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
    @setRuntimeSafety(checked);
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

/// Whether anything in `inner` changed.
fn fill(reference: Image, inner: Span, edges: *const [4]Edge, kind: Hole) bool {
    @setRuntimeSafety(checked);
    var change: f32 = 0;
    var counted: usize = 0;
    for (edges) |edge| {
        if (!edge.present) continue;
        for (edge.shift) |value| change += @abs(value);
        counted += edge.shift.len;
    }
    if (counted == 0) return false;
    // With nothing changed along the edges, a known hole would stay as it is.
    if (kind == .known and change == 0) return false;

    const fade: f32 = switch (kind) {
        .known => fade_rate * @min(change / @as(f32, @floatFromInt(counted)) / fade_level, 1),
        .unknown => 1,
    };

    var moved_any = false;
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
            const old: Rgb = target.*;
            const moved = old + shift * scale;
            const new = moved + (level * scale - moved) * @as(Rgb, @splat(fade));
            if (@reduce(.Max, @abs(new - old)) > 0.01) moved_any = true;
            target.* = new;
        }
    }
    return moved_any;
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

        try testing.expectEqual(case.changed, try mend(gpa, reference, current, case.at, case.hole, .known) != null);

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

/// Each block's average, its pixels added one by one, as the shrink defines it.
fn shrunkOneByOne(gpa: Allocator, frame: Frame, factor: usize, skip: ?Span) Allocator.Error![]f32 {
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
    const values = try gpa.alloc(f32, rows.blocks * columns.blocks * 3);
    @memset(values, 0);
    for (0..rows.blocks) |block_row| {
        for (0..columns.blocks) |block_column| {
            const x = if (turned) block_row else block_column;
            const y = if (turned) block_column else block_row;
            if (skip) |hole| if (hole.holds(x, y)) continue;
            const target = values[(y * across + x) * 3 ..][0..3];
            for (0..rows.run) |row| {
                for (0..columns.run) |column| {
                    const at = (rows.start(block_row) + row) * frame.stride + (columns.start(block_column) + column) * 4;
                    const value = std.mem.readInt(u32, frame.pixels[at..][0..4], .little);
                    const red: u5 = if (frame.swapped) 0 else 16;
                    target[0] += @floatFromInt((value >> red) & 0xff);
                    target[1] += @floatFromInt((value >> 8) & 0xff);
                    target[2] += @floatFromInt((value >> (16 - red)) & 0xff);
                }
            }
        }
    }
    const count: f32 = @floatFromInt(columns.run * rows.run);
    for (values) |*value| value.* /= count;
    return values;
}

test "a shrink gives each block what adding its pixels one by one gives, however the frame lies" {
    const gpa = testing.allocator;
    var random: std.Random.DefaultPrng = .init(0x5124);
    for (0..400) |round| {
        const width = 1 + random.random().uintLessThan(usize, 40);
        const height = 1 + random.random().uintLessThan(usize, 30);
        const stride = (width + random.random().uintLessThan(usize, 3)) * 4;
        const pixels = try gpa.alloc(u8, stride * height);
        defer gpa.free(pixels);
        random.random().bytes(pixels);

        const frame: Frame = .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = stride,
            .swapped = random.random().boolean(),
            .inverted = random.random().boolean(),
            .quarters = @intCast(round % 4),
            .flipped = random.random().boolean(),
        };
        const factor = random.random().uintLessThan(usize, 7);
        const skip: ?Span = if (round % 3 == 0) null else .{
            .x = random.random().uintLessThan(usize, 12),
            .y = random.random().uintLessThan(usize, 12),
            .width = random.random().uintLessThan(usize, 12),
            .height = random.random().uintLessThan(usize, 12),
        };

        const wanted = try shrunkOneByOne(gpa, frame, factor, skip);
        defer gpa.free(wanted);
        const image = try shrinkAround(gpa, frame, factor, skip);
        defer image.deinit(gpa);
        try testing.expectEqual(wanted.len, image.values.len);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(wanted), std.mem.sliceAsBytes(image.values));
    }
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

test "mending reports the part that changed, holding the hole when it was filled" {
    const gpa = testing.allocator;
    const reference = try flat(gpa, 32, 24, 100);
    defer reference.deinit(gpa);
    const current = try flat(gpa, 20, 14, 100);
    defer current.deinit(gpa);
    const none: Span = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    try testing.expectEqual(null, try mend(gpa, reference, current, .{ 4, 2 }, none, .known));

    current.values[(3 * 20 + 5) * 3 + 1] = 140;
    current.values[(9 * 20 + 2) * 3] = 10;
    try testing.expectEqual(Span{ .x = 6, .y = 5, .width = 4, .height = 7 }, (try mend(gpa, reference, current, .{ 4, 2 }, none, .known)).?);

    // The edges around the hole changed, so the hole was filled too.
    const hole: Span = .{ .x = 10, .y = 6, .width = 6, .height = 4 };
    const brighter = try flat(gpa, 20, 14, 160);
    defer brighter.deinit(gpa);
    const found = (try mend(gpa, reference, brighter, .{ 4, 2 }, hole, .known)).?;
    try testing.expectEqual(Span{ .x = 4, .y = 2, .width = 20, .height = 14 }, found);
}

test "blurring again only where a change reaches gives what blurring everything gives" {
    const gpa = testing.allocator;
    var random: std.Random.DefaultPrng = .init(0x7a11);
    const width = 96;
    const height = 64;

    const image = try flat(gpa, width, height, 0);
    defer image.deinit(gpa);
    for (image.values) |*value| value.* = random.random().float(f32) * 255;

    var kept: [width * height * 3]u8 = undefined;
    {
        const copy = try crop(gpa, image, .{ .x = 0, .y = 0, .width = width, .height = height });
        defer copy.deinit(gpa);
        try blur(gpa, copy);
        pack(copy, &kept);
    }

    const changes = [_]Span{
        .{ .x = 40, .y = 30, .width = 5, .height = 3 },
        .{ .x = 0, .y = 0, .width = 7, .height = 50 },
        .{ .x = 80, .y = 55, .width = 16, .height = 9 },
    };
    for (changes) |changed| {
        for (0..changed.height) |row| {
            for (0..changed.width) |column| {
                const at = ((changed.y + row) * width + changed.x + column) * 3;
                image.values[at..][0..3].* = .{ 255, 0, random.random().float(f32) * 255 };
            }
        }
        const reached = try blurArea(gpa, image, changed, &kept);
        try testing.expect(reached.width <= changed.width + 2 * spread);

        const copy = try crop(gpa, image, .{ .x = 0, .y = 0, .width = width, .height = height });
        defer copy.deinit(gpa);
        try blur(gpa, copy);
        var whole: [width * height * 3]u8 = undefined;
        pack(copy, &whole);
        for (kept, whole) |part, all| try testing.expect(@abs(@as(i16, part) - all) <= 1);
    }
}
