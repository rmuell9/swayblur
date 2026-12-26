//! The static blur behind one panel of a GTK 4 window on sway.
//!
//! A worker follows the window with a `swayblur.Tracker`; each blurred patch
//! it hands back fades in behind the panel. While the first one is on its way
//! the panel is kept all but invisible, since the first capture must not see
//! the window. Once nothing changes the screen is looked at less often.
//!
//! A window that moves is looked for twice a frame until it stops, and each
//! move only shifts the blur, so the background keeps up with a drag. Sway
//! takes the pointer from a window it starts to drag, so for a while after
//! the pointer leaves the panel the window is looked for often enough to
//! catch a drag as it begins.
//!
//! The host creates it before the window is realized, calls `layout` from its
//! surface's "layout" signal and `destroy` when the window goes. Should the
//! blur fail to start, the backdrop is dropped, the panel shown plain, and the
//! `dropped` hook called so the host can make its tint opaque again.

const std = @import("std");
const swayblur = @import("swayblur");
const Backdrop = @import("Backdrop.zig");
const c = @import("c.zig");
const runner_mod = @import("runner.zig");

const Static = @This();

const Allocator = std.mem.Allocator;
const Tracker = swayblur.Tracker;
const log = std.log.scoped(.swayblur);

// At 0 GTK 4.12 attaches no buffer, hence sway never maps the window to place.
pub const waiting_opacity = 0.01;
const refresh_fast_ms = 100;
const refresh_idle_ms = 400;
// Half a frame: at 60Hz the blur trails a drag by a frame or less.
const follow_longest_ms = 8;
const follow_shortest_ms = 3;
const watch_ms = 25;
const watch_away_us = 1500 * std.time.us_per_ms;
const watch_moved_us = 300 * std.time.us_per_ms;

pub const Options = struct {
    identity: swayblur.sway.Identity,
    /// Names the setting that turned the blur on, in warnings.
    setting: []const u8 = "static_blur",
    /// Told of each `Event`, for timing; `worker_began` and `worker_ended`
    /// come from the worker thread.
    trace: ?*const fn (event: Event) void = null,
};

pub const Event = enum {
    worker_began,
    worker_ended,
    /// The first blur, taken while the window was invisible, arrived.
    delivered,
    /// The panel became fully opaque, with the blur behind it or without.
    panel_shown,
};

/// What the blur needs from the process, gathered at startup.
pub const Source = struct {
    gpa: Allocator,
    io: std.Io,
    socket: ?[]const u8,
    options: Options,

    /// Null unless `wanted`; `environ` must outlive the source.
    pub fn of(
        gpa: Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        wanted: bool,
        options: Options,
    ) ?Source {
        if (!wanted) return null;

        const socket = environ.get("SWAYSOCK") orelse "";
        return .{ .gpa = gpa, .io = io, .socket = if (socket.len > 0) socket else null, .options = options };
    }
};

pub const Hook = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque) void,
};

// The worker reads only `tracker` and `options`, which stay put while it runs.
const Blurring = struct {
    pub const Member = *Static;
    pub const Work = void;
    pub const Result = Tracker.Outcome;

    pub fn begin(owner: *anyopaque) void {
        staticFrom(owner).tick();
    }

    pub fn produce(static: Member, _: Allocator, _: Work) Result {
        static.emit(.worker_began);
        defer static.emit(.worker_ended);
        return static.tracker.?.step();
    }

    pub fn discard(_: Member, _: Allocator, _: Work) void {}

    pub fn release(_: Member, gpa: Allocator, result: Result) void {
        result.deinit(gpa);
    }

    pub fn accept(owner: *anyopaque, _: usize, static: Member, result: Result) void {
        defer release(static, static.gpa, result);
        staticFrom(owner).arrived(result);
    }

    pub fn settle(_: *anyopaque) void {}
};

gpa: Allocator,
io: std.Io,
socket: []const u8,
options: Options,
panel: *c.Widget,
dropped: ?Hook,
backdrop: Backdrop,
live: bool = true,
tracker: ?*Tracker = null,
blurring: ?runner_mod.Runner(Blurring) = null,
refreshing: bool = false,
quiet: u4 = 0,
motion: ?*c.EventController = null,
/// The last step found the window moved.
moving: bool = false,
/// The pointer left the panel, as it does when sway starts a drag.
away: bool = false,
/// Until then, on the monotonic clock, a still window is looked for often.
watch_until: i64 = 0,
layout_height: c_int = 0,
suspended: bool = false,
closing: bool = false,

/// Puts a backdrop behind `panel`, a GtkOverlay, and starts following the
/// window. Null when sway or Wayland is missing, which it warns about.
pub fn create(source: Source, panel: anytype, dropped: ?Hook) ?*Static {
    const setting = source.options.setting;
    const socket = source.socket orelse {
        log.warn("{s} needs sway, however $SWAYSOCK is not set, so the window has no blurred background", .{setting});
        return null;
    };
    if (waylandDisplay() == null) {
        log.warn("{s} needs a Wayland session, so the window has no blurred background", .{setting});
        return null;
    }

    const self = make(source.gpa, source.io, socket, source.options, c.widget(panel), dropped) orelse {
        log.warn("cannot start {s}: out of memory", .{setting});
        return null;
    };
    self.start();
    return self;
}

fn make(gpa: Allocator, io: std.Io, socket: []const u8, options: Options, panel: *c.Widget, dropped: ?Hook) ?*Static {
    const self = gpa.create(Static) catch return null;
    self.* = .{
        .gpa = gpa,
        .io = io,
        .socket = socket,
        .options = options,
        .panel = panel,
        .dropped = dropped,
        .backdrop = .{ .gpa = gpa },
    };

    const picture = self.backdrop.widget();
    c.gtk_overlay_add_overlay(panel, picture);
    c.gtk_widget_insert_after(picture, panel, null);
    c.gtk_widget_set_opacity(panel, waiting_opacity);

    // Kept, so that `destroy` finds it whether or not the panel went first.
    const motion = c.gtk_event_controller_motion_new();
    _ = c.g_object_ref(motion);
    c.connect(motion, "enter", &onEnter, self);
    c.connect(motion, "leave", &onLeave, self);
    c.gtk_widget_add_controller(panel, motion);
    self.motion = motion;
    return self;
}

pub fn destroy(self: *Static) void {
    self.closing = true;
    if (self.motion) |motion| {
        if (c.gtk_event_controller_get_widget(motion)) |owner| c.gtk_widget_remove_controller(owner, motion);
        c.g_object_unref(motion);
    }
    if (self.blurring) |*runner| runner.stop();
    if (self.tracker) |tracker| tracker.destroy();
    if (self.live) self.backdrop.release();
    self.gpa.destroy(self);
}

/// Whether the backdrop is still up; the host's tint can be lighter while it is.
pub fn active(self: *const Static) bool {
    return self.live;
}

/// From the surface's "layout" signal: a window that changed height is looked at again at once.
pub fn layout(self: *Static, height: c_int) void {
    if (self.closing or !self.live or height == self.layout_height) return;
    self.layout_height = height;
    self.quiet = 0;
    self.hurry();
}

fn hurry(self: *Static) void {
    if (self.closing or !self.live) return;
    if (self.blurring) |*runner| if (runner.pending != 0) runner.after(self, 0);
}

fn watch(self: *Static, length_us: i64) void {
    self.watch_until = @max(self.watch_until, c.g_get_monotonic_time() + length_us);
}

fn onLeave(_: *c.EventController, data: c.gpointer) callconv(.c) void {
    const self = staticFrom(data);
    self.away = true;
    self.watch(watch_away_us);
    self.hurry();
}

fn onEnter(_: *c.EventController, _: f64, _: f64, data: c.gpointer) callconv(.c) void {
    const self = staticFrom(data);
    self.away = false;
    self.watch_until = 0;
}

/// Stops looking at the screen while the window is hidden.
pub fn conceal(self: *Static) void {
    self.suspended = true;
    if (self.blurring) |*runner| runner.cancel();
}

/// Before the window is shown again: the screen is captured afresh while the panel waits.
pub fn reveal(self: *Static) void {
    if (self.closing) return;
    self.suspended = false;
    if (self.live) {
        self.backdrop.fresh = false;
        self.backdrop.placed = false;
        if (self.tracker) |tracker| tracker.restart.store(true, .release);
        c.gtk_widget_set_opacity(self.panel, waiting_opacity);
    }
    self.tick();
}

fn start(self: *Static) void {
    const tracker = Tracker.create(self.gpa, self.io, self.socket, self.options.identity) orelse {
        log.warn("cannot start {s}: out of memory", .{self.options.setting});
        return self.drop();
    };
    self.tracker = tracker;
    self.blurring = .{ .gpa = self.gpa, .io = self.io };
    self.tick();
}

fn tick(self: *Static) void {
    if (self.closing or self.suspended or self.refreshing or !self.live) return;
    if (self.tracker == null) return;
    const runner = if (self.blurring) |*found| found else return;

    if (runner.spawn(self, 0, self, runner.current(), {})) {
        self.refreshing = true;
        return;
    }
    log.warn("cannot start {s}, so the window has no blurred background", .{self.options.setting});
    self.drop();
}

fn arrived(self: *Static, outcome: Tracker.Outcome) void {
    self.refreshing = false;
    if (self.closing or !self.live) return;
    const found = &self.backdrop;
    self.moving = outcome == .moved;

    switch (outcome) {
        .failed => |failure| {
            if (failure.starting) return self.drop();
            self.quiet +|= 1;
        },
        .unchanged => {
            self.quiet +|= 1;
            if (found.fresh and !found.placed) self.place();
        },
        // The blur reaches over the whole output, so moving it is enough.
        .moved => |window| {
            self.quiet = 0;
            self.watch(if (self.away) watch_away_us else watch_moved_us);
            if (found.follow(window) and found.fresh and found.placed) self.place();
        },
        .blurred => |blurred| {
            self.quiet = 0;
            if (blurred.fresh) {
                self.emit(.delivered);
                found.fresh = true;
            }
            // A result begun before the window was hidden saw a stale screen.
            if (found.fresh) {
                found.show(blurred, !blurred.fresh);
                self.place();
            }
        },
    }
    self.scheduleRefresh();
}

fn scheduleRefresh(self: *Static) void {
    if (self.closing or self.suspended or !self.live) return;
    const runner = if (self.blurring) |*runner| runner else return;
    if (!self.backdrop.fresh) return self.tick();
    if (self.moving) return runner.after(self, self.followInterval());
    if (c.g_get_monotonic_time() < self.watch_until) return runner.after(self, watch_ms);

    const backoff = @as(c.guint, refresh_fast_ms) << @min(self.quiet, 4);
    runner.after(self, @min(backoff, refresh_idle_ms));
}

/// Half a frame of the monitor the window is on.
fn followInterval(self: *Static) c.guint {
    const native = c.gtk_widget_get_native(self.panel) orelse return follow_longest_ms;
    const surface = c.gtk_native_get_surface(native) orelse return follow_longest_ms;
    const display = c.gdk_display_get_default() orelse return follow_longest_ms;
    const monitor = c.gdk_display_get_monitor_at_surface(display, surface) orelse return follow_longest_ms;
    const millihertz = c.gdk_monitor_get_refresh_rate(monitor);
    if (millihertz <= 0) return follow_longest_ms;
    const half: c.guint = @intCast(@divTrunc(500 * std.time.ms_per_s, millihertz));
    return std.math.clamp(half, follow_shortest_ms, follow_longest_ms);
}

fn place(self: *Static) void {
    const origin = surfaceOrigin(self.backdrop.fixed) orelse return;
    self.backdrop.place(origin[0], origin[1]);
    self.showPanel();
}

fn drop(self: *Static) void {
    if (!self.live) return;
    self.backdrop.hide();
    self.backdrop.release();
    self.live = false;
    if (self.dropped) |hook| hook.call(hook.context);
    self.showPanel();
}

fn showPanel(self: *Static) void {
    self.emit(.panel_shown);
    c.gtk_widget_set_opacity(self.panel, 1);
}

fn emit(self: *const Static, event: Event) void {
    if (self.options.trace) |trace| trace(event);
}

fn staticFrom(data: ?*anyopaque) *Static {
    return @ptrCast(@alignCast(data.?));
}

/// Where `target` sits on its window's surface, which is where sway places the window.
fn surfaceOrigin(target: *c.Widget) ?[2]f64 {
    const native = c.gtk_widget_get_native(target) orelse return null;

    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(target, native, &bounds) == c.FALSE) return null;

    var x: f64 = 0;
    var y: f64 = 0;
    c.gtk_native_get_surface_transform(native, &x, &y);
    return .{ bounds.x + x, bounds.y + y };
}

pub fn waylandDisplay() ?*c.Display {
    const display = c.gdk_display_get_default() orelse return null;
    if (c.g_type_check_instance_is_a(display, c.gdk_wayland_display_get_type()) == c.FALSE) return null;
    return display;
}

const testing = std.testing;

extern fn gtk_init_check() c.gboolean;
extern fn gtk_disable_setlocale() void;
extern fn gtk_overlay_new() *c.Widget;
extern fn g_object_ref_sink(object: *anyopaque) *anyopaque;

var display_opened: ?bool = null;

fn withDisplay() !void {
    if (display_opened == null) {
        gtk_disable_setlocale();
        display_opened = gtk_init_check() != c.FALSE;
    }
    if (!display_opened.?) return error.SkipZigTest;
}

const Fixture = struct {
    panel: *c.Widget,
    static: *Static,
    drops: usize = 0,

    fn create(self: *Fixture) !void {
        try withDisplay();
        const panel = gtk_overlay_new();
        _ = g_object_ref_sink(panel);
        self.* = .{ .panel = panel, .static = undefined };
        self.static = make(testing.allocator, testing.io, "", .{ .identity = .{ .app_id = "test" } }, panel, .{
            .context = self,
            .call = &counted,
        }) orelse return error.OutOfMemory;
        self.static.blurring = .{ .gpa = testing.allocator, .io = testing.io };
    }

    fn destroy(self: *Fixture) void {
        self.static.destroy();
        c.g_object_unref(self.panel);
    }

    fn counted(context: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.drops += 1;
    }
};

var gray: [4 * 2 * 3]u8 = @splat(0x80);
var dark: [4 * 2 * 3]u8 = @splat(0x00);
var light: [4 * 2 * 3]u8 = @splat(0xff);

fn delivered(fresh: bool) Tracker.Outcome {
    return deliveredWith(&gray, fresh);
}

fn deliveredWith(bytes: []u8, fresh: bool) Tracker.Outcome {
    return .{ .blurred = .{
        .area = .{ .x = -10, .y = -20, .width = 400, .height = 200 },
        .window = .{ .x = 0, .y = 0, .width = 100, .height = 50 },
        .width = 4,
        .height = 2,
        .bytes = bytes,
        .fresh = fresh,
    } };
}

test "a static blur that cannot start hides the backdrop, shows the panel and tells the host" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;
    const fixed = static.backdrop.fixed;

    try testing.expectApproxEqAbs(waiting_opacity, c.gtk_widget_get_opacity(fixture.panel), 1.0 / 255.0);
    static.arrived(.{ .failed = .{ .starting = true } });

    try testing.expect(!static.active());
    try testing.expect(c.gtk_widget_get_visible(fixed) == c.FALSE);
    try testing.expectEqual(1, c.gtk_widget_get_opacity(fixture.panel));
    try testing.expectEqual(1, fixture.drops);
}

test "a fresh static blur result gives the picture its texture at its area's size and keeps refreshing" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;

    static.arrived(delivered(true));

    try testing.expect(static.backdrop.fresh);
    try testing.expect(c.gtk_picture_get_paintable(static.backdrop.front.picture) != null);

    var wide: c_int = 0;
    var tall: c_int = 0;
    c.gtk_widget_get_size_request(static.backdrop.front.picture, &wide, &tall);
    try testing.expectEqual(400, wide);
    try testing.expectEqual(200, tall);
    try testing.expect(static.blurring.?.pending != 0);
}

test "a refresh fades from what is on screen, and one during a fade starts from the blend" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;
    const found = &static.backdrop;

    static.arrived(delivered(true));
    try testing.expectEqual(0, found.fading);
    try testing.expectEqual(1, c.gtk_widget_get_opacity(found.front.picture));
    try testing.expectEqual(0, c.gtk_widget_get_opacity(found.back.picture));

    static.arrived(deliveredWith(&dark, false));
    try testing.expect(found.fading != 0);
    try testing.expectEqual(0, c.gtk_widget_get_opacity(found.front.picture));
    try testing.expectEqual(1, c.gtk_widget_get_opacity(found.back.picture));
    try testing.expectEqualSlices(u8, &gray, found.back.bytes.items);

    found.progress = 0.5;
    static.arrived(deliveredWith(&light, false));
    try testing.expectEqual(0x40, found.back.bytes.items[0]);
    try testing.expectEqualSlices(u8, &light, found.front.bytes.items);
}

test "a refresh that saw a stale screen or failed later keeps the backdrop as it was" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;
    static.backdrop.fresh = true;

    static.arrived(.{ .failed = .{ .starting = false } });
    try testing.expect(static.active());
    try testing.expectEqual(1, static.quiet);

    static.backdrop.fresh = false;
    static.arrived(delivered(false));
    try testing.expectEqual(null, c.gtk_picture_get_paintable(static.backdrop.front.picture));
    try testing.expectApproxEqAbs(waiting_opacity, c.gtk_widget_get_opacity(fixture.panel), 1.0 / 255.0);
    try testing.expectEqual(0, fixture.drops);
}

test "a static blur result while the window is hidden schedules no refresh" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;
    static.backdrop.fresh = true;

    static.suspended = true;
    static.arrived(.unchanged);
    try testing.expectEqual(0, static.blurring.?.pending);

    static.suspended = false;
    static.arrived(.unchanged);
    try testing.expect(static.blurring.?.pending != 0);
}

test "a move only shifts the blur, with no fade, and the window is looked for again within a frame" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;
    const found = &static.backdrop;

    static.arrived(delivered(true));
    const painted = c.gtk_picture_get_paintable(found.front.picture);
    static.arrived(.{ .moved = .{ .x = 40, .y = 50, .width = 100, .height = 80 } });

    try testing.expectEqual(painted, c.gtk_picture_get_paintable(found.front.picture));
    try testing.expectEqual([2]i32{ 40, 50 }, found.window);
    try testing.expectEqual(0, found.fading);
    try testing.expect(static.moving);
    try testing.expect(static.watch_until > c.g_get_monotonic_time());
    try testing.expect(static.blurring.?.pending != 0);

    static.arrived(.unchanged);
    try testing.expect(!static.moving);
}

test "the pointer leaving the panel watches for a drag until it comes back" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    const static = fixture.static;

    onLeave(undefined, static);
    try testing.expect(static.away);
    try testing.expect(static.watch_until - c.g_get_monotonic_time() > watch_moved_us);

    onEnter(undefined, 0, 0, static);
    try testing.expect(!static.away);
    try testing.expectEqual(0, static.watch_until);
}

test "a static blur outlives its panel without touching it" {
    var fixture: Fixture = undefined;
    try fixture.create();

    c.g_object_unref(fixture.panel);
    try testing.expectEqual(null, c.gtk_event_controller_get_widget(fixture.static.motion.?));
    fixture.static.destroy();
}

var traced: std.ArrayList(Event) = .empty;

fn record(event: Event) void {
    traced.append(testing.allocator, event) catch {};
}

test "the trace hears of the first blur and of the panel being shown, as sysdeck's benchmark marks did" {
    var fixture: Fixture = undefined;
    try fixture.create();
    defer fixture.destroy();
    defer traced.clearAndFree(testing.allocator);
    fixture.static.options.trace = &record;

    fixture.static.arrived(delivered(true));
    fixture.static.arrived(.{ .failed = .{ .starting = true } });

    // Placing needs a realized window, so only the drop shows the panel here.
    try testing.expectEqualSlices(Event, &.{ .delivered, .panel_shown }, traced.items);
}
