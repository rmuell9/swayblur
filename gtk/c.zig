//! The handful of GLib, GDK and GTK 4 calls the backdrop makes. Hosts pass
//! their own widget pointers in, which `widget` and friends cast to these.

const wl = @import("swayblur").wayland;

pub const gboolean = c_int;
pub const gpointer = ?*anyopaque;
pub const guint = c_uint;
pub const gsize = usize;
pub const GType = usize;

pub const TRUE: gboolean = 1;
pub const FALSE: gboolean = 0;
pub const source_remove: gboolean = FALSE;
pub const source_continue: gboolean = TRUE;

pub const Widget = opaque {};
pub const Paintable = opaque {};
pub const Texture = opaque {};
pub const Bytes = opaque {};
pub const FrameClock = opaque {};
pub const Display = opaque {};
pub const Surface = opaque {};
pub const Monitor = opaque {};
pub const EventController = opaque {};

pub const graphene_rect_t = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

pub const content_fit_fill: c_uint = 0;
pub const memory_r8g8b8: c_uint = 7;

pub const TickCallback = *const fn (widget: *Widget, clock: *FrameClock, data: gpointer) callconv(.c) gboolean;
pub const SourceFunc = *const fn (data: gpointer) callconv(.c) gboolean;
pub const DestroyNotify = *const fn (data: gpointer) callconv(.c) void;
pub const Callback = *const fn () callconv(.c) void;

/// Any GtkWidget pointer, from whichever bindings the host uses.
pub fn widget(pointer: anytype) *Widget {
    return @ptrCast(pointer);
}

pub extern fn g_object_unref(object: *anyopaque) void;
pub extern fn g_object_ref(object: *anyopaque) *anyopaque;
pub extern fn g_bytes_new(data: ?*const anyopaque, size: gsize) *Bytes;
pub extern fn g_bytes_unref(bytes: *Bytes) void;
pub extern fn g_get_monotonic_time() i64;
pub extern fn g_timeout_add(interval: guint, function: SourceFunc, data: gpointer) guint;
pub extern fn g_idle_add(function: SourceFunc, data: gpointer) guint;
pub extern fn g_source_remove(tag: guint) gboolean;
pub const io_in: c_uint = 1;
pub const io_err: c_uint = 8;
pub const io_hup: c_uint = 16;
pub const FdFunc = *const fn (fd: c_int, condition: c_uint, data: gpointer) callconv(.c) gboolean;
pub extern fn g_unix_fd_add(fd: c_int, condition: c_uint, function: FdFunc, data: gpointer) guint;
pub extern fn g_type_check_instance_is_a(instance: *anyopaque, iface_type: GType) gboolean;
pub extern fn g_signal_connect_data(
    instance: *anyopaque,
    signal: [*:0]const u8,
    handler: Callback,
    data: gpointer,
    destroy: ?*const anyopaque,
    flags: c_uint,
) c_ulong;

pub fn connect(instance: *anyopaque, signal: [*:0]const u8, handler: anytype, data: gpointer) void {
    _ = g_signal_connect_data(instance, signal, @ptrCast(handler), data, null, 0);
}

pub extern fn gdk_display_get_default() ?*Display;
pub extern fn gdk_wayland_display_get_type() GType;
pub extern fn gdk_wayland_display_get_wl_display(display: *Display) ?*wl.Display;
pub extern fn gdk_wayland_surface_get_wl_surface(surface: *Surface) ?*wl.Surface;
pub extern fn gdk_display_get_monitor_at_surface(display: *Display, surface: *Surface) ?*Monitor;
pub extern fn gdk_monitor_get_refresh_rate(monitor: *Monitor) c_int;
pub extern fn gdk_memory_texture_new(
    width: c_int,
    height: c_int,
    format: c_uint,
    bytes: *Bytes,
    stride: gsize,
) *Texture;

pub extern fn gtk_get_major_version() guint;
pub extern fn gtk_get_minor_version() guint;
pub extern fn gtk_get_micro_version() guint;

pub extern fn gtk_picture_new() *Widget;
pub extern fn gtk_picture_set_content_fit(picture: *Widget, fit: c_uint) void;
pub extern fn gtk_picture_set_paintable(picture: *Widget, paintable: ?*Paintable) void;
pub extern fn gtk_picture_get_paintable(picture: *Widget) ?*Paintable;
pub extern fn gtk_fixed_new() *Widget;
pub extern fn gtk_fixed_put(fixed: *Widget, child: *Widget, x: f64, y: f64) void;
pub extern fn gtk_fixed_move(fixed: *Widget, child: *Widget, x: f64, y: f64) void;
pub extern fn gtk_overlay_add_overlay(overlay: *Widget, child: *Widget) void;
pub extern fn gtk_widget_insert_after(child: *Widget, parent: *Widget, previous: ?*Widget) void;
pub extern fn gtk_widget_add_css_class(target: *Widget, class: [*:0]const u8) void;
pub extern fn gtk_widget_set_size_request(target: *Widget, width: c_int, height: c_int) void;
pub extern fn gtk_widget_get_size_request(target: *Widget, width: ?*c_int, height: ?*c_int) void;
pub extern fn gtk_widget_set_opacity(target: *Widget, opacity: f64) void;
pub extern fn gtk_widget_get_opacity(target: *Widget) f64;
pub extern fn gtk_widget_set_visible(target: *Widget, visible: gboolean) void;
pub extern fn gtk_widget_get_visible(target: *Widget) gboolean;
pub extern fn gtk_widget_set_can_target(target: *Widget, can_target: gboolean) void;
pub extern fn gtk_widget_get_native(target: *Widget) ?*Widget;
pub extern fn gtk_widget_get_width(target: *Widget) c_int;
pub extern fn gtk_widget_get_height(target: *Widget) c_int;
pub extern fn gtk_widget_compute_bounds(target: *Widget, relative: *Widget, bounds: *graphene_rect_t) gboolean;
pub extern fn gtk_native_get_surface_transform(native: *Widget, x: *f64, y: *f64) void;
pub extern fn gtk_native_get_surface(native: *Widget) ?*Surface;
pub extern fn gtk_event_controller_motion_new() *EventController;
pub extern fn gtk_widget_add_controller(target: *Widget, controller: *EventController) void;
pub extern fn gtk_widget_remove_controller(target: *Widget, controller: *EventController) void;
pub extern fn gtk_event_controller_get_widget(controller: *EventController) ?*Widget;
pub extern fn gtk_widget_add_tick_callback(
    target: *Widget,
    callback: TickCallback,
    data: gpointer,
    notify: ?DestroyNotify,
) guint;
pub extern fn gtk_widget_remove_tick_callback(target: *Widget, id: guint) void;
