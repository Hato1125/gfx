const Color = @import("color.zig").Color;
const Corners = @import("geometry.zig").Corners;
const MaterialFill = @import("material.zig").MaterialFill;

pub const Border = struct {
    width: f32 = 0,
    color: Color = .black,
};

pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    color: Color = .white,
    material: ?MaterialFill = null,
    corners: Corners = .{},
    border: Border = .{},
};

// `x` and `y` are the center.
pub const Circle = struct {
    x: f32,
    y: f32,
    radius: f32,
    color: Color = .white,
    material: ?MaterialFill = null,
    border: Border = .{},
};
