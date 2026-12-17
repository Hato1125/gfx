// The field order and sizes are the vertex layout of the rectangle shader.
pub const Instance = extern struct {
    rect: [4]f32,
    fill: [4]f32,
    radii: [4]f32,
    border_color: [4]f32,
    clip: [4]f32,
    border_width: f32 = 0,
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    kind: f32 = kind_shape,
    clip_radii: [4]f32 = .{ 0, 0, 0, 0 },

    pub const kind_shape: f32 = 0;
    pub const kind_glyph: f32 = 1;
    pub const kind_color_glyph: f32 = 2;
    // `uv` runs from 0 to 1 over the bound image, and the fill gives only
    // the opacity.
    pub const kind_image: f32 = 3;
};
