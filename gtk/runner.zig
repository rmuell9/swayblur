//! Runs a job on a worker and hands its result back on the GLib main loop,
//! and times when the next run begins.
//!
//! `Job` declares:
//!   - `Owner`, the type the runner works for, and `Result`, what a run gives;
//!   - `produce(*Owner) Result`, the work, on the worker;
//!   - `accept(*Owner, Result)`, on the main loop, which takes the result over;
//!   - `release(Allocator, Result)`, which frees a result left undelivered;
//!   - `begin(*Owner)`, on the main loop when a wait set by `after` ends.

const std = @import("std");
const c = @import("c.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.swayblur);

pub fn Runner(comptime Job: type) type {
    return struct {
        const Self = @This();

        const Delivery = struct {
            node: std.DoublyLinkedList.Node = .{},
            result: Job.Result = undefined,
        };

        gpa: Allocator,
        io: std.Io,
        owner: *Job.Owner,
        group: std.Io.Group = .init,
        /// The wait `after` set, 0 when none is.
        pending: c.guint = 0,
        stopping: bool = false,
        /// Results finished on a worker, waiting for the main loop.
        guard: std.Io.Mutex = .init,
        delivered: std.DoublyLinkedList = .{},
        /// The idle source that hands `delivered` over, 0 when none is.
        posted: c.guint = 0,

        /// Calls `Job.begin` in `milliseconds`, in place of a call still waiting.
        pub fn after(self: *Self, milliseconds: c.guint) void {
            self.cancel();
            self.pending = c.g_timeout_add(milliseconds, &onTimeout, self);
        }

        pub fn cancel(self: *Self) void {
            if (self.pending == 0) return;
            _ = c.g_source_remove(self.pending);
            self.pending = 0;
        }

        /// Runs `Job.produce` on a worker; false when it cannot be started.
        pub fn spawn(self: *Self) bool {
            const delivery = self.gpa.create(Delivery) catch {
                log.warn("cannot start a job: out of memory", .{});
                return false;
            };
            delivery.* = .{};

            self.group.concurrent(self.io, task, .{ self, delivery }) catch |err| {
                self.gpa.destroy(delivery);
                log.warn("cannot start a job: {t}", .{err});
                return false;
            };
            return true;
        }

        /// Waits for a run still going and drops every result not yet accepted.
        pub fn stop(self: *Self) void {
            self.stopping = true;
            self.cancel();
            self.group.cancel(self.io);

            if (self.posted != 0) _ = c.g_source_remove(self.posted);
            var taken = self.take();
            while (taken.popFirst()) |node| {
                const delivery = deliveryOf(node);
                Job.release(self.gpa, delivery.result);
                self.gpa.destroy(delivery);
            }
        }

        fn task(self: *Self, delivery: *Delivery) void {
            std.Io.checkCancel(self.io) catch return self.gpa.destroy(delivery);
            delivery.result = Job.produce(self.owner);
            self.post(delivery);
        }

        fn post(self: *Self, delivery: *Delivery) void {
            self.guard.lockUncancelable(self.io);
            defer self.guard.unlock(self.io);

            self.delivered.append(&delivery.node);
            if (self.posted == 0) self.posted = c.g_idle_add(&onDelivered, self);
        }

        fn take(self: *Self) std.DoublyLinkedList {
            self.guard.lockUncancelable(self.io);
            defer self.guard.unlock(self.io);

            const taken = self.delivered;
            self.delivered = .{};
            self.posted = 0;
            return taken;
        }

        fn deliveryOf(node: *std.DoublyLinkedList.Node) *Delivery {
            return @fieldParentPtr("node", node);
        }

        fn onTimeout(data: c.gpointer) callconv(.c) c.gboolean {
            const self: *Self = @ptrCast(@alignCast(data.?));
            self.pending = 0;
            if (!self.stopping) Job.begin(self.owner);
            return c.source_remove;
        }

        fn onDelivered(data: c.gpointer) callconv(.c) c.gboolean {
            const self: *Self = @ptrCast(@alignCast(data.?));
            var taken = self.take();
            while (taken.popFirst()) |node| {
                const delivery = deliveryOf(node);
                defer self.gpa.destroy(delivery);
                Job.accept(self.owner, delivery.result);
            }
            return c.source_remove;
        }
    };
}

const testing = std.testing;

extern fn g_main_context_iteration(context: ?*anyopaque, may_block: c.gboolean) c.gboolean;

const Counting = struct {
    const Owner = struct { begun: u32 = 0, accepted: ?u32 = null };
    const Result = u32;

    fn produce(_: *Owner) Result {
        return 42;
    }

    fn accept(owner: *Owner, result: Result) void {
        owner.accepted = result;
    }

    fn release(_: Allocator, _: Result) void {}

    fn begin(owner: *Owner) void {
        owner.begun += 1;
    }
};

test "a run's result is handed back on the main loop, and a wait ends in a begin" {
    var owner: Counting.Owner = .{};
    var runner: Runner(Counting) = .{ .gpa = testing.allocator, .io = testing.io, .owner = &owner };
    defer runner.stop();

    try testing.expect(runner.spawn());
    while (owner.accepted == null) _ = g_main_context_iteration(null, c.TRUE);
    try testing.expectEqual(42, owner.accepted.?);

    runner.after(0);
    try testing.expect(runner.pending != 0);
    while (owner.begun == 0) _ = g_main_context_iteration(null, c.TRUE);
    try testing.expectEqual(0, runner.pending);
}
