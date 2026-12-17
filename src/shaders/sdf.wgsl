// `p` is relative to the center, y pointing down. `radii` is top left,
// top right, bottom right, bottom left. Negative inside.
fn roundedBox(p: vec2f, half_size: vec2f, radii: vec4f) -> f32 {
    let side = select(radii.yz, radii.xw, p.x < 0.0);
    let radius = select(side.y, side.x, p.y < 0.0);
    let q = abs(p) - (half_size - radius);

    return min(max(q.x, q.y), 0.0) + length(max(q, vec2f(0.0))) - radius;
}

// `bounds` is left, top, right, bottom.
fn coverage(pixel: vec2f, bounds: vec4f, radii: vec4f) -> f32 {
    let half_size = (bounds.zw - bounds.xy) * 0.5;
    let distance = roundedBox(pixel - bounds.xy - half_size, half_size, radii);

    return saturate(0.5 - distance);
}
