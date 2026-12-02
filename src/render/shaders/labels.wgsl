// zigmol labels: screen-space text quads anchored to atoms, rendered from a
// signed-distance-field atlas so they stay crisp at any zoom (SPEC §7 ラベル).

struct LabelUniforms {
    view: mat4x4<f32>,
    proj: mat4x4<f32>,
    viewport: vec4<f32>,  // w, h, 1/w, 1/h
    color: vec4<f32>,     // text color
    halo: vec4<f32>,      // halo color; a = halo strength
    params: vec4<f32>,    // x = view-space offset toward the camera (Å), y = sdf edge softness,
                          // z = 1: screen mode (anchor.xy is NDC, drawn in front of everything)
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
    var o: VOut;
    o.uv = in.uv;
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
    let d = textureSample(atlas, samp, in.uv).r;
    // fwidth(d) is the field's change per screen pixel, so edge width, boldness and the halo
    // reach are set in pixels and look the same at any text size:
    // a 0.7 px anti-aliasing ramp, strokes fattened by 0.2 px, a halo 1.2 px outside the outline
    let px = max(fwidth(d), 1e-4);
    let w = clamp(px * 0.35, u.params.y, 0.3);
    // JetBrains Mono's stems are 1.2 px at label size: fatten by 0.4 px per side so strokes
    // cover whole pixels instead of reading as a grey, broken line (a medium weight)
    let edge = 0.5 - px * 0.4;
    let hedge = edge - px * 1.2;
    // strokes are about a pixel wide at label size: average four taps inside the pixel so a
    // stroke that falls between sample points still counts (one tap gives speckled text)
    let dx = dpdx(in.uv) * 0.25;
    let dy = dpdy(in.uv) * 0.25;
    let d0 = textureSample(atlas, samp, in.uv - dx - dy).r;
    let d1 = textureSample(atlas, samp, in.uv + dx - dy).r;
    let d2 = textureSample(atlas, samp, in.uv - dx + dy).r;
    let d3 = textureSample(atlas, samp, in.uv + dx + dy).r;
    let glyph = (smoothstep(edge - w, edge + w, d0) + smoothstep(edge - w, edge + w, d1)
               + smoothstep(edge - w, edge + w, d2) + smoothstep(edge - w, edge + w, d3)) * 0.25;
    let halo = (smoothstep(hedge - w, hedge + w, d0) + smoothstep(hedge - w, hedge + w, d1)
              + smoothstep(hedge - w, hedge + w, d2) + smoothstep(hedge - w, hedge + w, d3)) * 0.25 * u.halo.a;
    // blending happens in linear light, which makes thin dark-on-light text look lighter than
    // it is; a mild gamma on the coverage restores the weight (what text renderers call font gamma)
    let glyph_g = pow(glyph, 0.8);
    let alpha = max(glyph_g, halo);
    if (alpha < 0.01) { discard; }
    let col = mix(srgb_to_linear(u.halo.rgb), srgb_to_linear(u.color.rgb), glyph_g / max(alpha, 1e-3));
    return vec4<f32>(col, alpha);
}
