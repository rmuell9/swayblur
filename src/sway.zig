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
    const address = std.Io.net.UnixAddress.init(path) catch return error.Unreachable;

    const stream = address.connect(io) catch return error.Refused;
    defer stream.close(io);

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
