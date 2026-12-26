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
