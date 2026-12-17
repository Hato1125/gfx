const std = @import("std");

const geometry = @import("geometry.zig");
const Bounds = geometry.Bounds;
const Corners = geometry.Corners;
const Point = geometry.Point;

pub const max_depth = 32;
pub const max_effects = 4;

const inf = std.math.inf(f32);

pub const Layer = struct {
    x: f32 = 0,
    y: f32 = 0,
    clip: ?Bounds = null,
    corners: Corners = .{},
    opacity: f32 = 1,
    scale: f32 = 1,
    rotation: f32 = 0,
    origin: Point = .{
        .x = 0,
        .y = 0,
    },
};

// In pixels. Clips are left, top, right, bottom, and their radii go clockwise
// from the top left.
pub const Composite = struct {
    region: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    outer_clip: [4]f32,
    outer_clip_radii: [4]f32,
    opacity: f32,
    scale: f32,
    rotation: f32,
    origin: [2]f32,

    pub fn bounds(self: Composite, area: [4]f32) [4]f32 {
        const cos = @cos(self.rotation);
        const sin = @sin(self.rotation);
        var held: [4]f32 = .{ inf, inf, -inf, -inf };
        const corners = [_][2]usize{
            .{ 0, 1 },
            .{ 2, 1 },
            .{ 0, 3 },
            .{ 2, 3 },
        };
        for (corners) |corner| {
            const dx = (area[corner[0]] - self.origin[0]) * self.scale;
            const dy = (area[corner[1]] - self.origin[1]) * self.scale;
            const x = self.origin[0] + dx * cos - dy * sin;
            const y = self.origin[1] + dx * sin + dy * cos;

            held = .{
                @min(held[0], x),
                @min(held[1], y),
                @max(held[2], x),
                @max(held[3], y),
            };
        }

        return held;
    }
};
