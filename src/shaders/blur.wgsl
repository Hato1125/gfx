// Dual Kawase blur. The sample positions and weights are the ones from
// Marius Bjørge's "Bandwidth-Efficient Rendering" (SIGGRAPH 2015).

struct Params {
    // Take the 0 to 1 of what is drawn to the coordinates of the source.
    scale: vec2f,
    offset: vec2f,
    // The coordinates are kept between these, inside what the source holds.
    low: vec2f,
    high: vec2f,
    // Half a texel of the source, times the offset of the blur.
    spread: vec2f,
    mode: u32,
}

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var bilinear: sampler;
@group(0) @binding(2) var<uniform> params: Params;

const mode_downsample = 1u;
const mode_upsample = 2u;

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
}

@vertex
fn vertex(@builtin(vertex_index) index: u32) -> Varyings {
    var output: Varyings;
    let unit = vec2f(f32(index & 1u), f32(index >> 1u));
    output.position = vec4f(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
    output.uv = unit * params.scale + params.offset;

    return output;
}

fn tap(uv: vec2f, x: f32, y: f32) -> vec4f {
    let at = clamp(uv + vec2f(x, y) * params.spread, params.low, params.high);

    return textureSampleLevel(source, bilinear, at, 0.0);
}

@fragment
fn fragment(input: Varyings) -> @location(0) vec4f {
    let uv = input.uv;

    if params.mode == mode_downsample {
        let corners = tap(uv, -1.0, -1.0) + tap(uv, 1.0, 1.0) +
            tap(uv, 1.0, -1.0) + tap(uv, -1.0, 1.0);

        return (tap(uv, 0.0, 0.0) * 4.0 + corners) / 8.0;
    }
    if params.mode == mode_upsample {
        let edges = tap(uv, -2.0, 0.0) + tap(uv, 0.0, 2.0) +
            tap(uv, 2.0, 0.0) + tap(uv, 0.0, -2.0);
        let corners = tap(uv, -1.0, 1.0) + tap(uv, 1.0, 1.0) +
            tap(uv, 1.0, -1.0) + tap(uv, -1.0, -1.0);

        return (edges + corners * 2.0) / 12.0;
    }

    return tap(uv, 0.0, 0.0);
}
