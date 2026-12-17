struct Frame {
    size: vec2f,
}

@group(0) @binding(0) var mask_atlas: texture_2d<f32>;
@group(0) @binding(1) var color_atlas: texture_2d<f32>;
@group(0) @binding(2) var picture: texture_2d<f32>;
@group(0) @binding(3) var bilinear: sampler;
@group(0) @binding(4) var<uniform> frame: Frame;

const kind_glyph = 1.0;
const kind_color_glyph = 2.0;
const kind_image = 3.0;

struct Instance {
    @location(0) rect: vec4f,
    @location(1) fill: vec4f,
    @location(2) radii: vec4f,
    @location(3) border_color: vec4f,
    @location(4) clip: vec4f,
    @location(5) border_width: f32,
    @location(6) uv: vec4f,
    @location(7) kind: f32,
    @location(8) clip_radii: vec4f,
}

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) local: vec2f,
    @location(1) pixel: vec2f,
    @location(2) uv: vec2f,
    @location(3) @interpolate(flat) half_size: vec2f,
    @location(4) @interpolate(flat) fill: vec4f,
    @location(5) @interpolate(flat) radii: vec4f,
    @location(6) @interpolate(flat) border_color: vec4f,
    @location(7) @interpolate(flat) clip: vec4f,
    @location(8) @interpolate(flat) clip_radii: vec4f,
    @location(9) @interpolate(flat) border_width: f32,
    @location(10) @interpolate(flat) kind: f32,
}

fn premultiply(color: vec4f) -> vec4f {
    return vec4f(color.rgb * color.a, color.a);
}

@vertex
fn vertex(instance: Instance, @builtin(vertex_index) index: u32) -> Varyings {
    var output: Varyings;
    let unit = vec2f(f32(index & 1u), f32(index >> 1u));

    // One pixel larger on every side, for the antialiased edge.
    output.half_size = instance.rect.zw * 0.5;
    output.local = (unit * 2.0 - 1.0) * (output.half_size + 1.0);
    output.pixel = instance.rect.xy + output.half_size + output.local;

    let ndc = output.pixel / frame.size * 2.0 - 1.0;
    output.position = vec4f(ndc.x, -ndc.y, 0.0, 1.0);

    let across = output.local / max(instance.rect.zw, vec2f(0.001)) + 0.5;
    var uv = mix(instance.uv.xy, instance.uv.zw, across);
    if instance.kind == kind_glyph {
        uv /= vec2f(textureDimensions(mask_atlas));
    } else if instance.kind == kind_color_glyph {
        uv /= vec2f(textureDimensions(color_atlas));
    }
    output.uv = uv;

    output.fill = premultiply(instance.fill);
    output.radii = instance.radii;
    output.border_color = premultiply(instance.border_color);
    output.clip = instance.clip;
    output.clip_radii = instance.clip_radii;
    output.border_width = instance.border_width;
    output.kind = instance.kind;

    return output;
}

@fragment
fn fragment(input: Varyings) -> @location(0) vec4f {
    // Taken outside the branches, where derivatives are defined.
    let uv_dx = dpdx(input.uv);
    let uv_dy = dpdy(input.uv);
    let visible = coverage(input.pixel, input.clip, input.clip_radii);

    if input.kind == kind_glyph {
        let covered = textureSampleLevel(mask_atlas, bilinear, input.uv, 0.0).r;

        return input.fill * covered * visible;
    }
    if input.kind == kind_color_glyph {
        let color = textureSampleLevel(color_atlas, bilinear, input.uv, 0.0);

        return color * input.fill.a * visible;
    }

    let distance = roundedBox(input.local, input.half_size, input.radii);
    let shape = saturate(0.5 - distance);
    let inside = saturate(0.5 - (distance + input.border_width));

    var paint = input.fill;
    if input.kind == kind_image {
        let uv = input.uv;
        let color = textureSampleGrad(picture, bilinear, uv, uv_dx, uv_dy);
        paint = color * input.fill.a;
    }
    if input.border_width > 0.0 {
        paint = mix(input.border_color, paint, inside);
    }

    return paint * shape * visible;
}
