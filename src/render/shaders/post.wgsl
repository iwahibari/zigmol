// zigmol post-processing: screen-space ambient occlusion, outline, depth cue, FXAA.
// Every pass draws one fullscreen triangle over the offscreen G-buffer
// (color, view-space normal, depth) produced by mol.wgsl.

struct PostUniforms {
    proj: mat4x4<f32>,
    inv_proj: mat4x4<f32>,
    size: vec4<f32>,    // w, h, 1/w, 1/h
    params: vec4<f32>,  // x = AO radius (Å), y = AO strength, z = outline width (px), w = depth cue strength
    bg: vec4<f32>,      // background color (linear); a = 0 for a transparent image
    flags: vec4<f32>,   // x = AO on, y = outline on, z = FXAA on, w = orthographic
    cam: vec4<f32>,     // x = near, y = far, z = AO sample count, w = outline depth threshold (Å)
    shadow_mat: mat4x4<f32>, // view space -> light clip space
    light: vec4<f32>,   // view-space direction toward the light; w = ambient fraction
    shadow: vec4<f32>,  // x = shadows on, y = map size, z = normal offset (Å), w = depth bias
    glow: vec4<f32>,    // x = glow on, y = strength, zw = texel size of the half-res glow textures
    line: vec4<f32>,    // rgb = outline color (linear), w = shadow strength (0..1)
};

@group(0) @binding(0) var<uniform> u: PostUniforms;
@group(0) @binding(1) var samp: sampler;
@group(0) @binding(2) var tex_color: texture_2d<f32>;
@group(0) @binding(3) var tex_normal: texture_2d<f32>;
@group(0) @binding(4) var tex_depth: texture_depth_2d;
@group(0) @binding(5) var tex_ao: texture_2d<f32>;
@group(0) @binding(6) var tex_shadow: texture_depth_2d;
@group(0) @binding(7) var samp_cmp: sampler_comparison;
@group(0) @binding(8) var tex_bloom: texture_2d<f32>;
@group(0) @binding(9) var tex_bloom_tight: texture_2d<f32>;

struct Vary {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_fullscreen(@builtin(vertex_index) vi: u32) -> Vary {
    var o: Vary;
    let x = f32(i32(vi & 1u) * 4 - 1);
    let y = f32(i32(vi >> 1u) * 4 - 1);
    o.pos = vec4<f32>(x, y, 0.0, 1.0);
    o.uv = vec2<f32>((x + 1.0) * 0.5, 1.0 - (y + 1.0) * 0.5);
    return o;
}

fn pixel_of(uv: vec2<f32>) -> vec2<i32> {
    return vec2<i32>(clamp(uv * u.size.xy, vec2<f32>(0.0), u.size.xy - 1.0));
}

fn load_depth(p: vec2<i32>) -> f32 {
    let q = clamp(p, vec2<i32>(0), vec2<i32>(u.size.xy) - 1);
    return textureLoad(tex_depth, q, 0);
}

fn load_normal(p: vec2<i32>) -> vec3<f32> {
    let q = clamp(p, vec2<i32>(0), vec2<i32>(u.size.xy) - 1);
    return normalize(textureLoad(tex_normal, q, 0).xyz * 2.0 - 1.0);
}

// View-space position of pixel `p` with depth `d` (0..1, reverse of u.proj).
fn view_pos(p: vec2<i32>, d: f32) -> vec3<f32> {
    let uv = (vec2<f32>(p) + 0.5) * u.size.zw;
    let ndc = vec3<f32>(uv.x * 2.0 - 1.0, (1.0 - uv.y) * 2.0 - 1.0, d);
    let h = u.inv_proj * vec4<f32>(ndc, 1.0);
    return h.xyz / h.w;
}

fn hash12(p: vec2<f32>) -> f32 {
    var p3 = fract(vec3<f32>(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// ---------------------------------------------------------------- SSAO

const KERNEL = array<vec3<f32>, 16>(
    vec3<f32>( 0.5381, 0.1856, 0.4319), vec3<f32>( 0.1379, 0.2486, 0.4430),
    vec3<f32>( 0.3371, 0.5679, 0.0057), vec3<f32>(-0.6999,-0.0451, 0.0019),
    vec3<f32>( 0.0689,-0.1598, 0.8547), vec3<f32>( 0.0560, 0.0069, 0.1843),
    vec3<f32>(-0.0146, 0.1402, 0.0762), vec3<f32>( 0.0100,-0.1924, 0.0344),
    vec3<f32>(-0.3577,-0.5301, 0.4358), vec3<f32>(-0.3169, 0.1063, 0.0158),
    vec3<f32>( 0.0103,-0.5869, 0.0046), vec3<f32>(-0.0897,-0.4940, 0.3287),
    vec3<f32>( 0.7119,-0.0154, 0.0918), vec3<f32>(-0.0533, 0.0596, 0.5411),
    vec3<f32>( 0.0352,-0.0631, 0.5460), vec3<f32>(-0.4776, 0.2847, 0.0271),
);

@fragment
fn fs_ao(in: Vary) -> @location(0) vec4<f32> {
    let p = pixel_of(in.uv);
    let d = load_depth(p);
    if (d >= 1.0) {
        return vec4<f32>(1.0);
    }
    let pos = view_pos(p, d);
    let n = load_normal(p);
    let radius = u.params.x;
    // per-pixel random rotation (4x4 pattern, blurred away by fs_blur)
    let a = hash12(vec2<f32>(f32(p.x & 3), f32(p.y & 3)) + vec2<f32>(0.37, 0.91)) * 6.2831853;
    let rvec = vec3<f32>(cos(a), sin(a), 0.0);
    let t = normalize(rvec - n * dot(rvec, n));
    let b = cross(n, t);
    let count = u32(u.cam.z);
    // Two scales (docs/ROADMAP.md R4): a fine radius darkens the crevices between atoms and under
    // side chains, the full radius the pockets and the space between domains.
    let fine = occlusion_at(pos, n, t, b, radius * 0.3, count, 0u);
    let coarse = occlusion_at(pos, n, t, b, radius, count, 7u);
    let ao = (1.0 - fine * 0.8) * (1.0 - coarse * 0.8);
    return vec4<f32>(ao, ao, ao, 1.0);
}

fn occlusion_at(pos: vec3<f32>, n: vec3<f32>, t: vec3<f32>, b: vec3<f32>, radius: f32, count: u32, phase: u32) -> f32 {
    var occlusion = 0.0;
    for (var i = 0u; i < count; i = i + 1u) {
        let k = KERNEL[(i + phase) % 16u];
        // more samples near the origin
        let scale = mix(0.1, 1.0, f32(i + 1u) / f32(count));
        let s = (t * k.x + b * k.y + n * k.z) * radius * scale;
        let sp = pos + s;
        let clip = u.proj * vec4<f32>(sp, 1.0);
        let ndc = clip.xyz / clip.w;
        let suv = vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (suv.x < 0.0 || suv.x > 1.0 || suv.y < 0.0 || suv.y > 1.0) { continue; }
        let sp_pix = pixel_of(suv);
        let sd = load_depth(sp_pix);
        if (sd >= 1.0) { continue; }
        let scene_z = view_pos(sp_pix, sd).z;
        let range = smoothstep(0.0, 1.0, radius / max(abs(pos.z - scene_z), 1e-3));
        if (scene_z >= sp.z + 0.05) {
            occlusion += range;
        }
    }
    return occlusion / f32(count);
}

// 4x4 box blur of the AO term (removes the rotation pattern).
@fragment
fn fs_blur(in: Vary) -> @location(0) vec4<f32> {
    let p = pixel_of(in.uv);
    let d = load_depth(p);
    if (d >= 1.0) {
        return vec4<f32>(1.0);
    }
    let z = view_pos(p, d).z;
    var sum = 0.0;
    var wsum = 0.0;
    for (var y = -2; y <= 1; y = y + 1) {
        for (var x = -2; x <= 1; x = x + 1) {
            let q = clamp(p + vec2<i32>(x, y), vec2<i32>(0), vec2<i32>(u.size.xy) - 1);
            let qd = load_depth(q);
            if (qd >= 1.0) { continue; }
            // depth-aware: do not blur across silhouettes
            let qz = view_pos(q, qd).z;
            let w = select(0.0, 1.0, abs(qz - z) < u.params.x);
            sum += textureLoad(tex_ao, q, 0).r * w;
            wsum += w;
        }
    }
    let ao = select(sum / wsum, 1.0, wsum == 0.0);
    return vec4<f32>(ao, ao, ao, 1.0);
}

// ---------------------------------------------------------------- composite

fn linear_z(p: vec2<i32>) -> f32 {
    let d = load_depth(p);
    if (d >= 1.0) { return -1e9; }
    return view_pos(p, d).z;
}

// ---------------------------------------------------------------- glow (halo)

// Half resolution: premultiplied color of glowing pixels (G-buffer normal alpha) and coverage.
@fragment
fn fs_glow_extract(in: Vary) -> @location(0) vec4<f32> {
    let base = vec2<i32>(in.uv * u.size.xy);
    var acc = vec4<f32>(0.0);
    for (var dy = 0; dy < 2; dy = dy + 1) {
        for (var dx = 0; dx < 2; dx = dx + 1) {
            let q = clamp(base + vec2<i32>(dx, dy), vec2<i32>(0), vec2<i32>(u.size.xy) - 1);
            let g = textureLoad(tex_normal, q, 0).a;
            if (g > 0.0) {
                // the light has the atom's hue at full intensity, not the shaded (darkened) color
                let col = textureLoad(tex_color, q, 0).rgb;
                let hue = col / max(max(col.r, max(col.g, col.b)), 0.05);
                acc += vec4<f32>(hue * g, g);
            }
        }
    }
    return acc * 0.25;
}

const GLOW_W = array<f32, 5>(0.227, 0.1946, 0.1216, 0.054, 0.016);

fn glow_blur(uv: vec2<f32>, step: vec2<f32>) -> vec4<f32> {
    var acc = textureSample(tex_bloom, samp, uv) * GLOW_W[0];
    for (var i = 1; i < 5; i = i + 1) {
        let o = step * f32(i);
        acc += (textureSample(tex_bloom, samp, uv + o) + textureSample(tex_bloom, samp, uv - o)) * GLOW_W[i];
    }
    return acc;
}

@fragment
fn fs_glow_blur_h(in: Vary) -> @location(0) vec4<f32> {
    return glow_blur(in.uv, vec2<f32>(u.glow.z * 1.4, 0.0));
}

@fragment
fn fs_glow_blur_v(in: Vary) -> @location(0) vec4<f32> {
    return glow_blur(in.uv, vec2<f32>(0.0, u.glow.w * 1.4));
}

@fragment
fn fs_composite(in: Vary) -> @location(0) vec4<f32> {
    // sampled first (uniform control flow); it is a blurred coverage, so it also reaches
    // the background around a glowing object
    let wide = textureSample(tex_bloom, samp, in.uv);
    let tight = textureSample(tex_bloom_tight, samp, in.uv);
    let p = pixel_of(in.uv);
    let d = load_depth(p);
    var col = u.bg.rgb;
    var alpha = u.bg.a;
    if (d < 1.0) {
        alpha = 1.0;
        let gcol = textureLoad(tex_color, p, 0);
        col = gcol.rgb;
        let z = view_pos(p, d).z;

        if (u.flags.x > 0.5) {
            let ao = textureLoad(tex_ao, p, 0).r;
            col = col * mix(1.0, ao, u.params.y);
        }

        if (u.shadow.x > 0.5) {
            // Geometry was lit as albedo * (a + (1 - a) * n·l); scale that back toward the ambient
            // term where the light is blocked. 3x3 taps of a linear comparison sampler (2x2 PCF each).
            let n = load_normal(p);
            let l = normalize(u.light.xyz);
            let ndl = max(dot(n, l), 0.0);
            if (ndl > 0.0) {
                let pos = view_pos(p, d);
                let q = u.shadow_mat * vec4<f32>(pos + n * u.shadow.z, 1.0);
                let suv = vec2<f32>(q.x * 0.5 + 0.5, 0.5 - q.y * 0.5);
                if (all(suv >= vec2<f32>(0.0)) && all(suv <= vec2<f32>(1.0)) && q.z <= 1.0) {
                    let texel = 1.0 / u.shadow.y;
                    var vis = 0.0;
                    for (var j = -1; j <= 1; j = j + 1) {
                        for (var i = -1; i <= 1; i = i + 1) {
                            vis += textureSampleCompareLevel(tex_shadow, samp_cmp, suv + vec2<f32>(f32(i), f32(j)) * texel, q.z - u.shadow.w);
                        }
                    }
                    vis = mix(1.0, vis / 9.0, u.line.w);
                    let a = u.light.w;
                    col = col * (a + (1.0 - a) * ndl * vis) / max(a + (1.0 - a) * ndl, 1e-3);
                }
            }
        }

        // the G-buffer's alpha is the per-atom outline strength (`outline`); `set outline on`
        // draws it around everything
        let want = select(gcol.a, 1.0, u.flags.y > 0.5);
        if (want > 0.002) {
            // Silhouette: a neighbour that lies farther back than the threshold; the strength ramps
            // with the depth gap so the line is anti-aliased instead of a hard step. Crease: a
            // neighbour at about the same depth whose normal turns away. Eight neighbours at the
            // line width; a fractional width blends the second ring in.
            let wf = max(u.params.z, 0.5);
            let w = i32(ceil(wf));
            let n = load_normal(p);
            var edge = 0.0;
            let thresh = u.cam.w;
            let offs = array<vec2<i32>, 8>(vec2<i32>(1, 0), vec2<i32>(-1, 0), vec2<i32>(0, 1), vec2<i32>(0, -1), vec2<i32>(1, 1), vec2<i32>(-1, 1), vec2<i32>(1, -1), vec2<i32>(-1, -1));
            for (var i = 0; i < 8; i = i + 1) {
                let o = offs[i] * w;
                let q = p + o;
                let qz = linear_z(q);
                let diag = select(1.0, 0.7, i >= 4);
                // only the nearer surface draws the line (keeps lines one-sided)
                if (qz > -1e8) {
                    let gap = z - qz;
                    let sil = smoothstep(thresh * 0.5, thresh * 1.5, gap);
                    var crease = 0.0;
                    if (gap > -thresh && gap <= thresh) {
                        let qn = load_normal(q);
                        crease = smoothstep(0.45, 0.75, 1.0 - dot(n, qn)) * 0.6;
                    }
                    edge = max(edge, max(sil, crease) * diag);
                } else {
                    edge = max(edge, diag); // background behind: silhouette
                }
            }
            // thin lines: soften by the fractional part of the width
            edge = edge * clamp(wf, 0.5, 1.0);
            col = mix(col, u.line.rgb, edge * 0.9 * want);
        }

        if (u.params.w > 0.0) {
            let near = u.cam.x;
            let far = u.cam.y;
            let t = clamp((-z - near) / max(far - near, 1e-3), 0.0, 1.0);
            col = mix(col, u.bg.rgb, t * t * u.params.w);
        }
    }

    if (u.glow.x > 0.5) {
        // Light emitted by the glowing atoms: a bright core (tight blur) and a wide skirt.
        // Dark background: added as light (and the object itself brightens). Light background:
        // the light cannot brighten white, so it shows as a saturated aura of the hue.
        let light = (tight.rgb * 0.5 + wide.rgb * 0.35) * u.glow.y;
        let cov = clamp((tight.a * 0.5 + wide.a * 0.35) * u.glow.y, 0.0, 1.0);
        if (cov > 0.003) {
            let lum = dot(u.bg.rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
            let added = vec3<f32>(1.0) - (vec3<f32>(1.0) - col) * exp(-light * 1.1); // soft additive, never clips
            let hue = light / max(max(light.r, max(light.g, light.b)), 1e-3);
            let aura = mix(col, hue * 0.9, cov * 0.5);
            col = mix(added, aura, smoothstep(0.25, 0.6, lum));
            alpha = max(alpha, cov);
        }
    }
    return vec4<f32>(col, alpha);
}

// ---------------------------------------------------------------- FXAA (present)

fn luma(c: vec3<f32>) -> f32 {
    return dot(c, vec3<f32>(0.299, 0.587, 0.114));
}

fn linear_to_srgb(c: vec3<f32>) -> vec3<f32> {
    let lo = c * 12.92;
    let hi = 1.055 * pow(c, vec3<f32>(1.0 / 2.4)) - 0.055;
    return select(hi, lo, c <= vec3<f32>(0.0031308));
}

// `final` is sRGB-encoded storage read back as linear. Into an sRGB target the
// hardware re-encodes; into a plain UNORM target (the swapchain, which Dear ImGui
// draws display-referred colors into) fs_present_encode does it here.
@fragment
fn fs_present_encode(in: Vary) -> @location(0) vec4<f32> {
    let c = present(in);
    return vec4<f32>(linear_to_srgb(clamp(c.rgb, vec3<f32>(0.0), vec3<f32>(1.0))), c.a);
}

@fragment
fn fs_present(in: Vary) -> @location(0) vec4<f32> {
    return present(in);
}

fn present(in: Vary) -> vec4<f32> {
    let p = pixel_of(in.uv);
    let center = textureLoad(tex_color, p, 0);
    if (u.flags.z < 0.5) {
        return center;
    }
    let FXAA_SPAN_MAX = 8.0;
    let FXAA_REDUCE_MUL = 1.0 / 8.0;
    let FXAA_REDUCE_MIN = 1.0 / 128.0;
    let rgbNW = textureLoad(tex_color, clamp(p + vec2<i32>(-1, -1), vec2<i32>(0), vec2<i32>(u.size.xy) - 1), 0).rgb;
    let rgbNE = textureLoad(tex_color, clamp(p + vec2<i32>(1, -1), vec2<i32>(0), vec2<i32>(u.size.xy) - 1), 0).rgb;
    let rgbSW = textureLoad(tex_color, clamp(p + vec2<i32>(-1, 1), vec2<i32>(0), vec2<i32>(u.size.xy) - 1), 0).rgb;
    let rgbSE = textureLoad(tex_color, clamp(p + vec2<i32>(1, 1), vec2<i32>(0), vec2<i32>(u.size.xy) - 1), 0).rgb;
    let rgbM = center.rgb;
    let lumaNW = luma(rgbNW);
    let lumaNE = luma(rgbNE);
    let lumaSW = luma(rgbSW);
    let lumaSE = luma(rgbSE);
    let lumaM = luma(rgbM);
    let lumaMin = min(lumaM, min(min(lumaNW, lumaNE), min(lumaSW, lumaSE)));
    let lumaMax = max(lumaM, max(max(lumaNW, lumaNE), max(lumaSW, lumaSE)));
    var dir = vec2<f32>(-((lumaNW + lumaNE) - (lumaSW + lumaSE)), ((lumaNW + lumaSW) - (lumaNE + lumaSE)));
    let dirReduce = max((lumaNW + lumaNE + lumaSW + lumaSE) * (0.25 * FXAA_REDUCE_MUL), FXAA_REDUCE_MIN);
    let rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);
    dir = min(vec2<f32>(FXAA_SPAN_MAX), max(vec2<f32>(-FXAA_SPAN_MAX), dir * rcpDirMin)) * u.size.zw;
    let uv = in.uv;
    let rgbA = 0.5 * (textureSample(tex_color, samp, uv + dir * (1.0 / 3.0 - 0.5)).rgb + textureSample(tex_color, samp, uv + dir * (2.0 / 3.0 - 0.5)).rgb);
    let rgbB = rgbA * 0.5 + 0.25 * (textureSample(tex_color, samp, uv + dir * -0.5).rgb + textureSample(tex_color, samp, uv + dir * 0.5).rgb);
    let lumaB = luma(rgbB);
    var rgb = rgbB;
    if (lumaB < lumaMin || lumaB > lumaMax) {
        rgb = rgbA;
    }
    return vec4<f32>(rgb, center.a);
}
