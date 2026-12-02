//! Atom specifier parser and evaluator (docs/SPEC.md §6 "指定子").
//!
//!   #1  /A,B  :10-50  :HEM  @CA  #1/A:10-50@CA
//!   protein ligand solvent ions helix strand sel ...   (keywords)
//!   A & B   A | B   ~A   (A)   A B (juxtaposition = union)
//!   ligand :< 5   (residues within 5 Å; @< atoms, /< chains, #< models)
//!
//! `parse` consumes the longest prefix of a command line that is a specifier
//! and reports how many bytes it used, so commands can parse the remaining
//! words as arguments (`color /A red`). Errors carry a byte position and, for
//! misspelled keywords, a suggestion. Evaluation produces one bitset per model.
const std = @import("std");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;

pub const Keyword = enum {
    all,
    sel,
    protein,
    nucleic,
    ligand,
    solvent,
    water,
    ions,
    helix,
    strand,
    coil,
    backbone,
    sidechain,
    hydrogen,

    pub fn describe(k: Keyword) []const u8 {
        return switch (k) {
            .all => "every atom",
            .sel => "the current selection",
            .protein => "standard amino-acid residues",
            .nucleic => "standard nucleotide residues",
            .ligand => "non-polymer residues with more than one atom (not water)",
            .solvent, .water => "water",
            .ions => "single-atom non-polymer residues",
            .helix => "residues in a helix",
            .strand => "residues in a β-strand",
            .coil => "polymer residues that are neither helix nor strand",
            .backbone => "polymer backbone atoms (N CA C O / P ... O3')",
            .sidechain => "polymer atoms that are not backbone",
            .hydrogen => "hydrogen atoms",
        };
    }
};

pub const keyword_names: [std.meta.fieldNames(Keyword).len][]const u8 = blk: {
    var out: [std.meta.fieldNames(Keyword).len][]const u8 = undefined;
    for (std.meta.fieldNames(Keyword), 0..) |f, i| out[i] = f;
    break :blk out;
};

pub const Level = enum { model, chain, residue, atom };

/// Name pattern: exact (case-insensitive) or with a trailing `*` wildcard.
pub const NamePat = struct {
    text: []const u8,
    wildcard: bool = false,

    pub fn matches(p: NamePat, name: []const u8) bool {
        if (p.wildcard) {
            if (name.len < p.text.len) return false;
            return std.ascii.eqlIgnoreCase(p.text, name[0..p.text.len]);
        }
        return std.ascii.eqlIgnoreCase(p.text, name);
    }
};

pub const ResItem = union(enum) {
    /// Sequence number range with an optional insertion code (0 = any).
    range: struct { lo: i32, hi: i32, ins: u8 },
    name: NamePat,
};

pub const IntRange = struct { lo: u32, hi: u32 };

/// One hierarchical term: `#models/chains:residues@atoms`; null parts match everything.
pub const Hier = struct {
    models: ?[]const IntRange = null,
    chains: ?[]const NamePat = null,
    residues: ?[]const ResItem = null,
    atoms: ?[]const NamePat = null,
};

pub const Node = union(enum) {
    hier: Hier,
    keyword: Keyword,
    not: u32,
    and_: [2]u32,
    or_: [2]u32,
    zone: struct { child: u32, level: Level, cutoff: f32 },
};

pub const Parsed = struct {
    /// Null when the text does not start with a specifier.
    root: ?u32 = null,
    nodes: []const Node = &.{},
    /// Bytes of the input consumed (including trailing whitespace).
    consumed: usize = 0,
};

pub const Diag = struct {
    pos: usize = 0,
    msg: []const u8 = "",
    buf: [160]u8 = undefined,

    fn set(d: *Diag, pos: usize, comptime fmt: []const u8, args: anytype) void {
        d.pos = pos;
        d.msg = std.fmt.bufPrint(&d.buf, fmt, args) catch &d.buf;
    }
};

pub const ParseError = error{ Syntax, OutOfMemory };

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    i: usize = 0,
    nodes: std.ArrayList(Node) = .empty,
    diag: *Diag,

    fn push(p: *Parser, n: Node) ParseError!u32 {
        try p.nodes.append(p.arena, n);
        return @intCast(p.nodes.items.len - 1);
    }

    fn skipSpaces(p: *Parser) void {
        while (p.i < p.text.len and (p.text[p.i] == ' ' or p.text[p.i] == '\t')) p.i += 1;
    }

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.text.len) p.text[p.i] else 0;
    }

    fn peekAt(p: *const Parser, off: usize) u8 {
        return if (p.i + off < p.text.len) p.text[p.i + off] else 0;
    }

    /// At '#': the token is exactly 3, 6 or 8 hex digits followed by a non-word character.
    fn looksLikeHexColor(p: *const Parser) bool {
        var n: usize = 0;
        while (std.ascii.isHex(p.peekAt(1 + n))) n += 1;
        if (n != 3 and n != 6 and n != 8) return false;
        return !isWordChar(p.peekAt(1 + n));
    }

    fn fail(p: *Parser, pos: usize, comptime fmt: []const u8, args: anytype) ParseError {
        p.diag.set(pos, fmt, args);
        return error.Syntax;
    }

    /// or := and ((`|` | juxtaposition) and)*
    fn parseOr(p: *Parser) ParseError!?u32 {
        var left = (try p.parseAnd()) orelse return null;
        while (true) {
            p.skipSpaces();
            const save = p.i;
            if (p.peek() == '|') {
                p.i += 1;
                p.skipSpaces();
                const right = (try p.parseAnd()) orelse return p.fail(p.i, "expected an atom specifier after '|'", .{});
                left = try p.push(.{ .or_ = .{ left, right } });
                continue;
            }
            const right = (try p.parseAnd()) orelse {
                p.i = save;
                return left;
            };
            left = try p.push(.{ .or_ = .{ left, right } });
        }
    }

    /// and := unary ((`&` unary) | zoneop number)*
    /// A zone operator applies to everything parsed so far at this level:
    /// `ligand & ~solvent :< 5` is `(ligand & ~solvent) :< 5`.
    fn parseAnd(p: *Parser) ParseError!?u32 {
        var left = (try p.parseUnary()) orelse return null;
        while (true) {
            p.skipSpaces();
            const ch = p.peek();
            if ((ch == '#' or ch == '/' or ch == ':' or ch == '@') and p.peekAt(1) == '<') {
                const level: Level = switch (ch) {
                    '#' => .model,
                    '/' => .chain,
                    ':' => .residue,
                    else => .atom,
                };
                p.i += 2;
                p.skipSpaces();
                const start = p.i;
                while (p.i < p.text.len and (std.ascii.isDigit(p.text[p.i]) or p.text[p.i] == '.')) p.i += 1;
                const num = std.fmt.parseFloat(f32, p.text[start..p.i]) catch return p.fail(start, "expected a distance in Å after '{c}<'", .{ch});
                left = try p.push(.{ .zone = .{ .child = left, .level = level, .cutoff = num } });
                continue;
            }
            if (ch != '&') return left;
            p.i += 1;
            p.skipSpaces();
            const right = (try p.parseUnary()) orelse return p.fail(p.i, "expected an atom specifier after '&'", .{});
            left = try p.push(.{ .and_ = .{ left, right } });
        }
    }

    /// unary := `~` unary | `(` or `)` | term
    fn parseUnary(p: *Parser) ParseError!?u32 {
        p.skipSpaces();
        const ch = p.peek();
        if (ch == '~') {
            p.i += 1;
            const child = (try p.parseUnary()) orelse return p.fail(p.i, "expected an atom specifier after '~'", .{});
            return try p.push(.{ .not = child });
        }
        if (ch == '(') {
            const open = p.i;
            p.i += 1;
            const inner = (try p.parseOr()) orelse return p.fail(p.i, "expected an atom specifier after '('", .{});
            p.skipSpaces();
            if (p.peek() != ')') return p.fail(open, "missing ')'", .{});
            p.i += 1;
            return inner;
        }
        return p.parseTerm();
    }

    fn isWordChar(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '\'' or ch == '*' or ch == '+' or ch == '.';
    }

    /// term := hierarchical spec | keyword. Returns null (consuming nothing) when
    /// the text does not look like a specifier.
    fn parseTerm(p: *Parser) ParseError!?u32 {
        const ch = p.peek();
        if (ch == '#' or ch == '/' or ch == ':' or ch == '@') {
            // `#ffaa00` / `#7b74f0` is a color, not a model: a model list must start with a digit
            // and must not be a 3-, 6- or 8-digit hex word.
            if (ch == '#' and !std.ascii.isDigit(p.peekAt(1))) return null;
            if (ch == '#' and p.looksLikeHexColor()) return null;
            if (p.peekAt(1) == '<') return null;
            return try p.parseHier();
        }
        if (!std.ascii.isAlphabetic(ch)) return null;
        const start = p.i;
        while (p.i < p.text.len and isWordChar(p.text[p.i])) p.i += 1;
        const word = p.text[start..p.i];
        if (std.meta.stringToEnum(Keyword, word)) |k| return try p.push(.{ .keyword = k });
        p.i = start;
        return null;
    }

    fn parseHier(p: *Parser) ParseError!u32 {
        var h: Hier = .{};
        while (true) {
            const ch = p.peek();
            if (ch == '#') {
                p.i += 1;
                h.models = try p.parseIntList();
            } else if (ch == '/') {
                p.i += 1;
                h.chains = try p.parseNameList("chain");
            } else if (ch == ':') {
                p.i += 1;
                h.residues = try p.parseResList();
            } else if (ch == '@') {
                p.i += 1;
                h.atoms = try p.parseNameList("atom");
            } else break;
        }
        return try p.push(.{ .hier = h });
    }

    fn parseIntList(p: *Parser) ParseError![]const IntRange {
        var list: std.ArrayList(IntRange) = .empty;
        while (true) {
            const start = p.i;
            while (p.i < p.text.len and std.ascii.isDigit(p.text[p.i])) p.i += 1;
            if (p.i == start) return p.fail(start, "expected a model number after '#'", .{});
            const lo = std.fmt.parseInt(u32, p.text[start..p.i], 10) catch return p.fail(start, "model number too large", .{});
            var hi = lo;
            if (p.peek() == '-' and std.ascii.isDigit(p.peekAt(1))) {
                p.i += 1;
                const s2 = p.i;
                while (p.i < p.text.len and std.ascii.isDigit(p.text[p.i])) p.i += 1;
                hi = std.fmt.parseInt(u32, p.text[s2..p.i], 10) catch return p.fail(s2, "model number too large", .{});
            }
            try list.append(p.arena, .{ .lo = @min(lo, hi), .hi = @max(lo, hi) });
            if (p.peek() != ',') break;
            p.i += 1;
        }
        return list.items;
    }

    fn parseName(p: *Parser, what: []const u8) ParseError!NamePat {
        const start = p.i;
        while (p.i < p.text.len and isWordChar(p.text[p.i])) p.i += 1;
        if (p.i == start) return p.fail(start, "expected a {s} name", .{what});
        var text = p.text[start..p.i];
        var wildcard = false;
        if (text[text.len - 1] == '*') {
            wildcard = true;
            text = text[0 .. text.len - 1];
        }
        return .{ .text = text, .wildcard = wildcard };
    }

    fn parseNameList(p: *Parser, what: []const u8) ParseError![]const NamePat {
        var list: std.ArrayList(NamePat) = .empty;
        while (true) {
            try list.append(p.arena, try p.parseName(what));
            if (p.peek() != ',') break;
            p.i += 1;
        }
        return list.items;
    }

    fn parseSignedInt(p: *Parser) ?i32 {
        const start = p.i;
        var j = p.i;
        if (j < p.text.len and p.text[j] == '-') j += 1;
        const digits = j;
        while (j < p.text.len and std.ascii.isDigit(p.text[j])) j += 1;
        if (j == digits) return null;
        const v = std.fmt.parseInt(i32, p.text[start..j], 10) catch return null;
        p.i = j;
        return v;
    }

    fn parseResList(p: *Parser) ParseError![]const ResItem {
        var list: std.ArrayList(ResItem) = .empty;
        while (true) {
            const start = p.i;
            const ch = p.peek();
            if (std.ascii.isDigit(ch) or (ch == '-' and std.ascii.isDigit(p.peekAt(1)))) {
                const lo = p.parseSignedInt() orelse return p.fail(start, "expected a residue number", .{});
                var hi = lo;
                var ins: u8 = 0;
                if (std.ascii.isAlphabetic(p.peek()) and !isWordChar(p.peekAt(1))) {
                    ins = std.ascii.toUpper(p.peek());
                    p.i += 1;
                } else if (p.peek() == '-') {
                    p.i += 1;
                    hi = p.parseSignedInt() orelse return p.fail(p.i, "expected the end of the residue range", .{});
                }
                try list.append(p.arena, .{ .range = .{ .lo = @min(lo, hi), .hi = @max(lo, hi), .ins = ins } });
            } else {
                try list.append(p.arena, .{ .name = try p.parseName("residue") });
            }
            if (p.peek() != ',') break;
            p.i += 1;
        }
        return list.items;
    }
};

/// Parse the specifier prefix of `text`. `root == null` means `text` does not
/// start with a specifier (nothing consumed; not an error).
pub fn parse(arena: std.mem.Allocator, text: []const u8, diag: *Diag) ParseError!Parsed {
    var p: Parser = .{ .arena = arena, .text = text, .diag = diag };
    const root = try p.parseOr();
    if (root == null) return .{};
    p.skipSpaces();
    return .{ .root = root, .nodes = p.nodes.items, .consumed = p.i };
}

/// Edit distance based suggestion for a misspelled keyword (null when nothing is close).
pub fn suggestKeyword(word: []const u8) ?[]const u8 {
    return closest(word, &keyword_names, 2);
}

/// Closest candidate by Levenshtein distance (≤ max_dist), case-insensitive.
pub fn closest(word: []const u8, candidates: []const []const u8, max_dist: usize) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = max_dist + 1;
    for (candidates) |cand| {
        const d = levenshtein(word, cand);
        if (d < best_d) {
            best_d = d;
            best = cand;
        }
    }
    return best;
}

pub fn levenshtein(a: []const u8, b: []const u8) usize {
    var prev: [64]usize = undefined;
    var cur: [64]usize = undefined;
    if (b.len >= prev.len) return a.len + b.len;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

// ---------------------------------------------------------------- evaluation

/// One bitset per model; the result of evaluating a specifier.
pub const Set = struct {
    masks: []std.DynamicBitSetUnmanaged,

    pub fn initEmpty(arena: std.mem.Allocator, models: []const *Structure) !Set {
        const masks = try arena.alloc(std.DynamicBitSetUnmanaged, models.len);
        for (masks, models) |*m, s| m.* = try .initEmpty(arena, s.atomCount());
        return .{ .masks = masks };
    }

    pub fn initFull(arena: std.mem.Allocator, models: []const *Structure) !Set {
        const masks = try arena.alloc(std.DynamicBitSetUnmanaged, models.len);
        for (masks, models) |*m, s| m.* = try .initFull(arena, s.atomCount());
        return .{ .masks = masks };
    }

    /// Current selection of every model.
    pub fn fromSelection(arena: std.mem.Allocator, models: []const *Structure) !Set {
        const masks = try arena.alloc(std.DynamicBitSetUnmanaged, models.len);
        for (masks, models) |*m, s| m.* = try s.selected.clone(arena);
        return .{ .masks = masks };
    }

    pub fn count(self: *const Set) usize {
        var n: usize = 0;
        for (self.masks) |m| n += m.count();
        return n;
    }

    pub fn isEmpty(self: *const Set) bool {
        return self.count() == 0;
    }

    pub fn unionWith(self: *Set, other: Set) void {
        for (self.masks, other.masks) |*a, b| a.setUnion(b);
    }

    pub fn intersectWith(self: *Set, other: Set) void {
        for (self.masks, other.masks) |*a, b| a.setIntersection(b);
    }

    pub fn invert(self: *Set) void {
        for (self.masks) |*a| a.toggleAll();
    }

    /// Number of residues with at least one atom in the set.
    pub fn residueCount(self: *const Set, models: []const *Structure) usize {
        var n: usize = 0;
        for (self.masks, models) |m, s| {
            var last: ?u32 = null;
            var it = m.iterator(.{});
            while (it.next()) |i| {
                const r = s.atom_residue[i];
                if (last == null or last.? != r) {
                    n += 1;
                    last = r;
                }
            }
        }
        return n;
    }
};

pub const EvalError = error{OutOfMemory};

/// Evaluate a parsed specifier against the open models. `p.root` must be set.
pub fn evaluate(arena: std.mem.Allocator, models: []const *Structure, p: Parsed) EvalError!Set {
    var ev: Evaluator = .{ .arena = arena, .models = models, .nodes = p.nodes };
    return ev.eval(p.root.?);
}

const Evaluator = struct {
    arena: std.mem.Allocator,
    models: []const *Structure,
    nodes: []const Node,

    fn eval(ev: *Evaluator, idx: u32) EvalError!Set {
        switch (ev.nodes[idx]) {
            .hier => |h| return ev.evalHier(h),
            .keyword => |k| return ev.evalKeyword(k),
            .not => |child| {
                var s = try ev.eval(child);
                s.invert();
                return s;
            },
            .and_ => |ab| {
                var a = try ev.eval(ab[0]);
                const b = try ev.eval(ab[1]);
                a.intersectWith(b);
                return a;
            },
            .or_ => |ab| {
                var a = try ev.eval(ab[0]);
                const b = try ev.eval(ab[1]);
                a.unionWith(b);
                return a;
            },
            .zone => |z| {
                const ref = try ev.eval(z.child);
                return ev.evalZone(ref, z.level, z.cutoff);
            },
        }
    }

    fn matchesAny(comptime T: type, pats: []const T, name: []const u8) bool {
        for (pats) |p| if (p.matches(name)) return true;
        return false;
    }

    fn residueMatches(items: []const ResItem, r: *const structure.Residue) bool {
        for (items) |it| switch (it) {
            .range => |rg| {
                if (r.seq >= rg.lo and r.seq <= rg.hi and (rg.ins == 0 or rg.ins == std.ascii.toUpper(r.ins_code))) return true;
            },
            .name => |pat| if (pat.matches(r.compId())) return true,
        };
        return false;
    }

    fn evalHier(ev: *Evaluator, h: Hier) EvalError!Set {
        var out = try Set.initEmpty(ev.arena, ev.models);
        for (ev.models, 0..) |s, mi| {
            if (h.models) |ranges| {
                var ok = false;
                for (ranges) |rg| if (mi + 1 >= rg.lo and mi + 1 <= rg.hi) {
                    ok = true;
                };
                if (!ok) continue;
            }
            if (h.chains == null and h.residues == null and h.atoms == null) {
                out.masks[mi].setAll();
                continue;
            }
            const mask = &out.masks[mi];
            for (s.chains) |ch| {
                if (h.chains) |pats| if (!matchesAny(NamePat, pats, ch.name())) continue;
                for (s.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |*r| {
                    if (h.residues) |items| if (!residueMatches(items, r)) continue;
                    const a0 = r.atom_start;
                    const a1 = r.atom_start + r.atom_count;
                    if (h.atoms) |pats| {
                        for (a0..a1) |i| if (matchesAny(NamePat, pats, s.atomName(i))) mask.set(i);
                    } else {
                        mask.setRangeValue(.{ .start = a0, .end = a1 }, true);
                    }
                }
            }
        }
        return out;
    }

    fn evalKeyword(ev: *Evaluator, k: Keyword) EvalError!Set {
        switch (k) {
            .all => return Set.initFull(ev.arena, ev.models),
            .sel => return Set.fromSelection(ev.arena, ev.models),
            else => {},
        }
        var out = try Set.initEmpty(ev.arena, ev.models);
        for (ev.models, 0..) |s, mi| {
            const mask = &out.masks[mi];
            if (k == .hydrogen) {
                for (s.atom_element, 0..) |z, i| if (z == 1) mask.set(i);
                continue;
            }
            for (s.residues) |*r| {
                const name = r.compId();
                const a0 = r.atom_start;
                const a1 = r.atom_start + r.atom_count;
                const whole = switch (k) {
                    .protein => structure.isAminoAcid(name),
                    .nucleic => structure.isNucleotide(name),
                    .solvent, .water => structure.isWater(name),
                    .ions => !r.is_standard and !structure.isWater(name) and r.atom_count == 1,
                    .ligand => !r.is_standard and !structure.isWater(name) and r.atom_count > 1,
                    .helix => r.ss == .helix,
                    .strand => r.ss == .strand,
                    .coil => r.is_standard and r.ss == .none,
                    .backbone, .sidechain => blk: {
                        if (!r.is_standard) break :blk false;
                        const nucleic = structure.isNucleotide(name);
                        for (a0..a1) |i| {
                            const bb = structure.isBackboneAtom(s.atomName(i), nucleic);
                            if (bb == (k == .backbone)) mask.set(i);
                        }
                        break :blk false;
                    },
                    .all, .sel, .hydrogen => unreachable,
                };
                if (whole) mask.setRangeValue(.{ .start = a0, .end = a1 }, true);
            }
        }
        return out;
    }

    const GridKey = struct {
        x: i32,
        y: i32,
        z: i32,
        fn of(p: [3]f32, cell: f32) GridKey {
            return .{ .x = @intFromFloat(@floor(p[0] / cell)), .y = @intFromFloat(@floor(p[1] / cell)), .z = @intFromFloat(@floor(p[2] / cell)) };
        }
        fn hash(k: GridKey) u64 {
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&k));
        }
    };

    const Entry = struct { h: u64, pos: [3]f32 };

    fn lessEntry(_: void, a: Entry, b: Entry) bool {
        return a.h < b.h;
    }

    /// Atoms within `cutoff` of any atom in `ref`, expanded to `level`.
    fn evalZone(ev: *Evaluator, ref: Set, level: Level, cutoff: f32) EvalError!Set {
        const cell = @max(cutoff, 0.1);
        // reference atoms sorted by cell hash
        var entries: std.ArrayList(Entry) = .empty;
        for (ev.models, 0..) |s, mi| {
            var it = ref.masks[mi].iterator(.{});
            while (it.next()) |i| {
                const p = s.atomPos(i);
                try entries.append(ev.arena, .{ .h = GridKey.of(p, cell).hash(), .pos = p });
            }
        }
        std.mem.sort(Entry, entries.items, {}, lessEntry);
        const items = entries.items;

        var out = try Set.initEmpty(ev.arena, ev.models);
        const c2 = cutoff * cutoff;
        for (ev.models, 0..) |s, mi| {
            const mask = &out.masks[mi];
            atoms: for (0..s.atomCount()) |i| {
                const p = s.atomPos(i);
                const k = GridKey.of(p, cell);
                var dz: i32 = -1;
                while (dz <= 1) : (dz += 1) {
                    var dy: i32 = -1;
                    while (dy <= 1) : (dy += 1) {
                        var dx: i32 = -1;
                        while (dx <= 1) : (dx += 1) {
                            const h = (GridKey{ .x = k.x + dx, .y = k.y + dy, .z = k.z + dz }).hash();
                            var lo = lowerBound(items, h);
                            while (lo < items.len and items[lo].h == h) : (lo += 1) {
                                const q = items[lo].pos;
                                const ddx = q[0] - p[0];
                                const ddy = q[1] - p[1];
                                const ddz = q[2] - p[2];
                                if (ddx * ddx + ddy * ddy + ddz * ddz <= c2) {
                                    mask.set(i);
                                    continue :atoms;
                                }
                            }
                        }
                    }
                }
            }
            // expand to the requested level
            switch (level) {
                .atom => {},
                .residue => for (s.residues) |r| {
                    const rg: std.bit_set.Range = .{ .start = r.atom_start, .end = r.atom_start + r.atom_count };
                    if (anyInRange(mask, rg)) mask.setRangeValue(rg, true);
                },
                .chain => for (s.chains) |ch| {
                    if (ch.residue_count == 0) continue;
                    const r0 = s.residues[ch.residue_start];
                    const r1 = s.residues[ch.residue_start + ch.residue_count - 1];
                    const rg: std.bit_set.Range = .{ .start = r0.atom_start, .end = r1.atom_start + r1.atom_count };
                    if (anyInRange(mask, rg)) mask.setRangeValue(rg, true);
                },
                .model => if (mask.count() > 0) mask.setAll(),
            }
        }
        return out;
    }

    fn anyInRange(mask: *const std.DynamicBitSetUnmanaged, rg: std.bit_set.Range) bool {
        var i = rg.start;
        while (i < rg.end) : (i += 1) if (mask.isSet(i)) return true;
        return false;
    }

    fn lowerBound(items: []const Entry, h: u64) usize {
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (items[mid].h < h) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

/// Canonical specifier of one atom, e.g. `#1/A:44@CZ` (used when GUI clicks become commands).
pub fn atomSpec(buf: []u8, model_index: usize, s: *const Structure, atom: usize) []const u8 {
    const r = s.residueOfAtom(atom);
    const ch = s.chainOfAtom(atom);
    var ins: [1]u8 = .{r.ins_code};
    return std.fmt.bufPrint(buf, "#{d}/{s}:{d}{s}@{s}", .{ model_index + 1, ch.name(), r.seq, if (r.ins_code != 0) ins[0..] else "", s.atomName(atom) }) catch buf[0..0];
}

/// Canonical specifier of one residue, e.g. `#1/A:44`.
pub fn residueSpec(buf: []u8, model_index: usize, s: *const Structure, residue: usize) []const u8 {
    const r = &s.residues[residue];
    const ch = &s.chains[r.chain];
    var ins: [1]u8 = .{r.ins_code};
    return std.fmt.bufPrint(buf, "#{d}/{s}:{d}{s}", .{ model_index + 1, ch.name(), r.seq, if (r.ins_code != 0) ins[0..] else "" }) catch buf[0..0];
}

// ---------------------------------------------------------------- tests

const fixtures = @import("fixtures");
const pdb = @import("../io/pdb.zig");

fn loadCrambin(gpa: std.mem.Allocator) !*Structure {
    const s = try gpa.create(Structure);
    s.* = Structure.init(gpa);
    try pdb.parse(gpa, s, fixtures.crn_pdb);
    return s;
}

fn evalText(arena: std.mem.Allocator, models: []const *Structure, text: []const u8) !Set {
    var diag: Diag = .{};
    const p = try parse(arena, text, &diag);
    try std.testing.expect(p.root != null);
    return evaluate(arena, models, p);
}

test "hex colors starting with a digit are not model ids" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const r = try parse(arena, "#7b74f0", &diag);
    try std.testing.expect(r.root == null);
    try std.testing.expectEqual(@as(usize, 0), r.consumed);
    const r2 = try parse(arena, "#12/A", &diag);
    try std.testing.expect(r2.root != null);
    const r3 = try parse(arena, "#1 red", &diag);
    try std.testing.expect(r3.root != null);
}

test "parse consumes only the specifier prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};

    const a = try parse(arena, "/A:10-50@CA red", &diag);
    try std.testing.expectEqual(@as(usize, 12), a.consumed);
    const h = a.nodes[a.root.?].hier;
    try std.testing.expectEqualStrings("A", h.chains.?[0].text);
    try std.testing.expectEqual(@as(i32, 10), h.residues.?[0].range.lo);
    try std.testing.expectEqual(@as(i32, 50), h.residues.?[0].range.hi);
    try std.testing.expectEqualStrings("CA", h.atoms.?[0].text);

    const b = try parse(arena, "sel #ffaa00", &diag);
    try std.testing.expectEqual(@as(usize, 4), b.consumed);
    try std.testing.expectEqual(Keyword.sel, b.nodes[b.root.?].keyword);

    const none = try parse(arena, "bychain", &diag);
    try std.testing.expect(none.root == null);
    try std.testing.expectEqual(@as(usize, 0), none.consumed);

    const z = try parse(arena, "ligand :< 5 & ~solvent", &diag);
    try std.testing.expectEqual(@as(usize, 22), z.consumed);
    try std.testing.expect(z.nodes[z.root.?] == .and_);

    const m = try parse(arena, "#1,3-4/a,b:HEM,52A@c*", &diag);
    const hm = m.nodes[m.root.?].hier;
    try std.testing.expectEqual(@as(usize, 2), hm.models.?.len);
    try std.testing.expectEqual(@as(u32, 4), hm.models.?[1].hi);
    try std.testing.expectEqual(@as(u8, 'A'), hm.residues.?[1].range.ins);
    try std.testing.expect(hm.atoms.?[0].wildcard);

    try std.testing.expectError(error.Syntax, parse(arena, "/A &", &diag));
    try std.testing.expectEqual(@as(usize, 4), diag.pos);
    try std.testing.expectError(error.Syntax, parse(arena, "(ligand", &diag));
    try std.testing.expectEqualStrings("ligand", suggestKeyword("ligad").?);
    try std.testing.expect(suggestKeyword("xyzzyq") == null);
}

test "evaluate on crambin" {
    const gpa = std.testing.allocator;
    const s = try loadCrambin(gpa);
    defer {
        s.deinit();
        gpa.destroy(s);
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = [_]*Structure{s};

    try std.testing.expectEqual(s.atomCount(), (try evalText(arena, &models, "all")).count());
    try std.testing.expectEqual(s.atomCount(), (try evalText(arena, &models, "#1")).count());
    try std.testing.expectEqual(@as(usize, 0), (try evalText(arena, &models, "#2")).count());
    try std.testing.expectEqual(@as(usize, 46), (try evalText(arena, &models, "@CA")).count());
    try std.testing.expectEqual(@as(usize, 46), (try evalText(arena, &models, "protein & @ca")).count());
    try std.testing.expectEqual(@as(usize, 41), (try evalText(arena, &models, ":1-50@CA & ~:1-5")).count());
    try std.testing.expectEqual(@as(usize, 12), (try evalText(arena, &models, ":CYS@SG,CA")).count());
    // crambin: 2 helices (7-19, 23-30) and 2 strands (1-4, 32-35) in the PDB header
    const helix = try evalText(arena, &models, "helix");
    try std.testing.expectEqual(@as(usize, 21), helix.residueCount(&models));
    try std.testing.expectEqual(@as(usize, 8), (try evalText(arena, &models, "strand")).residueCount(&models));
    try std.testing.expectEqual(@as(usize, 0), (try evalText(arena, &models, "ligand | solvent")).count());
    // zone: residues within 4 Å of residue 1 include residue 1 itself and its neighbours
    const zone = try evalText(arena, &models, ":1 :< 4");
    try std.testing.expect(zone.residueCount(&models) >= 2);
    try std.testing.expect(zone.count() > (try evalText(arena, &models, ":1")).count());
    const sel = try evalText(arena, &models, "sel");
    try std.testing.expectEqual(@as(usize, 0), sel.count());
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("#1/A:1@N", atomSpec(&buf, 0, s, 0));
    try std.testing.expectEqualStrings("#1/A:1", residueSpec(&buf, 0, s, 0));
}
