//! Molecular structure data model (docs/SPEC.md §4, §10).
//!
//! Hierarchy model → chain → residue → atom is stored as ranges (start, count)
//! over flat arrays; there are no pointer trees. Atom attributes are structs of
//! arrays. Coordinates are one `f32` array per frame (x,y,z interleaved), so a
//! static structure is a one-frame trajectory. Everything lives in one arena
//! and is freed at once when the structure is closed.
const std = @import("std");

/// Largest |x|, |y| or |z| accepted from a file (Å). Keeps grid sizes sane.
pub const max_coordinate: f32 = 1.0e6;
const elements = @import("elements.zig");

pub const Repr = packed struct(u8) {
    spheres: bool = false,
    sticks: bool = false,
    lines: bool = false,
    ballstick: bool = false,
    cartoon: bool = false,
    surface: bool = false,
    _pad: u2 = 0,

    pub const none: Repr = .{};
    pub fn any(r: Repr) bool {
        return @as(u8, @bitCast(r)) != 0;
    }
};

pub const SecondaryStructure = enum(u8) { none = 0, helix = 1, strand = 2 };

/// Per-atom label state set by the `label` command.
pub const Label = enum(u8) { none = 0, atom = 1, residue = 2 };

/// Color layers: every atom has one color per kind of representation (`color … cartoon`).
/// `atom` is the base color (spheres, sticks, ball & stick, lines); the cartoon and surface
/// layers follow it until they are colored on their own, and the label layer is "automatic"
/// (text color from the background) until then.
pub const Layer = enum(u8) {
    atom,
    cartoon,
    surface,
    labels,

    pub fn name(l: Layer) []const u8 {
        return layer_names[@intFromEnum(l)];
    }
};
pub const layer_names = [_][]const u8{ "atom", "cartoon", "surface", "labels" };
/// Alpha of an entry in the label layer that is still automatic (no explicit color).
pub const label_auto_alpha: u8 = 0;

pub const Chain = struct {
    id: [4]u8, // chain id, NUL padded
    residue_start: u32,
    residue_count: u32,

    pub fn name(c: *const Chain) []const u8 {
        return std.mem.sliceTo(&c.id, 0);
    }
};

pub const Residue = struct {
    name: [6]u8, // comp id, NUL padded
    seq: i32, // author sequence number
    ins_code: u8, // insertion code or 0
    chain: u32,
    atom_start: u32,
    atom_count: u32,
    ss: SecondaryStructure = .none,
    /// DSSP letter (H G I E B T S, space = loop; from file records: H / E), for display.
    ss_code: u8 = ' ',
    /// Standard amino acid / nucleotide (polymer residue).
    is_standard: bool = false,

    pub fn compId(r: *const Residue) []const u8 {
        return std.mem.sliceTo(&r.name, 0);
    }
};

pub const Bond = struct {
    a: u32,
    b: u32,
};

pub const Structure = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8 = "",
    /// Source file path or PDB id (for the terminal's working directory and the HUD).
    source: []const u8 = "",
    /// Trajectory file attached with `open x.xtc` ("" = none).
    trajectory_source: []const u8 = "",
    /// Frames read on demand from that file (null = `frames` holds everything).
    traj: ?*@import("../io/trajectory.zig").Lazy = null,

    chains: []Chain = &.{},
    residues: []Residue = &.{},

    // --- per-atom immutable data
    atom_name: [][4]u8 = &.{}, // NUL padded (mmCIF names up to 4 chars)
    atom_element: []u8 = &.{},
    atom_residue: []u32 = &.{},
    /// B-factor and occupancy as half floats (0.25 steps above 256: enough for coloring; the
    /// file's serial numbers are not kept at all). 8 bytes per atom less on 3J3Q-sized files.
    atom_bfactor: []f16 = &.{},
    atom_occupancy: []f16 = &.{},
    atom_hetero: []bool = &.{}, // HETATM

    // --- per-atom display data
    atom_color: [][4]u8 = &.{},
    /// Colors of the other layers (see Layer); null until the layer is colored on its own.
    cartoon_color: ?[][4]u8 = null,
    surface_color: ?[][4]u8 = null,
    label_color: ?[][4]u8 = null,
    atom_repr: []Repr = &.{},
    atom_label: []Label = &.{},
    /// Glow strength 0..255 (`glow` command): a soft halo in the post pass.
    atom_glow: []u8 = &.{},
    /// Glow of the cartoon / surface layers; null until the layer glows on its own
    /// (`glow … cartoon`), then a copy of atom_glow that is edited separately.
    cartoon_glow: ?[]u8 = null,
    surface_glow: ?[]u8 = null,
    /// Outline strength 0..255 (`outline` command): a silhouette drawn by the post pass around
    /// these atoms even while `set outline` is off. Layers as for the glow.
    atom_outline: []u8 = &.{},
    cartoon_outline: ?[]u8 = null,
    surface_outline: ?[]u8 = null,
    /// Selection bitset (the single selection shared by 3D, sequence and commands).
    selected: std.DynamicBitSetUnmanaged = .{},

    // --- coordinates: one f32[3*atom_count] per frame
    frames: [][]f32 = &.{},
    current_frame: u32 = 0,

    // --- bonds
    bonds: []Bond = &.{},

    pub fn init(gpa: std.mem.Allocator) Structure {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Structure) void {
        if (self.traj) |t| t.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Frames available (1 for a static structure).
    pub fn frameCount(self: *const Structure) usize {
        return if (self.traj) |t| t.frame_count else self.frames.len;
    }

    /// Coordinates of frame `k` (lazily read for on-disk trajectories; main thread only).
    pub fn frameCoords(self: *const Structure, k: usize) []f32 {
        if (self.traj) |t| {
            if (t.frame(k)) |f| return f else |e| {
                if (!t.failed) {
                    t.failed = true;
                    @import("../log.zig").err("trajectory: cannot read frame {d}: {s}", .{ k + 1, @errorName(e) });
                }
                return self.frames[0];
            }
        }
        return self.frames[@min(k, self.frames.len - 1)];
    }

    /// Drop an attached on-disk trajectory (the file's own frames remain).
    pub fn detachTrajectory(self: *Structure) void {
        if (self.traj) |t| t.deinit();
        self.traj = null;
        self.current_frame = 0;
    }

    pub fn allocator(self: *Structure) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn atomCount(self: *const Structure) usize {
        return self.atom_element.len;
    }

    pub fn coords(self: *const Structure) []f32 {
        return self.frameCoords(self.current_frame);
    }

    pub fn atomPos(self: *const Structure, i: usize) [3]f32 {
        const c = self.coords();
        return .{ c[3 * i], c[3 * i + 1], c[3 * i + 2] };
    }

    pub fn atomName(self: *const Structure, i: usize) []const u8 {
        return std.mem.sliceTo(&self.atom_name[i], 0);
    }

    pub fn residueOfAtom(self: *const Structure, i: usize) *const Residue {
        return &self.residues[self.atom_residue[i]];
    }

    pub fn chainOfAtom(self: *const Structure, i: usize) *const Chain {
        return &self.chains[self.residueOfAtom(i).chain];
    }

    /// Allocate the per-atom arrays for `n` atoms in the arena (called once by parsers).
    pub fn allocAtoms(self: *Structure, n: usize, frame_count: usize) !void {
        const a = self.allocator();
        self.atom_name = try a.alloc([4]u8, n);
        self.atom_element = try a.alloc(u8, n);
        self.atom_residue = try a.alloc(u32, n);
        self.atom_bfactor = try a.alloc(f16, n);
        self.atom_occupancy = try a.alloc(f16, n);
        self.atom_hetero = try a.alloc(bool, n);
        self.atom_color = try a.alloc([4]u8, n);
        self.atom_repr = try a.alloc(Repr, n);
        self.atom_label = try a.alloc(Label, n);
        self.atom_glow = try a.alloc(u8, n);
        @memset(self.atom_glow, 0);
        self.atom_outline = try a.alloc(u8, n);
        @memset(self.atom_outline, 0);
        @memset(self.atom_color, .{ 0x90, 0x90, 0x90, 0xff });
        @memset(self.atom_repr, Repr.none);
        @memset(self.atom_label, .none);
        self.selected = try std.DynamicBitSetUnmanaged.initEmpty(a, n);
        self.frames = try a.alloc([]f32, frame_count);
        for (self.frames) |*f| f.* = try a.alloc(f32, 3 * n);
    }

    /// The colors drawn for `layer` (the atom colors while the layer follows them).
    pub fn layerColors(self: *const Structure, layer: Layer) [][4]u8 {
        return switch (layer) {
            .atom => self.atom_color,
            .cartoon => self.cartoon_color orelse self.atom_color,
            .surface => self.surface_color orelse self.atom_color,
            .labels => self.label_color orelse self.atom_color,
        };
    }

    /// The layer's own array (null while it follows the atom colors).
    pub fn layerOwn(self: *const Structure, layer: Layer) ?[][4]u8 {
        return switch (layer) {
            .atom => self.atom_color,
            .cartoon => self.cartoon_color,
            .surface => self.surface_color,
            .labels => self.label_color,
        };
    }

    /// Give `layer` its own colors: a copy of the atom colors (labels: all automatic), so a
    /// later write to part of it leaves the rest as it was drawn. Returns the array.
    pub fn ensureLayer(self: *Structure, layer: Layer) ![][4]u8 {
        if (self.layerOwn(layer)) |own| return own;
        const own = try self.allocator().alloc([4]u8, self.atomCount());
        if (layer == .labels) {
            @memset(own, .{ 0, 0, 0, label_auto_alpha });
        } else {
            @memcpy(own, self.atom_color);
        }
        switch (layer) {
            .atom => unreachable,
            .cartoon => self.cartoon_color = own,
            .surface => self.surface_color = own,
            .labels => self.label_color = own,
        }
        return own;
    }

    /// Per-atom effect strengths that the atom, cartoon and surface layers hold separately.
    pub const Attr = enum {
        glow,
        outline,

        pub fn name(a: Attr) []const u8 {
            return @tagName(a);
        }
    };

    fn attrField(self: anytype, attr: Attr, layer: Layer) @TypeOf(&self.cartoon_glow) {
        return switch (attr) {
            .glow => switch (layer) {
                .cartoon => &self.cartoon_glow,
                .surface => &self.surface_glow,
                .atom, .labels => unreachable,
            },
            .outline => switch (layer) {
                .cartoon => &self.cartoon_outline,
                .surface => &self.surface_outline,
                .atom, .labels => unreachable,
            },
        };
    }

    /// The atoms' array of `attr`.
    pub fn atomAttr(self: *const Structure, attr: Attr) []u8 {
        return switch (attr) {
            .glow => self.atom_glow,
            .outline => self.atom_outline,
        };
    }

    /// The `attr` drawn for `layer` (the atoms' while the layer follows it). Labels have none.
    pub fn layerAttr(self: *const Structure, attr: Attr, layer: Layer) []u8 {
        return switch (layer) {
            .atom, .labels => self.atomAttr(attr),
            .cartoon, .surface => @constCast(self).attrField(attr, layer).* orelse self.atomAttr(attr),
        };
    }

    /// The layer's own array of `attr` (null while it follows the atoms).
    pub fn layerAttrOwn(self: *const Structure, attr: Attr, layer: Layer) ?[]u8 {
        return switch (layer) {
            .atom => self.atomAttr(attr),
            .cartoon, .surface => @constCast(self).attrField(attr, layer).*,
            .labels => null,
        };
    }

    /// Give the cartoon or surface layer its own `attr`: a copy of the atoms'. Returns the array.
    pub fn ensureAttrLayer(self: *Structure, attr: Attr, layer: Layer) ![]u8 {
        if (self.layerAttrOwn(attr, layer)) |own| return own;
        std.debug.assert(layer == .cartoon or layer == .surface);
        const own = try self.allocator().alloc(u8, self.atomCount());
        @memcpy(own, self.atomAttr(attr));
        self.attrField(attr, layer).* = own;
        return own;
    }

    pub fn selectedCount(self: *const Structure) usize {
        return self.selected.count();
    }

    /// Axis-aligned bounding box of the current frame.
    pub fn bounds(self: *const Structure) struct { min: [3]f32, max: [3]f32 } {
        var lo = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
        var hi = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        const c = self.coords();
        var i: usize = 0;
        while (i + 2 < c.len) : (i += 3) {
            inline for (0..3) |k| {
                lo[k] = @min(lo[k], c[i + k]);
                hi[k] = @max(hi[k], c[i + k]);
            }
        }
        if (c.len == 0) return .{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } };
        return .{ .min = lo, .max = hi };
    }

    pub fn boundingSphere(self: *const Structure) struct { center: [3]f32, radius: f32 } {
        const b = self.bounds();
        const center = [3]f32{ (b.min[0] + b.max[0]) / 2, (b.min[1] + b.max[1]) / 2, (b.min[2] + b.max[2]) / 2 };
        var r2: f32 = 0;
        const c = self.coords();
        var i: usize = 0;
        while (i + 2 < c.len) : (i += 3) {
            const dx = c[i] - center[0];
            const dy = c[i + 1] - center[1];
            const dz = c[i + 2] - center[2];
            r2 = @max(r2, dx * dx + dy * dy + dz * dz);
        }
        return .{ .center = center, .radius = @sqrt(r2) };
    }
};

const amino_acids = [_][]const u8{
    "ALA", "ARG", "ASN", "ASP", "CYS", "GLN", "GLU", "GLY", "HIS", "ILE", "LEU", "LYS", "MET", "PHE", "PRO", "SER", "THR", "TRP", "TYR", "VAL",
    "MSE", "SEC", "PYL", "ASX", "GLX", "UNK",
    // force-field protonation / bonding variants (CHARMM HSD HSE HSP, AMBER HID HIE HIP, CYX, ASH GLH LYN)
    "HSD", "HSE", "HSP", "HID", "HIE", "HIP", "CYX", "CYM", "ASH", "GLH", "LYN",
};
const amino_one = "ARNDCQEGHILKMFPSTWYVMUOBZX" ++ "HHHHHHCCDEK";
const nucleotides = [_][]const u8{ "A", "C", "G", "U", "I", "DA", "DC", "DG", "DT", "DI", "N" };

pub fn isAminoAcid(name: []const u8) bool {
    for (amino_acids) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

pub fn isNucleotide(name: []const u8) bool {
    for (nucleotides) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

/// One-letter code for the sequence panel ('x' for non-standard residues).
pub fn oneLetter(name: []const u8) u8 {
    for (amino_acids, 0..) |s, i| if (std.mem.eql(u8, s, name)) return amino_one[i];
    for (nucleotides) |s| if (std.mem.eql(u8, s, name)) return name[name.len - 1];
    return 'x';
}

/// Backbone atom names of polymer residues (protein: N CA C O OXT; nucleic: sugar-phosphate).
pub fn isBackboneAtom(atom: []const u8, nucleic: bool) bool {
    const protein_bb = [_][]const u8{ "N", "CA", "C", "O", "OXT" };
    const nucleic_bb = [_][]const u8{ "P", "OP1", "OP2", "OP3", "O5'", "C5'", "C4'", "O4'", "C3'", "O3'", "C2'", "O2'", "C1'" };
    const list: []const []const u8 = if (nucleic) &nucleic_bb else &protein_bb;
    for (list) |s| if (std.mem.eql(u8, s, atom)) return true;
    return false;
}

/// Standard polymer residue names (amino acids + nucleotides).
pub fn isStandardResidue(name: []const u8) bool {
    return isAminoAcid(name) or isNucleotide(name);
}

/// Water residue names: the PDB ones and the MD force-field models (CHARMM TIP3, GROMACS SOL /
/// SPC, AMBER WAT / T3P, OPC, TIP4P / TIP5P).
pub fn isWater(name: []const u8) bool {
    const names = [_][]const u8{ "HOH", "WAT", "DOD", "TIP3", "TIP4", "TIP5", "SOL", "SPC", "SPCE", "T3P", "T4P", "T4E", "OPC", "TP3", "TP4", "TP5" };
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

test "force-field residue names are amino acids with the right one-letter code" {
    try std.testing.expect(isAminoAcid("HSD"));
    try std.testing.expect(isAminoAcid("HIE"));
    try std.testing.expect(isAminoAcid("CYX"));
    try std.testing.expectEqual(@as(u8, 'H'), oneLetter("HSD"));
    try std.testing.expectEqual(@as(u8, 'C'), oneLetter("CYX"));
    try std.testing.expectEqual(@as(u8, 'K'), oneLetter("LYN"));
    try std.testing.expectEqual(@as(u8, 'X'), oneLetter("UNK"));
    try std.testing.expect(!isAminoAcid("POPC"));
}

test "water names cover the PDB and the MD force fields" {
    try std.testing.expect(isWater("HOH"));
    try std.testing.expect(isWater("TIP3"));
    try std.testing.expect(isWater("SOL"));
    try std.testing.expect(isWater("WAT"));
    try std.testing.expect(!isWater("POPC"));
    try std.testing.expect(!isWater("HEM"));
}

/// Copy a string into a fixed NUL-padded buffer (truncating).
pub fn fixed(comptime n: usize, s: []const u8) [n]u8 {
    var out: [n]u8 = @splat(0);
    const len = @min(n, s.len);
    @memcpy(out[0..len], s[0..len]);
    return out;
}

/// Incremental builder used by the parsers: residues and chains are appended as
/// atoms stream in; atom arrays are preallocated from a first counting pass.
pub const Builder = struct {
    s: *Structure,
    gpa: std.mem.Allocator,
    chains: std.ArrayList(Chain) = .empty,
    residues: std.ArrayList(Residue) = .empty,
    atom_index: usize = 0,
    frame: usize = 0,
    cur_chain: ?usize = null,
    cur_residue: ?usize = null,
    chain_key: [4]u8 = @splat(0),
    residue_key: struct { seq: i32 = 0, ins: u8 = 0, name: [6]u8 = @splat(0) } = .{},

    pub fn init(gpa: std.mem.Allocator, s: *Structure) Builder {
        return .{ .s = s, .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.chains.deinit(b.gpa);
        b.residues.deinit(b.gpa);
    }

    pub const AtomInput = struct {
        name: []const u8,
        element: u8,
        serial: u32,
        chain: []const u8,
        res_name: []const u8,
        res_seq: i32,
        ins_code: u8,
        x: f32,
        y: f32,
        z: f32,
        occupancy: f32,
        bfactor: f32,
        hetero: bool,
    };

    /// Append an atom of the first frame (builds chains/residues as they change).
    pub fn addAtom(b: *Builder, in: AtomInput) !void {
        const s = b.s;
        const i = b.atom_index;
        if (i >= s.atomCount()) return error.TooManyAtoms;
        // nan / inf / absurd values (parseFloat accepts them) would break every grid downstream
        inline for (.{ in.x, in.y, in.z }) |v| if (!std.math.isFinite(v) or @abs(v) > max_coordinate) return error.InvalidCoordinate;
        const chain_key = fixed(4, in.chain);
        if (b.cur_chain == null or !std.mem.eql(u8, &chain_key, &b.chain_key)) {
            try b.chains.append(b.gpa, .{ .id = chain_key, .residue_start = @intCast(b.residues.items.len), .residue_count = 0 });
            b.cur_chain = b.chains.items.len - 1;
            b.chain_key = chain_key;
            b.cur_residue = null;
        }
        const res_name = fixed(6, in.res_name);
        if (b.cur_residue == null or in.res_seq != b.residue_key.seq or in.ins_code != b.residue_key.ins or !std.mem.eql(u8, &res_name, &b.residue_key.name)) {
            try b.residues.append(b.gpa, .{
                .name = res_name,
                .seq = in.res_seq,
                .ins_code = in.ins_code,
                .chain = @intCast(b.cur_chain.?),
                .atom_start = @intCast(i),
                .atom_count = 0,
                .is_standard = isStandardResidue(in.res_name),
            });
            b.cur_residue = b.residues.items.len - 1;
            b.residue_key = .{ .seq = in.res_seq, .ins = in.ins_code, .name = res_name };
            b.chains.items[b.cur_chain.?].residue_count += 1;
        }
        b.residues.items[b.cur_residue.?].atom_count += 1;
        s.atom_name[i] = fixed(4, in.name);
        s.atom_element[i] = in.element;
        s.atom_residue[i] = @intCast(b.cur_residue.?);
        s.atom_bfactor[i] = @floatCast(in.bfactor);
        s.atom_occupancy[i] = @floatCast(in.occupancy);
        s.atom_hetero[i] = in.hetero;
        const c = s.frames[0];
        c[3 * i] = in.x;
        c[3 * i + 1] = in.y;
        c[3 * i + 2] = in.z;
        b.atom_index += 1;
    }

    /// Chain/residue bookkeeping for atom `i` whose per-atom fields a parallel parser has already
    /// written (name, element, serial, coordinates, ...): only `atom_residue` is set here.
    pub fn groupAtom(b: *Builder, i: usize, chain_key: [4]u8, res_name: [6]u8, res_seq: i32, ins_code: u8) !void {
        const s = b.s;
        if (i >= s.atomCount()) return error.TooManyAtoms;
        if (b.cur_chain == null or !std.mem.eql(u8, &chain_key, &b.chain_key)) {
            try b.chains.append(b.gpa, .{ .id = chain_key, .residue_start = @intCast(b.residues.items.len), .residue_count = 0 });
            b.cur_chain = b.chains.items.len - 1;
            b.chain_key = chain_key;
            b.cur_residue = null;
        }
        if (b.cur_residue == null or res_seq != b.residue_key.seq or ins_code != b.residue_key.ins or !std.mem.eql(u8, &res_name, &b.residue_key.name)) {
            try b.residues.append(b.gpa, .{
                .name = res_name,
                .seq = res_seq,
                .ins_code = ins_code,
                .chain = @intCast(b.cur_chain.?),
                .atom_start = @intCast(i),
                .atom_count = 0,
                .is_standard = isStandardResidue(std.mem.sliceTo(&res_name, 0)),
            });
            b.cur_residue = b.residues.items.len - 1;
            b.residue_key = .{ .seq = res_seq, .ins = ins_code, .name = res_name };
            b.chains.items[b.cur_chain.?].residue_count += 1;
        }
        b.residues.items[b.cur_residue.?].atom_count += 1;
        s.atom_residue[i] = @intCast(b.cur_residue.?);
        b.atom_index = i + 1;
    }

    /// Set coordinates of atom `i` in a later frame.
    pub fn setFrameCoord(b: *Builder, frame: usize, i: usize, x: f32, y: f32, z: f32) void {
        const c = b.s.frames[frame];
        c[3 * i] = x;
        c[3 * i + 1] = y;
        c[3 * i + 2] = z;
    }

    /// Move chains/residues into the arena. The atom arrays are already final;
    /// if fewer atoms were added than allocated the slices are shrunk.
    pub fn finish(b: *Builder) !void {
        const s = b.s;
        const a = s.allocator();
        s.chains = try a.dupe(Chain, b.chains.items);
        s.residues = try a.dupe(Residue, b.residues.items);
        const n = b.atom_index;
        if (n < s.atomCount()) {
            s.atom_name = s.atom_name[0..n];
            s.atom_element = s.atom_element[0..n];
            s.atom_residue = s.atom_residue[0..n];
            s.atom_bfactor = s.atom_bfactor[0..n];
            s.atom_occupancy = s.atom_occupancy[0..n];
            s.atom_hetero = s.atom_hetero[0..n];
            s.atom_color = s.atom_color[0..n];
            s.atom_repr = s.atom_repr[0..n];
            s.atom_label = s.atom_label[0..n];
            s.atom_glow = s.atom_glow[0..n];
            s.atom_outline = s.atom_outline[0..n];
            for (s.frames) |*f| f.* = f.*[0 .. 3 * n];
            s.selected = try std.DynamicBitSetUnmanaged.initEmpty(a, n);
        }
    }
};

/// A break in a polymer chain: backbone atoms (CA, or P for nucleic acids) of two consecutive
/// polymer residues whose sequence numbers jump or that lie too far apart (missing residues
/// in a crystal structure). The view joins them with a dashed line.
pub const Gap = struct { a: u32, b: u32 };

fn backboneAtom(s: *const Structure, r: *const Residue) ?u32 {
    var p: ?u32 = null;
    for (r.atom_start..r.atom_start + r.atom_count) |i| {
        const name = s.atomName(i);
        if (std.mem.eql(u8, name, "CA") and s.atom_element[i] == 6) return @intCast(i);
        if (std.mem.eql(u8, name, "P")) p = @intCast(i);
    }
    return p;
}

/// Chain breaks between consecutive standard residues of each chain (caller frees).
pub fn chainGaps(s: *const Structure, gpa: std.mem.Allocator) ![]Gap {
    var out: std.ArrayList(Gap) = .empty;
    errdefer out.deinit(gpa);
    for (s.chains) |*ch| {
        var prev: ?*const Residue = null;
        var prev_atom: u32 = 0;
        for (ch.residue_start..ch.residue_start + ch.residue_count) |ri| {
            const r = &s.residues[ri];
            if (!r.is_standard) continue;
            const atom = backboneAtom(s, r) orelse continue;
            if (prev) |pr| {
                const nucleic = std.mem.eql(u8, s.atomName(atom), "P");
                const pa = s.atomPos(prev_atom);
                const pb = s.atomPos(atom);
                const d = @sqrt((pa[0] - pb[0]) * (pa[0] - pb[0]) + (pa[1] - pb[1]) * (pa[1] - pb[1]) + (pa[2] - pb[2]) * (pa[2] - pb[2]));
                const max_d: f32 = if (nucleic) 10.0 else 4.5;
                if (@as(i64, r.seq) - pr.seq > 1 or d > max_d) try out.append(gpa, .{ .a = prev_atom, .b = atom });
            }
            prev = r;
            prev_atom = atom;
        }
    }
    return out.toOwnedSlice(gpa);
}

test "chainGaps finds missing residues" {
    const gpa = std.testing.allocator;
    const pdb = @import("../io/pdb.zig");
    const fixtures = @import("fixtures");
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);
    const none = try chainGaps(&s, gpa);
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    var g = Structure.init(gpa);
    defer g.deinit();
    try pdb.parse(gpa, &g, fixtures.crn_gap_pdb);
    const gaps = try chainGaps(&g, gpa);
    defer gpa.free(gaps);
    try std.testing.expectEqual(@as(usize, 1), gaps.len);
    try std.testing.expectEqual(@as(i32, 9), g.residueOfAtom(gaps[0].a).seq);
    try std.testing.expectEqual(@as(i32, 14), g.residueOfAtom(gaps[0].b).seq);
}

test "builder groups atoms into residues and chains" {
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try s.allocAtoms(4, 1);
    var b = Builder.init(std.testing.allocator, &s);
    defer b.deinit();
    try b.addAtom(.{ .name = "N", .element = 7, .serial = 1, .chain = "A", .res_name = "ALA", .res_seq = 1, .ins_code = 0, .x = 0, .y = 0, .z = 0, .occupancy = 1, .bfactor = 10, .hetero = false });
    try b.addAtom(.{ .name = "CA", .element = 6, .serial = 2, .chain = "A", .res_name = "ALA", .res_seq = 1, .ins_code = 0, .x = 1.5, .y = 0, .z = 0, .occupancy = 1, .bfactor = 10, .hetero = false });
    try b.addAtom(.{ .name = "N", .element = 7, .serial = 3, .chain = "A", .res_name = "GLY", .res_seq = 2, .ins_code = 0, .x = 3, .y = 0, .z = 0, .occupancy = 1, .bfactor = 10, .hetero = false });
    try b.addAtom(.{ .name = "O", .element = 8, .serial = 4, .chain = "B", .res_name = "HOH", .res_seq = 101, .ins_code = 0, .x = 9, .y = 0, .z = 0, .occupancy = 1, .bfactor = 30, .hetero = true });
    try b.finish();
    try std.testing.expectEqual(@as(usize, 2), s.chains.len);
    try std.testing.expectEqual(@as(usize, 3), s.residues.len);
    try std.testing.expectEqualStrings("A", s.chains[0].name());
    try std.testing.expectEqual(@as(u32, 2), s.chains[0].residue_count);
    try std.testing.expectEqualStrings("GLY", s.residues[1].compId());
    try std.testing.expect(s.residues[0].is_standard);
    try std.testing.expect(!s.residues[2].is_standard);
    try std.testing.expectEqualStrings("CA", s.atomName(1));
    try std.testing.expectEqual(@as(f32, 1.5), s.atomPos(1)[0]);
    const bs = s.boundingSphere();
    try std.testing.expectApproxEqAbs(@as(f32, 4.5), bs.center[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 4.5), bs.radius, 1e-5);
}
