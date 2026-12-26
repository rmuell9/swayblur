const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Needs only libc and libwayland-client.
    const core = b.addModule("swayblur", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core.linkSystemLibrary("wayland-client", .{ .use_pkg_config = .yes });

    // Paints the blur in GTK 4, and asks the compositor for it where it can.
    const gtk = b.addModule("swayblur_gtk", .{
        .root_source_file = b.path("gtk/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gtk.addImport("swayblur", core);
    gtk.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    gtk.linkSystemLibrary("wayland-client", .{ .use_pkg_config = .yes });

    const test_step = b.step("test", "Run the unit tests");
    for ([_]*std.Build.Module{ core, gtk }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
