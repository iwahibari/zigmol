// zigmol labels: screen-space text quads anchored to atoms, drawn from a coverage atlas
// rasterized at the display size, one texel per pixel (SPEC §7 ラベル).

struct LabelUniforms {
    view: mat4x4<f32>,
    proj: mat4x4<f32>,
    viewport: vec4<f32>,  // w, h, 1/w, 1/h
    color: vec4<f32>,     // text color
    halo: vec4<f32>,      // halo color; a = halo strength
    params: vec4<f32>,    // x = view-space offset toward the camera (Å), y = unused,
                          // z = 1: screen mode (anchor.xy is NDC, drawn in front of everything)
};

@group(0) @binding(0) var<uniform> u: LabelUniforms;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;

struct VIn {
    @location(0) anchor: vec3<f32>,   // world position of the atom
    @location(1) offset: vec2<f32>,   // pixel offset of this corner from the anchor (y up)
    @location(2) uv: vec2<f32>,
    @location(3) color: u32,          // 0xAABBGGRR text color; 0 = the uniform (automatic) color
};

struct VOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) @interpolate(flat) color: vec3<f32>,
};

@vertex
fn vs_label(in: VIn) -> VOut {
    var o: VOut;
    o.uv = in.uv;
    if (in.color == 0u) {
        o.color = u.color.rgb;
    } else {
        o.color = vec3<f32>(f32(in.color & 0xffu), f32((in.color >> 8u) & 0xffu), f32((in.color >> 16u) & 0xffu)) / 255.0;
    }
    let ndc = in.offset * 2.0 * u.viewport.zw;
    if (u.params.z > 0.5) {
        o.pos = vec4<f32>(in.anchor.x + ndc.x, in.anchor.y + ndc.y, 0.0, 1.0);
        return o;
    }
    var v = u.view * vec4<f32>(in.anchor, 1.0);
    v.z += u.params.x; // in front of the atom's own surface so the label is not hidden by it
    var clip = u.proj * v;
    // snap the anchor to a whole pixel: the glyphs keep the same sub-pixel phase while the
    // view moves, so small text does not shimmer, and stems land on pixel columns more often
    let pix = floor((clip.xy / clip.w * 0.5 + 0.5) * u.viewport.xy + 0.5);
    let snapped = (pix * u.viewport.zw) * 2.0 - 1.0;
    clip.x = (snapped.x + ndc.x) * clip.w;
    clip.y = (snapped.y + ndc.y) * clip.w;
    o.pos = clip;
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
    if (in.uv.y < -0.5) {
        // solid quad (legend bar, scale bar): rgb packed into uv.x as r*65536 + g*256 + b
        let packed = in.uv.x;
        let r = floor(packed / 65536.0);
        let g = floor((packed - r * 65536.0) / 256.0);
        let b = packed - r * 65536.0 - g * 256.0;
        return vec4<f32>(srgb_to_linear(vec3<f32>(r, g, b) / 255.0), 1.0);
    }
    // the atlas is built at the display size and the quads are pixel-snapped, so each pixel
    // reads one texel of anti-aliased coverage: the text is as crisp as the UI's. The halo is
    // the strongest coverage within about a pixel (8 neighboring texels), drawn in the
    // background color behind the glyph so labels stay readable over the structure
    let t = 1.0 / vec2<f32>(textureDimensions(atlas));
    let cov = textureSample(atlas, samp, in.uv).r;
    let l = textureSample(atlas, samp, in.uv + vec2<f32>(-t.x, 0.0)).r;
    let r = textureSample(atlas, samp, in.uv + vec2<f32>(t.x, 0.0)).r;
    let up = textureSample(atlas, samp, in.uv + vec2<f32>(0.0, -t.y)).r;
    let dn = textureSample(atlas, samp, in.uv + vec2<f32>(0.0, t.y)).r;
    let d0 = textureSample(atlas, samp, in.uv + vec2<f32>(-t.x, -t.y)).r;
    let d1 = textureSample(atlas, samp, in.uv + vec2<f32>(t.x, -t.y)).r;
    let d2 = textureSample(atlas, samp, in.uv + vec2<f32>(-t.x, t.y)).r;
    let d3 = textureSample(atlas, samp, in.uv + vec2<f32>(t.x, t.y)).r;
    // unhinted stems at label size straddle two pixel columns at ~60 % coverage each: a
    // contrast lift makes them read as solid strokes instead of grey pairs (a medium weight)
    let glyph_g = clamp(cov * 1.45 - 0.05, 0.0, 1.0);
    // halo: a dilated, slightly blurred copy of the coverage in the background color
    let spread = clamp(cov * 1.5 + 0.8 * (l + r + up + dn) + 0.45 * (d0 + d1 + d2 + d3), 0.0, 1.0);
    let halo = spread * u.halo.a;
    let alpha = max(glyph_g, halo);
    if (alpha < 0.01) { discard; }
    let col = mix(srgb_to_linear(u.halo.rgb), srgb_to_linear(in.color), glyph_g / max(alpha, 1e-3));
    return vec4<f32>(col, alpha);
}
