// zigmol labels: screen-space text quads anchored to atoms, rendered from a
// signed-distance-field atlas so they stay crisp at any zoom (SPEC §7 ラベル).

struct LabelUniforms {
    view: mat4x4<f32>,
    proj: mat4x4<f32>,
    viewport: vec4<f32>,  // w, h, 1/w, 1/h
    color: vec4<f32>,     // text color
    halo: vec4<f32>,      // halo color; a = halo strength
    params: vec4<f32>,    // x = view-space offset toward the camera (Å), y = sdf edge softness
};

@group(0) @binding(0) var<uniform> u: LabelUniforms;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;

struct VIn {
    @location(0) anchor: vec3<f32>,   // world position of the atom
    @location(1) offset: vec2<f32>,   // pixel offset of this corner from the anchor (y up)
    @location(2) uv: vec2<f32>,
};

struct VOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_label(in: VIn) -> VOut {
    var v = u.view * vec4<f32>(in.anchor, 1.0);
    v.z += u.params.x; // in front of the atom's own surface so the label is not hidden by it
    var clip = u.proj * v;
    let ndc = in.offset * 2.0 * u.viewport.zw;
    clip.x += ndc.x * clip.w;
    clip.y += ndc.y * clip.w;
    var o: VOut;
    o.pos = clip;
    o.uv = in.uv;
    return o;
}

fn srgb_to_linear(c: vec3<f32>) -> vec3<f32> {
    let lo = c / 12.92;
    let hi = pow((c + 0.055) / 1.055, vec3<f32>(2.4));
    return select(hi, lo, c <= vec3<f32>(0.04045));
}

// The target is the sRGB `final` texture: write linear light (encoded on store).
@fragment
fn fs_label(in: VOut) -> @location(0) vec4<f32> {
    let d = textureSample(atlas, samp, in.uv).r;
    let w = clamp(fwidth(d) * 0.5, u.params.y, 0.1);
    let glyph = smoothstep(0.46 - w, 0.46 + w, d);
    let halo = smoothstep(0.30 - w, 0.30 + w, d) * u.halo.a;
    let alpha = max(glyph, halo);
    if (alpha < 0.01) { discard; }
    let col = mix(srgb_to_linear(u.halo.rgb), srgb_to_linear(u.color.rgb), glyph / max(alpha, 1e-3));
    return vec4<f32>(col, alpha);
}
