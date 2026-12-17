const max_shader_params = @import("effect.zig").max_shader_params;

pub const Material = enum(u16) { _ };

// The fragment stage of a Vulkan 1.3 SPIR-V shader, starting at `entry`.
// It reads
//
//     location 0: vec2             // The pixel, from the top left.
//     set 0, binding 0: texture2D  // What is under the shape, blurred,
//                                  // with premultiplied alpha.
//     set 0, binding 1: sampler    // Linear, clamped to the edges.
//     set 0, binding 2: std140 uniform block
//         vec4 params[4];
//         vec4 region;             // Left, top, width, height in pixels.
//         vec4 shape;              // Center and half size in pixels.
//         vec4 radii;              // Top left, top right, bottom right,
//                                  // bottom left.
//         vec4 clip;               // Left, top, right, bottom in pixels.
//         vec4 clip_radii;
//         vec2 size;               // The frame in pixels.
//         float time;
//         float scale;
//
// and writes the premultiplied color to location 0, covering the shape
// and the clip itself. What is under `pixel` is in the texture at
// `(pixel - region.xy) / region.zw`. The texture reaches `reach` past the
// shape and is blurred by `blur`, both in coordinates.
pub const MaterialSource = struct {
    spirv: []const u32,
    entry: [:0]const u8 = "main",
    blur: f32 = 0,
    reach: f32 = 0,
};

pub const MaterialFill = struct {
    material: Material,
    params: []const [4]f32 = &.{},
};

pub const MaterialPass = struct {
    material: Material,
    params: [max_shader_params][4]f32,
    rect: [4]f32,
    radii: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    region: [4]f32,
    scale: f32,
};
