// zigmol molecular impostors: spheres, cylinders (sticks) and screen-space lines.
// All geometry is generated from vertex/instance indices; atom data comes from
// storage buffers, so no per-vertex buffers are needed.

struct Uniforms {
    view: mat4x4<f32>,
    proj: mat4x4<f32>,
    viewport: vec4<f32>,   // x, y, w, h in pixels
    light_dir: vec4<f32>,  // view-space direction toward the light; w = ambient
    params: vec4<f32>,     // x = stick radius, y = line width (px), z = specular strength
    camera: vec4<f32>,     // x = near, y = far, z = 1 for orthographic
};

@group(0) @binding(0) var<uniform> u: Uniforms;
@group(1) @binding(0) var<storage, read> positions: array<f32>;    // xyz per atom
@group(1) @binding(1) var<storage, read> colors: array<u32>;       // RGBA8 per atom
@group(1) @binding(2) var<storage, read> radii: array<f32>;        // sphere radius per atom
@group(1) @binding(3) var<storage, read> sphere_atoms: array<u32>; // instance -> atom
@group(1) @binding(4) var<storage, read> bond_atoms: array<u32>;   // 2 per stick instance
@group(1) @binding(5) var<storage, read> line_atoms: array<u32>;   // 2 per line bond
@group(1) @binding(6) var<uniform> model_info: vec4<u32>;          // x = first pick id of this model
@group(1) @binding(7) var<storage, read> glow: array<u32>;         // per atom: halo strength 0..255 | outline 0..255 << 8

// x = glow strength, y = outline strength (the G-buffer color's alpha; post.wgsl draws the
// silhouette where it is set or where `set outline on` applies to everything)
fn fx_of(i: u32) -> vec2<f32> {
    let v = glow[i];
    return vec2<f32>(f32(v & 0xffu), f32((v >> 8u) & 0xffu)) / 255.0;
}

fn atom_pos(i: u32) -> vec3<f32> {
    return vec3<f32>(positions[3u * i], positions[3u * i + 1u], positions[3u * i + 2u]);
}

fn is_ortho() -> bool {
    return u.camera.z > 0.5;
}

// Ray through a view-space point: origin + direction (not normalized for ortho).
fn ray(point_v: vec3<f32>) -> array<vec3<f32>, 2> {
    if (is_ortho()) {
        return array<vec3<f32>, 2>(vec3<f32>(point_v.xy, 0.0), vec3<f32>(0.0, 0.0, -1.0));
    }
    return array<vec3<f32>, 2>(vec3<f32>(0.0), normalize(point_v));
}

// Atom colors are sRGB bytes; lighting happens in linear light and the sRGB
// G-buffer encodes the result on store (post.wgsl decodes it on load).
fn srgb_to_linear(c: vec3<f32>) -> vec3<f32> {
    let lo = c / 12.92;
    let hi = pow((c + 0.055) / 1.055, vec3<f32>(2.4));
    return select(hi, lo, c <= vec3<f32>(0.04045));
}

fn shade(albedo_srgb: vec3<f32>, n: vec3<f32>) -> vec3<f32> {
    let albedo = srgb_to_linear(albedo_srgb);
    let l = normalize(u.light_dir.xyz);
    let ambient = u.light_dir.w;
    let diffuse = max(dot(n, l), 0.0);
    let h = normalize(l + vec3<f32>(0.0, 0.0, 1.0));
    let spec = pow(max(dot(n, h), 0.0), 40.0) * u.params.z;
    return albedo * (ambient + (1.0 - ambient) * diffuse) + vec3<f32>(spec);
}

// Glowing atoms are self-lit: their shading flattens toward a bright version of their color.
fn shade_glow(albedo_srgb: vec3<f32>, n: vec3<f32>, g: f32) -> vec3<f32> {
    let lit = shade(albedo_srgb, n);
    let emissive = srgb_to_linear(albedo_srgb) * 1.3 + vec3<f32>(0.03);
    return mix(lit, emissive, g * 0.6);
}

fn depth_of(hit_v: vec3<f32>) -> f32 {
    let clip = u.proj * vec4<f32>(hit_v, 1.0);
    return clip.z / clip.w;
}

struct FragOut {
    @location(0) color: vec4<f32>,
    @location(1) normal: vec4<f32>,  // view-space normal * 0.5 + 0.5 (G-buffer for post.wgsl)
    @builtin(frag_depth) depth: f32,
};

// The G-buffer normal's alpha carries the glow strength for the post pass.
fn encode_normal(n: vec3<f32>, g: f32) -> vec4<f32> {
    return vec4<f32>(n * 0.5 + 0.5, g);
}

struct PickOut {
    @location(0) id: u32,
    @builtin(frag_depth) depth: f32,
};

// See-through atoms and cartoon (color alpha < 1): left out of the G-buffer and blended over
// the composited image afterwards (MolRenderer.drawTransparent), like transparent surfaces.
struct AlphaOut {
    @location(0) color: vec4<f32>,
    @builtin(frag_depth) depth: f32,
};

fn is_opaque(a: f32) -> bool {
    return a >= 0.999;
}

// ---------------------------------------------------------------- spheres

struct SphereVary {
    @builtin(position) pos: vec4<f32>,
    @location(0) @interpolate(flat) center: vec3<f32>,
    @location(1) @interpolate(flat) radius: f32,
    @location(2) point: vec3<f32>,
    @location(3) @interpolate(flat) color: vec4<f32>,
    @location(4) @interpolate(flat) atom_id: u32,
    @location(5) @interpolate(flat) fx: vec2<f32>,
};

@vertex
fn vs_sphere(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32) -> SphereVary {
    let atom = sphere_atoms[ii];
    let r = radii[atom];
    let c = (u.view * vec4<f32>(atom_pos(atom), 1.0)).xyz;
    let corner = vec2<f32>(f32(vi & 1u) * 2.0 - 1.0, f32((vi >> 1u) & 1u) * 2.0 - 1.0);
    var rr = r;
    if (!is_ortho()) {
        let d = length(c);
        rr = r / sqrt(max(1.0 - (r * r) / (d * d), 0.01));
    }
    // Quad through the sphere center facing the camera. The fragment shader
    // ray-casts the true sphere and writes its depth.
    let q = c + vec3<f32>(corner * rr, 0.0);
    var o: SphereVary;
    o.pos = u.proj * vec4<f32>(q, 1.0);
    o.center = c;
    o.radius = r;
    o.point = q;
    o.color = unpack4x8unorm(colors[atom]);
    o.atom_id = atom + 1u + model_info.x;
    o.fx = fx_of(atom);
    return o;
}

fn sphere_hit(center: vec3<f32>, radius: f32, point: vec3<f32>) -> vec4<f32> {
    let rr = ray(point);
    let ro = rr[0];
    let rd = rr[1];
    let oc = ro - center;
    let b = dot(oc, rd);
    let cc = dot(oc, oc) - radius * radius;
    let disc = b * b - cc;
    if (disc < 0.0) {
        return vec4<f32>(0.0, 0.0, 0.0, -1.0);
    }
    let t = -b - sqrt(disc);
    return vec4<f32>(ro + t * rd, 1.0);
}

@fragment
fn fs_sphere(in: SphereVary) -> FragOut {
    if (!is_opaque(in.color.a)) { discard; }
    let h = sphere_hit(in.center, in.radius, in.point);
    if (h.w < 0.0) { discard; }
    let n = (h.xyz - in.center) / in.radius;
    var o: FragOut;
    o.color = vec4<f32>(shade_glow(in.color.rgb, n, in.fx.x), in.fx.y);
    o.normal = encode_normal(n, in.fx.x);
    o.depth = depth_of(h.xyz);
    return o;
}

@fragment
fn fs_sphere_pick(in: SphereVary) -> PickOut {
    let h = sphere_hit(in.center, in.radius, in.point);
    if (h.w < 0.0) { discard; }
    var o: PickOut;
    o.id = in.atom_id;
    o.depth = depth_of(h.xyz);
    return o;
}

@fragment
fn fs_sphere_alpha(in: SphereVary) -> AlphaOut {
    if (is_opaque(in.color.a)) { discard; }
    let h = sphere_hit(in.center, in.radius, in.point);
    if (h.w < 0.0) { discard; }
    let n = (h.xyz - in.center) / in.radius;
    var o: AlphaOut;
    o.color = vec4<f32>(shade_glow(in.color.rgb, n, in.fx.x), in.color.a);
    o.depth = depth_of(h.xyz);
    return o;
}

// Depth only, from the light's orthographic view (MolRenderer.drawShadow). See-through
// atoms cast no shadow.
@fragment
fn fs_sphere_shadow(in: SphereVary) -> @builtin(frag_depth) f32 {
    if (!is_opaque(in.color.a)) { discard; }
    let h = sphere_hit(in.center, in.radius, in.point);
    if (h.w < 0.0) { discard; }
    return depth_of(h.xyz);
}

// ---------------------------------------------------------------- cylinders (sticks)

struct CylVary {
    @builtin(position) pos: vec4<f32>,
    @location(0) @interpolate(flat) pa: vec3<f32>,
    @location(1) @interpolate(flat) pb: vec3<f32>,
    @location(2) point: vec3<f32>,
    @location(3) @interpolate(flat) color_a: vec4<f32>,
    @location(4) @interpolate(flat) color_b: vec4<f32>,
    @location(5) @interpolate(flat) id_a: u32,
    @location(6) @interpolate(flat) id_b: u32,
    @location(7) @interpolate(flat) fx_a: vec2<f32>,
    @location(8) @interpolate(flat) fx_b: vec2<f32>,
};

// 12 triangles of a unit box; bit 0 = along axis, bit 1 = u, bit 2 = v.
const BOX_IDX = array<u32, 36>(
    0u, 2u, 1u, 1u, 2u, 3u,  // -w face... (orientation irrelevant, cull is off)
    4u, 5u, 6u, 5u, 7u, 6u,
    0u, 1u, 4u, 1u, 5u, 4u,
    2u, 6u, 3u, 3u, 6u, 7u,
    0u, 4u, 2u, 2u, 4u, 6u,
    1u, 3u, 5u, 3u, 7u, 5u
);

fn perp_basis(d: vec3<f32>) -> array<vec3<f32>, 2> {
    var a = vec3<f32>(1.0, 0.0, 0.0);
    if (abs(d.x) > 0.9) { a = vec3<f32>(0.0, 1.0, 0.0); }
    let u1 = normalize(cross(d, a));
    let u2 = cross(d, u1);
    return array<vec3<f32>, 2>(u1, u2);
}

@vertex
fn vs_cylinder(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32) -> CylVary {
    let a = bond_atoms[2u * ii];
    let b = bond_atoms[2u * ii + 1u];
    let pa = (u.view * vec4<f32>(atom_pos(a), 1.0)).xyz;
    let pb = (u.view * vec4<f32>(atom_pos(b), 1.0)).xyz;
    let r = u.params.x * 1.02;
    let axis = pb - pa;
    let d = normalize(axis);
    let basis = perp_basis(d);
    let corner = BOX_IDX[vi];
    let s = f32(corner & 1u);
    let su = f32((corner >> 1u) & 1u) * 2.0 - 1.0;
    let sv = f32((corner >> 2u) & 1u) * 2.0 - 1.0;
    let q = pa + axis * s + basis[0] * (su * r) + basis[1] * (sv * r);
    var o: CylVary;
    o.pos = u.proj * vec4<f32>(q, 1.0);
    o.pa = pa;
    o.pb = pb;
    o.point = q;
    o.color_a = unpack4x8unorm(colors[a]);
    o.color_b = unpack4x8unorm(colors[b]);
    o.fx_a = fx_of(a);
    o.fx_b = fx_of(b);
    o.id_a = a + 1u;
    o.id_b = b + 1u;
    return o;
}

// Returns hit point (xyz) and axial fraction (w) or w < 0 on miss.
fn cylinder_hit(pa: vec3<f32>, pb: vec3<f32>, radius: f32, point: vec3<f32>) -> vec4<f32> {
    let rr = ray(point);
    let ro = rr[0];
    let rd = rr[1];
    let axis = pb - pa;
    let len = length(axis);
    let d = axis / len;
    let oc = ro - pa;
    let rd_p = rd - dot(rd, d) * d;
    let oc_p = oc - dot(oc, d) * d;
    let a = dot(rd_p, rd_p);
    if (a < 1e-8) {
        return vec4<f32>(0.0, 0.0, 0.0, -1.0);
    }
    let b = dot(rd_p, oc_p);
    let c = dot(oc_p, oc_p) - radius * radius;
    let disc = b * b - a * c;
    if (disc < 0.0) {
        return vec4<f32>(0.0, 0.0, 0.0, -1.0);
    }
    let t = (-b - sqrt(disc)) / a;
    let hit = ro + t * rd;
    let axial = dot(hit - pa, d) / len;
    if (axial < 0.0 || axial > 1.0) {
        return vec4<f32>(0.0, 0.0, 0.0, -1.0);
    }
    return vec4<f32>(hit, axial);
}

@fragment
fn fs_cylinder(in: CylVary) -> FragOut {
    let r = u.params.x;
    let h = cylinder_hit(in.pa, in.pb, r, in.point);
    if (h.w < 0.0) { discard; }
    let axis = normalize(in.pb - in.pa);
    let rel = h.xyz - in.pa;
    let n = normalize(rel - dot(rel, axis) * axis);
    let col = select(in.color_b, in.color_a, h.w < 0.5);
    if (!is_opaque(col.a)) { discard; }
    let fx = select(in.fx_b, in.fx_a, h.w < 0.5);
    var o: FragOut;
    o.color = vec4<f32>(shade_glow(col.rgb, n, fx.x), fx.y);
    o.normal = encode_normal(n, fx.x);
    o.depth = depth_of(h.xyz);
    return o;
}

@fragment
fn fs_cylinder_alpha(in: CylVary) -> AlphaOut {
    let r = u.params.x;
    let h = cylinder_hit(in.pa, in.pb, r, in.point);
    if (h.w < 0.0) { discard; }
    let col = select(in.color_b, in.color_a, h.w < 0.5);
    if (is_opaque(col.a)) { discard; }
    let axis = normalize(in.pb - in.pa);
    let rel = h.xyz - in.pa;
    let n = normalize(rel - dot(rel, axis) * axis);
    let g = select(in.fx_b.x, in.fx_a.x, h.w < 0.5);
    var o: AlphaOut;
    o.color = vec4<f32>(shade_glow(col.rgb, n, g), col.a);
    o.depth = depth_of(h.xyz);
    return o;
}

@fragment
fn fs_cylinder_pick(in: CylVary) -> PickOut {
    let h = cylinder_hit(in.pa, in.pb, u.params.x, in.point);
    if (h.w < 0.0) { discard; }
    var o: PickOut;
    o.id = select(in.id_b, in.id_a, h.w < 0.5);
    o.depth = depth_of(h.xyz);
    return o;
}

@fragment
fn fs_cylinder_shadow(in: CylVary) -> @builtin(frag_depth) f32 {
    let h = cylinder_hit(in.pa, in.pb, u.params.x, in.point);
    if (h.w < 0.0) { discard; }
    if (!is_opaque(select(in.color_b.a, in.color_a.a, h.w < 0.5))) { discard; }
    return depth_of(h.xyz);
}

// ---------------------------------------------------------------- lines

struct LineVary {
    @builtin(position) pos: vec4<f32>,
    @location(0) @interpolate(flat) color: vec4<f32>,
    @location(1) @interpolate(flat) atom_id: u32,
    @location(2) @interpolate(flat) fx: vec2<f32>,
};

const LINE_IDX = array<u32, 6>(0u, 1u, 2u, 2u, 1u, 3u);

@vertex
fn vs_line(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32) -> LineVary {
    // Two half-segments per bond so each half carries its atom's color.
    let bond = ii >> 1u;
    let half = ii & 1u;
    let a = line_atoms[2u * bond];
    let b = line_atoms[2u * bond + 1u];
    let wa = atom_pos(a);
    let wb = atom_pos(b);
    let mid = (wa + wb) * 0.5;
    var p0 = wa;
    var p1 = mid;
    var atom = a;
    if (half == 1u) {
        p0 = mid;
        p1 = wb;
        atom = b;
    }
    let c0 = u.proj * u.view * vec4<f32>(p0, 1.0);
    let c1 = u.proj * u.view * vec4<f32>(p1, 1.0);
    let n0 = c0.xy / c0.w;
    let n1 = c1.xy / c1.w;
    let px0 = n0 * u.viewport.zw * 0.5;
    let px1 = n1 * u.viewport.zw * 0.5;
    var dir = px1 - px0;
    let l = length(dir);
    if (l > 0.0) { dir = dir / l; } else { dir = vec2<f32>(1.0, 0.0); }
    let perp_px = vec2<f32>(-dir.y, dir.x) * (u.params.y * 0.5);
    let off_ndc = perp_px * 2.0 / u.viewport.zw;
    let corner = LINE_IDX[vi];
    var c = c0;
    if ((corner & 2u) != 0u) { c = c1; }
    let sgn = select(1.0, -1.0, (corner & 1u) != 0u);
    c = vec4<f32>(c.xy + off_ndc * sgn * c.w, c.z, c.w);
    var o: LineVary;
    o.pos = c;
    o.color = unpack4x8unorm(colors[atom]);
    o.atom_id = atom + 1u + model_info.x;
    o.fx = fx_of(atom);
    return o;
}

struct LineOut {
    @location(0) color: vec4<f32>,
    @location(1) normal: vec4<f32>,
};

@fragment
fn fs_line(in: LineVary) -> LineOut {
    var o: LineOut;
    o.color = vec4<f32>(srgb_to_linear(in.color.rgb) * 0.9, in.fx.y); // unlit; 0.9 linear ≈ 0.95 sRGB
    o.normal = encode_normal(vec3<f32>(0.0, 0.0, 1.0), in.fx.x);
    return o;
}

@fragment
fn fs_line_pick(in: LineVary) -> @location(0) u32 {
    return in.atom_id;
}

// ---------------------------------------------------------------- cartoon mesh

struct MeshIn {
    @location(0) pos: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) atom: u32,
};

struct MeshVary {
    @builtin(position) pos: vec4<f32>,
    @location(0) n: vec3<f32>,
    @location(1) vpos: vec3<f32>,
    // interpolated, so surface patches of different atoms blend instead of stepping (R7)
    @location(2) color: vec4<f32>,
    @location(3) @interpolate(flat) atom_id: u32,
    @location(4) fx: vec2<f32>,
};

@vertex
fn vs_mesh(in: MeshIn) -> MeshVary {
    let v = u.view * vec4<f32>(in.pos, 1.0);
    var o: MeshVary;
    o.pos = u.proj * v;
    o.vpos = v.xyz;
    o.n = (u.view * vec4<f32>(in.normal, 0.0)).xyz;
    o.color = unpack4x8unorm(colors[in.atom]);
    o.atom_id = in.atom + 1u + model_info.x;
    o.fx = fx_of(in.atom);
    return o;
}

@fragment
fn fs_mesh(in: MeshVary) -> LineOut {
    if (!is_opaque(in.color.a)) { discard; }
    var n = normalize(in.n);
    // ribbons are two-sided: light the face that looks at the camera
    let to_eye = select(normalize(-in.vpos), vec3<f32>(0.0, 0.0, 1.0), is_ortho());
    if (dot(n, to_eye) < 0.0) { n = -n; }
    var o: LineOut;
    o.color = vec4<f32>(shade_glow(in.color.rgb, n, in.fx.x), in.fx.y);
    o.normal = encode_normal(n, in.fx.x);
    return o;
}

@fragment
fn fs_mesh_pick(in: MeshVary) -> @location(0) u32 {
    return in.atom_id;
}

// Transparent surfaces: forward shaded and blended over the composited image
// (no AO / outline / shadow on them), back faces then front faces.
@fragment
fn fs_mesh_alpha(in: MeshVary) -> @location(0) vec4<f32> {
    var n = normalize(in.n);
    let to_eye = select(normalize(-in.vpos), vec3<f32>(0.0, 0.0, 1.0), is_ortho());
    if (dot(n, to_eye) < 0.0) { n = -n; }
    return vec4<f32>(shade(in.color.rgb, n), in.color.a);
}

// The cartoon's see-through part only (its opaque residues stay in the G-buffer).
@fragment
fn fs_mesh_alpha_part(in: MeshVary) -> @location(0) vec4<f32> {
    if (is_opaque(in.color.a)) { discard; }
    var n = normalize(in.n);
    let to_eye = select(normalize(-in.vpos), vec3<f32>(0.0, 0.0, 1.0), is_ortho());
    if (dot(n, to_eye) < 0.0) { n = -n; }
    return vec4<f32>(shade(in.color.rgb, n), in.color.a);
}

// Shadow map: depth only, no see-through residues.
@fragment
fn fs_mesh_shadow(in: MeshVary) {
    if (!is_opaque(in.color.a)) { discard; }
}

// ---------------------------------------------------------------- plugin overlay geometry

struct OverlayIn {
    @location(0) pos: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) color: u32,
};

struct OverlayVary {
    @builtin(position) pos: vec4<f32>,
    @location(0) n: vec3<f32>,
    @location(1) vpos: vec3<f32>,
    @location(2) @interpolate(flat) color: vec4<f32>,
};

@vertex
fn vs_overlay(in: OverlayIn) -> OverlayVary {
    let v = u.view * vec4<f32>(in.pos, 1.0);
    var o: OverlayVary;
    o.pos = u.proj * v;
    o.vpos = v.xyz;
    o.n = (u.view * vec4<f32>(in.normal, 0.0)).xyz;
    o.color = unpack4x8unorm(in.color);
    return o;
}

@fragment
fn fs_overlay(in: OverlayVary) -> LineOut {
    var n = normalize(in.n);
    let to_eye = select(normalize(-in.vpos), vec3<f32>(0.0, 0.0, 1.0), is_ortho());
    if (dot(n, to_eye) < 0.0) { n = -n; }
    var o: LineOut;
    o.color = vec4<f32>(shade(in.color.rgb, n), 0.0);
    o.normal = encode_normal(n, 0.0);
    return o;
}
