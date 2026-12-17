const Border = @import("shape.zig").Border;
const Corners = @import("geometry.zig").Corners;

pub const Image = enum(u32) { _ };

// Rows from the top down, RGBA with straight alpha.
pub const ImageData = struct {
    width: u32,
    height: u32,
    pixels: []const u8,
};

pub const Fit = enum {
    contain,
    cover,
    fill,
};

pub const Picture = struct {
    image: Image,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    fit: Fit = .fill,
    corners: Corners = .{},
    border: Border = .{},
    opacity: f32 = 1,
};
