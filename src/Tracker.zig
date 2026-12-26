//! Follows a window of this process on sway and keeps a blurred copy of the
//! screen behind it. Lives on a worker thread: only one step runs at a time.
//!
//! A capture of the whole output is taken once, while the window is still
//! invisible. After that only a narrow band around the window is captured
//! again, and the part the window hides is guessed from the change along its
//! edges, so the window never sees itself in its own background.
//!
//! The whole output is blurred, not only what lies behind the window, so a
//! window that is dragged is followed by moving the blur, without a capture:
//! each step that finds the window moved hands back only where it is now.
//! Once it stops, the band around it and the spot it left are captured again.

const std = @import("std");
const blur = @import("blur.zig");
const box = @import("box.zig");
const capture = @import("capture.zig");
const sway = @import("sway.zig");
const wl = @import("wayland/c.zig");

const Tracker = @This();

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.swayblur);

pub const shrink_factor = 4;
// The panel sits 28px or more inside the window, so a narrow live band covers most of the blur's reach.
const capture_margin = 8;
const settle_captures = 3;
// A still window's band is captured at most this often, however often the window is looked for.
const capture_ms = 100;
const idle_capture_ms = 1200;
// A dragged window can sit still between two looks; it has stopped once it sits this long.
const settle_ms = 50;
const appear_tries = 100;
const appear_interval_ms = 10;
const leave_tries = 30;
// Sway draws a closed window until its transaction applies, which it forces after 200ms.
const redraw_wait_ms = 250;
const redraw_level = 8;

/// A blurred patch of the screen, packed as 8-bit RGB, `width * height * 3`
/// bytes, to be stretched over `area`: the whole output the window is on, in
/// sway's layout coordinates, the same as `window`.
pub const Blurred = struct {
    area: box.Box,
    /// Where the window was when the patch was blurred.
    window: box.Box,
    width: usize,
    height: usize,
    bytes: []u8,
    /// Taken while the window was still invisible.
    fresh: bool,
};

pub const Outcome = union(enum) {
    failed: struct { starting: bool },
    unchanged,
    /// The window is moving, or changing size, over the same output, and is
    /// at this rectangle in sway's layout coordinates; the last blur still
    /// holds. It is handed back until the window has stopped.
    moved: box.Box,
    blurred: Blurred,

    pub fn deinit(self: Outcome, gpa: Allocator) void {
        switch (self) {
            .blurred => |found| gpa.free(found.bytes),
            else => {},
        }
    }
};

const Named = struct {
    buffer: [64]u8 = undefined,
    len: usize = 0,
    rect: box.Box,

    fn of(text: []const u8, rect: box.Box) Named {
        var made: Named = .{ .rect = rect };
        made.len = @min(text.len, made.buffer.len);
        @memcpy(made.buffer[0..made.len], text[0..made.len]);
        return made;
    }

    fn name(self: *const Named) []const u8 {
        return self.buffer[0..self.len];
    }
};

const Screen = struct {
    named: Named,
    output: *wl.Output,
    transform: wl.Transform,
    factor: usize,
    block: [2]f64,
};

const Spot = struct { window: box.Box, output: Named, covered: bool = false };

const Located = union(enum) { unreadable, missing, found: Spot };

const Tree = struct { root: std.json.Value, windows: []const sway.Window };

gpa: Allocator,
io: std.Io,
socket: []const u8,
identity: sway.Identity,
restart: std.atomic.Value(bool) = .init(true),
display: ?*wl.Display = null,
shot: ?*capture.Capture = null,
screen: ?Screen = null,
reference: ?blur.Image = null,
/// Where the window was at the last capture: the part of `reference` it hid.
window: box.Box = nowhere,
/// Where the window was at the last step.
seen: box.Box = nowhere,
moved_at: i64 = 0,
captured_at: i64 = 0,
still: u8 = 0,

const nowhere: box.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

/// `socket` is sway's IPC socket, `$SWAYSOCK`, and must outlive the tracker.
pub fn create(gpa: Allocator, io: std.Io, socket: []const u8, identity: sway.Identity) ?*Tracker {
    const self = gpa.create(Tracker) catch return null;
    self.* = .{ .gpa = gpa, .io = io, .socket = socket, .identity = identity };
    return self;
}

pub fn destroy(self: *Tracker) void {
    self.forget();
    if (self.shot) |found| found.close();
    if (self.display) |found| wl.wl_display_disconnect(found);
    self.gpa.destroy(self);
}

/// Takes the next look at the screen. Set `restart` before the window is
/// shown, so the first step captures the screen while the window is invisible.
pub fn step(self: *Tracker) Outcome {
    if (self.restart.swap(false, .acq_rel)) return self.start();
    const spot = switch (self.locate()) {
        .unreadable, .missing => return .{ .failed = .{ .starting = false } },
        .found => |found| found,
    };

    // A capture now would catch the window halfway, and the blur already reaches where it went.
    const time = self.now();
    if (self.follows(spot)) {
        self.seen = spot.window;
        self.moved_at = time;
        self.still = 0;
        return .{ .moved = spot.window };
    }
    const settled = std.meta.eql(spot.window, self.window);
    if (!settled and self.over(spot) and time - self.moved_at < settle_ms) return .{ .moved = spot.window };

    // A still screen is captured less often; a window that stopped is captured at once.
    if (settled) {
        const wait: i64 = if (self.still >= settle_captures) idle_capture_ms else capture_ms;
        if (time - self.captured_at < wait) return .unchanged;
    }

    const outcome = self.track(spot, false);
    self.still = if (outcome == .unchanged) self.still +| 1 else 0;
    return outcome;
}

/// Whether the window moved since the last step without leaving its output.
fn follows(self: *const Tracker, spot: Spot) bool {
    return !std.meta.eql(spot.window, self.seen) and self.over(spot);
}

/// Whether the window is over the output that was blurred.
fn over(self: *const Tracker, spot: Spot) bool {
    const screen = self.screen orelse return false;
    return std.mem.eql(u8, screen.named.name(), spot.output.name());
}

fn now(self: *const Tracker) i64 {
    return std.Io.Clock.awake.now(self.io).toMilliseconds();
}

fn forget(self: *Tracker) void {
    if (self.reference) |found| found.deinit(self.gpa);
    self.reference = null;
    self.screen = null;
    self.window = nowhere;
}

// Runs while the panel is still invisible, so this capture is the only clean one.
fn start(self: *Tracker) Outcome {
    const failed: Outcome = .{ .failed = .{ .starting = true } };
    self.forget();

    const output = self.focused() orelse return failed;
    // A deck this one replaces would darken the capture, so its part is taken again once it is gone.
    const replaced = self.closing(output.rect);
    if (!self.adopt(output)) return failed;

    var waited: usize = 0;
    for (0..appear_tries) |_| {
        switch (self.locate()) {
            .unreadable => return failed,
            .found => |spot| if (!spot.covered or waited == leave_tries) {
                if (replaced) |rect| if (!spot.covered) self.awaitRedraw(rect);
                return self.track(spot, true);
            } else {
                waited += 1;
            },
            .missing => {},
        }
        self.io.sleep(.fromMilliseconds(appear_interval_ms), .awake) catch return failed;
    }
    log.warn(
        "sway shows no window of this process after {d}ms, so the window has no blurred background",
        .{appear_tries * appear_interval_ms},
    );
    return failed;
}

fn focused(self: *Tracker) ?Named {
    const reply = sway.request(self.gpa, self.io, self.socket, .get_outputs, "") catch |err| {
        log.warn("cannot ask sway for its outputs: {t}, so the window has no blurred background", .{err});
        return null;
    };
    defer self.gpa.free(reply);

    const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, reply, .{}) catch {
        log.warn("sway answered the output query with something other than JSON", .{});
        return null;
    };
    defer parsed.deinit();

    const found = sway.focusedOutput(parsed.value) orelse {
        log.warn("sway reports no focused output, so the window has no blurred background", .{});
        return null;
    };
    return .of(found.name, found.rect);
}

fn connect(self: *Tracker) ?*capture.Capture {
    if (self.shot) |found| return found;

    const display = wl.wl_display_connect(null) orelse {
        log.warn("cannot open a Wayland connection for the static blur", .{});
        return null;
    };
    const shot = capture.Capture.connect(self.gpa, self.io, display) orelse {
        wl.wl_display_disconnect(display);
        return null;
    };
    self.display = display;
    self.shot = shot;
    return shot;
}

fn adopt(self: *Tracker, named: Named) bool {
    const shot = self.connect() orelse return false;
    const output = shot.outputNamed(named.name()) orelse {
        log.warn("no Wayland output is named {s}, so the window has no blurred background", .{named.name()});
        return false;
    };

    const frame = shot.grab(output.output, false) orelse return false;
    defer frame.release();

    const across: usize = if (output.transform.turned()) frame.height else frame.width;
    const scale = @as(f64, @floatFromInt(across)) / @as(f64, @floatFromInt(@max(named.rect.width, 1)));
    const factor: usize = @intFromFloat(@max(1, @round(shrink_factor * scale)));

    const shrunk = shrinkFrame(self.gpa, frame, output.transform, factor, null) orelse return false;
    self.forget();
    self.reference = shrunk;
    self.screen = .{
        .named = named,
        .output = output.output,
        .transform = output.transform,
        .factor = factor,
        .block = .{
            @as(f64, @floatFromInt(named.rect.width)) / @as(f64, @floatFromInt(@max(shrunk.width, 1))),
            @as(f64, @floatFromInt(named.rect.height)) / @as(f64, @floatFromInt(@max(shrunk.height, 1))),
        },
    };
    return true;
}

fn readTree(self: *Tracker, arena: Allocator) ?Tree {
    const reply = sway.request(arena, self.io, self.socket, .get_tree, "") catch |err| {
        log.warn("cannot read the sway tree: {t}", .{err});
        return null;
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch {
        log.warn("sway answered the tree query with something other than JSON", .{});
        return null;
    };
    var found: std.ArrayList(sway.Window) = .empty;
    sway.collect(arena, root, self.identity.staying_mark, &found) catch return null;
    return .{ .root = root, .windows = found.items };
}

fn closing(self: *Tracker, rect: box.Box) ?box.Box {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    const tree = self.readTree(arena.allocator()) orelse return null;
    return sway.closingOver(tree.windows, std.c.getpid(), self.identity.app_id, rect);
}

fn locate(self: *Tracker) Located {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    const tree = self.readTree(arena.allocator()) orelse return .unreadable;
    const window = sway.rectOfPid(tree.windows, std.c.getpid()) orelse return .missing;
    const output = sway.outputAt(
        tree.root,
        window.x + @divTrunc(window.width, 2),
        window.y + @divTrunc(window.height, 2),
    ) orelse return .missing;
    return .{ .found = .{
        .window = window,
        .output = .of(output.name, output.rect),
        .covered = sway.closingOver(tree.windows, std.c.getpid(), self.identity.app_id, output.rect) != null,
    } };
}

fn awaitRedraw(self: *Tracker, rect: box.Box) void {
    const screen = self.screen orelse return;
    const reference = self.reference orelse return;
    const shot = self.shot orelse return;
    const span = blocksOf(screen, reference, rect, 0);
    if (span.width == 0 or span.height == 0) return;
    const area = logicalOf(screen, span);

    const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + redraw_wait_ms;
    while (std.Io.Clock.awake.now(self.io).toMilliseconds() < deadline) {
        const frame = shot.grabArea(screen.output, area) orelse return;
        const current = blk: {
            defer frame.release();
            break :blk shrinkFrame(self.gpa, frame, screen.transform, screen.factor, null) orelse return;
        };
        defer current.deinit(self.gpa);

        if (!differs(reference, current, span)) continue;
        const none: blur.Span = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        _ = blur.mend(self.gpa, reference, current, .{ span.x, span.y }, none, .known) catch {};
        return;
    }
}

fn track(self: *Tracker, spot: Spot, fresh: bool) Outcome {
    const failed: Outcome = .{ .failed = .{ .starting = fresh } };

    var hole_kind: blur.Hole = .known;
    const same = if (self.screen) |*screen| std.mem.eql(u8, screen.named.name(), spot.output.name()) else false;
    if (!same) {
        // The window already covers part of this output, so that part is guessed from around it.
        if (!self.adopt(spot.output)) return failed;
        hole_kind = .unknown;
    }
    const screen = self.screen.?;
    const reference = self.reference.?;

    // A window that moved left behind a spot whose blur was only guessed, which can be seen now.
    const hole = blocksOf(screen, reference, spot.window, 0);
    const span = blocksOf(screen, reference, spot.window.unite(self.window), capture_margin);
    if (span.width == 0 or span.height == 0) return failed;
    const area = logicalOf(screen, span);

    const shot = self.shot orelse return failed;
    const frame = shot.grabArea(screen.output, area) orelse return failed;
    const current = blk: {
        defer frame.release();
        const skip: blur.Span = .{ .x = hole.x -| span.x, .y = hole.y -| span.y, .width = hole.width, .height = hole.height };
        break :blk shrinkFrame(self.gpa, frame, screen.transform, screen.factor, skip) orelse return failed;
    };
    defer current.deinit(self.gpa);

    const changed = blur.mend(self.gpa, reference, current, .{ span.x, span.y }, hole, hole_kind) catch
        return failed;
    self.window = spot.window;
    self.seen = spot.window;
    self.captured_at = self.now();
    // The blur covers the whole output, so a window that only moved needs no new one.
    if (!changed and !fresh and hole_kind == .known) return .unchanged;

    return self.blurred(screen, spot.window, fresh) orelse failed;
}

fn blurred(self: *Tracker, screen: Screen, window: box.Box, fresh: bool) ?Outcome {
    const reference = self.reference.?;
    const whole: blur.Span = .{ .x = 0, .y = 0, .width = reference.width, .height = reference.height };
    const area = logicalOf(screen, whole);
    const patch = blur.crop(self.gpa, reference, whole) catch return null;
    defer patch.deinit(self.gpa);
    blur.blur(self.gpa, patch) catch return null;

    const bytes = self.gpa.alloc(u8, patch.values.len) catch return null;
    blur.pack(patch, bytes);
    return .{ .blurred = .{
        .area = .{
            .x = screen.named.rect.x + area.x,
            .y = screen.named.rect.y + area.y,
            .width = area.width,
            .height = area.height,
        },
        .window = window,
        .width = patch.width,
        .height = patch.height,
        .bytes = bytes,
        .fresh = fresh,
    } };
}

fn differs(reference: blur.Image, current: blur.Image, at: blur.Span) bool {
    const width = @min(current.width, at.width) * 3;
    for (0..@min(current.height, at.height)) |row| {
        const old = reference.values[((at.y + row) * reference.width + at.x) * 3 ..][0..width];
        const new = current.values[row * current.width * 3 ..][0..width];
        for (old, new) |before, after| if (@abs(after - before) > redraw_level) return true;
    }
    return false;
}

fn blocksOf(screen: Screen, reference: blur.Image, window: box.Box, margin: usize) blur.Span {
    const rect = screen.named.rect;
    const left = @as(f64, @floatFromInt(window.x - rect.x)) / screen.block[0];
    const top = @as(f64, @floatFromInt(window.y - rect.y)) / screen.block[1];
    const right = @as(f64, @floatFromInt(window.x + window.width - rect.x)) / screen.block[0];
    const bottom = @as(f64, @floatFromInt(window.y + window.height - rect.y)) / screen.block[1];

    const extra: f64 = @floatFromInt(margin);
    const x0 = clampBlock(@floor(left) - extra, reference.width);
    const y0 = clampBlock(@floor(top) - extra, reference.height);
    const x1 = clampBlock(@ceil(right) + extra, reference.width);
    const y1 = clampBlock(@ceil(bottom) + extra, reference.height);
    return .{ .x = x0, .y = y0, .width = x1 -| x0, .height = y1 -| y0 };
}

fn clampBlock(value: f64, limit: usize) usize {
    return @intFromFloat(std.math.clamp(value, 0, @as(f64, @floatFromInt(limit))));
}

fn logicalOf(screen: Screen, span: blur.Span) box.Box {
    const x: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(span.x)) * screen.block[0]));
    const y: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(span.y)) * screen.block[1]));
    const right: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(span.x + span.width)) * screen.block[0]));
    const bottom: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(span.y + span.height)) * screen.block[1]));
    return .{ .x = x, .y = y, .width = right - x, .height = bottom - y };
}

fn shrinkFrame(gpa: Allocator, frame: capture.Frame, transform: wl.Transform, factor: usize, skip: ?blur.Span) ?blur.Image {
    const input = frameOf(frame, transform) orelse {
        log.warn("this compositor uses a pixel format the static blur cannot read: 0x{x}", .{@backingInt(frame.format)});
        return null;
    };
    return blur.shrinkAround(gpa, input, factor, skip) catch {
        log.warn("out of memory while shrinking the screen", .{});
        return null;
    };
}

fn frameOf(frame: capture.Frame, transform: wl.Transform) ?blur.Frame {
    const layout = capture.layoutOf(frame.format) orelse return null;
    return .{
        .pixels = frame.pixels,
        .width = frame.width,
        .height = frame.height,
        .stride = frame.stride,
        .swapped = layout.swapped,
        .inverted = frame.inverted,
        .quarters = transform.quarters(),
        .flipped = transform.flipped_over(),
    };
}

const testing = std.testing;

test "the blur covers the whole output, so a window moved or grown over it stays covered" {
    const gpa = testing.allocator;
    const values = try gpa.alloc(f32, 400 * 225 * 3);
    @memset(values, 128);

    const tracker = Tracker.create(gpa, testing.io, "", .{ .app_id = "test" }).?;
    defer tracker.destroy();
    tracker.reference = .{ .width = 400, .height = 225, .values = values };
    const screen: Screen = .{
        .named = .of("DP-2", .{ .x = 1920, .y = 0, .width = 1600, .height = 900 }),
        .output = undefined,
        .transform = .normal,
        .factor = 4,
        .block = .{ 4, 4 },
    };
    const window: box.Box = .{ .x = 2320, .y = 200, .width = 720, .height = 80 };

    const outcome = tracker.blurred(screen, window, true).?;
    defer outcome.deinit(gpa);
    const found = outcome.blurred;
    try testing.expectEqual(screen.named.rect, found.area);
    try testing.expectEqual(window, found.window);
    try testing.expectEqual(400, found.width);
    try testing.expectEqual(225, found.height);
    try testing.expectEqual(400 * 225 * 3, found.bytes.len);
    try testing.expectEqual(128, found.bytes[found.bytes.len / 2]);
}

test "a move over the same output is followed without a capture, and one onto another is not" {
    const tracker = Tracker.create(testing.allocator, testing.io, "", .{ .app_id = "test" }).?;
    defer tracker.destroy();
    const window: box.Box = .{ .x = 100, .y = 100, .width = 400, .height = 300 };
    const output: Named = .of("DP-1", .{ .x = 0, .y = 0, .width = 1600, .height = 900 });

    try testing.expect(!tracker.follows(.{ .window = window, .output = output }));
    tracker.screen = .{ .named = output, .output = undefined, .transform = .normal, .factor = 4, .block = .{ 4, 4 } };
    tracker.seen = window;

    try testing.expect(!tracker.follows(.{ .window = window, .output = output }));
    var moved = window;
    moved.x += 3;
    try testing.expect(tracker.follows(.{ .window = moved, .output = output }));
    moved.height += 40;
    try testing.expect(tracker.follows(.{ .window = moved, .output = output }));
    try testing.expect(!tracker.follows(.{ .window = moved, .output = .of("HDMI-A-1", output.rect) }));
}

/// Turns a captured buffer upright the way a screenshot composes it with cairo:
/// about the center, flipped across, turned by quarters, inverted down, into
/// native 0x00RRGGBB.
fn upright(gpa: Allocator, frame: capture.Frame, transform: wl.Transform) ![]u32 {
    const turned = transform.turned();
    const across: usize = if (turned) frame.height else frame.width;
    const down: usize = if (turned) frame.width else frame.height;
    const out = try gpa.alloc(u32, across * down);
    const swapped = capture.layoutOf(frame.format).?.swapped;

    for (0..frame.height) |y| {
        const line: []align(1) const u32 = std.mem.bytesAsSlice(u32, frame.pixels[y * frame.stride ..][0 .. frame.width * 4]);
        for (0..frame.width) |x| {
            var px = 2 * @as(i64, @intCast(x)) + 1 - @as(i64, frame.width);
            var py = 2 * @as(i64, @intCast(y)) + 1 - @as(i64, frame.height);
            if (frame.inverted) py = -py;
            const rotated: [2]i64 = switch (transform.quarters()) {
                0 => .{ px, py },
                1 => .{ -py, px },
                2 => .{ -px, -py },
                3 => .{ py, -px },
            };
            px = if (transform.flipped_over()) -rotated[0] else rotated[0];
            py = rotated[1];
            const tx: usize = @intCast(@divExact(px + @as(i64, @intCast(across)) - 1, 2));
            const ty: usize = @intCast(@divExact(py + @as(i64, @intCast(down)) - 1, 2));

            const value = line[x];
            out[ty * across + tx] = if (swapped)
                (value & 0xff00) | ((value & 0xff) << 16) | ((value >> 16) & 0xff)
            else
                value & 0xffffff;
        }
    }
    return out;
}

test "the static blur shrinks a frame the way a screenshot composes it, in every orientation" {
    const gpa = testing.allocator;
    const page = comptime std.mem.Alignment.fromByteUnits(std.heap.page_size_min);
    var random: std.Random.DefaultPrng = .init(0x0b1e);

    const transforms = [_]wl.Transform{
        .normal,  .rotate_90,  .rotate_180,  .rotate_270,
        .flipped, .flipped_90, .flipped_180, .flipped_270,
    };
    const sizes = [_][2]u32{ .{ 23, 13 }, .{ 3, 2 } };

    for (sizes) |size| {
        const width = size[0];
        const height = size[1];
        const stride = width * 4 + 8;

        const pixels = try gpa.alignedAlloc(u8, page, stride * height);
        defer gpa.free(pixels);
        random.random().bytes(pixels);

        for (transforms) |transform| {
            for ([_]bool{ false, true }) |inverted| {
                for ([_]wl.Format{ .xrgb8888, .xbgr8888 }) |format| {
                    for ([_]usize{ 1, 4, 5 }) |factor| {
                        const frame: capture.Frame = .{
                            .format = format,
                            .width = width,
                            .height = height,
                            .stride = stride,
                            .inverted = inverted,
                            .pixels = pixels,
                        };

                        const direct = try blur.shrink(gpa, frameOf(frame, transform).?, factor);
                        defer direct.deinit(gpa);

                        const composed_pixels = try upright(gpa, frame, transform);
                        defer gpa.free(composed_pixels);
                        const across: usize = if (transform.turned()) height else width;
                        const composed = try blur.shrink(gpa, .{
                            .pixels = std.mem.sliceAsBytes(composed_pixels),
                            .width = across,
                            .height = composed_pixels.len / across,
                            .stride = across * 4,
                        }, factor);
                        defer composed.deinit(gpa);

                        try testing.expectEqual(composed.width, direct.width);
                        try testing.expectEqual(composed.height, direct.height);
                        try testing.expectEqualSlices(f32, composed.values, direct.values);
                    }
                }
            }
        }
    }
}
