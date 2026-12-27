//! The few sway IPC queries the static blur needs: the outputs, the tree, and
//! where in it a process's window sits.

const std = @import("std");
const box = @import("box.zig");

const Allocator = std.mem.Allocator;

const max_reply = 8 << 20;
const magic = "i3-ipc";
const header_len = magic.len + 8;

pub const Message = enum(u32) {
    run_command = 0,
    subscribe = 2,
    get_outputs = 3,
    get_tree = 4,
};

/// Names the application whose windows a backdrop must not capture: another
/// window of the same app that is about to close darkens what lies under it.
pub const Identity = struct {
    /// The sway `app_id` of the application's windows.
    app_id: []const u8,
    /// A window wearing a mark with this prefix stays open, so it is not closing.
    staying_mark: ?[]const u8 = null,
};

pub const Window = struct {
    id: i64,
    pid: i32,
    name: []const u8,
    app_id: []const u8,
    rect: box.Box,
    visible: bool,
    staying: bool = false,
};

pub fn collect(
    arena: Allocator,
    node: std.json.Value,
    staying_mark: ?[]const u8,
    out: *std.ArrayList(Window),
) Allocator.Error!void {
    const fields = switch (node) {
        .object => |object| object,
        else => return,
    };

    if (windowOf(fields, staying_mark)) |window| try out.append(arena, window);

    for ([_][]const u8{ "nodes", "floating_nodes" }) |branch| {
        const children = fields.get(branch) orelse continue;
        const items = switch (children) {
            .array => |array| array.items,
            else => continue,
        };
        for (items) |child| try collect(arena, child, staying_mark, out);
    }
}

fn windowOf(fields: std.json.ObjectMap, staying_mark: ?[]const u8) ?Window {
    const pid = switch (fields.get("pid") orelse return null) {
        .integer => |value| value,
        else => return null,
    };

    const id = switch (fields.get("id") orelse return null) {
        .integer => |value| value,
        else => return null,
    };

    return .{
        .id = id,
        .pid = std.math.cast(i32, pid) orelse return null,
        .name = text(fields, "name"),
        .app_id = appId(fields),
        .rect = rectOf(fields),
        .visible = flag(fields, "visible"),
        .staying = if (staying_mark) |prefix| marked(fields, prefix) else false,
    };
}

fn marked(fields: std.json.ObjectMap, prefix: []const u8) bool {
    const marks = switch (fields.get("marks") orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    for (marks) |mark| {
        switch (mark) {
            .string => |name| if (std.mem.startsWith(u8, name, prefix)) return true,
            else => {},
        }
    }
    return false;
}

fn rectOf(fields: std.json.ObjectMap) box.Box {
    const found = switch (fields.get("rect") orelse return .{ .x = 0, .y = 0, .width = 0, .height = 0 }) {
        .object => |object| object,
        else => return .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    };

    return .{
        .x = number(found, "x"),
        .y = number(found, "y"),
        .width = number(found, "width"),
        .height = number(found, "height"),
    };
}

fn number(fields: std.json.ObjectMap, key: []const u8) i32 {
    return switch (fields.get(key) orelse return 0) {
        .integer => |value| std.math.cast(i32, value) orelse 0,
        else => 0,
    };
}

fn flag(fields: std.json.ObjectMap, key: []const u8) bool {
    return switch (fields.get(key) orelse return false) {
        .bool => |value| value,
        else => false,
    };
}

fn appId(fields: std.json.ObjectMap) []const u8 {
    const found = text(fields, "app_id");
    if (found.len > 0) return found;

    const properties = switch (fields.get("window_properties") orelse return "") {
        .object => |object| object,
        else => return "",
    };
    return text(properties, "class");
}

fn text(fields: std.json.ObjectMap, key: []const u8) []const u8 {
    return switch (fields.get(key) orelse return "") {
        .string => |value| value,
        else => "",
    };
}

pub const Output = struct {
    name: []const u8,
    rect: box.Box,
};

pub fn focusedOutput(listed: std.json.Value) ?Output {
    const items = switch (listed) {
        .array => |array| array.items,
        else => return null,
    };

    for (items) |item| {
        const fields = switch (item) {
            .object => |object| object,
            else => continue,
        };
        if (!flag(fields, "focused")) continue;
        return .{ .name = text(fields, "name"), .rect = rectOf(fields) };
    }
    return null;
}

pub fn outputAt(listed: std.json.Value, x: i32, y: i32) ?Output {
    const root = switch (listed) {
        .object => |object| object,
        else => return null,
    };
    const items = switch (root.get("nodes") orelse return null) {
        .array => |array| array.items,
        else => return null,
    };

    for (items) |item| {
        const fields = switch (item) {
            .object => |object| object,
            else => continue,
        };
        if (!std.mem.eql(u8, text(fields, "type"), "output")) continue;
        if (std.mem.startsWith(u8, text(fields, "name"), "__")) continue;
        const rect = rectOf(fields);
        if (x >= rect.x and y >= rect.y and x < rect.x + rect.width and y < rect.y + rect.height) {
            return .{ .name = text(fields, "name"), .rect = rect };
        }
    }
    return null;
}

pub const Place = struct {
    window: box.Box,
    output: Output,
    /// The workspace the window is on.
    workspace: []const u8,
    /// Every other visible window, in the order sway stacks them, bottom first.
    views: []const View,
};

/// A visible window other than the one looked for.
pub const View = struct {
    /// The container, borders and title included, in layout coordinates.
    rect: box.Box,
    /// Where the window's own content is, in layout coordinates: what a capture of it holds.
    content: box.Box,
    /// Its ext-foreign-toplevel identifier, empty if sway gave none.
    identifier: []const u8,
    /// Whether sway draws it under the window looked for: before it on the same workspace.
    below: bool,
};

/// Where the first window of `pid` that has a rectangle is, the output under
/// its middle, its workspace and the other visible windows, read straight
/// from a `get_tree` reply: nothing else in the tree is kept.
/// Names point into `reply`, or into `scratch` where they had escapes.
pub fn place(scratch: Allocator, reply: []const u8, pid: i32) ?Place {
    var scanner = std.json.Scanner.initCompleteInput(scratch, reply);
    defer scanner.deinit();
    var walk: Walk = .{ .scanner = &scanner, .scratch = scratch, .pid = pid };

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;
    walk.node(0) catch return null;

    const window = walk.window orelse return null;
    const x = window.x + @divTrunc(window.width, 2);
    const y = window.y + @divTrunc(window.height, 2);
    for (walk.outputs.items) |output| {
        const rect = output.rect;
        if (x >= rect.x and y >= rect.y and x < rect.x + rect.width and y < rect.y + rect.height) {
            return .{ .window = window, .output = output, .workspace = walk.home, .views = walk.views.items };
        }
    }
    return null;
}

const Walk = struct {
    scanner: *std.json.Scanner,
    scratch: Allocator,
    pid: i32,
    window: ?box.Box = null,
    outputs: std.ArrayList(Output) = .empty,
    views: std.ArrayList(View) = .empty,
    /// The workspace being walked, and the one the window was found on.
    workspace: []const u8 = "",
    home: []const u8 = "",
    /// Windows before this one on the window's workspace are under it.
    workspace_start: usize = 0,

    const Failure = std.json.Scanner.AllocError || std.json.Scanner.PeekError || error{Malformed};

    /// From after a node's `{` through its `}`; the root is at depth 0, the
    /// outputs at 1, their workspaces at 2. Sway puts a node's type and name
    /// before its children, and its pid and visibility after them.
    fn node(self: *Walk, depth: usize) Failure!void {
        var kind: []const u8 = "";
        var name: []const u8 = "";
        var pid: ?i64 = null;
        var visible = false;
        var identifier: []const u8 = "";
        var rect: box.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        var inner: box.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

        while (true) {
            const key = switch (try self.scanner.nextAlloc(self.scratch, .alloc_if_needed)) {
                .object_end => break,
                .string, .allocated_string => |word| word,
                else => return error.Malformed,
            };
            if (std.mem.eql(u8, key, "nodes") or std.mem.eql(u8, key, "floating_nodes")) {
                if (depth == 2 and std.mem.eql(u8, kind, "workspace") and !std.mem.eql(u8, name, self.workspace)) {
                    self.workspace = name;
                    self.workspace_start = self.views.items.len;
                }
                try self.children(depth + 1);
            } else if (std.mem.eql(u8, key, "rect")) {
                rect = try self.readRect();
            } else if (std.mem.eql(u8, key, "window_rect")) {
                inner = try self.readRect();
            } else if (std.mem.eql(u8, key, "pid")) {
                pid = try self.readInteger();
            } else if (std.mem.eql(u8, key, "visible")) {
                visible = try self.scanner.peekNextTokenType() == .true;
                try self.scanner.skipValue();
            } else if (std.mem.eql(u8, key, "foreign_toplevel_identifier")) {
                identifier = try self.readString();
            } else if (depth <= 2 and std.mem.eql(u8, key, "type")) {
                kind = try self.readString();
            } else if (depth <= 2 and std.mem.eql(u8, key, "name")) {
                name = try self.readString();
            } else {
                try self.scanner.skipValue();
            }
        }

        if (pid != null and !rect.empty()) {
            if (self.window == null and pid == self.pid) {
                self.window = rect;
                self.home = self.workspace;
                // What came before on another workspace is under nothing of this one.
                for (self.views.items[0..self.workspace_start]) |*view| view.below = false;
            } else if (visible) {
                try self.views.append(self.scratch, .{
                    .rect = rect,
                    .content = .{ .x = rect.x + inner.x, .y = rect.y + inner.y, .width = inner.width, .height = inner.height },
                    .identifier = identifier,
                    .below = self.window == null,
                });
            }
        }
        if (depth == 1 and std.mem.eql(u8, kind, "output") and !std.mem.startsWith(u8, name, "__")) {
            try self.outputs.append(self.scratch, .{ .name = name, .rect = rect });
        }
    }

    fn children(self: *Walk, depth: usize) Failure!void {
        if (try self.scanner.next() != .array_begin) return error.Malformed;
        while (true) {
            switch (try self.scanner.peekNextTokenType()) {
                .array_end => {
                    _ = try self.scanner.next();
                    return;
                },
                .object_begin => {
                    _ = try self.scanner.next();
                    try self.node(depth);
                },
                else => try self.scanner.skipValue(),
            }
        }
    }

    fn readRect(self: *Walk) Failure!box.Box {
        var rect: box.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        if (try self.scanner.peekNextTokenType() != .object_begin) {
            try self.scanner.skipValue();
            return rect;
        }
        _ = try self.scanner.next();
        while (true) {
            const key = switch (try self.scanner.nextAlloc(self.scratch, .alloc_if_needed)) {
                .object_end => return rect,
                .string, .allocated_string => |word| word,
                else => return error.Malformed,
            };
            const value = std.math.cast(i32, try self.readInteger() orelse 0) orelse 0;
            if (std.mem.eql(u8, key, "x")) rect.x = value;
            if (std.mem.eql(u8, key, "y")) rect.y = value;
            if (std.mem.eql(u8, key, "width")) rect.width = value;
            if (std.mem.eql(u8, key, "height")) rect.height = value;
        }
    }

    fn readInteger(self: *Walk) Failure!?i64 {
        if (try self.scanner.peekNextTokenType() != .number) {
            try self.scanner.skipValue();
            return null;
        }
        return switch (try self.scanner.next()) {
            .number => |digits| std.fmt.parseInt(i64, digits, 10) catch null,
            else => null,
        };
    }

    fn readString(self: *Walk) Failure![]const u8 {
        if (try self.scanner.peekNextTokenType() != .string) {
            try self.scanner.skipValue();
            return "";
        }
        return switch (try self.scanner.nextAlloc(self.scratch, .alloc_if_needed)) {
            .string, .allocated_string => |word| word,
            else => "",
        };
    }
};

pub fn rectOfPid(windows: []const Window, pid: i32) ?box.Box {
    for (windows) |window| {
        if (window.pid == pid and !window.rect.empty()) return window.rect;
    }
    return null;
}

/// A visible window of the same application, other than `pid`'s, that will
/// close and meets `rect`.
pub fn closingOver(windows: []const Window, pid: i32, app_id: []const u8, rect: box.Box) ?box.Box {
    for (windows) |window| {
        if (window.pid == pid or window.staying or !window.visible) continue;
        if (std.mem.eql(u8, window.app_id, app_id) and window.rect.meets(rect)) return window.rect;
    }
    return null;
}

fn frame(buffer: *[header_len]u8, kind: Message, length: u32) void {
    @memcpy(buffer[0..magic.len], magic);
    std.mem.writeInt(u32, buffer[magic.len..][0..4], length, .little);
    std.mem.writeInt(u32, buffer[magic.len + 4 ..][0..4], @backingInt(kind), .little);
}

pub const Header = struct {
    length: u32,
    kind: u32,
};

fn parseHeader(bytes: []const u8) ?Header {
    if (bytes.len < header_len) return null;
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return null;

    return .{
        .length = std.mem.readInt(u32, bytes[magic.len..][0..4], .little),
        .kind = std.mem.readInt(u32, bytes[magic.len + 4 ..][0..4], .little),
    };
}

pub const Error = error{ Unreachable, Refused, Malformed, TooLarge } || Allocator.Error;

pub fn request(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    kind: Message,
    payload: []const u8,
) Error![]u8 {
    const stream = try open(io, path);
    defer stream.close(io);
    return exchange(gpa, io, stream, kind, payload);
}

/// A connection to sway kept open from one request to the next, since a
/// window followed through a drag is asked for many times a second.
pub const Link = struct {
    path: []const u8,
    stream: ?std.Io.net.Stream = null,

    pub fn request(self: *Link, gpa: Allocator, io: std.Io, kind: Message, payload: []const u8) Error![]u8 {
        // A connection kept from before may have been closed by sway in the meantime.
        if (self.stream) |stream| {
            if (exchange(gpa, io, stream, kind, payload)) |body| return body else |_| self.close(io);
        }
        const stream = try open(io, self.path);
        self.stream = stream;
        // A reply left half read would be taken for the next one.
        errdefer self.close(io);
        return exchange(gpa, io, stream, kind, payload);
    }

    pub fn close(self: *Link, io: std.Io) void {
        if (self.stream) |stream| stream.close(io);
        self.stream = null;
    }
};

/// A connection on which sway tells of the events named in `events`, a JSON
/// array such as `["workspace"]`. What it sends is for the caller to read.
pub fn subscribe(gpa: Allocator, io: std.Io, path: []const u8, events: []const u8) Error!std.Io.net.Stream {
    const stream = try open(io, path);
    errdefer stream.close(io);
    const body = try exchange(gpa, io, stream, .subscribe, events);
    defer gpa.free(body);
    if (std.mem.indexOf(u8, body, "true") == null) return error.Refused;
    return stream;
}

fn open(io: std.Io, path: []const u8) Error!std.Io.net.Stream {
    const address = std.Io.net.UnixAddress.init(path) catch return error.Unreachable;
    return address.connect(io) catch error.Refused;
}

fn exchange(gpa: Allocator, io: std.Io, stream: std.Io.net.Stream, kind: Message, payload: []const u8) Error![]u8 {
    var head: [header_len]u8 = undefined;
    frame(&head, kind, @intCast(payload.len));

    var sending: [header_len]u8 = undefined;
    var out = stream.writer(io, &sending);
    out.interface.writeAll(&head) catch return error.Refused;
    out.interface.writeAll(payload) catch return error.Refused;
    out.interface.flush() catch return error.Refused;

    var receiving: [header_len]u8 = undefined;
    var in = stream.reader(io, &receiving);

    var reply: [header_len]u8 = undefined;
    in.interface.readSliceAll(&reply) catch return error.Malformed;

    const header = parseHeader(&reply) orelse return error.Malformed;
    if (header.length > max_reply) return error.TooLarge;

    const body = try gpa.alloc(u8, header.length);
    errdefer gpa.free(body);

    in.interface.readSliceAll(body) catch return error.Malformed;
    return body;
}

const testing = std.testing;

test "a request is framed the way sway expects" {
    var buffer: [header_len]u8 = undefined;
    frame(&buffer, .get_tree, 0);

    try testing.expectEqualStrings("i3-ipc", buffer[0..6]);
    try testing.expectEqual(0, std.mem.readInt(u32, buffer[6..10], .little));
    try testing.expectEqual(4, std.mem.readInt(u32, buffer[10..14], .little));

    frame(&buffer, .run_command, 15);
    try testing.expectEqual(15, std.mem.readInt(u32, buffer[6..10], .little));
    try testing.expectEqual(0, std.mem.readInt(u32, buffer[10..14], .little));
}

test "a reply header is read back" {
    var buffer: [header_len]u8 = undefined;
    frame(&buffer, .get_tree, 4436);

    const header = parseHeader(&buffer).?;
    try testing.expectEqual(4436, header.length);
    try testing.expectEqual(4, header.kind);
}

test "a header that is short or wrong is refused" {
    var buffer: [header_len]u8 = undefined;
    frame(&buffer, .get_tree, 0);

    try testing.expectEqual(null, parseHeader(buffer[0 .. header_len - 1]));

    buffer[0] = 'x';
    try testing.expectEqual(null, parseHeader(&buffer));
}

fn walked(arena: Allocator, source: []const u8) []const Window {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, source, .{}) catch unreachable;
    var found: std.ArrayList(Window) = .empty;
    collect(arena, parsed.value, null, &found) catch unreachable;
    return found.items;
}

const tree =
    \\{"type":"root","name":"root","nodes":[
    \\  {"type":"output","name":"HEADLESS-1","nodes":[
    \\    {"type":"workspace","name":"1","nodes":[
    \\      {"id":5,"type":"con","name":"Find Files/Folders","app_id":"org.kde.kfind","pid":131633,
    \\       "visible":true,"rect":{"x":0,"y":0,"width":640,"height":800}},
    \\      {"id":7,"type":"con","name":"Xterm","app_id":null,"pid":900,"visible":false,
    \\       "rect":{"x":640,"y":0,"width":640,"height":800},
    \\       "window_properties":{"class":"XTerm","instance":"xterm"}}
    \\    ],"floating_nodes":[
    \\      {"id":9,"type":"con","name":"Floater","app_id":"foot","pid":901,"visible":true,
    \\       "rect":{"x":100,"y":100,"width":400,"height":300}}
    \\    ]}
    \\  ]}
    \\]}
;

test "the tree walk finds windows at any depth, floating ones too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const found = walked(arena.allocator(), tree);

    try testing.expectEqual(3, found.len);
    try testing.expectEqual(5, found[0].id);
    try testing.expectEqualStrings("org.kde.kfind", found[0].app_id);
    try testing.expectEqual(131633, found[0].pid);
    try testing.expectEqualStrings("XTerm", found[1].app_id);
    try testing.expectEqualStrings("foot", found[2].app_id);
}

test "a window carries its rectangle and whether it is shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const found = walked(arena.allocator(), tree);

    try testing.expect(found[0].visible);
    try testing.expectEqual(640, found[0].rect.width);
    try testing.expectEqual(800, found[0].rect.height);
    try testing.expect(!found[1].visible);
    try testing.expectEqual(100, found[2].rect.x);

    const bare = walked(arena.allocator(),
        \\{"id":3,"type":"con","name":"Bare","app_id":"none","pid":7}
    );
    try testing.expect(bare[0].rect.empty());
    try testing.expect(!bare[0].visible);
}

const outputs =
    \\[{"name":"DP-1","active":true,"focused":false,"rect":{"x":0,"y":0,"width":2560,"height":1440}},
    \\ {"name":"HEADLESS-1","active":true,"focused":true,"rect":{"x":2560,"y":0,"width":1920,"height":1080}}]
;

test "the focused output is the one sway marks" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, outputs, .{});
    defer parsed.deinit();

    const found = focusedOutput(parsed.value).?;
    try testing.expectEqualStrings("HEADLESS-1", found.name);
    try testing.expectEqual(2560, found.rect.x);
    try testing.expectEqual(1920, found.rect.width);
    try testing.expectEqual(1080, found.rect.height);

    const none = try std.json.parseFromSlice(std.json.Value, testing.allocator, "[{\"name\":\"DP-1\",\"focused\":false}]", .{});
    defer none.deinit();
    try testing.expectEqual(null, focusedOutput(none.value));
}

test "a point lies on the output whose rect holds it" {
    const placed =
        \\{"type":"root","nodes":[
        \\ {"type":"output","name":"__i3","rect":{"x":0,"y":0,"width":4480,"height":1440}},
        \\ {"type":"output","name":"DP-1","rect":{"x":0,"y":0,"width":2560,"height":1440}},
        \\ {"type":"output","name":"HDMI-A-1","rect":{"x":2560,"y":0,"width":1920,"height":1080}}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, placed, .{});
    defer parsed.deinit();

    try testing.expectEqualStrings("DP-1", outputAt(parsed.value, 2559, 1439).?.name);
    try testing.expectEqualStrings("HDMI-A-1", outputAt(parsed.value, 2560, 0).?.name);
    try testing.expectEqual(null, outputAt(parsed.value, 3000, 1200));
}

test "a window is found by its pid, and one with no rectangle is passed over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const found = walked(arena.allocator(),
        \\{"type":"workspace","nodes":[
        \\  {"id":1,"app_id":"a","pid":42,"rect":{"x":0,"y":0,"width":0,"height":0}},
        \\  {"id":2,"app_id":"a","pid":42,"rect":{"x":5,"y":6,"width":7,"height":8}}
        \\]}
    );
    try testing.expectEqual(box.Box{ .x = 5, .y = 6, .width = 7, .height = 8 }, rectOfPid(found, 42).?);
    try testing.expectEqual(null, rectOfPid(found, 43));
}

test "a visible window of the same app that will close counts as closing over what it meets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const source =
        \\{"type":"workspace","nodes":[
        \\  {"id":1,"app_id":"foot","pid":10,"visible":true,"rect":{"x":0,"y":0,"width":800,"height":600}},
        \\  {"id":2,"app_id":"sysdeck","pid":20,"visible":true,"rect":{"x":100,"y":100,"width":400,"height":300}},
        \\  {"id":3,"app_id":"sysdeck","pid":30,"visible":true,"marks":["_sysdeck_staying_30"],
        \\   "rect":{"x":100,"y":100,"width":400,"height":300}},
        \\  {"id":4,"app_id":"sysdeck","pid":40,"visible":false,"rect":{"x":100,"y":100,"width":400,"height":300}}
        \\]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), source, .{});
    var found: std.ArrayList(Window) = .empty;
    try collect(arena.allocator(), parsed, "_sysdeck_staying_", &found);

    const over: box.Box = .{ .x = 300, .y = 200, .width = 400, .height = 300 };
    const apart: box.Box = .{ .x = 600, .y = 450, .width = 100, .height = 100 };
    try testing.expectEqual(found.items[1].rect, closingOver(found.items, 99, "sysdeck", over).?);
    try testing.expectEqual(null, closingOver(found.items, 20, "sysdeck", over));
    try testing.expectEqual(null, closingOver(found.items, 99, "sysdeck", apart));
    try testing.expectEqual(null, closingOver(found.items, 99, "browserselect", over));
}

test "a window's place is read straight from the tree, the same as from the parsed tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        \\{"id":1,"type":"root","name":"root","rect":{"x":0,"y":0,"width":4480,"height":1440},"nodes":[
        \\ {"id":2,"type":"output","name":"__i3","rect":{"x":0,"y":0,"width":4480,"height":1440},"nodes":[]},
        \\ {"id":3,"type":"output","name":"DP-1","rect":{"x":0,"y":0,"width":2560,"height":1440},"nodes":[
        \\   {"id":4,"type":"workspace","name":"1","rect":{"x":0,"y":0,"width":2560,"height":1440},"nodes":[
        \\     {"id":5,"type":"con","name":"esc\"aped","pid":10,"marks":["a"],"window_properties":{"class":"x"},
        \\      "rect":{"x":0,"y":0,"width":800,"height":600},"nodes":[]}
        \\   ],"floating_nodes":[
        \\     {"id":6,"type":"floating_con","name":"deck","pid":42,"rect":{"x":0,"y":0,"width":0,"height":0},"nodes":[]},
        \\     {"id":7,"type":"floating_con","name":"deck","pid":42,"percent":0.5,"focus":[],"urgent":false,
        \\      "rect":{"x":2400,"y":100,"width":400,"height":300},"nodes":[]}
        \\   ]}
        \\ ]},
        \\ {"id":8,"type":"output","name":"HDMI-A-1","rect":{"x":2560,"y":0,"width":1920,"height":1080},"nodes":[]}
        \\]}
    ;

    const found = place(arena.allocator(), source, 42).?;
    try testing.expectEqual(box.Box{ .x = 2400, .y = 100, .width = 400, .height = 300 }, found.window);
    try testing.expectEqualStrings("HDMI-A-1", found.output.name);
    try testing.expectEqual(2560, found.output.rect.x);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), source, .{});
    var windows: std.ArrayList(Window) = .empty;
    try collect(arena.allocator(), parsed, null, &windows);
    try testing.expectEqual(rectOfPid(windows.items, 42).?, found.window);
    try testing.expectEqualStrings(outputAt(parsed, 2600, 250).?.name, found.output.name);

    try testing.expectEqual(box.Box{ .x = 0, .y = 0, .width = 800, .height = 600 }, place(arena.allocator(), source, 10).?.window);
    try testing.expectEqual(null, place(arena.allocator(), source, 99));
    try testing.expectEqual(null, place(arena.allocator(), "[1,2", 42));
}

test "the windows under one are those before it on its workspace, in the order sway stacks them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        \\{"id":1,"type":"root","name":"root","rect":{"x":0,"y":0,"width":3840,"height":1080},"nodes":[
        \\ {"id":2,"type":"output","name":"DP-1","rect":{"x":0,"y":0,"width":1920,"height":1080},"nodes":[
        \\   {"id":3,"type":"workspace","name":"1","rect":{"x":0,"y":0,"width":1920,"height":1080},"nodes":[
        \\     {"id":4,"type":"con","name":"left","rect":{"x":0,"y":0,"width":960,"height":1080},
        \\      "window_rect":{"x":2,"y":24,"width":956,"height":1054},"nodes":[],"pid":10,
        \\      "foreign_toplevel_identifier":"aa","visible":true},
        \\     {"id":5,"type":"con","name":"tab","rect":{"x":960,"y":0,"width":960,"height":1080},
        \\      "window_rect":{"x":0,"y":0,"width":960,"height":1080},"nodes":[],"pid":11,
        \\      "foreign_toplevel_identifier":"hidden","visible":false}
        \\   ],"floating_nodes":[
        \\     {"id":6,"type":"floating_con","name":"under","rect":{"x":100,"y":100,"width":300,"height":200},
        \\      "window_rect":{"x":0,"y":0,"width":300,"height":200},"nodes":[],"pid":12,
        \\      "foreign_toplevel_identifier":"bb","visible":true},
        \\     {"id":7,"type":"floating_con","name":"deck","rect":{"x":200,"y":150,"width":400,"height":300},
        \\      "window_rect":{"x":0,"y":0,"width":400,"height":300},"nodes":[],"pid":42,"visible":true},
        \\     {"id":8,"type":"floating_con","name":"over","rect":{"x":500,"y":400,"width":300,"height":200},
        \\      "window_rect":{"x":0,"y":0,"width":300,"height":200},"nodes":[],"pid":13,
        \\      "foreign_toplevel_identifier":"cc","visible":true}
        \\   ]}
        \\ ]},
        \\ {"id":9,"type":"output","name":"DP-2","rect":{"x":1920,"y":0,"width":1920,"height":1080},"nodes":[
        \\   {"id":10,"type":"workspace","name":"2","rect":{"x":1920,"y":0,"width":1920,"height":1080},"nodes":[
        \\     {"id":11,"type":"con","name":"far","rect":{"x":1920,"y":0,"width":1920,"height":1080},
        \\      "window_rect":{"x":0,"y":0,"width":1920,"height":1080},"nodes":[],"pid":14,
        \\      "foreign_toplevel_identifier":"dd","visible":true}
        \\   ],"floating_nodes":[]}
        \\ ]}
        \\]}
    ;

    const found = place(arena.allocator(), source, 42).?;
    try testing.expectEqualStrings("1", found.workspace);
    try testing.expectEqual(4, found.views.len);
    try testing.expectEqualStrings("aa", found.views[0].identifier);
    try testing.expect(found.views[0].below);
    try testing.expectEqual(box.Box{ .x = 2, .y = 24, .width = 956, .height = 1054 }, found.views[0].content);
    try testing.expectEqualStrings("bb", found.views[1].identifier);
    try testing.expect(found.views[1].below);
    try testing.expectEqualStrings("cc", found.views[2].identifier);
    try testing.expect(!found.views[2].below);
    try testing.expectEqualStrings("dd", found.views[3].identifier);
    try testing.expect(!found.views[3].below);

    // A window on a later workspace has those of an earlier one under nothing of its own.
    const far = place(arena.allocator(), source, 14).?;
    try testing.expectEqualStrings("2", far.workspace);
    for (far.views) |view| try testing.expect(!view.below);
}
