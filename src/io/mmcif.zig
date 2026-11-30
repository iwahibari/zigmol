//! mmCIF reader: a streaming CIF tokenizer plus the atom_site, struct_conf and
//! struct_sheet_range categories. Alternate locations: only the first is kept.
//! Multiple models (pdbx_PDB_model_num) with equal atom counts become frames.
const std = @import("std");

/// Widest _atom_site loop we keep per row (wwPDB files use about 21 columns; some tools add more).
const max_columns = 96;
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Structure = structure.Structure;

pub const Error = error{ NoAtoms, TooManyAtoms, OutOfMemory, InvalidCoordinate, Syntax };

/// CIF token stream. Values are returned without quotes; `?` and `.` are returned as-is
/// (callers treat them as missing).
pub const Tokenizer = struct {
    text: []const u8,
    pos: usize = 0,

    pub const Token = struct {
        text: []const u8,
        kind: Kind,
        pub const Kind = enum { value, tag, loop, data, save, stop };
    };

    pub fn next(t: *Tokenizer) ?Token {
        const s = t.text;
        while (t.pos < s.len) {
            const c = s[t.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                t.pos += 1;
                continue;
            }
            if (c == '#') {
                while (t.pos < s.len and s[t.pos] != '\n') t.pos += 1;
                continue;
            }
            // text field: ';' at the start of a line
            if (c == ';' and (t.pos == 0 or s[t.pos - 1] == '\n')) {
                const start = t.pos + 1;
                var p = start;
                while (true) {
                    const nl = std.mem.indexOfScalarPos(u8, s, p, '\n') orelse {
                        t.pos = s.len;
                        return .{ .text = s[start..], .kind = .value };
                    };
                    if (nl + 1 < s.len and s[nl + 1] == ';') {
                        t.pos = nl + 2;
                        var end = nl;
                        if (end > start and s[end - 1] == '\r') end -= 1;
                        return .{ .text = s[start..end], .kind = .value };
                    }
                    p = nl + 1;
                }
            }
            if (c == '\'' or c == '"') {
                // quoted: ends at a matching quote followed by whitespace/EOL
                const start = t.pos + 1;
                var p = start;
                while (p < s.len) : (p += 1) {
                    if (s[p] == c and (p + 1 >= s.len or s[p + 1] == ' ' or s[p + 1] == '\t' or s[p + 1] == '\n' or s[p + 1] == '\r')) {
                        t.pos = p + 1;
                        return .{ .text = s[start..p], .kind = .value };
                    }
                }
                t.pos = s.len;
                return .{ .text = s[start..], .kind = .value };
            }
            const start = t.pos;
            var p = start;
            while (p < s.len and s[p] != ' ' and s[p] != '\t' and s[p] != '\n' and s[p] != '\r') p += 1;
            t.pos = p;
            const word = s[start..p];
            if (word[0] == '_') return .{ .text = word, .kind = .tag };
            if (word.len >= 5 and std.ascii.eqlIgnoreCase(word[0..5], "loop_")) return .{ .text = word, .kind = .loop };
            if (word.len >= 5 and std.ascii.eqlIgnoreCase(word[0..5], "data_")) return .{ .text = word, .kind = .data };
            if (word.len >= 5 and std.ascii.eqlIgnoreCase(word[0..5], "save_")) return .{ .text = word, .kind = .save };
            if (word.len == 5 and std.ascii.eqlIgnoreCase(word, "stop_")) return .{ .text = word, .kind = .stop };
            return .{ .text = word, .kind = .value };
        }
        return null;
    }

    pub fn peekKind(t: *Tokenizer) ?Token.Kind {
        const save = t.pos;
        defer t.pos = save;
        const tok = t.next() orelse return null;
        return tok.kind;
    }
};

fn missing(v: []const u8) bool {
    return v.len == 0 or (v.len == 1 and (v[0] == '?' or v[0] == '.'));
}

/// Fast path for plain decimals ("-12.345"); falls back to std for exponents etc.
pub fn parseF(v: []const u8) ?f32 {
    if (missing(v)) return null;
    var i: usize = 0;
    var neg = false;
    if (v[0] == '-' or v[0] == '+') {
        neg = v[0] == '-';
        i = 1;
    }
    var mant: u64 = 0;
    var digits: u32 = 0;
    var frac_digits: u32 = 0;
    var seen_dot = false;
    while (i < v.len) : (i += 1) {
        const ch = v[i];
        if (ch >= '0' and ch <= '9') {
            if (digits < 18) {
                mant = mant * 10 + (ch - '0');
                digits += 1;
                if (seen_dot) frac_digits += 1;
            }
        } else if (ch == '.' and !seen_dot) {
            seen_dot = true;
        } else {
            return std.fmt.parseFloat(f32, v) catch null;
        }
    }
    if (digits == 0) return std.fmt.parseFloat(f32, v) catch null;
    const pow10 = [_]f64{ 1, 10, 100, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18 };
    var f = @as(f64, @floatFromInt(mant)) / pow10[frac_digits];
    if (neg) f = -f;
    return @floatCast(f);
}

fn parseI(v: []const u8) ?i32 {
    if (missing(v)) return null;
    return std.fmt.parseInt(i32, v, 10) catch null;
}

const AtomSiteCols = struct {
    group: ?usize = null,
    id: ?usize = null,
    type_symbol: ?usize = null,
    label_atom_id: ?usize = null,
    label_alt_id: ?usize = null,
    label_comp_id: ?usize = null,
    label_asym_id: ?usize = null,
    label_seq_id: ?usize = null,
    ins_code: ?usize = null,
    x: ?usize = null,
    y: ?usize = null,
    z: ?usize = null,
    occupancy: ?usize = null,
    bfactor: ?usize = null,
    auth_seq_id: ?usize = null,
    auth_comp_id: ?usize = null,
    auth_asym_id: ?usize = null,
    auth_atom_id: ?usize = null,
    model_num: ?usize = null,
    count: usize = 0,

    fn assign(c: *AtomSiteCols, tag: []const u8, idx: usize) void {
        const item = tag["_atom_site.".len..];
        const map = .{
            .{ "group_PDB", "group" },            .{ "id", "id" },                       .{ "type_symbol", "type_symbol" },      .{ "label_atom_id", "label_atom_id" },
            .{ "label_alt_id", "label_alt_id" },  .{ "label_comp_id", "label_comp_id" }, .{ "label_asym_id", "label_asym_id" },  .{ "label_seq_id", "label_seq_id" },
            .{ "pdbx_PDB_ins_code", "ins_code" }, .{ "Cartn_x", "x" },                   .{ "Cartn_y", "y" },                    .{ "Cartn_z", "z" },
            .{ "occupancy", "occupancy" },        .{ "B_iso_or_equiv", "bfactor" },      .{ "auth_seq_id", "auth_seq_id" },      .{ "auth_comp_id", "auth_comp_id" },
            .{ "auth_asym_id", "auth_asym_id" },  .{ "auth_atom_id", "auth_atom_id" },   .{ "pdbx_PDB_model_num", "model_num" },
        };
        inline for (map) |m| {
            if (std.mem.eql(u8, item, m[0])) @field(c, m[1]) = idx;
        }
    }
};

const SsRange = struct { chain: [4]u8, start: i32, end: i32, kind: structure.SecondaryStructure };

/// Parse mmCIF text into `s` (freshly initialized).
pub fn parse(gpa: std.mem.Allocator, s: *Structure, text: []const u8) !void {
    return parseWith(gpa, s, text, null);
}

/// `progress` (when given) is advanced over both passes (0..2·text.len).
pub fn parseWith(gpa: std.mem.Allocator, s: *Structure, text: []const u8, progress: ?*@import("loader.zig").Progress) !void {
    // Pass 1: locate the atom_site loop, read its column order, count rows per model.
    var cols: AtomSiteCols = .{};
    var values_start: usize = 0;
    var toks: usize = 0;
    {
        var t = Tokenizer{ .text = text };
        var found = false;
        while (t.next()) |tok| {
            toks += 1;
            if (toks % 8192 == 0) if (progress) |p| p.set(.parse, t.pos, 2 * text.len);
            if (tok.kind != .loop) continue;
            // collect tags of this loop
            var idx: usize = 0;
            var is_atom_site = false;
            while (t.peekKind() == .tag) {
                const tag = t.next().?;
                if (std.mem.startsWith(u8, tag.text, "_atom_site.")) {
                    is_atom_site = true;
                    cols.assign(tag.text, idx);
                }
                idx += 1;
            }
            if (is_atom_site) {
                cols.count = idx;
                values_start = t.pos;
                found = true;
                break;
            }
        }
        if (!found or cols.x == null or cols.y == null or cols.z == null) return error.NoAtoms;
    }

    // Count rows (values until next tag/loop/data), and how many are in the first model.
    var row_count: usize = 0;
    var first_model_rows: usize = 0;
    var model_count: usize = 0;
    {
        var t = Tokenizer{ .text = text, .pos = values_start };
        var col: usize = 0;
        var row_first_model = true;
        var first_model: ?[]const u8 = null;
        var keep_alt = true;
        while (t.next()) |tok| {
            toks += 1;
            if (toks % 8192 == 0) if (progress) |p| p.set(.parse, text.len + t.pos, 2 * text.len);
            if (tok.kind != .value) break;
            if (cols.model_num != null and col == cols.model_num.?) {
                if (first_model == null) first_model = tok.text;
                row_first_model = std.mem.eql(u8, first_model.?, tok.text);
            }
            if (cols.label_alt_id != null and col == cols.label_alt_id.?) keep_alt = keepAlt(tok.text);
            col += 1;
            if (col == cols.count) {
                row_count += 1;
                if (row_first_model and keep_alt) first_model_rows += 1;
                col = 0;
                row_first_model = true;
                keep_alt = true;
            }
        }
        if (cols.model_num != null and row_count > 0) {
            // models counted below during fill; estimate frames by distinct model ids
            model_count = countModels(text, values_start, cols);
        }
    }
    if (first_model_rows == 0) return error.NoAtoms;
    const frames: usize = if (model_count > 1) model_count else 1;
    try s.allocAtoms(first_model_rows, frames);

    var b = structure.Builder.init(gpa, s);
    defer b.deinit();

    // Pass 2: fill atoms.
    {
        var t = Tokenizer{ .text = text, .pos = values_start };
        var col: usize = 0;
        var row: [max_columns][]const u8 = undefined;
        var first_model: ?[]const u8 = null;
        var frame: usize = 0;
        var frame_atom: usize = 0;
        var frames_valid = true;
        var cur_model: []const u8 = "";
        while (t.next()) |tok| {
            if (tok.kind != .value) break;
            if (col < row.len) row[col] = tok.text;
            col += 1;
            if (col < cols.count) continue;
            col = 0;
            // --- complete row
            const get = struct {
                fn f(r: *const [max_columns][]const u8, idx: ?usize) []const u8 {
                    const i = idx orelse return "";
                    return if (i < max_columns) r[i] else "";
                }
            }.f;
            if (cols.label_alt_id != null and !keepAlt(get(&row, cols.label_alt_id))) continue;
            const model = get(&row, cols.model_num);
            if (cols.model_num != null) {
                if (first_model == null) first_model = model;
                if (!std.mem.eql(u8, model, cur_model)) {
                    if (cur_model.len != 0) {
                        if (frame > 0 and frame_atom != first_model_rows) frames_valid = false;
                        frame += 1;
                        frame_atom = 0;
                    }
                    cur_model = model;
                }
            }
            const x = parseF(get(&row, cols.x)) orelse return error.InvalidCoordinate;
            const y = parseF(get(&row, cols.y)) orelse return error.InvalidCoordinate;
            const z = parseF(get(&row, cols.z)) orelse return error.InvalidCoordinate;
            if (frame > 0) {
                if (frame < s.frames.len and frame_atom < first_model_rows) {
                    b.setFrameCoord(frame, frame_atom, x, y, z);
                    frame_atom += 1;
                } else frames_valid = false;
                continue;
            }
            const name = if (cols.auth_atom_id != null and !missing(get(&row, cols.auth_atom_id))) get(&row, cols.auth_atom_id) else get(&row, cols.label_atom_id);
            const res_name = if (cols.auth_comp_id != null and !missing(get(&row, cols.auth_comp_id))) get(&row, cols.auth_comp_id) else get(&row, cols.label_comp_id);
            const chain = if (cols.auth_asym_id != null and !missing(get(&row, cols.auth_asym_id))) get(&row, cols.auth_asym_id) else get(&row, cols.label_asym_id);
            const seq = parseI(get(&row, cols.auth_seq_id)) orelse parseI(get(&row, cols.label_seq_id)) orelse 0;
            const ins_raw = get(&row, cols.ins_code);
            const ins: u8 = if (missing(ins_raw)) 0 else ins_raw[0];
            var element = elements.fromSymbol(get(&row, cols.type_symbol));
            if (element == 0) element = elements.guessFromAtomName(name, structure.isStandardResidue(res_name));
            const serial: u32 = @intCast(@max(parseI(get(&row, cols.id)) orelse 0, 0));
            const group = get(&row, cols.group);
            try b.addAtom(.{
                .name = name,
                .element = element,
                .serial = serial,
                .chain = chain,
                .res_name = res_name,
                .res_seq = seq,
                .ins_code = ins,
                .x = x,
                .y = y,
                .z = z,
                .occupancy = parseF(get(&row, cols.occupancy)) orelse 1.0,
                .bfactor = parseF(get(&row, cols.bfactor)) orelse 0.0,
                .hetero = std.mem.eql(u8, group, "HETATM"),
            });
        }
        try b.finish();
        if (!frames_valid or (s.frames.len > 1 and frame_atom != first_model_rows and frame_atom != 0)) s.frames = s.frames[0..1];
    }

    // Secondary structure from struct_conf (helices) and struct_sheet_range (strands).
    var ss: std.ArrayList(SsRange) = .empty;
    defer ss.deinit(gpa);
    try readSsRanges(gpa, text, &ss);
    for (ss.items) |r| {
        for (s.chains) |ch| {
            if (!std.mem.eql(u8, &ch.id, &r.chain)) continue;
            for (s.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |*res| {
                if (res.seq >= r.start and res.seq <= r.end) res.ss = r.kind;
            }
        }
    }
}

fn keepAlt(v: []const u8) bool {
    return missing(v) or std.mem.eql(u8, v, "A") or std.mem.eql(u8, v, "1");
}

fn countModels(text: []const u8, values_start: usize, cols: AtomSiteCols) usize {
    var t = Tokenizer{ .text = text, .pos = values_start };
    var col: usize = 0;
    var last: []const u8 = "";
    var n: usize = 0;
    while (t.next()) |tok| {
        if (tok.kind != .value) break;
        if (col == cols.model_num.?) {
            if (!std.mem.eql(u8, last, tok.text)) {
                n += 1;
                last = tok.text;
            }
        }
        col += 1;
        if (col == cols.count) col = 0;
    }
    return n;
}

/// Read a loop (or single-row key/value block) for one category into rows,
/// calling `onRow(tags, values)`. Generic helper for the small categories.
fn readCategory(gpa: std.mem.Allocator, text: []const u8, category: []const u8, ctx: anytype, comptime onRow: fn (@TypeOf(ctx), []const []const u8, []const []const u8) anyerror!void) !void {
    var t = Tokenizer{ .text = text };
    var tags: std.ArrayList([]const u8) = .empty;
    defer tags.deinit(gpa);
    var vals: std.ArrayList([]const u8) = .empty;
    defer vals.deinit(gpa);
    while (t.next()) |tok| {
        switch (tok.kind) {
            .loop => {
                tags.clearRetainingCapacity();
                var is_cat = false;
                while (t.peekKind() == .tag) {
                    const tag = t.next().?;
                    if (std.mem.startsWith(u8, tag.text, category)) is_cat = true;
                    try tags.append(gpa, tag.text);
                }
                if (!is_cat) continue;
                while (t.peekKind() == .value) {
                    vals.clearRetainingCapacity();
                    var k: usize = 0;
                    while (k < tags.items.len) : (k += 1) {
                        const v = t.next() orelse break;
                        try vals.append(gpa, v.text);
                    }
                    if (vals.items.len == tags.items.len) try onRow(ctx, tags.items, vals.items);
                }
            },
            .tag => {
                if (!std.mem.startsWith(u8, tok.text, category)) continue;
                // key/value block: collect consecutive tag value pairs of this category
                tags.clearRetainingCapacity();
                vals.clearRetainingCapacity();
                try tags.append(gpa, tok.text);
                const v = t.next() orelse break;
                try vals.append(gpa, v.text);
                while (t.peekKind() == .tag) {
                    const save = t.pos;
                    const tag = t.next().?;
                    if (!std.mem.startsWith(u8, tag.text, category)) {
                        t.pos = save;
                        break;
                    }
                    try tags.append(gpa, tag.text);
                    const vv = t.next() orelse break;
                    try vals.append(gpa, vv.text);
                }
                try onRow(ctx, tags.items, vals.items);
            },
            else => {},
        }
    }
}

fn colValue(tags: []const []const u8, vals: []const []const u8, name: []const u8) []const u8 {
    for (tags, 0..) |t, i| {
        const dot = std.mem.indexOfScalar(u8, t, '.') orelse continue;
        if (std.mem.eql(u8, t[dot + 1 ..], name)) return vals[i];
    }
    return "";
}

fn readSsRanges(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(SsRange)) !void {
    const Ctx = struct { gpa: std.mem.Allocator, out: *std.ArrayList(SsRange) };
    const ctx: Ctx = .{ .gpa = gpa, .out = out };
    try readCategory(gpa, text, "_struct_conf.", ctx, struct {
        fn f(c: Ctx, tags: []const []const u8, vals: []const []const u8) anyerror!void {
            const kind = colValue(tags, vals, "conf_type_id");
            if (!std.mem.startsWith(u8, kind, "HELX")) return;
            const chain = colValue(tags, vals, "beg_auth_asym_id");
            const start = parseI(colValue(tags, vals, "beg_auth_seq_id")) orelse return;
            const end = parseI(colValue(tags, vals, "end_auth_seq_id")) orelse return;
            try c.out.append(c.gpa, .{ .chain = structure.fixed(4, chain), .start = start, .end = end, .kind = .helix });
        }
    }.f);
    try readCategory(gpa, text, "_struct_sheet_range.", ctx, struct {
        fn f(c: Ctx, tags: []const []const u8, vals: []const []const u8) anyerror!void {
            const chain = colValue(tags, vals, "beg_auth_asym_id");
            const start = parseI(colValue(tags, vals, "beg_auth_seq_id")) orelse return;
            const end = parseI(colValue(tags, vals, "end_auth_seq_id")) orelse return;
            try c.out.append(c.gpa, .{ .chain = structure.fixed(4, chain), .start = start, .end = end, .kind = .strand });
        }
    }.f);
}

test "tokenizer handles quotes, comments and text fields" {
    const text =
        \\data_X
        \\# comment
        \\_a.b 'two words' "dq" plain
        \\;multi
        \\line
        \\;
        \\loop_
    ;
    var t = Tokenizer{ .text = text };
    try std.testing.expectEqual(Tokenizer.Token.Kind.data, t.next().?.kind);
    try std.testing.expectEqualStrings("_a.b", t.next().?.text);
    try std.testing.expectEqualStrings("two words", t.next().?.text);
    try std.testing.expectEqualStrings("dq", t.next().?.text);
    try std.testing.expectEqualStrings("plain", t.next().?.text);
    try std.testing.expectEqualStrings("multi\nline", t.next().?.text);
    try std.testing.expectEqual(Tokenizer.Token.Kind.loop, t.next().?.kind);
    try std.testing.expect(t.next() == null);
}

test "fast float parsing" {
    try std.testing.expectApproxEqAbs(@as(f32, -12.345), parseF("-12.345").?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), parseF("100").?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), parseF(".5").?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5e3), parseF("1.5e3").?, 1e-3);
    try std.testing.expect(parseF("?") == null);
    try std.testing.expect(parseF("abc") == null);
}

test "parse minimal mmcif" {
    const text =
        \\data_T
        \\loop_
        \\_struct_conf.conf_type_id
        \\_struct_conf.beg_auth_asym_id
        \\_struct_conf.beg_auth_seq_id
        \\_struct_conf.end_auth_asym_id
        \\_struct_conf.end_auth_seq_id
        \\HELX_P A 1 A 2
        \\loop_
        \\_atom_site.group_PDB
        \\_atom_site.id
        \\_atom_site.type_symbol
        \\_atom_site.label_atom_id
        \\_atom_site.label_alt_id
        \\_atom_site.label_comp_id
        \\_atom_site.label_asym_id
        \\_atom_site.Cartn_x
        \\_atom_site.Cartn_y
        \\_atom_site.Cartn_z
        \\_atom_site.occupancy
        \\_atom_site.B_iso_or_equiv
        \\_atom_site.auth_seq_id
        \\_atom_site.auth_comp_id
        \\_atom_site.auth_asym_id
        \\_atom_site.pdbx_PDB_model_num
        \\ATOM 1 N N . ALA A 0.0 0.0 0.0 1.00 10.0 1 ALA A 1
        \\ATOM 2 C CA . ALA A 1.5 0.0 0.0 1.00 10.0 1 ALA A 1
        \\ATOM 3 C CA A GLY A 3.0 0.0 0.0 0.50 10.0 2 GLY A 1
        \\ATOM 4 C CA B GLY A 3.1 0.0 0.0 0.50 10.0 2 GLY A 1
        \\HETATM 5 FE FE . HEM B 9.0 0.0 0.0 1.00 20.0 101 HEM B 1
        \\ATOM 1 N N . ALA A 0.0 1.0 0.0 1.00 10.0 1 ALA A 2
        \\ATOM 2 C CA . ALA A 1.5 1.0 0.0 1.00 10.0 1 ALA A 2
        \\ATOM 3 C CA A GLY A 3.0 1.0 0.0 0.50 10.0 2 GLY A 2
        \\HETATM 5 FE FE . HEM B 9.0 1.0 0.0 1.00 20.0 101 HEM B 2
        \\#
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 4), s.atomCount());
    try std.testing.expectEqual(@as(usize, 2), s.frames.len);
    try std.testing.expectEqual(@as(f32, 1.0), s.frames[1][1]);
    try std.testing.expectEqual(@as(usize, 2), s.chains.len);
    try std.testing.expectEqual(@as(usize, 3), s.residues.len);
    try std.testing.expectEqual(@as(u8, 26), s.atom_element[3]);
    try std.testing.expect(s.atom_hetero[3]);
    try std.testing.expectEqual(structure.SecondaryStructure.helix, s.residues[1].ss);
    try std.testing.expectEqual(@as(i32, 101), s.residues[2].seq);
}

test "parse 1crn and 5f2b fixtures" {
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, @import("fixtures").crn_cif);
    try std.testing.expectEqual(@as(usize, 327), s.atomCount());
    try std.testing.expectEqual(@as(usize, 46), s.residues.len);
    try std.testing.expectEqual(structure.SecondaryStructure.helix, s.residues[7].ss);
    try std.testing.expectEqual(structure.SecondaryStructure.strand, s.residues[1].ss); // SHEET 1 res 1-4 in 1CRN

    var s2 = Structure.init(std.testing.allocator);
    defer s2.deinit();
    try parse(std.testing.allocator, &s2, @import("fixtures").f2b_cif);
    try std.testing.expectEqual(@as(usize, 1017), s2.atomCount()); // 1041 rows, 24 are altloc B
    try std.testing.expect(s2.chains.len >= 1);
}
