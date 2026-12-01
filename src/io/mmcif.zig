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
/// One decoded atom_site row (slices point into the file text).
const RowFields = struct {
    name: []const u8,
    res_name: []const u8,
    chain: []const u8,
    seq: i32,
    ins: u8,
    element: u8,
    serial: u32,
    x: f32,
    y: f32,
    z: f32,
    occupancy: f32,
    bfactor: f32,
    hetero: bool,
};

fn getCol(r: *const [max_columns][]const u8, idx: ?usize) []const u8 {
    const i = idx orelse return "";
    return if (i < max_columns) r[i] else "";
}

/// Decode a complete row (auth_* names win over label_* when present).
fn rowFields(cols: *const AtomSiteCols, row: *const [max_columns][]const u8) !RowFields {
    const x = parseF(getCol(row, cols.x)) orelse return error.InvalidCoordinate;
    const y = parseF(getCol(row, cols.y)) orelse return error.InvalidCoordinate;
    const z = parseF(getCol(row, cols.z)) orelse return error.InvalidCoordinate;
    const name = if (cols.auth_atom_id != null and !missing(getCol(row, cols.auth_atom_id))) getCol(row, cols.auth_atom_id) else getCol(row, cols.label_atom_id);
    const res_name = if (cols.auth_comp_id != null and !missing(getCol(row, cols.auth_comp_id))) getCol(row, cols.auth_comp_id) else getCol(row, cols.label_comp_id);
    const chain = if (cols.auth_asym_id != null and !missing(getCol(row, cols.auth_asym_id))) getCol(row, cols.auth_asym_id) else getCol(row, cols.label_asym_id);
    const seq = parseI(getCol(row, cols.auth_seq_id)) orelse parseI(getCol(row, cols.label_seq_id)) orelse 0;
    const ins_raw = getCol(row, cols.ins_code);
    var element = elements.fromSymbol(getCol(row, cols.type_symbol));
    if (element == 0) element = elements.guessFromAtomName(name, structure.isStandardResidue(res_name));
    return .{
        .name = name,
        .res_name = res_name,
        .chain = chain,
        .seq = seq,
        .ins = if (missing(ins_raw)) 0 else ins_raw[0],
        .element = element,
        .serial = @intCast(@max(parseI(getCol(row, cols.id)) orelse 0, 0)),
        .x = x,
        .y = y,
        .z = z,
        .occupancy = parseF(getCol(row, cols.occupancy)) orelse 1.0,
        .bfactor = parseF(getCol(row, cols.bfactor)) orelse 0.0,
        .hetero = std.mem.eql(u8, getCol(row, cols.group), "HETATM"),
    };
}

/// End of the atom_site values: the first line after `from` that starts a tag, a loop, a
/// data block or the `#` terminator (wwPDB files end every loop with a `#` line).
fn loopEnd(text: []const u8, from: usize) usize {
    var pos = from;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse return text.len;
        const line_start = nl + 1;
        if (line_start >= text.len) return text.len;
        const c = text[line_start];
        if (c == '#' or c == '_' or std.mem.startsWith(u8, text[line_start..], "loop_") or std.mem.startsWith(u8, text[line_start..], "data_") or std.mem.startsWith(u8, text[line_start..], "stop_") or std.mem.startsWith(u8, text[line_start..], "save_")) return line_start;
        pos = line_start;
    }
    return text.len;
}

/// Files this big get the atom_site rows decoded on all cores (one row per line, single model).
const parallel_min_bytes: usize = 4 << 20;

/// One slice of the atom_site rows for a worker thread: pass A counts, pass B fills.
const Chunk = struct {
    text: []const u8,
    cols: *const AtomSiteCols,
    progress: ?*@import("loader.zig").Progress,
    // pass A
    rows: usize = 0,
    kept: usize = 0,
    tokens: usize = 0,
    model: []const u8 = "",
    model_uniform: bool = true,
    // pass B
    s: *Structure = undefined,
    start: usize = 0,
    keys: []Key = &.{},
    err: ?anyerror = null,
    /// The text is a private file mapping: drop this chunk's pages once decoded (they are
    /// never read again), so the file does not stay resident on top of the atom arrays.
    drop_pages: bool = false,

    const Key = struct { chain: [4]u8, name: [6]u8, seq: i32, ins: u8 };

    fn count(c: *Chunk) void {
        var t = Tokenizer{ .text = c.text };
        var col: usize = 0;
        var keep = true;
        var first = true;
        var last_pos: usize = 0;
        while (t.next()) |tok| {
            if (tok.kind != .value) break;
            c.tokens += 1;
            if (c.cols.label_alt_id != null and col == c.cols.label_alt_id.?) keep = keepAlt(tok.text);
            if (c.cols.model_num != null and col == c.cols.model_num.?) {
                if (first) c.model = tok.text else if (!std.mem.eql(u8, c.model, tok.text)) c.model_uniform = false;
            }
            col += 1;
            if (col == c.cols.count) {
                c.rows += 1;
                if (keep) c.kept += 1;
                col = 0;
                keep = true;
                first = false;
                if (c.rows % 4096 == 0) {
                    if (c.progress) |p| p.add(t.pos - last_pos);
                    last_pos = t.pos;
                }
            }
        }
        if (c.progress) |p| p.add(c.text.len - last_pos);
    }

    fn fill(c: *Chunk) void {
        c.fillInner() catch |e| {
            c.err = e;
        };
    }

    fn fillInner(c: *Chunk) !void {
        var t = Tokenizer{ .text = c.text };
        var row: [max_columns][]const u8 = undefined;
        var col: usize = 0;
        var i = c.start;
        const s = c.s;
        const coords = s.frames[0];
        var last_pos: usize = 0;
        while (t.next()) |tok| {
            if (tok.kind != .value) break;
            if (col < row.len) row[col] = tok.text;
            col += 1;
            if (col < c.cols.count) continue;
            col = 0;
            if (c.cols.label_alt_id != null and !keepAlt(getCol(&row, c.cols.label_alt_id))) continue;
            const f = try rowFields(c.cols, &row);
            if (i >= c.start + c.kept) return error.TooManyAtoms;
            inline for (.{ f.x, f.y, f.z }) |v| if (!std.math.isFinite(v) or @abs(v) > structure.max_coordinate) return error.InvalidCoordinate;
            s.atom_name[i] = structure.fixed(4, f.name);
            s.atom_element[i] = f.element;
            s.atom_serial[i] = f.serial;
            s.atom_bfactor[i] = f.bfactor;
            s.atom_occupancy[i] = f.occupancy;
            s.atom_hetero[i] = f.hetero;
            coords[3 * i] = f.x;
            coords[3 * i + 1] = f.y;
            coords[3 * i + 2] = f.z;
            c.keys[i] = .{ .chain = structure.fixed(4, f.chain), .name = structure.fixed(6, f.res_name), .seq = f.seq, .ins = f.ins };
            i += 1;
            if ((i - c.start) % 4096 == 0) {
                if (c.progress) |p| p.add(t.pos - last_pos);
                last_pos = t.pos;
            }
        }
        if (i != c.start + c.kept) return error.ParseMismatch;
        if (c.progress) |p| p.add(c.text.len - last_pos);
        if (c.drop_pages and @import("builtin").os.tag != .windows) {
            // only whole pages inside this chunk: the neighbours may still read the shared edge pages
            const page = std.heap.pageSize();
            const lo = std.mem.alignForward(usize, @intFromPtr(c.text.ptr), page);
            const hi = std.mem.alignBackward(usize, @intFromPtr(c.text.ptr) + c.text.len, page);
            if (hi > lo) std.posix.madvise(@ptrFromInt(lo), hi - lo, std.posix.MADV.DONTNEED) catch {};
        }
    }
};

/// Decode the atom_site rows on all cores. Returns false when the file is not eligible (small,
/// multi-line text fields, several models, rows spanning lines); the caller then takes the
/// sequential path. On true the structure's atoms, chains and residues are complete.
fn parseAtomsParallel(gpa: std.mem.Allocator, s: *Structure, text: []const u8, values_start: usize, cols: *const AtomSiteCols, region_end: usize, progress: ?*@import("loader.zig").Progress, force: bool, mapped: bool) !bool {
    const region = text[values_start..region_end];
    if (!force and region.len < parallel_min_bytes) return false;
    if (std.mem.indexOf(u8, region, "\n;") != null) return false; // multi-line text fields
    const cpus = std.Thread.getCpuCount() catch 1;
    const threads: usize = if (force) 3 else @min(@min(cpus, 16), region.len / (1 << 20));
    if (threads < 2) return false;

    const chunks = try gpa.alloc(Chunk, threads);
    defer gpa.free(chunks);
    var pos: usize = 0;
    for (chunks, 0..) |*c, k| {
        var end = if (k + 1 == threads) region.len else @min(region.len, (k + 1) * (region.len / threads));
        if (end < region.len) end = (std.mem.indexOfScalarPos(u8, region, end, '\n') orelse region.len - 1) + 1;
        c.* = .{ .text = region[pos..end], .cols = cols, .progress = progress };
        pos = end;
    }
    if (progress) |p| p.set(.parse, 0, 2 * region.len);

    // pass A: count rows per chunk (and check the single-model / one-row-per-line assumptions)
    const handles = try gpa.alloc(?std.Thread, threads);
    defer gpa.free(handles);
    for (chunks, 0..) |*c, k| handles[k] = std.Thread.spawn(.{}, Chunk.count, .{c}) catch null;
    for (chunks, 0..) |*c, k| if (handles[k]) |h| h.join() else c.count();
    var n: usize = 0;
    for (chunks) |*c| {
        if (c.tokens % cols.count != 0 or !c.model_uniform) return false;
        if (c.model.len > 0 and chunks[0].model.len > 0 and !std.mem.eql(u8, c.model, chunks[0].model)) return false;
        c.start = n;
        n += c.kept;
    }
    if (n == 0) return error.NoAtoms;

    // pass B: decode rows straight into the atom arrays, plus the residue keys for grouping
    try s.allocAtoms(n, 1);
    const keys = try gpa.alloc(Chunk.Key, n);
    defer gpa.free(keys);
    for (chunks, 0..) |*c, k| {
        c.s = s;
        c.keys = keys;
        c.drop_pages = mapped;
        handles[k] = std.Thread.spawn(.{}, Chunk.fill, .{c}) catch null;
    }
    for (chunks, 0..) |*c, k| if (handles[k]) |h| h.join() else c.fill();
    for (chunks) |*c| if (c.err) |e| return e;

    var b = structure.Builder.init(gpa, s);
    defer b.deinit();
    for (keys, 0..) |key, i| try b.groupAtom(i, key.chain, key.name, key.seq, key.ins);
    try b.finish();
    return true;
}

/// Pass 1: the atom_site loop's column order and where its values start.
fn locateAtomSite(text: []const u8, progress: ?*@import("loader.zig").Progress) !struct { cols: AtomSiteCols, values_start: usize } {
    var cols: AtomSiteCols = .{};
    var toks: usize = 0;
    var t = Tokenizer{ .text = text };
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
            if (cols.x == null or cols.y == null or cols.z == null) return error.NoAtoms;
            return .{ .cols = cols, .values_start = t.pos };
        }
    }
    return error.NoAtoms;
}

pub fn parseWith(gpa: std.mem.Allocator, s: *Structure, text: []const u8, progress: ?*@import("loader.zig").Progress) !void {
    return parseMapped(gpa, s, text, progress, false);
}

/// `mapped`: `text` is a private file mapping whose decoded pages may be dropped (loader.FileText).
pub fn parseMapped(gpa: std.mem.Allocator, s: *Structure, text: []const u8, progress: ?*@import("loader.zig").Progress, mapped: bool) !void {
    const loc = try locateAtomSite(text, progress);
    const cols = loc.cols;
    const values_start = loc.values_start;
    const region_end = loopEnd(text, values_start);

    if (try parseAtomsParallel(gpa, s, text, values_start, &cols, region_end, progress, false, mapped)) {
        try applySsRanges(gpa, s, text, values_start, region_end);
        return;
    }

    // Count rows (values until next tag/loop/data), and how many are in the first model.
    var row_count: usize = 0;
    var first_model_rows: usize = 0;
    var model_count: usize = 0;
    var toks: usize = 0;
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
            const get = getCol;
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
            if (frame > 0) {
                const x = parseF(get(&row, cols.x)) orelse return error.InvalidCoordinate;
                const y = parseF(get(&row, cols.y)) orelse return error.InvalidCoordinate;
                const z = parseF(get(&row, cols.z)) orelse return error.InvalidCoordinate;
                if (frame < s.frames.len and frame_atom < first_model_rows) {
                    b.setFrameCoord(frame, frame_atom, x, y, z);
                    frame_atom += 1;
                } else frames_valid = false;
                continue;
            }
            const f = try rowFields(&cols, &row);
            try b.addAtom(.{
                .name = f.name,
                .element = f.element,
                .serial = f.serial,
                .chain = f.chain,
                .res_name = f.res_name,
                .res_seq = f.seq,
                .ins_code = f.ins,
                .x = f.x,
                .y = f.y,
                .z = f.z,
                .occupancy = f.occupancy,
                .bfactor = f.bfactor,
                .hetero = f.hetero,
            });
        }
        try b.finish();
        if (!frames_valid or (s.frames.len > 1 and frame_atom != first_model_rows and frame_atom != 0)) s.frames = s.frames[0..1];
    }
    try applySsRanges(gpa, s, text, values_start, region_end);
}

/// Secondary structure from struct_conf (helices) and struct_sheet_range (strands). The scan
/// skips the atom_site values (`skip_from..skip_to`), which are most of a big file.
fn applySsRanges(gpa: std.mem.Allocator, s: *Structure, text: []const u8, skip_from: usize, skip_to: usize) !void {
    var ss: std.ArrayList(SsRange) = .empty;
    defer ss.deinit(gpa);
    try readSsRanges(gpa, text, &ss, skip_from, skip_to);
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
fn readCategory(gpa: std.mem.Allocator, text: []const u8, category: []const u8, skip_from: usize, skip_to: usize, ctx: anytype, comptime onRow: fn (@TypeOf(ctx), []const []const u8, []const []const u8) anyerror!void) !void {
    var t = Tokenizer{ .text = text };
    var tags: std.ArrayList([]const u8) = .empty;
    defer tags.deinit(gpa);
    var vals: std.ArrayList([]const u8) = .empty;
    defer vals.deinit(gpa);
    while (true) {
        if (skip_to > skip_from and t.pos >= skip_from and t.pos < skip_to) t.pos = skip_to;
        const tok = t.next() orelse break;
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

fn readSsRanges(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(SsRange), skip_from: usize, skip_to: usize) !void {
    const Ctx = struct { gpa: std.mem.Allocator, out: *std.ArrayList(SsRange) };
    const ctx: Ctx = .{ .gpa = gpa, .out = out };
    try readCategory(gpa, text, "_struct_conf.", skip_from, skip_to, ctx, struct {
        fn f(c: Ctx, tags: []const []const u8, vals: []const []const u8) anyerror!void {
            const kind = colValue(tags, vals, "conf_type_id");
            if (!std.mem.startsWith(u8, kind, "HELX")) return;
            const chain = colValue(tags, vals, "beg_auth_asym_id");
            const start = parseI(colValue(tags, vals, "beg_auth_seq_id")) orelse return;
            const end = parseI(colValue(tags, vals, "end_auth_seq_id")) orelse return;
            try c.out.append(c.gpa, .{ .chain = structure.fixed(4, chain), .start = start, .end = end, .kind = .helix });
        }
    }.f);
    try readCategory(gpa, text, "_struct_sheet_range.", skip_from, skip_to, ctx, struct {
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

test "parallel atom decoding matches the sequential parser" {
    const gpa = std.testing.allocator;
    const text = @import("fixtures").f2b_cif;
    var a = Structure.init(gpa);
    defer a.deinit();
    try parse(gpa, &a, text);
    var b = Structure.init(gpa);
    defer b.deinit();
    const loc = try locateAtomSite(text, null);
    try std.testing.expect(try parseAtomsParallel(gpa, &b, text, loc.values_start, &loc.cols, loopEnd(text, loc.values_start), null, true, false));
    try std.testing.expectEqual(a.atomCount(), b.atomCount());
    try std.testing.expectEqual(a.residues.len, b.residues.len);
    try std.testing.expectEqual(a.chains.len, b.chains.len);
    for (0..a.atomCount()) |i| {
        try std.testing.expectEqualSlices(u8, &a.atom_name[i], &b.atom_name[i]);
        try std.testing.expectEqual(a.atom_element[i], b.atom_element[i]);
        try std.testing.expectEqual(a.atom_residue[i], b.atom_residue[i]);
        try std.testing.expectEqual(a.atom_serial[i], b.atom_serial[i]);
        try std.testing.expectEqual(a.atom_hetero[i], b.atom_hetero[i]);
        try std.testing.expectEqual(a.atom_bfactor[i], b.atom_bfactor[i]);
        try std.testing.expectEqual(a.atom_occupancy[i], b.atom_occupancy[i]);
        inline for (0..3) |k| try std.testing.expectEqual(a.frames[0][3 * i + k], b.frames[0][3 * i + k]);
    }
    for (a.residues, b.residues) |ra, rb| {
        try std.testing.expectEqualSlices(u8, &ra.name, &rb.name);
        try std.testing.expectEqual(ra.seq, rb.seq);
        try std.testing.expectEqual(ra.ins_code, rb.ins_code);
        try std.testing.expectEqual(ra.chain, rb.chain);
        try std.testing.expectEqual(ra.atom_start, rb.atom_start);
        try std.testing.expectEqual(ra.atom_count, rb.atom_count);
        try std.testing.expectEqual(ra.is_standard, rb.is_standard);
    }
    for (a.chains, b.chains) |ca, cb| {
        try std.testing.expectEqualSlices(u8, &ca.id, &cb.id);
        try std.testing.expectEqual(ca.residue_start, cb.residue_start);
        try std.testing.expectEqual(ca.residue_count, cb.residue_count);
    }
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
