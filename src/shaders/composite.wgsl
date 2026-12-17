struct Params {
    // The rows of the matrix that takes a pixel of the destination,
    // relative to the origin, to the pixel of the layer shown there.
    inverse: vec4f,
    origin: vec2f,
    // The frame in pixels.
    size: vec2f,
    // Left, top, right, bottom and the four radii. The layer's own clip
    // is in the layer's pixels; the outer one is in the destination's.
    clip: vec4f,
    clip_radii: vec4f,
    outer_clip: vec4f,
    outer_clip_radii: vec4f,
    // Take a pixel of the layer to the coordinates of the source.
    scale: vec2f,
    offset: vec2f,
    // The coordinates are kept between these, inside what the source holds.
    low: vec2f,
    high: vec2f,
    opacity: f32,
}

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var bilinear: sampler;
@group(0) @binding(2) var<uniform> params: Params;

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel: vec2f,
}

@vertex
fn vertex(@builtin(vertex_index) index: u32) -> Varyings {
    var output: Varyings;
    let unit = vec2f(f32(index & 1u), f32(index >> 1u));
    output.position = vec4f(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
    output.pixel = unit * params.size;

    return output;
}

@fragment
fn fragment(input: Varyings) -> @location(0) vec4f {
    let away = input.pixel - params.origin;
    let inner = params.origin + vec2f(
        dot(params.inverse.xy, away),
        dot(params.inverse.zw, away),
    );
    let visible = coverage(inner, params.clip, params.clip_radii) *
        coverage(input.pixel, params.outer_clip, params.outer_clip_radii);
    let uv = inner * params.scale + params.offset;
    let at = clamp(uv, params.low, params.high);
    let color = textureSampleLevel(source, bilinear, at, 0.0);

    return color * visible * params.opacity;
}
