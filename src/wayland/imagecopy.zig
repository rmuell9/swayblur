//! ext-foreign-toplevel-list-v1, ext-image-capture-source-v1 and
//! ext-image-copy-capture-v1, as far as capturing a window by itself needs.

const c = @import("c.zig");

const Interface = c.Interface;
const Message = c.Message;
const Proxy = c.Proxy;

pub extern const wl_pointer_interface: Interface;

const handle_types = [_]?*const Interface{&handle_interface};

const list_requests = [_]Message{
    .{ .name = "stop", .signature = "", .types = &c.no_types },
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

const list_events = [_]Message{
    .{ .name = "toplevel", .signature = "n", .types = &handle_types },
    .{ .name = "finished", .signature = "", .types = &c.no_types },
};

pub const list_interface: Interface = .{
    .name = "ext_foreign_toplevel_list_v1",
    .version = 1,
    .method_count = list_requests.len,
    .methods = &list_requests,
    .event_count = list_events.len,
    .events = &list_events,
};

const handle_requests = [_]Message{
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

const handle_events = [_]Message{
    .{ .name = "closed", .signature = "", .types = &c.no_types },
    .{ .name = "done", .signature = "", .types = &c.no_types },
    .{ .name = "title", .signature = "s", .types = &c.no_types },
    .{ .name = "app_id", .signature = "s", .types = &c.no_types },
    .{ .name = "identifier", .signature = "s", .types = &c.no_types },
};

pub const handle_interface: Interface = .{
    .name = "ext_foreign_toplevel_handle_v1",
    .version = 1,
    .method_count = handle_requests.len,
    .methods = &handle_requests,
    .event_count = handle_events.len,
    .events = &handle_events,
};

const source_requests = [_]Message{
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

pub const source_interface: Interface = .{
    .name = "ext_image_capture_source_v1",
    .version = 1,
    .method_count = source_requests.len,
    .methods = &source_requests,
    .event_count = 0,
    .events = null,
};

const create_source_types = [_]?*const Interface{ &source_interface, &handle_interface };

const source_manager_requests = [_]Message{
    .{ .name = "create_source", .signature = "no", .types = &create_source_types },
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

pub const source_manager_interface: Interface = .{
    .name = "ext_foreign_toplevel_image_capture_source_manager_v1",
    .version = 1,
    .method_count = source_manager_requests.len,
    .methods = &source_manager_requests,
    .event_count = 0,
    .events = null,
};

const create_session_types = [_]?*const Interface{ &session_interface, &source_interface, null };
const create_cursor_session_types = [_]?*const Interface{ &cursor_session_interface, &source_interface, &wl_pointer_interface };

const manager_requests = [_]Message{
    .{ .name = "create_session", .signature = "nou", .types = &create_session_types },
    .{ .name = "create_pointer_cursor_session", .signature = "noo", .types = &create_cursor_session_types },
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

pub const manager_interface: Interface = .{
    .name = "ext_image_copy_capture_manager_v1",
    .version = 1,
    .method_count = manager_requests.len,
    .methods = &manager_requests,
    .event_count = 0,
    .events = null,
};

const frame_types = [_]?*const Interface{&frame_interface};

const session_requests = [_]Message{
    .{ .name = "create_frame", .signature = "n", .types = &frame_types },
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
};

const session_events = [_]Message{
    .{ .name = "buffer_size", .signature = "uu", .types = &c.no_types },
    .{ .name = "shm_format", .signature = "u", .types = &c.no_types },
    .{ .name = "dmabuf_device", .signature = "a", .types = &c.no_types },
    .{ .name = "dmabuf_format", .signature = "ua", .types = &c.no_types },
    .{ .name = "done", .signature = "", .types = &c.no_types },
    .{ .name = "stopped", .signature = "", .types = &c.no_types },
};

pub const session_interface: Interface = .{
    .name = "ext_image_copy_capture_session_v1",
    .version = 1,
    .method_count = session_requests.len,
    .methods = &session_requests,
    .event_count = session_events.len,
    .events = &session_events,
};

const attach_types = [_]?*const Interface{&c.wl_buffer_interface};

const frame_requests = [_]Message{
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
    .{ .name = "attach_buffer", .signature = "o", .types = &attach_types },
    .{ .name = "damage_buffer", .signature = "iiii", .types = &c.no_types },
    .{ .name = "capture", .signature = "", .types = &c.no_types },
};

const frame_events = [_]Message{
    .{ .name = "transform", .signature = "u", .types = &c.no_types },
    .{ .name = "damage", .signature = "iiii", .types = &c.no_types },
    .{ .name = "presentation_time", .signature = "uuu", .types = &c.no_types },
    .{ .name = "ready", .signature = "", .types = &c.no_types },
    .{ .name = "failed", .signature = "u", .types = &c.no_types },
};

pub const frame_interface: Interface = .{
    .name = "ext_image_copy_capture_frame_v1",
    .version = 1,
    .method_count = frame_requests.len,
    .methods = &frame_requests,
    .event_count = frame_events.len,
    .events = &frame_events,
};

const cursor_session_types = [_]?*const Interface{&session_interface};

const cursor_session_requests = [_]Message{
    .{ .name = "destroy", .signature = "", .types = &c.no_types },
    .{ .name = "get_capture_session", .signature = "n", .types = &cursor_session_types },
};

const cursor_session_events = [_]Message{
    .{ .name = "enter", .signature = "", .types = &c.no_types },
    .{ .name = "leave", .signature = "", .types = &c.no_types },
    .{ .name = "position", .signature = "ii", .types = &c.no_types },
    .{ .name = "hotspot", .signature = "ii", .types = &c.no_types },
};

pub const cursor_session_interface: Interface = .{
    .name = "ext_image_copy_capture_cursor_session_v1",
    .version = 1,
    .method_count = cursor_session_requests.len,
    .methods = &cursor_session_requests,
    .event_count = cursor_session_events.len,
    .events = &cursor_session_events,
};

pub const ListListener = extern struct {
    toplevel: *const fn (data: ?*anyopaque, list: *Proxy, handle: *Proxy) callconv(.c) void,
    finished: *const fn (data: ?*anyopaque, list: *Proxy) callconv(.c) void,
};

pub const HandleListener = extern struct {
    closed: *const fn (data: ?*anyopaque, handle: *Proxy) callconv(.c) void,
    done: *const fn (data: ?*anyopaque, handle: *Proxy) callconv(.c) void,
    title: *const fn (data: ?*anyopaque, handle: *Proxy, title: [*:0]const u8) callconv(.c) void,
    app_id: *const fn (data: ?*anyopaque, handle: *Proxy, app_id: [*:0]const u8) callconv(.c) void,
    identifier: *const fn (data: ?*anyopaque, handle: *Proxy, identifier: [*:0]const u8) callconv(.c) void,
};

pub const SessionListener = extern struct {
    buffer_size: *const fn (data: ?*anyopaque, session: *Proxy, width: u32, height: u32) callconv(.c) void,
    shm_format: *const fn (data: ?*anyopaque, session: *Proxy, format: u32) callconv(.c) void,
    dmabuf_device: *const fn (data: ?*anyopaque, session: *Proxy, device: *const anyopaque) callconv(.c) void,
    dmabuf_format: *const fn (data: ?*anyopaque, session: *Proxy, format: u32, modifiers: *const anyopaque) callconv(.c) void,
    done: *const fn (data: ?*anyopaque, session: *Proxy) callconv(.c) void,
    stopped: *const fn (data: ?*anyopaque, session: *Proxy) callconv(.c) void,
};

pub const FrameListener = extern struct {
    transform: *const fn (data: ?*anyopaque, frame: *Proxy, transform: u32) callconv(.c) void,
    damage: *const fn (data: ?*anyopaque, frame: *Proxy, x: i32, y: i32, width: i32, height: i32) callconv(.c) void,
    presentation_time: *const fn (data: ?*anyopaque, frame: *Proxy, high: u32, low: u32, nanoseconds: u32) callconv(.c) void,
    ready: *const fn (data: ?*anyopaque, frame: *Proxy) callconv(.c) void,
    failed: *const fn (data: ?*anyopaque, frame: *Proxy, reason: u32) callconv(.c) void,
};

/// Asks for no cursor in what is captured.
pub const no_options: u32 = 0;

pub fn destroyList(list: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(list, 1, null, c.wl_proxy_get_version(list), c.marshal_destroy);
}

pub fn destroyHandle(handle: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(handle, 0, null, c.wl_proxy_get_version(handle), c.marshal_destroy);
}

pub fn createSource(manager: *Proxy, handle: *Proxy) ?*Proxy {
    return c.wl_proxy_marshal_flags(
        manager,
        0,
        &source_interface,
        c.wl_proxy_get_version(manager),
        0,
        @as(?*anyopaque, null),
        handle,
    );
}

pub fn destroySource(source: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(source, 0, null, c.wl_proxy_get_version(source), c.marshal_destroy);
}

pub fn destroySourceManager(manager: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(manager, 1, null, c.wl_proxy_get_version(manager), c.marshal_destroy);
}

pub fn createSession(manager: *Proxy, source: *Proxy, options: u32) ?*Proxy {
    return c.wl_proxy_marshal_flags(
        manager,
        0,
        &session_interface,
        c.wl_proxy_get_version(manager),
        0,
        @as(?*anyopaque, null),
        source,
        options,
    );
}

pub fn destroyManager(manager: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(manager, 2, null, c.wl_proxy_get_version(manager), c.marshal_destroy);
}

pub fn createFrame(session: *Proxy) ?*Proxy {
    return c.wl_proxy_marshal_flags(
        session,
        0,
        &frame_interface,
        c.wl_proxy_get_version(session),
        0,
        @as(?*anyopaque, null),
    );
}

pub fn destroySession(session: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(session, 1, null, c.wl_proxy_get_version(session), c.marshal_destroy);
}

pub fn destroyFrame(frame: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(frame, 0, null, c.wl_proxy_get_version(frame), c.marshal_destroy);
}

pub fn attachBuffer(frame: *Proxy, buffer: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(frame, 1, null, c.wl_proxy_get_version(frame), 0, buffer);
}

pub fn damageBuffer(frame: *Proxy, x: i32, y: i32, width: i32, height: i32) void {
    _ = c.wl_proxy_marshal_flags(frame, 2, null, c.wl_proxy_get_version(frame), 0, x, y, width, height);
}

pub fn captureFrame(frame: *Proxy) void {
    _ = c.wl_proxy_marshal_flags(frame, 3, null, c.wl_proxy_get_version(frame), 0);
}
