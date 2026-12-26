const std = @import("std");

pub const Box = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn empty(self: Box) bool {
        return self.width <= 0 or self.height <= 0;
    }

    fn area(self: Box) i64 {
        if (self.empty()) return 0;
        return @as(i64, self.width) * @as(i64, self.height);
    }

    fn holds(self: Box, x: i32, y: i32) bool {
        return self.x <= x and x < self.x + self.width and
            self.y <= y and y < self.y + self.height;
    }

    pub fn meets(self: Box, other: Box) bool {
        return self.clip(other) != null;
    }

    /// The smallest box holding both; an empty one adds nothing.
    pub fn unite(self: Box, other: Box) Box {
        if (other.empty()) return self;
        if (self.empty()) return other;

        const left = @min(self.x, other.x);
        const top = @min(self.y, other.y);
        return .{
            .x = left,
            .y = top,
            .width = @max(self.x + self.width, other.x + other.width) - left,
            .height = @max(self.y + self.height, other.y + other.height) - top,
        };
    }

    fn clip(self: Box, other: Box) ?Box {
        if (self.empty() or other.empty()) return null;

        const left = @max(self.x, other.x);
        const top = @max(self.y, other.y);
        const right = @min(self.x + self.width, other.x + other.width);
        const bottom = @min(self.y + self.height, other.y + other.height);

        const found: Box = .{
            .x = left,
            .y = top,
            .width = right - left,
            .height = bottom - top,
        };
        return if (found.empty()) null else found;
    }
};

const testing = std.testing;

test "a union holds both boxes, and an empty box adds nothing" {
    const left: Box = .{ .x = 10, .y = 20, .width = 30, .height = 40 };
    const right: Box = .{ .x = 100, .y = 5, .width = 10, .height = 10 };
    const none: Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    try testing.expectEqual(Box{ .x = 10, .y = 5, .width = 100, .height = 55 }, left.unite(right));
    try testing.expectEqual(left.unite(right), right.unite(left));
    try testing.expectEqual(left, left.unite(none));
    try testing.expectEqual(left, none.unite(left));
}
