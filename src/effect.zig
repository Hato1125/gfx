pub const max_shader_params = 4;

pub const Blur = struct {
    sigma: f32,
};

pub const Shader = union(enum) {
    blur: Blur,
    custom: Custom,

    pub const Custom = enum(u16) { _ };
};

// The fragment stage of a Vulkan 1.3 SPIR-V shader, starting at `entry`.
// It reads
//
//     location 0: vec2             // The pixel, from 0 to 1 from the top
//                                  // left.
//     set 0, binding 0: texture2D  // The layer, with premultiplied alpha.
//     set 0, binding 1: sampler    // Linear, clamped to the edges.
//     set 0, binding 2: std140 uniform block
//         vec4 params[4];
//         vec2 size;               // The frame in pixels.
//         float time;
//
// and writes the premultiplied color to location 0.
pub const ShaderSource = struct {
    spirv: []const u32,
    entry: [:0]const u8 = "main",
};

pub const Effect = struct {
    shader: Shader,
    params: []const [4]f32 = &.{},
};

pub fn blur(options: Blur) Effect {
    return .{ .shader = .{ .blur = options } };
}

pub const Pass = union(enum) {
    blur: Blur,
    shader: struct {
        shader: Shader.Custom,
        params: [max_shader_params][4]f32,
    },
};
