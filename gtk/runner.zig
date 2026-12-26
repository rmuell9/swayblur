//! Runs a job on a worker and hands its result back on the GLib main loop.

const std = @import("std");
const c = @import("c.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.swayblur);

pub fn Runner(comptime Job: type) type {
    return struct {
        const Self = @This();

        const Delivery = struct {
            node: std.DoublyLinkedList.Node = .{},
            at: usize,
            member: Job.Member,
            generation: u64,
            result: Job.Result = undefined,
        };

        gpa: Allocator,
        io: std.Io,
        group: std.Io.Group = .init,
        generation: std.atomic.Value(u64) = .init(0),
        owner: ?*anyopaque = null,
        pending: c.guint = 0,
        stopping: bool = false,
        guard: std.Io.Mutex = .init,
        delivered: std.DoublyLinkedList = .{},
        posted: c.guint = 0,

        pub fn bump(self: *Self) u64 {
            return self.generation.fetchAdd(1, .monotonic) + 1;
        }

        pub fn current(self: *Self) u64 {
            return self.generation.load(.monotonic);
        }

        pub fn after(self: *Self, owner: *anyopaque, milliseconds: c.guint) void {
            self.cancel();
            self.owner = owner;
            self.pending = c.g_timeout_add(milliseconds, &onTimeout, self);
        }

        pub fn cancel(self: *Self) void {
            if (self.pending == 0) return;
            _ = c.g_source_remove(self.pending);
            self.pending = 0;
        }

        pub fn spawn(
            self: *Self,
            owner: *anyopaque,
            at: usize,
            member: Job.Member,
            generation: u64,
            work: Job.Work,
        ) bool {
            const delivery = self.gpa.create(Delivery) catch {
                log.warn("cannot start job {d}: out of memory", .{at});
                return false;
            };
            delivery.* = .{ .at = at, .member = member, .generation = generation };
            self.owner = owner;

            self.group.concurrent(self.io, task, .{ self, delivery, work }) catch |err| {
                self.gpa.destroy(delivery);
                log.warn("cannot start job {d}: {t}", .{ at, err });
                return false;
            };
            return true;
        }

        pub fn stop(self: *Self) void {
            self.stopping = true;
            self.cancel();
            self.group.cancel(self.io);

            if (self.posted != 0) _ = c.g_source_remove(self.posted);
            var taken = self.take();
            while (taken.popFirst()) |node| {
                const delivery = deliveryOf(node);
                Job.release(delivery.member, self.gpa, delivery.result);
                self.gpa.destroy(delivery);
            }
        }

        fn task(self: *Self, delivery: *Delivery, work: Job.Work) void {
            const member = delivery.member;
            defer Job.discard(member, self.gpa, work);

            std.Io.checkCancel(self.io) catch return self.gpa.destroy(delivery);
            // A newer generation began while this waited, so its result would be dropped.
            if (delivery.generation != self.current()) return self.gpa.destroy(delivery);

            delivery.result = Job.produce(member, self.gpa, work);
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

            const owner = self.owner orelse return c.source_remove;
            if (!self.stopping) Job.begin(owner);
            return c.source_remove;
        }

        fn onDelivered(data: c.gpointer) callconv(.c) c.gboolean {
            const self: *Self = @ptrCast(@alignCast(data.?));
            var taken = self.take();
            var accepted = false;

            while (taken.popFirst()) |node| {
                const delivery = deliveryOf(node);
                defer self.gpa.destroy(delivery);

                if (delivery.generation != self.current()) {
                    Job.release(delivery.member, self.gpa, delivery.result);
                    continue;
                }

                Job.accept(self.owner.?, delivery.at, delivery.member, delivery.result);
                accepted = true;
            }

            if (accepted) Job.settle(self.owner.?);
            return c.source_remove;
        }
    };
}
