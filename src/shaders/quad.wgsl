// The vertex stages of the shaders that are given to the canvas, which
// bring only a fragment stage.

struct Material {
    params: array<vec4f, 4>,
    region: vec4f,
    shape: vec4f,
    radii: vec4f,
    clip: vec4f,
    clip_radii: vec4f,
    size: vec2f,
    time: f32,
    scale: f32,
}

@group(0) @binding(2) var<uniform> material_block: Material;

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) at: vec2f,
}

fn corner(index: u32) -> vec2f {
    return vec2f(f32(index & 1u), f32(index >> 1u));
}

fn cover(unit: vec2f) -> vec4f {
    return vec4f(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
}

@vertex
fn effect(@builtin(vertex_index) index: u32) -> Varyings {
    var output: Varyings;
    let unit = corner(index);
    output.position = cover(unit);
    output.at = unit;

    return output;
}

@vertex
fn material(@builtin(vertex_index) index: u32) -> Varyings {
    var output: Varyings;
    let unit = corner(index);
    output.position = cover(unit);
    output.at = unit * material_block.size;

    return output;
}
