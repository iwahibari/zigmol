//! plugin.toml parser (docs/SPEC.md §9). A small TOML subset is enough:
//!   key = "string"      key = 123      key = ["a", "b"]      # comments
const std = @import("std");

pub const Permission = enum {
    read_atoms,
    write_colors,
    write_selection,
    run_command,
    add_geometry,
    panel,
    file,
    network,

    pub fn describe(p: Permission) []const u8 {
        return switch (p) {
            .read_atoms => "read atom coordinates, names and the selection",
            .write_colors => "change atom colors",
            .write_selection => "change the selection",
            .run_command => "run zigmol commands",
            .add_geometry => "draw extra lines, spheres and meshes",
            .panel => "show widgets in the plugin tab",
            .file => "read files (not available in v1)",
            .network => "network access (not available in v1)",
        };
    }
};

pub const Manifest = struct {
    name: []const u8 = "",
    version: []const u8 = "0.0.0",
    description: []const u8 = "",
    entry: []const u8 = "plugin.wasm",
    api: u32 = 1,
    permissions: std.EnumSet(Permission) = .{},
    memory_limit_mb: u32 = 64,
    /// Permission names that zigmol does not know (reported, not granted).
    unknown_permissions: std.ArrayList([]const u8) = .empty,

    pub fn deinit(m: *Manifest, gpa: std.mem.Allocator) void {
        gpa.free(m.name);
        gpa.free(m.version);
        gpa.free(m.description);
        gpa.free(m.entry);
        for (m.unknown_permissions.items) |p| gpa.free(p);
        m.unknown_permissions.deinit(gpa);
    }

    pub fn has(m: *const Manifest, p: Permission) bool {
        return m.permissions.contains(p);
    }

    /// Stable text of the permission set ("read_atoms,write_colors"), used to
    /// remember what the user approved.
    pub fn permissionText(m: *const Manifest, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var first = true;
        inline for (std.meta.tags(Permission)) |p| {
            if (m.permissions.contains(p)) {
                if (!first) w.writeByte(',') catch {};
                w.writeAll(@tagName(p)) catch {};
                first = false;
            }
        }
        return w.buffered();
    }
};

pub const Diag = struct { line: usize = 0, msg: []const u8 = "" };

pub const ParseError = error{ Syntax, OutOfMemory };

/// Parse `text`; strings are copied with `gpa` (free with `Manifest.deinit`).
pub fn parse(gpa: std.mem.Allocator, text: []const u8, diag: *Diag) ParseError!Manifest {
    var m: Manifest = .{
        .name = try gpa.dupe(u8, ""),
        .version = try gpa.dupe(u8, "0.0.0"),
        .description = try gpa.dupe(u8, ""),
        .entry = try gpa.dupe(u8, "plugin.wasm"),
    };
    errdefer m.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') continue; // tables are ignored in v1
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            diag.* = .{ .line = line_no, .msg = "expected key = value" };
            return error.Syntax;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (value.len == 0) {
            diag.* = .{ .line = line_no, .msg = "missing value" };
            return error.Syntax;
        }
        if (std.mem.eql(u8, key, "name")) {
            gpa.free(m.name);
            m.name = try parseString(gpa, value, line_no, diag);
        } else if (std.mem.eql(u8, key, "version")) {
            gpa.free(m.version);
            m.version = try parseString(gpa, value, line_no, diag);
        } else if (std.mem.eql(u8, key, "description")) {
            gpa.free(m.description);
            m.description = try parseString(gpa, value, line_no, diag);
        } else if (std.mem.eql(u8, key, "entry")) {
            gpa.free(m.entry);
            m.entry = try parseString(gpa, value, line_no, diag);
        } else if (std.mem.eql(u8, key, "api")) {
            m.api = std.fmt.parseInt(u32, value, 10) catch {
                diag.* = .{ .line = line_no, .msg = "api must be an integer" };
                return error.Syntax;
            };
        } else if (std.mem.eql(u8, key, "memory_limit_mb")) {
            m.memory_limit_mb = std.fmt.parseInt(u32, value, 10) catch {
                diag.* = .{ .line = line_no, .msg = "memory_limit_mb must be an integer" };
                return error.Syntax;
            };
        } else if (std.mem.eql(u8, key, "permissions")) {
            if (value[0] != '[' or value[value.len - 1] != ']') {
                diag.* = .{ .line = line_no, .msg = "permissions must be an array of strings" };
                return error.Syntax;
            }
            var items = std.mem.splitScalar(u8, value[1 .. value.len - 1], ',');
            while (items.next()) |item| {
                const t = std.mem.trim(u8, item, " \t");
                if (t.len == 0) continue;
                const s = try parseString(gpa, t, line_no, diag);
                if (std.meta.stringToEnum(Permission, s)) |p| {
                    m.permissions.insert(p);
                    gpa.free(s);
                } else {
                    try m.unknown_permissions.append(gpa, s);
                }
            }
        }
        // unknown keys are ignored (forward compatibility)
    }
    if (m.name.len == 0) {
        diag.* = .{ .line = 0, .msg = "name is required" };
        return error.Syntax;
    }
    for (m.name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) {
        diag.* = .{ .line = 0, .msg = "name may only contain letters, digits, '-' and '_'" };
        return error.Syntax;
    };
    return m;
}

fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    for (line, 0..) |ch, i| {
        if (ch == '"') in_str = !in_str;
        if (ch == '#' and !in_str) return line[0..i];
    }
    return line;
}

fn parseString(gpa: std.mem.Allocator, value: []const u8, line_no: usize, diag: *Diag) ParseError![]u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') {
        diag.* = .{ .line = line_no, .msg = "expected a quoted string" };
        return error.Syntax;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 1;
    while (i < value.len - 1) : (i += 1) {
        const ch = value[i];
        if (ch == '\\' and i + 1 < value.len - 1) {
            i += 1;
            try out.append(gpa, switch (value[i]) {
                'n' => '\n',
                't' => '\t',
                '"' => '"',
                '\\' => '\\',
                else => value[i],
            });
        } else try out.append(gpa, ch);
    }
    return out.toOwnedSlice(gpa);
}

test "parse a manifest" {
    const gpa = std.testing.allocator;
    var diag: Diag = .{};
    var m = try parse(gpa,
        \\# sample
        \\name = "contact-map"
        \\version = "0.1.0"
        \\entry = "contact_map.wasm"
        \\api = 1
        \\permissions = ["read_atoms", "write_colors", "add_geometry", "panel", "teleport"]
        \\memory_limit_mb = 64
        \\description = "says \"hi\" # not a comment"
    , &diag);
    defer m.deinit(gpa);
    try std.testing.expectEqualStrings("contact-map", m.name);
    try std.testing.expectEqualStrings("contact_map.wasm", m.entry);
    try std.testing.expect(m.has(.read_atoms) and m.has(.panel) and !m.has(.run_command));
    try std.testing.expectEqual(@as(usize, 1), m.unknown_permissions.items.len);
    try std.testing.expectEqualStrings("teleport", m.unknown_permissions.items[0]);
    try std.testing.expectEqualStrings("says \"hi\" # not a comment", m.description);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("read_atoms,write_colors,add_geometry,panel", m.permissionText(&buf));

    try std.testing.expectError(error.Syntax, parse(gpa, "version = \"1\"", &diag));
    try std.testing.expectError(error.Syntax, parse(gpa, "name = \"a b\"", &diag));
    try std.testing.expectError(error.Syntax, parse(gpa, "name = \"x\"\napi = many", &diag));
    try std.testing.expectEqual(@as(usize, 2), diag.line);
}
