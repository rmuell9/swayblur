//! Captures an output, or a part of it, through wlr-screencopy on a Wayland
//! connection of its own; and, where the compositor offers
//! ext-image-copy-capture, single windows, whole even where they are covered.

const std = @import("std");
const builtin = @import("builtin");
const box = @import("box.zig");
const wl = @import("wayland/c.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.swayblur);

const screencopy = wl.screencopy;
const imagecopy = wl.imagecopy;

const frame_timeout_ms = 2000;
const max_pixels: u64 = 1 << 28;

const Error = error{Unavailable};

pub const Frame = struct {
    format: wl.Format,
    width: u32,
    height: u32,
    stride: u32,
    inverted: bool,
    pixels: []align(std.heap.page_size_min) u8,
    owned: bool = true,

    pub fn release(self: Frame) void {
        if (self.owned) std.posix.munmap(self.pixels);
    }
};

const Kept = struct {
    format: u32,
    width: u32,
    height: u32,
    stride: u32,
    pixels: []align(std.heap.page_size_min) u8,
    buffer: *wl.Proxy,

    fn fits(self: Kept, pending: Pending) bool {
        return self.format == pending.format and self.width == pending.width and
            self.height == pending.height and self.stride == pending.stride;
    }

    fn drop(self: Kept) void {
        wl.destroyBuffer(self.buffer);
        std.posix.munmap(self.pixels);
    }
};

const Pending = struct {
    format: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    flags: u32 = 0,
    described: bool = false,
    copied: bool = false,
    broken: bool = false,
};

fn readable(pending: Pending) bool {
    if (layoutOf(@fromBackingInt(pending.format)) == null) return false;
    if (pending.width == 0 or pending.height == 0) return false;
    if (@as(u64, pending.width) * pending.height > max_pixels) return false;
    if (pending.stride % 4 != 0 or pending.stride < @as(u64, pending.width) * 4) return false;
    return @as(u64, pending.stride) * pending.height <= std.math.maxInt(i32);
}

/// An ext-foreign-toplevel identifier, kept in place. Sway's are far shorter
/// than `max`; a longer one is cut short, and never asked for.
const Identifier = struct {
    const max = 64;

    bytes: [max]u8 = undefined,
    len: usize = 0,

    fn of(text: []const u8) Identifier {
        var made: Identifier = .{ .len = @min(text.len, max) };
        @memcpy(made.bytes[0..made.len], text[0..made.len]);
        return made;
    }

    fn slice(self: *const Identifier) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// A window the compositor tells of, by its ext-foreign-toplevel identifier.
const Toplevel = struct {
    owner: *Capture,
    proxy: *wl.Proxy,
    identifier: Identifier = .{},
    closed: bool = false,
};

/// One window captured again each time it changes, into a buffer of its own.
/// A frame is asked for ahead: the compositor answers it once the window
/// changes, and until `again` nothing more is copied.
pub const Watch = struct {
    owner: *Capture,
    identifier: Identifier,
    source: *wl.Proxy,
    session: *wl.Proxy,
    /// What the compositor last said the buffer must be.
    width: u32 = 0,
    height: u32 = 0,
    format: ?u32 = null,
    described: bool = false,
    stopped: bool = false,
    kept: ?Kept = null,
    frame: ?*wl.Proxy = null,
    copied: bool = false,
    broken: bool = false,
    /// The buffer holds the whole window.
    whole: bool = false,
    /// A frame came that has not been looked at.
    fresh: bool = false,
    /// Asked for since the last sweep.
    wanted: bool = true,

    /// The window as last captured; it stays put until `again`.
    pub fn image(self: *const Watch) ?Frame {
        if (!self.whole or self.broken or self.stopped) return null;
        const kept = self.kept orelse return null;
        return .{
            .format = @fromBackingInt(kept.format),
            .width = kept.width,
            .height = kept.height,
            .stride = kept.stride,
            .inverted = false,
            .pixels = kept.pixels,
            .owned = false,
        };
    }

    /// Whether the window changed since it was last looked at, or can no longer be captured.
    pub fn changed(self: *const Watch) bool {
        return self.fresh or self.broken or self.stopped;
    }

    /// Asks for the next change, once the last one has been read.
    pub fn again(self: *Watch) void {
        self.fresh = false;
        if (!self.copied or self.broken or self.stopped) return;
        self.request(false);
    }

    fn request(self: *Watch, first: bool) void {
        if (self.frame) |found| imagecopy.destroyFrame(found);
        self.frame = null;
        self.copied = false;
        const kept = self.kept orelse return;
        const frame = imagecopy.createFrame(self.session) orelse {
            self.broken = true;
            return;
        };
        self.owner.link.adopt(frame);
        _ = wl.wl_proxy_add_listener(frame, @ptrCast(&watch_frame_listener), self);
        imagecopy.attachBuffer(frame, kept.buffer);
        if (first) imagecopy.damageBuffer(frame, 0, 0, @intCast(kept.width), @intCast(kept.height));
        imagecopy.captureFrame(frame);
        self.frame = frame;
    }

    fn destroy(self: *Watch) void {
        if (self.frame) |found| imagecopy.destroyFrame(found);
        imagecopy.destroySession(self.session);
        imagecopy.destroySource(self.source);
        if (self.kept) |found| found.drop();
        self.owner.gpa.destroy(self);
    }
};

const Bound = struct {
    owner: *Capture,
    proxy: *wl.Proxy,
    /// The registry's name for the output, which tells when it goes.
    global: u32,
    name: std.ArrayList(u8) = .empty,
    transform: wl.Transform = .normal,
};

pub const Capture = struct {
    gpa: Allocator,
    io: std.Io,
    link: wl.Connection,
    registry: *wl.Proxy,
    shm: ?*wl.Proxy = null,
    manager: ?*wl.Proxy = null,
    outputs: std.ArrayList(*Bound) = .empty,
    kept: ?Kept = null,
    toplevel_list: ?*wl.Proxy = null,
    source_manager: ?*wl.Proxy = null,
    copy_manager: ?*wl.Proxy = null,
    toplevels: std.ArrayList(*Toplevel) = .empty,
    watches: std.ArrayList(*Watch) = .empty,

    pub fn connect(gpa: Allocator, io: std.Io, display: *wl.Display) ?*Capture {
        const link = wl.Connection.open(display) orelse return null;
        const registry = link.registry() orelse {
            link.close();
            return null;
        };

        const self = gpa.create(Capture) catch {
            wl.wl_proxy_destroy(registry);
            link.close();
            return null;
        };
        self.* = .{ .gpa = gpa, .io = io, .link = link, .registry = registry };

        _ = wl.wl_proxy_add_listener(registry, @ptrCast(&registry_listener), self);
        if (!link.roundtrip() or !link.roundtrip()) {
            self.close();
            return null;
        }

        if (self.manager == null or self.shm == null) {
            log.warn("this compositor has no wlr-screencopy, so nothing can be captured", .{});
            self.close();
            return null;
        }
        return self;
    }

    pub fn close(self: *Capture) void {
        for (self.watches.items) |found| found.destroy();
        self.watches.deinit(self.gpa);
        for (self.toplevels.items) |toplevel| {
            imagecopy.destroyHandle(toplevel.proxy);
            self.gpa.destroy(toplevel);
        }
        self.toplevels.deinit(self.gpa);
        if (self.toplevel_list) |found| imagecopy.destroyList(found);
        if (self.source_manager) |found| imagecopy.destroySourceManager(found);
        if (self.copy_manager) |found| imagecopy.destroyManager(found);
        if (self.kept) |found| found.drop();
        for (self.outputs.items) |bound| {
            bound.name.deinit(self.gpa);
            wl.releaseOutput(bound.proxy);
            self.gpa.destroy(bound);
        }
        self.outputs.deinit(self.gpa);

        if (self.manager) |found| screencopy.destroyManager(found);
        if (self.shm) |found| wl.wl_proxy_destroy(found);
        wl.wl_proxy_destroy(self.registry);
        self.link.close();
        self.gpa.destroy(self);
    }

    pub fn settle(self: *Capture) void {
        _ = self.link.roundtrip();
    }

    /// Whether single windows can be captured.
    pub fn watchesWindows(self: *const Capture) bool {
        return self.toplevel_list != null and self.source_manager != null and self.copy_manager != null;
    }

    /// Reads what the compositor sent without waiting: windows that came or
    /// went, and frames of watched windows that changed.
    pub fn poll(self: *Capture) void {
        for (0..64) |_| {
            if (self.link.pump(0) != .arrived) break;
        }
        var index: usize = 0;
        while (index < self.toplevels.items.len) {
            const toplevel = self.toplevels.items[index];
            if (!toplevel.closed) {
                index += 1;
                continue;
            }
            imagecopy.destroyHandle(toplevel.proxy);
            self.gpa.destroy(toplevel);
            _ = self.toplevels.swapRemove(index);
        }
    }

    /// Whether a watched window changed since it was last looked at.
    pub fn anyChanged(self: *const Capture) bool {
        for (self.watches.items) |found| if (found.changed()) return true;
        return false;
    }

    /// The window with this ext-foreign-toplevel identifier, captured whole:
    /// at once the first time, then as it was at its last change. Null when
    /// it cannot be captured.
    pub fn watch(self: *Capture, identifier: []const u8) ?*Watch {
        if (!self.watchesWindows() or identifier.len == 0 or identifier.len > Identifier.max) return null;
        for (self.watches.items, 0..) |found, index| {
            if (!std.mem.eql(u8, found.identifier.slice(), identifier)) continue;
            found.wanted = true;
            if (!found.broken and !found.stopped and found.whole) return found;
            // A window resized or closed starts over, so its first frame comes at once.
            found.destroy();
            _ = self.watches.swapRemove(index);
            break;
        }
        return self.begin(identifier) catch null;
    }

    /// Lets go of every window not asked for since the last sweep.
    pub fn sweep(self: *Capture) void {
        var index: usize = 0;
        while (index < self.watches.items.len) {
            const found = self.watches.items[index];
            if (found.wanted and !found.stopped) {
                found.wanted = false;
                index += 1;
                continue;
            }
            found.destroy();
            _ = self.watches.swapRemove(index);
        }
    }

    fn toplevelNamed(self: *Capture, identifier: []const u8) ?*Toplevel {
        for (self.toplevels.items) |toplevel| {
            if (!toplevel.closed and std.mem.eql(u8, toplevel.identifier.slice(), identifier)) return toplevel;
        }
        return null;
    }

    fn begin(self: *Capture, identifier: []const u8) Error!*Watch {
        // A window that just opened may not have been told of yet.
        const toplevel = self.toplevelNamed(identifier) orelse blk: {
            _ = self.link.roundtrip();
            break :blk self.toplevelNamed(identifier) orelse return error.Unavailable;
        };
        const source = imagecopy.createSource(self.source_manager.?, toplevel.proxy) orelse return error.Unavailable;
        const session = imagecopy.createSession(self.copy_manager.?, source, imagecopy.no_options) orelse {
            imagecopy.destroySource(source);
            return error.Unavailable;
        };
        self.link.adopt(source);
        self.link.adopt(session);

        const made = self.gpa.create(Watch) catch {
            imagecopy.destroySession(session);
            imagecopy.destroySource(source);
            return error.Unavailable;
        };
        made.* = .{ .owner = self, .identifier = .of(identifier), .source = source, .session = session };
        _ = wl.wl_proxy_add_listener(session, @ptrCast(&session_listener), made);
        errdefer made.destroy();

        if (!self.wait(made, .described)) return error.Unavailable;
        const format = made.format orelse return error.Unavailable;
        const pending: Pending = .{ .format = format, .width = made.width, .height = made.height, .stride = made.width * 4 };
        if (!readable(pending)) return error.Unavailable;
        made.kept = try self.allocate(self.shm.?, pending);

        made.request(true);
        if (!self.wait(made, .copied)) return error.Unavailable;
        made.whole = true;
        made.fresh = false;
        made.again();

        self.watches.append(self.gpa, made) catch return error.Unavailable;
        return made;
    }

    /// Reads the connection until the compositor sets `flag` on `made`, for
    /// `frame_timeout_ms` at most; false if the window cannot be captured.
    fn wait(self: *Capture, made: *Watch, comptime flag: std.meta.FieldEnum(Watch)) bool {
        const clock: std.Io.Clock = .awake;
        const deadline = clock.now(self.io).addDuration(.fromMilliseconds(frame_timeout_ms));
        while (!@field(made, @tagName(flag))) {
            if (made.broken or made.stopped) return false;
            const left = clock.now(self.io).durationTo(deadline).toMilliseconds();
            if (left <= 0) return false;
            switch (self.link.pump(@intCast(left))) {
                .arrived, .interrupted => {},
                .timeout, .broken => return false,
            }
        }
        return true;
    }

    pub const Named = struct {
        output: *wl.Output,
        transform: wl.Transform,
        /// The registry's name for the output: a monitor plugged in again gets a new one.
        global: u32,
    };

    /// The output with this name, as the compositor last told. The pointer
    /// holds only until the connection is read again, as an output that goes
    /// is let go then.
    pub fn outputNamed(self: *Capture, name: []const u8) ?Named {
        // The newest first: a monitor plugged in again may be told of before the old one goes.
        var index = self.outputs.items.len;
        while (index > 0) {
            index -= 1;
            const bound = self.outputs.items[index];
            if (std.mem.eql(u8, bound.name.items, name)) {
                return .{ .output = @ptrCast(bound.proxy), .transform = bound.transform, .global = bound.global };
            }
        }
        return null;
    }

    pub fn grab(self: *Capture, output: *wl.Output, cursor: bool) ?Frame {
        return self.take(output, cursor, null) catch null;
    }

    /// The frame's pixels are reused by the next grabArea, which spares a buffer per refresh.
    pub fn grabArea(self: *Capture, output: *wl.Output, area: box.Box) ?Frame {
        return self.take(output, false, area) catch null;
    }

    fn take(self: *Capture, output: *wl.Output, cursor: bool, area: ?box.Box) Error!Frame {
        const manager = self.manager orelse return error.Unavailable;
        const shm = self.shm orelse return error.Unavailable;

        var pending: Pending = .{};

        const requested = if (area) |found|
            screencopy.captureOutputRegion(manager, cursor, output, found.x, found.y, found.width, found.height)
        else
            screencopy.captureOutput(manager, cursor, output);
        const frame = requested orelse return error.Unavailable;
        defer screencopy.destroyFrame(frame);

        self.link.adopt(frame);
        _ = wl.wl_proxy_add_listener(frame, @ptrCast(&frame_listener), &pending);

        if (!self.until(&pending, .described)) return error.Unavailable;

        if (!readable(pending)) {
            log.warn("the compositor offered a {d}x{d} frame with a stride of {d} in format {x}", .{
                pending.width,
                pending.height,
                pending.stride,
                pending.format,
            });
            return error.Unavailable;
        }
        const kept = if (area != null) try self.keep(shm, pending) else try self.allocate(shm, pending);
        defer if (area == null) wl.destroyBuffer(kept.buffer);
        errdefer if (area == null) std.posix.munmap(kept.pixels);

        screencopy.copy(frame, kept.buffer);
        if (!self.until(&pending, .copied)) return error.Unavailable;

        return .{
            .format = @fromBackingInt(pending.format),
            .width = pending.width,
            .height = pending.height,
            .stride = pending.stride,
            .inverted = pending.flags & screencopy.y_invert != 0,
            .pixels = kept.pixels,
            .owned = area == null,
        };
    }

    fn keep(self: *Capture, shm: *wl.Proxy, pending: Pending) Error!Kept {
        if (self.kept) |found| {
            if (found.fits(pending)) return found;
            found.drop();
            self.kept = null;
        }
        self.kept = try self.allocate(shm, pending);
        return self.kept.?;
    }

    fn allocate(self: *Capture, shm: *wl.Proxy, pending: Pending) Error!Kept {
        const size = @as(usize, pending.stride) * @as(usize, pending.height);

        const fd = try shareable(size);
        defer _ = std.c.close(fd);

        const pixels = std.posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch |err| {
            log.warn("cannot map {d} bytes for a frame: {t}", .{ size, err });
            return error.Unavailable;
        };
        errdefer std.posix.munmap(pixels);

        const buffer = self.wrap(shm, fd, size, pending) orelse return error.Unavailable;
        return .{
            .format = pending.format,
            .width = pending.width,
            .height = pending.height,
            .stride = pending.stride,
            .pixels = pixels,
            .buffer = buffer,
        };
    }

    fn wrap(
        self: *Capture,
        shm: *wl.Proxy,
        fd: std.posix.fd_t,
        size: usize,
        pending: Pending,
    ) ?*wl.Proxy {
        const pool = wl.createPool(shm, fd, @intCast(size)) orelse return null;
        defer wl.destroyPool(pool);

        self.link.adopt(pool);
        return wl.createBuffer(
            pool,
            0,
            @intCast(pending.width),
            @intCast(pending.height),
            @intCast(pending.stride),
            pending.format,
        );
    }

    /// Reads the connection until the compositor sets `flag` on `pending`, for
    /// `frame_timeout_ms` at most; false, with a warning, if it never does.
    fn until(self: *Capture, pending: *Pending, comptime flag: std.meta.FieldEnum(Pending)) bool {
        const clock: std.Io.Clock = .awake;
        const deadline = clock.now(self.io).addDuration(.fromMilliseconds(frame_timeout_ms));

        while (!@field(pending, @tagName(flag)) and !pending.broken) {
            const left = clock.now(self.io).durationTo(deadline).toMilliseconds();
            const outcome: wl.Ready = if (left > 0) self.link.pump(@intCast(left)) else .timeout;

            switch (outcome) {
                .arrived, .interrupted => {},
                .timeout => {
                    log.warn("the compositor sent no frame within {d}ms", .{frame_timeout_ms});
                    return false;
                },
                .broken => {
                    log.warn("the Wayland connection broke while capturing", .{});
                    return false;
                },
            }
        }

        if (pending.broken) log.warn("the compositor refused the capture", .{});
        return !pending.broken;
    }
};

pub const Layout = struct {
    /// Red sits in the low byte of each pixel instead of the third.
    swapped: bool,
};

pub fn layoutOf(format: wl.Format) ?Layout {
    return switch (format) {
        .argb8888, .xrgb8888 => .{ .swapped = false },
        .abgr8888, .xbgr8888 => .{ .swapped = true },
        else => null,
    };
}

fn runtimeDir() []const u8 {
    const found = std.c.getenv("XDG_RUNTIME_DIR") orelse return "/tmp";
    const dir = std.mem.span(found);
    return if (dir.len > 0) dir else "/tmp";
}

fn shareable(size: usize) Error!std.posix.fd_t {
    const fd = switch (builtin.target.os.tag) {
        .linux, .freebsd => std.posix.memfd_create("swayblur", 0) catch |err| {
            log.warn("cannot create a shared buffer: {t}", .{err});
            return error.Unavailable;
        },
        else => try unlinkedIn(runtimeDir()),
    };
    errdefer _ = std.c.close(fd);

    if (std.c.ftruncate(fd, @intCast(size)) != 0) {
        log.warn("cannot size a shared buffer to {d} bytes", .{size});
        return error.Unavailable;
    }
    return fd;
}

extern "c" fn mkostemp(template: [*:0]u8, flags: std.c.O) c_int;

fn unlinkedIn(directory: []const u8) Error!std.posix.fd_t {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const template = std.mem.printSentinel(&buffer, "{s}/swayblur-XXXXXX", .{directory}, 0) catch {
        log.warn("cannot create a shared buffer in {s}: the path is too long", .{directory});
        return error.Unavailable;
    };

    const fd = mkostemp(template.ptr, .{ .CLOEXEC = true });
    if (fd < 0) {
        log.warn("cannot create a shared buffer in {s}: {t}", .{ directory, std.c.errno(fd) });
        return error.Unavailable;
    }
    const removed = std.c.unlink(template.ptr);
    if (removed != 0) log.warn("cannot remove {s}: {t}", .{ template, std.c.errno(removed) });
    return fd;
}

fn onGlobal(
    data: ?*anyopaque,
    registry: *wl.Proxy,
    name: u32,
    interface: [*:0]const u8,
    version: u32,
) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(data.?));
    const offered = std.mem.span(interface);

    if (std.mem.eql(u8, offered, "wl_shm")) {
        self.shm = wl.bind(registry, name, &wl.wl_shm_interface, 1);
        return;
    }

    if (std.mem.eql(u8, offered, std.mem.span(screencopy.manager_interface.name))) {
        self.manager = wl.bind(registry, name, &screencopy.manager_interface, 1);
        return;
    }

    if (std.mem.eql(u8, offered, std.mem.span(imagecopy.list_interface.name))) {
        // The compositor tells of every window as soon as the list is bound.
        self.toplevel_list = wl.bind(registry, name, &imagecopy.list_interface, 1);
        if (self.toplevel_list) |list| _ = wl.wl_proxy_add_listener(list, @ptrCast(&list_listener), self);
        return;
    }
    if (std.mem.eql(u8, offered, std.mem.span(imagecopy.source_manager_interface.name))) {
        self.source_manager = wl.bind(registry, name, &imagecopy.source_manager_interface, 1);
        return;
    }
    if (std.mem.eql(u8, offered, std.mem.span(imagecopy.manager_interface.name))) {
        self.copy_manager = wl.bind(registry, name, &imagecopy.manager_interface, 1);
        return;
    }

    if (!std.mem.eql(u8, offered, "wl_output")) return;

    const proxy = wl.bind(registry, name, &wl.wl_output_interface, @min(version, 4)) orelse return;
    const bound = self.gpa.create(Bound) catch {
        wl.releaseOutput(proxy);
        return;
    };
    bound.* = .{ .owner = self, .proxy = proxy, .global = name };

    self.outputs.append(self.gpa, bound) catch {
        self.gpa.destroy(bound);
        wl.releaseOutput(proxy);
        return;
    };
    _ = wl.wl_proxy_add_listener(proxy, @ptrCast(&output_listener), bound);
}

/// An output unplugged is let go, so that it is not taken for one plugged in
/// again under the same name.
fn onGlobalRemove(data: ?*anyopaque, _: *wl.Proxy, name: u32) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(data.?));
    for (self.outputs.items, 0..) |bound, index| {
        if (bound.global != name) continue;
        _ = self.outputs.orderedRemove(index);
        bound.name.deinit(self.gpa);
        wl.releaseOutput(bound.proxy);
        self.gpa.destroy(bound);
        return;
    }
}

const registry_listener: wl.RegistryListener = .{
    .global = &onGlobal,
    .global_remove = &onGlobalRemove,
};

fn onOutputGeometry(
    data: ?*anyopaque,
    _: *wl.Proxy,
    _: i32,
    _: i32,
    _: i32,
    _: i32,
    _: i32,
    _: [*:0]const u8,
    _: [*:0]const u8,
    transform: i32,
) callconv(.c) void {
    const self: *Bound = @ptrCast(@alignCast(data.?));
    self.transform = .of(transform);
}

fn onOutputMode(_: ?*anyopaque, _: *wl.Proxy, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}

fn onOutputDone(_: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {}

fn onOutputScale(_: ?*anyopaque, _: *wl.Proxy, _: i32) callconv(.c) void {}

fn onOutputName(data: ?*anyopaque, _: *wl.Proxy, name: [*:0]const u8) callconv(.c) void {
    const self: *Bound = @ptrCast(@alignCast(data.?));

    self.name.clearRetainingCapacity();
    self.name.appendSlice(self.owner.gpa, std.mem.span(name)) catch |err| {
        log.warn("cannot keep the name of an output: {t}", .{err});
    };
}

fn onOutputDescription(_: ?*anyopaque, _: *wl.Proxy, _: [*:0]const u8) callconv(.c) void {}

const output_listener: wl.OutputListener = .{
    .geometry = &onOutputGeometry,
    .mode = &onOutputMode,
    .done = &onOutputDone,
    .scale = &onOutputScale,
    .name = &onOutputName,
    .description = &onOutputDescription,
};

fn onFrameBuffer(
    data: ?*anyopaque,
    _: *wl.Proxy,
    format: u32,
    width: u32,
    height: u32,
    stride: u32,
) callconv(.c) void {
    const self: *Pending = @ptrCast(@alignCast(data.?));
    self.format = format;
    self.width = width;
    self.height = height;
    self.stride = stride;
    self.described = true;
}

fn onFrameFlags(data: ?*anyopaque, _: *wl.Proxy, flags: u32) callconv(.c) void {
    const self: *Pending = @ptrCast(@alignCast(data.?));
    self.flags = flags;
}

fn onFrameReady(data: ?*anyopaque, _: *wl.Proxy, _: u32, _: u32, _: u32) callconv(.c) void {
    const self: *Pending = @ptrCast(@alignCast(data.?));
    self.copied = true;
}

fn onFrameFailed(data: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {
    const self: *Pending = @ptrCast(@alignCast(data.?));
    self.broken = true;
}

const frame_listener: screencopy.FrameListener = .{
    .buffer = &onFrameBuffer,
    .flags = &onFrameFlags,
    .ready = &onFrameReady,
    .failed = &onFrameFailed,
};

fn onToplevel(data: ?*anyopaque, _: *wl.Proxy, handle: *wl.Proxy) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(data.?));
    const made = self.gpa.create(Toplevel) catch {
        imagecopy.destroyHandle(handle);
        return;
    };
    made.* = .{ .owner = self, .proxy = handle };
    self.toplevels.append(self.gpa, made) catch {
        self.gpa.destroy(made);
        imagecopy.destroyHandle(handle);
        return;
    };
    _ = wl.wl_proxy_add_listener(handle, @ptrCast(&handle_listener), made);
}

fn onListFinished(_: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {}

const list_listener: imagecopy.ListListener = .{ .toplevel = &onToplevel, .finished = &onListFinished };

fn onToplevelClosed(data: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {
    const self: *Toplevel = @ptrCast(@alignCast(data.?));
    self.closed = true;
}

fn onToplevelDone(_: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {}

fn onToplevelText(_: ?*anyopaque, _: *wl.Proxy, _: [*:0]const u8) callconv(.c) void {}

fn onToplevelIdentifier(data: ?*anyopaque, _: *wl.Proxy, identifier: [*:0]const u8) callconv(.c) void {
    const self: *Toplevel = @ptrCast(@alignCast(data.?));
    self.identifier = .of(std.mem.span(identifier));
}

const handle_listener: imagecopy.HandleListener = .{
    .closed = &onToplevelClosed,
    .done = &onToplevelDone,
    .title = &onToplevelText,
    .app_id = &onToplevelText,
    .identifier = &onToplevelIdentifier,
};

fn onSessionSize(data: ?*anyopaque, _: *wl.Proxy, width: u32, height: u32) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    // A new size is told again in full, then done; a frame of the old size fails meanwhile.
    if (self.described and (width != self.width or height != self.height)) self.broken = true;
    self.width = width;
    self.height = height;
}

fn onSessionFormat(data: ?*anyopaque, _: *wl.Proxy, format: u32) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    if (self.described or layoutOf(@fromBackingInt(format)) == null) return;
    // The first readable format offered is taken; an opaque one is as good as any.
    if (self.format == null) self.format = format;
}

fn onSessionDevice(_: ?*anyopaque, _: *wl.Proxy, _: *const anyopaque) callconv(.c) void {}

fn onSessionDmabuf(_: ?*anyopaque, _: *wl.Proxy, _: u32, _: *const anyopaque) callconv(.c) void {}

fn onSessionDone(data: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    self.described = true;
}

fn onSessionStopped(data: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    self.stopped = true;
}

const session_listener: imagecopy.SessionListener = .{
    .buffer_size = &onSessionSize,
    .shm_format = &onSessionFormat,
    .dmabuf_device = &onSessionDevice,
    .dmabuf_format = &onSessionDmabuf,
    .done = &onSessionDone,
    .stopped = &onSessionStopped,
};

fn onWatchTransform(data: ?*anyopaque, _: *wl.Proxy, transform: u32) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    // A window handed over turned is not read; it is taken again later.
    if (transform != 0) self.broken = true;
}

fn onWatchDamage(_: ?*anyopaque, _: *wl.Proxy, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}

fn onWatchTime(_: ?*anyopaque, _: *wl.Proxy, _: u32, _: u32, _: u32) callconv(.c) void {}

fn onWatchReady(data: ?*anyopaque, _: *wl.Proxy) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    self.copied = true;
    self.fresh = true;
}

fn onWatchFailed(data: ?*anyopaque, _: *wl.Proxy, _: u32) callconv(.c) void {
    const self: *Watch = @ptrCast(@alignCast(data.?));
    self.broken = true;
}

const watch_frame_listener: imagecopy.FrameListener = .{
    .transform = &onWatchTransform,
    .damage = &onWatchDamage,
    .presentation_time = &onWatchTime,
    .ready = &onWatchReady,
    .failed = &onWatchFailed,
};

const testing = std.testing;

fn tmpRoot(tmp: *const testing.TmpDir, buffer: []u8) !usize {
    switch (builtin.target.os.tag) {
        .netbsd, .openbsd => {
            var name: [64]u8 = undefined;
            const relative = try std.mem.print(&name, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
            return std.Io.Dir.cwd().realPathFile(testing.io, relative, buffer);
        },
        else => return tmp.dir.realPath(testing.io, buffer),
    }
}

test "an output is found by name, the one plugged in last first, with its registry name" {
    const gpa = testing.allocator;
    var self: Capture = .{ .gpa = gpa, .io = testing.io, .link = undefined, .registry = undefined };
    defer {
        for (self.outputs.items) |bound| {
            bound.name.deinit(gpa);
            gpa.destroy(bound);
        }
        self.outputs.deinit(gpa);
    }
    // Stand-ins for the proxies, never sent to.
    var proxies: [2]u8 = undefined;
    for ([_]u32{ 7, 12 }, &proxies) |global, *proxy| {
        const bound = try gpa.create(Bound);
        bound.* = .{ .owner = &self, .proxy = @ptrCast(proxy), .global = global };
        try self.outputs.append(gpa, bound);
        try bound.name.appendSlice(gpa, "DP-1");
    }

    try testing.expectEqual(12, self.outputNamed("DP-1").?.global);
    try testing.expectEqual(null, self.outputNamed("HDMI-A-1"));
}

test "a frame is read only in a known format, with room for every pixel of a row" {
    const fine: Pending = .{
        .format = @backingInt(wl.Format.xrgb8888),
        .width = 1920,
        .height = 1080,
        .stride = 7680,
    };
    try testing.expect(readable(fine));

    var narrow = fine;
    narrow.stride = 7676;
    try testing.expect(!readable(narrow));

    var uneven = fine;
    uneven.stride = 7682;
    try testing.expect(!readable(uneven));

    var unknown = fine;
    unknown.format = 0x34325258;
    try testing.expect(!readable(unknown));

    var empty = fine;
    empty.height = 0;
    try testing.expect(!readable(empty));

    const padded: Pending = .{
        .format = @backingInt(wl.Format.argb8888),
        .width = 16,
        .height = 1_000_000,
        .stride = 4096,
    };
    try testing.expect(!readable(padded));
}

test "without memfd_create a shared buffer is a file that is removed from its folder at once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmpRoot(&tmp, &buffer);

    const fd = try unlinkedIn(buffer[0..length]);
    defer _ = std.c.close(fd);

    try testing.expectEqual(0, std.c.ftruncate(fd, 4096));
    try testing.expectEqual(4096, std.c.lseek(fd, 0, std.c.SEEK.END));

    // A FUSE mount keeps an unlinked file that is still open under a hidden name.
    var entries = tmp.dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        try testing.expect(std.mem.startsWith(u8, entry.name, ".fuse_hidden"));
    }
}

test "without memfd_create a missing runtime folder gives no shared buffer" {
    try testing.expectError(error.Unavailable, unlinkedIn("/nonexistent/swayblur"));
}

test "every format the compositors offer has a known channel order" {
    try testing.expect(!layoutOf(.argb8888).?.swapped);
    try testing.expect(!layoutOf(.xrgb8888).?.swapped);
    try testing.expect(layoutOf(.abgr8888).?.swapped);
    try testing.expect(layoutOf(.xbgr8888).?.swapped);
    try testing.expectEqual(null, layoutOf(@fromBackingInt(0x34325258)));
}
