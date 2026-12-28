//! Follows a window of this process on sway and keeps a blurred copy of the
//! screen behind it. Lives on a worker thread: only one step runs at a time.
//!
//! A capture of the whole output is taken once, while the window is still
//! invisible. After that only a narrow band around the window is captured
//! again, and the part the window hides is guessed from the change along its
//! edges, so the window never sees itself in its own background.
//!
//! Where the compositor can capture single windows, the part the window hides
//! is not guessed but put together: from the windows under it, each captured
//! by itself whenever it changes, and from the ground (the wallpaper and all
//! else that is no window), learned wherever it shows. A ground that changed
//! out of sight, such as a new wallpaper, can only be seen with the window
//! hidden, so the step asks for that.
//!
//! The whole output is blurred, not only what lies behind the window, so a
//! window that is dragged is followed by moving the blur, without a capture:
//! each step that finds the window moved hands back only where it is now.
//! Once it stops, the band around it and the spot it left are captured again.

const std = @import("std");
const blur = @import("blur.zig");
const box = @import("box.zig");
const capture = @import("capture.zig");
const scene = @import("scene.zig");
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
// A capture with the window hidden is asked for at most this often, and only
// a few times in a row: a ground that keeps changing, as a moving wallpaper
// does, is left alone until it has not changed for this long.
const recapture_least_ms = 3 * std.time.ms_per_s;
const recapture_streak_most = 3;
const recapture_calm_ms = 10 * std.time.ms_per_s;
// Sway tells of another workspace before it has drawn it.
const workspace_draw_ms = 40;
// Grounds kept, one per output: sway shows the same wallpaper under every
// workspace of an output, so one capture with the window hidden serves them all.
const grounds_kept = 4;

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
    /// The window is moving over the same output, and is at this rectangle in
    /// sway's layout coordinates; the last blur still holds. It is handed back
    /// until the window has stopped.
    moved: box.Box,
    blurred: Blurred,
    /// What lies behind the window changed where only a capture with the
    /// window hidden can see, as when the wallpaper changes: hide it, then
    /// set `restart` and step again.
    recapture,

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
    /// The registry's name for the output; it is looked up again for each
    /// capture, since an output unplugged is let go.
    global: u32,
    transform: wl.Transform,
    factor: usize,
    block: [2]f64,
};

const Spot = struct {
    window: box.Box,
    output: Named,
    covered: bool = false,
    workspace: Named = .{ .rect = nowhere },
    /// The other visible windows over the output, bottom first; they live until the next look.
    views: []const View = &.{},
    /// Tells the workspace and the windows under this one apart from others.
    scene: u64 = 0,
};

/// A visible window other than this one, as the tree last told.
const View = struct {
    rect: box.Box,
    content: box.Box,
    below: bool,
    identifier: [64]u8 = undefined,
    identifier_len: usize = 0,

    fn named(self: *const View) []const u8 {
        return self.identifier[0..self.identifier_len];
    }
};

/// Where a window's content was found in its capture, kept while neither changes size.
const Placed = struct {
    identifier: [64]u8 = undefined,
    identifier_len: usize = 0,
    frame: [2]usize,
    content: [2]i32,
    located: scene.Located,

    fn named(self: *const Placed) []const u8 {
        return self.identifier[0..self.identifier_len];
    }
};

/// The most windows whose placement is kept; the oldest is let go first.
const placed_kept = 32;

/// The ground of one output.
const Kept = struct {
    output: Named,
    ground: scene.Ground,
};

const Located = union(enum) { unreadable, missing, found: Spot };

/// A `get_tree` reply, with its windows parsed.
const Tree = struct { windows: []const sway.Window, reply: []const u8 };

gpa: Allocator,
io: std.Io,
link: sway.Link,
identity: sway.Identity,
restart: std.atomic.Value(bool) = .init(true),
display: ?*wl.Display = null,
shot: ?*capture.Capture = null,
screen: ?Screen = null,
reference: ?blur.Image = null,
/// `reference` blurred and packed, kept so that a change is blurred again only where it reaches.
kept: []u8 = &.{},
/// Where the window was at the last capture: the part of `reference` it hid.
window: box.Box = nowhere,
/// Where the window was at the last step.
seen: box.Box = nowhere,
moved_at: i64 = 0,
captured_at: i64 = 0,
still: u8 = 0,
/// The other windows, as the last look found them.
views: std.ArrayList(View) = .empty,
/// The workspace and windows under this one, at the last capture.
scene_seen: u64 = 0,
/// Grounds, the one used last at the end.
grounds: std.ArrayList(Kept) = .empty,
/// Where the content of windows under this one lies in their captures.
placements: std.ArrayList(Placed) = .empty,
/// The workspace at the last capture.
workspace_seen: Named = .{ .rect = nowhere },
/// The screen away from the window no longer shows what is there, as after a
/// new wallpaper, so the next capture takes all of it.
stale_far: bool = false,
recaptures: Recaptures = .{},
/// How many blocks of `unfillable_hole`, what the window hid, were still
/// unknown after a capture with the window hidden: another would not fill them.
unfillable: usize = 0,
unfillable_hole: blur.Span = no_blocks,

const nowhere: box.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
const no_blocks: blur.Span = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

/// `socket` is sway's IPC socket, `$SWAYSOCK`, and must outlive the tracker.
pub fn create(gpa: Allocator, io: std.Io, socket: []const u8, identity: sway.Identity) ?*Tracker {
    const self = gpa.create(Tracker) catch return null;
    self.* = .{ .gpa = gpa, .io = io, .link = .{ .path = socket }, .identity = identity };
    return self;
}

pub fn destroy(self: *Tracker) void {
    self.forget();
    for (self.grounds.items) |kept| kept.ground.deinit(self.gpa);
    self.grounds.deinit(self.gpa);
    self.placements.deinit(self.gpa);
    self.views.deinit(self.gpa);
    self.link.close(self.io);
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

    // A still screen is captured less often; a window that stopped, or another
    // workspace or windows under this one, are captured at once; a window under
    // this one that changed, soon.
    if (settled and spot.scene == self.scene_seen) {
        const behind = if (self.shot) |shot| blk: {
            shot.poll();
            break :blk shot.anyChanged();
        } else false;
        const wait: i64 = if (behind or self.still < settle_captures) capture_ms else idle_capture_ms;
        if (time - self.captured_at < wait) return .unchanged;
    }

    const outcome = self.track(spot, false);
    self.still = if (outcome == .unchanged) self.still +| 1 else 0;
    return outcome;
}

/// Whether the window moved since the last step without leaving its output.
/// One that only changed size stays put, so it is captured at once instead.
fn follows(self: *const Tracker, spot: Spot) bool {
    const moved = spot.window.x != self.seen.x or spot.window.y != self.seen.y;
    return moved and self.over(spot);
}

/// Whether the window is over the output that was blurred, laid out as it was.
fn over(self: *const Tracker, spot: Spot) bool {
    const screen = self.screen orelse return false;
    return std.mem.eql(u8, screen.named.name(), spot.output.name()) and
        std.meta.eql(screen.named.rect, spot.output.rect);
}

/// Whether the window is over the output that was blurred, and that output is
/// still the one captured: not plugged in again, turned, rescaled or resized.
fn holds(self: *Tracker, spot: Spot) bool {
    const screen = self.screen orelse return false;
    if (!self.over(spot)) return false;
    const shot = self.shot orelse return false;
    // Reads what the compositor told meanwhile, such as an output that went.
    shot.poll();
    return self.outputOf(screen) != null;
}

/// The screen's output as the compositor has it now; null once it went, came
/// back as another, or turned.
fn outputOf(self: *Tracker, screen: Screen) ?*wl.Output {
    const shot = self.shot orelse return null;
    const found = shot.outputNamed(screen.named.name()) orelse return null;
    if (found.global != screen.global or found.transform != screen.transform) return null;
    return found.output;
}

fn now(self: *const Tracker) i64 {
    return std.Io.Clock.awake.now(self.io).toMilliseconds();
}

fn forget(self: *Tracker) void {
    if (self.reference) |found| found.deinit(self.gpa);
    self.reference = null;
    self.gpa.free(self.kept);
    self.kept = &.{};
    self.screen = null;
    self.window = nowhere;
    self.unfillable = 0;
    self.unfillable_hole = no_blocks;
}

// Runs while the panel is still invisible, so this capture is the only clean one.
fn start(self: *Tracker) Outcome {
    const failed: Outcome = .{ .failed = .{ .starting = true } };
    self.forget();

    // The window's own output, where sway shows it already, as when it is
    // captured again; a window still to be shown opens on the focused one.
    const output = switch (self.inspect()) {
        .found => |spot| spot.output,
        .unreadable, .missing => self.focused() orelse return failed,
    };
    // A deck this one replaces would darken the capture, so its part is taken again once it is gone.
    const replaced = self.closing(output.rect);
    if (!self.adopt(output)) return failed;

    var waited: usize = 0;
    for (0..appear_tries) |_| {
        switch (self.inspect()) {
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
    const reply = self.link.request(self.gpa, self.io, .get_outputs, "") catch |err| {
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
    shot.poll();
    const output = shot.outputNamed(named.name()) orelse blk: {
        // An output just plugged in may not have told its name yet.
        shot.settle();
        break :blk shot.outputNamed(named.name()) orelse {
            log.warn("no Wayland output is named {s}, so the window has no blurred background", .{named.name()});
            return false;
        };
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
        .global = output.global,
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
    const reply = self.link.request(arena, self.io, .get_tree, "") catch |err| {
        log.warn("cannot read the sway tree: {t}", .{err});
        return null;
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch {
        log.warn("sway answered the tree query with something other than JSON", .{});
        return null;
    };
    var found: std.ArrayList(sway.Window) = .empty;
    sway.collect(arena, root, self.identity.staying_mark, &found) catch return null;
    return .{ .windows = found.items, .reply = reply };
}

fn closing(self: *Tracker, rect: box.Box) ?box.Box {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    const tree = self.readTree(arena.allocator()) orelse return null;
    return sway.closingOver(tree.windows, std.c.getpid(), self.identity.app_id, rect);
}

/// Where the window is, read straight from the tree, for each step.
fn locate(self: *Tracker) Located {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    const reply = self.link.request(arena.allocator(), self.io, .get_tree, "") catch |err| {
        log.warn("cannot read the sway tree: {t}", .{err});
        return .unreadable;
    };
    const found = sway.place(arena.allocator(), reply, std.c.getpid()) orelse return .missing;
    var spot: Spot = .{ .window = found.window, .output = .of(found.output.name, found.output.rect) };
    self.know(&spot, found);
    return .{ .found = spot };
}

/// Keeps the windows over the window's output, and tells the scene under it apart.
fn know(self: *Tracker, spot: *Spot, found: sway.Place) void {
    self.views.clearRetainingCapacity();
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(found.workspace);
    for (found.views) |view| {
        if (!view.rect.meets(found.output.rect)) continue;
        var kept: View = .{ .rect = view.rect, .content = view.content, .below = view.below };
        kept.identifier_len = @min(view.identifier.len, kept.identifier.len);
        @memcpy(kept.identifier[0..kept.identifier_len], view.identifier[0..kept.identifier_len]);
        self.views.append(self.gpa, kept) catch break;
        if (!view.below) continue;
        hasher.update(view.identifier);
        hasher.update(std.mem.asBytes(&view.rect));
        hasher.update(std.mem.asBytes(&view.content));
    }
    spot.workspace = .of(found.workspace, nowhere);
    spot.views = self.views.items;
    spot.scene = hasher.final();
}

/// Where the window is, and whether another window of this app that is about
/// to close covers its output, from the whole tree, for the first capture.
fn inspect(self: *Tracker) Located {
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    const tree = self.readTree(arena.allocator()) orelse return .unreadable;
    const found = sway.place(arena.allocator(), tree.reply, std.c.getpid()) orelse return .missing;
    var spot: Spot = .{
        .window = found.window,
        .output = .of(found.output.name, found.output.rect),
        .covered = sway.closingOver(tree.windows, std.c.getpid(), self.identity.app_id, found.output.rect) != null,
    };
    self.know(&spot, found);
    return .{ .found = spot };
}

fn awaitRedraw(self: *Tracker, rect: box.Box) void {
    const screen = self.screen orelse return;
    const reference = self.reference orelse return;
    const shot = self.shot orelse return;
    const span = blocksOf(screen, reference, rect, 0);
    if (span.width == 0 or span.height == 0) return;
    const area = logicalOf(screen, span);

    const deadline = self.now() + redraw_wait_ms;
    while (self.now() < deadline) {
        const output = self.outputOf(screen) orelse return;
        const frame = shot.grabArea(output, area) orelse return;
        const current = blk: {
            defer frame.release();
            break :blk shrinkFrame(self.gpa, frame, screen.transform, screen.factor, null) orelse return;
        };
        defer current.deinit(self.gpa);

        if (!differs(reference, current, span)) continue;
        _ = blur.mend(self.gpa, reference, current, .{ span.x, span.y }, no_blocks, .known) catch {};
        return;
    }
}

fn track(self: *Tracker, spot: Spot, fresh: bool) Outcome {
    const failed: Outcome = .{ .failed = .{ .starting = fresh } };

    var hole_kind: blur.Hole = .known;
    const same = self.holds(spot);
    if (!same) {
        if (!self.adopt(spot.output)) return failed;
        // A window already shown covers part of this output, so that part is
        // guessed from around it; one still invisible hides nothing.
        if (!fresh) hole_kind = .unknown;
    }
    const screen = self.screen.?;
    const reference = self.reference.?;

    // A window that moved left behind a spot whose blur was only guessed, which can be seen now.
    const hole = blocksOf(screen, reference, spot.window, 0);
    const band = blocksOf(screen, reference, spot.window.unite(self.window), capture_margin);
    // Another workspace, or a new wallpaper, changed all of the screen: it is captured whole, once.
    const elsewhere = !std.mem.eql(u8, spot.workspace.name(), self.workspace_seen.name());
    const far = same and !fresh and (elsewhere or self.stale_far);
    const span = if (far) reference.span() else band;
    if (span.width == 0 or span.height == 0) return failed;
    if (far and elsewhere) self.io.sleep(.fromMilliseconds(workspace_draw_ms), .awake) catch {};
    const area = logicalOf(screen, span);

    const shot = self.shot orelse return failed;
    const output = self.outputOf(screen) orelse return failed;
    const frame = shot.grabArea(output, area) orelse return failed;
    const current = blk: {
        defer frame.release();
        const skip: blur.Span = .{ .x = hole.x -| span.x, .y = hole.y -| span.y, .width = hole.width, .height = hole.height };
        break :blk shrinkFrame(self.gpa, frame, screen.transform, screen.factor, skip) orelse return failed;
    };
    defer current.deinit(self.gpa);

    var changed = blur.mend(self.gpa, reference, current, .{ span.x, span.y }, hole, hole_kind) catch
        return failed;
    self.window = spot.window;
    self.seen = spot.window;
    self.captured_at = self.now();
    self.scene_seen = spot.scene;
    self.workspace_seen = spot.workspace;
    self.stale_far = false;

    if (self.compose(spot, screen, span, hole, fresh, fresh or !same or far)) |composed| {
        if (composed.recapture) return .recapture;
        if (composed.changed) |found| changed = if (changed) |before| before.unite(found) else found;
    }

    // The blur covers the whole output, so a window that only moved needs no new one.
    if (changed == null and !fresh and hole_kind == .known) return .unchanged;

    const redone = if (fresh or hole_kind == .unknown) null else changed;
    return self.blurred(screen, spot.window, fresh, redone) orelse failed;
}

const Composed = struct { changed: ?blur.Span, recapture: bool };

/// Puts together what the window hides, from the windows under it and the
/// ground, and learns the ground from what was captured. `whole` tells that
/// all of `reference` was just captured, and `clean` that the window was
/// hidden meanwhile. Null when single windows cannot be captured.
fn compose(self: *Tracker, spot: Spot, screen: Screen, span: blur.Span, hole: blur.Span, clean: bool, whole: bool) ?Composed {
    const shot = self.shot orelse return null;
    if (!shot.watchesWindows()) return null;
    const reference = self.reference.?;
    const grid: scene.Grid = .{ .block = screen.block };
    const origin = screen.named.rect;

    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    // Every window over the output, this one too, hides the ground.
    var windows: std.ArrayList(box.Box) = .empty;
    windows.append(scratch, relative(spot.window, origin)) catch return null;
    for (spot.views) |view| windows.append(scratch, relative(view.rect, origin)) catch return null;

    const ground = self.groundOf(screen);
    var replaced = false;
    if (ground) |found| {
        const area = if (whole) reference.span() else span;
        // A capture taken with the window hidden sees the ground under it too.
        const unseen: ?blur.Span = if (clean) null else hole;
        // This window is no ground, unless it was hidden.
        const hiding = if (clean) windows.items[1..] else windows.items;
        if (scene.learn(found, reference, area, unseen, grid, hiding).replaced()) {
            // What is out of sight changed with what can be seen.
            found.forgetAll();
            _ = scene.learn(found, reference, area, unseen, grid, hiding);
            replaced = true;
            if (!whole) self.stale_far = true;
        }
    }

    // The windows under this one that meet what it hides, bottom first, then those over it, which hide it.
    const hidden = logicalOf(screen, hole);
    var layers: std.ArrayList(scene.Layer) = .empty;
    var watched: std.ArrayList(*capture.Watch) = .empty;
    for (spot.views, 0..) |*view, index| {
        if (!view.below or !relative(view.rect, origin).meets(hidden)) continue;
        var frame: ?blur.Frame = null;
        var placement: scene.Placement = .{};
        if (shot.watch(view.named())) |watch| {
            if (watch.image()) |image| frame = frameOf(image, .normal);
            if (frame) |found| {
                // What lies over the window hides it from the screen it is matched against.
                var covering: std.ArrayList(box.Box) = .empty;
                covering.append(scratch, windows.items[0]) catch return null;
                for (spot.views[index + 1 ..]) |above| covering.append(scratch, relative(above.rect, origin)) catch return null;
                placement = self.placementOf(scratch, view, found, relative(view.content, origin), watch.changed(), screen, hole, covering.items);
            }
            watched.append(scratch, watch) catch return null;
        }
        layers.append(scratch, .{ .rect = relative(view.rect, origin), .content = relative(view.content, origin), .frame = frame, .placement = placement }) catch return null;
    }
    for (spot.views) |view| {
        if (view.below or !relative(view.rect, origin).meets(hidden)) continue;
        layers.append(scratch, .{ .rect = relative(view.rect, origin), .content = relative(view.content, origin), .frame = null }) catch return null;
    }

    const filled = scene.fill(reference, hole, grid, layers.items, ground);
    for (watched.items) |watch| watch.again();
    shot.sweep();

    if (clean) {
        self.unfillable = filled.unknown;
        self.unfillable_hole = hole;
    }
    const unfillable = if (std.meta.eql(hole, self.unfillable_hole)) self.unfillable else 0;
    const wanted = outOfSight(filled.unknown, unfillable, hole.width * hole.height, replaced);
    return .{ .changed = filled.changed, .recapture = wanted and !clean and self.recaptures.ask(self.now(), replaced) };
}

/// Where the content of `view`, at `content`, lies in `frame`, its capture.
/// It is looked for again once either changes size, and while it was only
/// guessed, each time the window changes.
fn placementOf(self: *Tracker, scratch: Allocator, view: *const View, frame: blur.Frame, content: box.Box, changed: bool, screen: Screen, hole: blur.Span, covering: []const box.Box) scene.Placement {
    const sizes: [2]usize = .{ frame.width, frame.height };
    const spans: [2]i32 = .{ content.width, content.height };
    var kept: ?*Placed = null;
    for (self.placements.items) |*placed| {
        if (std.mem.eql(u8, placed.named(), view.named())) kept = placed;
    }
    if (kept) |placed| {
        const same = std.mem.eql(usize, &placed.frame, &sizes) and std.mem.eql(i32, &placed.content, &spans);
        if (same and (placed.located.matched or !changed)) return placed.located.placement;
    }

    const output_scale = @as(f64, @floatFromInt(screen.factor)) / @max(screen.block[0], 1e-6);
    const located = scene.locate(scratch, frame, content, output_scale, self.reference.?, .{ .block = screen.block }, hole, covering);
    const placed = kept orelse blk: {
        if (self.placements.items.len >= placed_kept) _ = self.placements.orderedRemove(0);
        const slot = self.placements.addOne(self.gpa) catch return located.placement;
        slot.* = .{ .frame = sizes, .content = spans, .located = located };
        const name = view.named();
        @memcpy(slot.identifier[0..name.len], name);
        slot.identifier_len = name.len;
        break :blk slot;
    };
    placed.frame = sizes;
    placed.content = spans;
    placed.located = located;
    return located.placement;
}

/// Whether ground out of sight is worth a look with the window hidden: a
/// tenth of what the window hides, or any of it once the ground changed.
/// Blocks a look with the window hidden left unknown, as where a window
/// touches them, count for nothing, since another look would not fill them.
fn outOfSight(unknown: usize, unfillable: usize, hidden_blocks: usize, replaced: bool) bool {
    const owed = unknown -| unfillable;
    return owed > 0 and (replaced or owed * 10 >= hidden_blocks);
}

/// How often a capture with the window hidden was given. A ground that keeps
/// changing, as a moving wallpaper does, is given a few in a row and then left
/// alone until it stops; a ground that changed once is given one as soon as
/// that is allowed, however often it was asked for meanwhile.
const Recaptures = struct {
    given_at: i64 = std.math.minInt(i64) / 2,
    /// When the ground last changed: asking again over the same change is no change.
    changed_at: i64 = std.math.minInt(i64) / 2,
    streak: u8 = 0,

    /// Whether a capture with the window hidden may be taken at `time`, in
    /// milliseconds, `changed` telling that the ground changed just now; if
    /// so, it counts as taken.
    fn ask(self: *Recaptures, time: i64, changed: bool) bool {
        if (time - self.changed_at >= recapture_calm_ms) self.streak = 0;
        if (changed) self.changed_at = time;
        if (self.streak >= recapture_streak_most or time - self.given_at < recapture_least_ms) return false;
        self.streak += 1;
        self.given_at = time;
        return true;
    }
};

/// The ground of the screen's output, the same under each of its workspaces.
/// One of another size, from before the output changed, is let go.
fn groundOf(self: *Tracker, screen: Screen) ?scene.Ground {
    const reference = self.reference.?;
    const size = reference.width * reference.height;
    var index = self.grounds.items.len;
    while (index > 0) {
        index -= 1;
        const kept = self.grounds.items[index];
        if (!std.mem.eql(u8, kept.output.name(), screen.named.name())) continue;
        const found = self.grounds.orderedRemove(index);
        if (found.ground.known.len != size) {
            found.ground.deinit(self.gpa);
            break;
        }
        // The one used last goes to the end.
        self.grounds.append(self.gpa, found) catch {
            found.ground.deinit(self.gpa);
            return null;
        };
        return found.ground;
    }

    const ground = scene.Ground.init(self.gpa, reference.width, reference.height) catch return null;
    if (self.grounds.items.len >= grounds_kept) {
        const oldest = self.grounds.orderedRemove(0);
        oldest.ground.deinit(self.gpa);
    }
    self.grounds.append(self.gpa, .{ .output = screen.named, .ground = ground }) catch {
        ground.deinit(self.gpa);
        return null;
    };
    return ground;
}

fn relative(rect: box.Box, origin: box.Box) box.Box {
    return .{ .x = rect.x - origin.x, .y = rect.y - origin.y, .width = rect.width, .height = rect.height };
}

/// Blurs `reference` where it changed, within `changed`, or all of it when null.
fn blurred(self: *Tracker, screen: Screen, window: box.Box, fresh: bool, changed: ?blur.Span) ?Outcome {
    const reference = self.reference.?;
    const whole = reference.span();
    const area = logicalOf(screen, whole);

    if (changed != null and self.kept.len == reference.values.len) {
        _ = blur.blurArea(self.gpa, reference, changed.?, self.kept) catch {
            // What is kept no longer matches the reference, so the next blur starts over.
            self.gpa.free(self.kept);
            self.kept = &.{};
            return null;
        };
    } else {
        const patch = blur.crop(self.gpa, reference, whole) catch return null;
        defer patch.deinit(self.gpa);
        blur.blur(self.gpa, patch) catch return null;
        if (self.kept.len != patch.values.len) {
            self.gpa.free(self.kept);
            self.kept = &.{};
            self.kept = self.gpa.alloc(u8, patch.values.len) catch return null;
        }
        blur.pack(patch, self.kept);
    }

    const bytes = self.gpa.dupe(u8, self.kept) catch return null;
    return .{ .blurred = .{
        .area = .{
            .x = screen.named.rect.x + area.x,
            .y = screen.named.rect.y + area.y,
            .width = area.width,
            .height = area.height,
        },
        .window = window,
        .width = reference.width,
        .height = reference.height,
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
        .global = 0,
        .transform = .normal,
        .factor = 4,
        .block = .{ 4, 4 },
    };
    const window: box.Box = .{ .x = 2320, .y = 200, .width = 720, .height = 80 };

    const outcome = tracker.blurred(screen, window, true, null).?;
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
    tracker.screen = .{ .named = output, .global = 0, .transform = .normal, .factor = 4, .block = .{ 4, 4 } };
    tracker.seen = window;

    try testing.expect(!tracker.follows(.{ .window = window, .output = output }));
    var moved = window;
    moved.x += 3;
    try testing.expect(tracker.follows(.{ .window = moved, .output = output }));
    moved.height += 40;
    try testing.expect(tracker.follows(.{ .window = moved, .output = output }));
    var grown = window;
    grown.height += 40;
    try testing.expect(!tracker.follows(.{ .window = grown, .output = output }));
    try testing.expect(!tracker.follows(.{ .window = moved, .output = .of("HDMI-A-1", output.rect) }));
}

test "every workspace of an output shares its ground, and few grounds are kept" {
    const gpa = testing.allocator;
    const tracker = Tracker.create(gpa, testing.io, "", .{ .app_id = "test" }).?;
    defer tracker.destroy();
    tracker.reference = .{ .width = 4, .height = 2, .values = try gpa.alloc(f32, 4 * 2 * 3) };
    const screen: Screen = .{
        .named = .of("DP-1", .{ .x = 0, .y = 0, .width = 16, .height = 8 }),
        .global = 0,
        .transform = .normal,
        .factor = 4,
        .block = .{ 4, 4 },
    };

    const first = tracker.groundOf(screen).?;
    try testing.expect(!first.known[0]);
    first.values[0] = 42;
    first.known[0] = true;
    // A wallpaper learned once holds under the next workspace too.
    try testing.expectEqual(42, tracker.groundOf(screen).?.values[0]);
    try testing.expectEqual(1, tracker.grounds.items.len);

    // Another output starts from nothing.
    var other = screen;
    other.named = .of("DP-2", screen.named.rect);
    try testing.expect(!tracker.groundOf(other).?.known[0]);
    try testing.expect(tracker.groundOf(screen).?.known[0]);

    for (0..grounds_kept + 4) |index| {
        var name: [8]u8 = undefined;
        var many = screen;
        many.named = .of(try std.fmt.bufPrint(&name, "O-{d}", .{index}), screen.named.rect);
        _ = tracker.groundOf(many).?;
    }
    try testing.expectEqual(grounds_kept, tracker.grounds.items.len);
}

test "an output that changed size starts its ground over" {
    const gpa = testing.allocator;
    const tracker = Tracker.create(gpa, testing.io, "", .{ .app_id = "test" }).?;
    defer tracker.destroy();
    tracker.reference = .{ .width = 4, .height = 2, .values = try gpa.alloc(f32, 4 * 2 * 3) };
    const screen: Screen = .{
        .named = .of("DP-1", .{ .x = 0, .y = 0, .width = 16, .height = 8 }),
        .global = 0,
        .transform = .normal,
        .factor = 4,
        .block = .{ 4, 4 },
    };
    tracker.groundOf(screen).?.known[0] = true;

    tracker.reference.?.deinit(gpa);
    tracker.reference = .{ .width = 8, .height = 4, .values = try gpa.alloc(f32, 8 * 4 * 3) };
    const grown = tracker.groundOf(screen).?;
    try testing.expectEqual(32, grown.known.len);
    try testing.expect(!grown.known[0]);
    try testing.expectEqual(1, tracker.grounds.items.len);
}

test "a capture with the window hidden is given now and then, and a few times in a row at most" {
    var asked: Recaptures = .{};
    try testing.expect(asked.ask(10_000, true));
    // Too soon after the last.
    try testing.expect(!asked.ask(11_000, true));
    try testing.expect(asked.ask(14_000, true));
    try testing.expect(asked.ask(18_000, true));
    // A ground that keeps changing, as a moving wallpaper does, is left alone.
    var time: i64 = 22_000;
    while (time < 100_000) : (time += 1_000) try testing.expect(!asked.ask(time, true));
    // Once it has not changed for a while, again, though it was asked for meanwhile.
    const last_change = time - 1_000;
    try testing.expect(!asked.ask(last_change + recapture_calm_ms - 1_000, false));
    try testing.expect(asked.ask(last_change + recapture_calm_ms, false));
}

test "a ground changed a fourth time in quick succession is seen once it has been still a while" {
    var asked: Recaptures = .{};
    const changes = [_]i64{ 0, 3_500, 7_000, 9_000 };
    var granted: [changes.len]?i64 = @splat(null);
    for (changes, 0..) |change, index| {
        const until = if (index + 1 < changes.len) changes[index + 1] else change + 60_000;
        var time = change;
        // Each step asks again, as what is out of sight stays unknown until it is given.
        while (time < until) : (time += 1_200) {
            if (asked.ask(time, time == change)) {
                granted[index] = time;
                break;
            }
        }
    }
    try testing.expect(granted[0] != null and granted[1] != null and granted[2] != null);
    try testing.expect(granted[3].? <= changes[3] + recapture_calm_ms + 1_200);
}

test "ground out of sight that a capture with the window hidden could not fill asks for none" {
    // A tenth of what the window hides.
    try testing.expect(outOfSight(100, 0, 1000, false));
    try testing.expect(!outOfSight(99, 0, 1000, false));
    // Any of it once the ground changed.
    try testing.expect(outOfSight(1, 0, 1000, true));
    // What the last look with the window hidden left unknown is no reason for another.
    try testing.expect(!outOfSight(150, 150, 1000, false));
    try testing.expect(!outOfSight(150, 150, 1000, true));
    try testing.expect(outOfSight(260, 150, 1000, false));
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
