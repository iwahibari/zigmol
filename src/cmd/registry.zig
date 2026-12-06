//! Command registry types and the generators that derive help, completion and
//! docs/commands.md from it (docs/SPEC.md §6 "実装上の要件").
const std = @import("std");
const spec = @import("spec.zig");
const color = @import("color.zig");
const schemes = @import("../core/schemes.zig");
const settings = @import("../platform/settings.zig");
const engine = @import("engine.zig");

pub const Context = engine.Context;
pub const Args = engine.Args;
pub const Result = engine.Result;
pub const RunError = engine.RunError;

pub const ArgKind = enum {
    /// Atom specifier (optional ones default to the selection, else everything).
    spec,
    /// Named color or #rrggbb.
    color,
    /// Color or scheme name.
    color_or_scheme,
    /// Representation name.
    repr,
    /// One of `choices`.
    choice,
    number,
    /// File path or PDB id.
    path,
    /// Settings key.
    setting_key,
    /// Command name.
    command,
    /// Free text to the end of the line.
    text,
};

pub const Arg = struct {
    name: []const u8,
    kind: ArgKind,
    optional: bool = false,
    choices: []const []const u8 = &.{},
    desc: []const u8 = "",
};

pub const Command = struct {
    name: []const u8,
    summary: []const u8,
    /// One-line syntax, e.g. "color [spec] <color|scheme>".
    usage: []const u8,
    args: []const Arg = &.{},
    examples: []const []const u8 = &.{},
    /// False for commands that cannot be undone (they clear the undo history when they change models).
    undoable: bool = true,
    run: *const fn (ctx: *Context, args: *Args) RunError!Result,
};

pub const repr_names = [_][]const u8{ "sticks", "spheres", "ballstick", "lines", "cartoon", "surface" };

/// Keys accepted by `set` (session-only view settings).
pub const set_keys = [_]struct { key: []const u8, values: []const u8, desc: []const u8, since: []const u8 = "" }{
    .{ .key = "bg", .values = "<color>", .desc = "background color (alias: background)" },
    .{ .key = "projection", .values = "perspective|orthographic", .desc = "camera projection" },
    .{ .key = "outline", .values = "on|off, width <0.5-6>, color <color>", .desc = "silhouette outlines around everything (the `outline` command marks atoms individually); line width in px (default 1) and color (default near-black #0a0b0d)" },
    .{ .key = "ao", .values = "on|off, strength <0-2>, radius <0.5-30>", .desc = "screen-space ambient occlusion; strength = how dark the crevices get (default 1), radius in Å = how far the occlusion reaches (default 5)" },
    .{ .key = "depthcue", .values = "on|off, strength <0-1>", .desc = "fade distant atoms toward the background; strength = how much the far end fades (default 0.5)" },
    .{ .key = "shadows", .values = "on|off, strength <0-1>", .desc = "shadow map from the light (soft, off at quality low); strength = how dark the shadow is (default 1)" },
    .{ .key = "legend", .values = "on|off", .desc = "color bar for the last gradient scheme (bfactor, plddt, rainbow, hydrophobic, electrostatic) at the right edge" },
    .{ .key = "scalebar", .values = "on|off", .desc = "scale bar in Å at the bottom left" },
    .{ .key = "glow", .values = "<0-3>|on|off", .desc = "strength of the halo around atoms marked with the `glow` command (default 1)" },
    .{ .key = "quality", .values = "low|medium|high", .desc = "rendering quality: low = no AO/FXAA, medium = 8 AO samples, high = 16" },
    .{ .key = "lighting", .values = "full|soft|flat", .desc = "lighting model (flat suits publication figures)" },
    .{ .key = "cartoon", .values = "xsection rounded|oval|barbell, width F, thickness F, pipe F, trace on|off", .desc = "cartoon cross-section style, scale factors (1 = default) and whether coils and helices pass through the Cα atoms (default on; strands are always smoothed)" },
};

pub fn setKeyList(buf: [][]const u8) []const []const u8 {
    for (set_keys, 0..) |k, i| buf[i] = k.key;
    return buf[0..set_keys.len];
}

pub const Registry = struct {
    commands: []const Command,

    pub fn find(self: Registry, name: []const u8) ?*const Command {
        for (self.commands) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    pub fn names(self: Registry, buf: [][]const u8) []const []const u8 {
        for (self.commands, 0..) |c, i| buf[i] = c.name;
        return buf[0..self.commands.len];
    }

    pub fn suggest(self: Registry, word: []const u8) ?[]const u8 {
        var buf: [64][]const u8 = undefined;
        return spec.closest(word, self.names(&buf), 2);
    }

    /// Help text for one command, or the one-line summary of every command.
    pub fn help(self: Registry, w: *std.Io.Writer, name: ?[]const u8) !void {
        if (name) |n| {
            const c = self.find(n) orelse {
                try w.print("unknown command '{s}'", .{n});
                if (self.suggest(n)) |s| try w.print(" — did you mean '{s}'?", .{s});
                return;
            };
            try w.print("{s}\n  {s}\n", .{ c.usage, c.summary });
            for (c.args) |a| {
                try w.print("  {s}{s}: {s}", .{ a.name, if (a.optional) " (optional)" else "", a.desc });
                if (a.choices.len > 0) {
                    try w.writeAll(" [");
                    for (a.choices, 0..) |ch, i| try w.print("{s}{s}", .{ if (i > 0) " " else "", ch });
                    try w.writeAll("]");
                }
                try w.writeByte('\n');
            }
            if (c.examples.len > 0) {
                try w.writeAll("  examples:");
                for (c.examples) |e| try w.print("  {s}", .{e});
                try w.writeByte('\n');
            }
            if (!c.undoable) try w.writeAll("  (not undoable)\n");
            return;
        }
        var width: usize = 0;
        for (self.commands) |c| width = @max(width, c.usage.len);
        for (self.commands) |c| {
            try w.print("{s}", .{c.usage});
            try w.splatByteAll(' ', width + 2 - c.usage.len);
            try w.print("{s}\n", .{c.summary});
        }
        try w.writeAll("help <command> for details; specifiers: #model /chain :residue @atom, keywords ");
        for (spec.keyword_names, 0..) |k, i| try w.print("{s}{s}", .{ if (i > 0) " " else "", k });
    }

    /// Completion candidates for the last word of `line` (cursor at the end).
    /// Returns the candidates written into `out` and the partial word being completed.
    pub fn complete(self: Registry, line: []const u8, out: [][]const u8) struct { items: []const []const u8, partial: []const u8 } {
        // only the last `;`-separated statement matters
        const stmt_start = if (std.mem.lastIndexOfScalar(u8, line, ';')) |i| i + 1 else 0;
        const stmt = std.mem.trimStart(u8, line[stmt_start..], " ");
        const word_start = if (std.mem.lastIndexOfScalar(u8, stmt, ' ')) |i| i + 1 else 0;
        const partial = stmt[word_start..];
        const before = std.mem.trim(u8, stmt[0..word_start], " ");
        var n: usize = 0;
        const first_word = before.len == 0;
        if (first_word) {
            for (self.commands) |c| if (std.mem.startsWith(u8, c.name, partial)) {
                if (n < out.len) out[n] = c.name;
                n += 1;
            };
        } else {
            const cmd_name = before[0 .. std.mem.indexOfScalar(u8, before, ' ') orelse before.len];
            const cmd = self.find(cmd_name) orelse return .{ .items = out[0..0], .partial = partial };
            var seen_kinds: std.EnumSet(ArgKind) = .{};
            for (cmd.args) |a| {
                for (a.choices) |ch| n = addCandidate(out, n, ch, partial);
                if (seen_kinds.contains(a.kind)) continue;
                seen_kinds.insert(a.kind);
                switch (a.kind) {
                    .spec => for (spec.keyword_names) |k| {
                        n = addCandidate(out, n, k, partial);
                    },
                    .color => n = addColors(out, n, partial),
                    .color_or_scheme => {
                        for (schemes.scheme_names) |s| n = addCandidate(out, n, s, partial);
                        n = addColors(out, n, partial);
                    },
                    .repr => for (repr_names) |r| {
                        n = addCandidate(out, n, r, partial);
                    },
                    .setting_key => for (settings.schema) |e| {
                        n = addCandidate(out, n, e.key, partial);
                    },
                    .command => for (self.commands) |c| {
                        n = addCandidate(out, n, c.name, partial);
                    },
                    else => {},
                }
            }
        }
        return .{ .items = out[0..@min(n, out.len)], .partial = partial };
    }

    fn addCandidate(out: [][]const u8, n: usize, cand: []const u8, partial: []const u8) usize {
        if (!std.mem.startsWith(u8, cand, partial)) return n;
        for (out[0..@min(n, out.len)]) |o| if (std.mem.eql(u8, o, cand)) return n;
        if (n < out.len) out[n] = cand;
        return n + 1;
    }

    fn addColors(out: [][]const u8, n_in: usize, partial: []const u8) usize {
        var n = n_in;
        if (partial.len == 0) return n; // too many to list
        for (color.names) |c| n = addCandidate(out, n, c.name, partial);
        return n;
    }

    /// docs/commands.md, generated from the registry (`zigmol --write-commands-doc <path>`).
    pub fn writeMarkdown(self: Registry, w: *std.Io.Writer) !void {
        try w.writeAll(
            \\# zigmol コマンド一覧
            \\
            \\このファイルはコマンドレジストリ（src/cmd/commands.zig）から `zig build docs` で生成する。手で編集しない。
            \\
            \\コマンドは「動詞 ＋ 対象指定子 ＋ 引数」の 1 行。指定子を省略すると現在の選択（なければ全体）が対象になる。
            \\`;` で区切って 1 行に複数のコマンドを書ける。GUI 操作はすべてコマンドに変換して実行され、log タブに
            \\`[gui ]` として残る。
            \\
            \\## コマンド
            \\
            \\| コマンド | 書式 | 働き | Undo |
            \\| --- | --- | --- | --- |
            \\
        );
        for (self.commands) |c| try w.print("| `{s}` | `{s}` | {s} | {s} |\n", .{ c.name, c.usage, c.summary, if (c.undoable) "○" else "—" });
        try w.writeAll("\n## 各コマンド\n");
        for (self.commands) |c| {
            try w.print("\n### {s}\n\n`{s}`\n\n{s}\n", .{ c.name, c.usage, c.summary });
            if (c.args.len > 0) {
                try w.writeAll("\n| 引数 | 種類 | 説明 |\n| --- | --- | --- |\n");
                for (c.args) |a| {
                    try w.print("| `{s}`{s} | {s}", .{ a.name, if (a.optional) "（省略可）" else "", @tagName(a.kind) });
                    if (a.choices.len > 0) {
                        try w.writeAll(": ");
                        for (a.choices, 0..) |ch, i| try w.print("{s}`{s}`", .{ if (i > 0) " / " else "", ch });
                    }
                    try w.print(" | {s} |\n", .{a.desc});
                }
            }
            if (c.examples.len > 0) {
                try w.writeAll("\n例:\n\n```\n");
                for (c.examples) |e| try w.print("{s}\n", .{e});
                try w.writeAll("```\n");
            }
        }
        try w.writeAll(
            \\
            \\## 指定子（atom spec）
            \\
            \\| 書き方 | 意味 |
            \\| --- | --- |
            \\| `#1`, `#1-3`, `#1,3` | モデル |
            \\| `/A`, `/A,B` | 鎖 |
            \\| `:10-50`, `:HEM`, `:52A`, `:-5-10` | 残基番号の範囲・残基名・挿入コード付き番号（負の番号も可） |
            \\| `@CA`, `@C*` | 原子名（末尾 `*` は前方一致） |
            \\| `#1/A:10-50@CA` | 上記の組み合わせ（大文字小文字は区別しない） |
            \\| `A & B`, `A \| B`, `~A`, `(A)` | 積、和、否定、括弧。空白で並べたものは和 |
            \\| `A :< 5` | A から 5 Å 以内に原子を持つ残基（`@<` 原子、`/<` 鎖、`#<` モデル） |
            \\
            \\組み込みキーワード:
            \\
            \\| キーワード | 意味 |
            \\| --- | --- |
            \\
        );
        inline for (std.meta.tags(spec.Keyword)) |k| try w.print("| `{s}` | {s} |\n", .{ @tagName(k), k.describe() });
        try w.writeAll(
            \\
            \\## 配色スキーム（`color`）
            \\
            \\| 名前 | 意味 |
            \\| --- | --- |
            \\
        );
        inline for (std.meta.tags(schemes.Scheme)) |s| try w.print("| `{s}` | {s} |\n", .{ @tagName(s), s.describe() });
        try w.writeAll("\n色は `#rrggbb` / `#rgb` または次の名前: ");
        for (color.names, 0..) |c, i| try w.print("{s}`{s}`", .{ if (i > 0) ", " else "", c.name });
        try w.writeAll(
            \\
            \\
            \\## `set` のキー（セッション限り）
            \\
            \\| キー | 値 | 説明 |
            \\| --- | --- | --- |
            \\
        );
        for (set_keys) |k| {
            try w.print("| `{s}` | `{s}` | {s}", .{ k.key, k.values, k.desc });
            if (k.since.len > 0) try w.print("（{s} で有効）", .{k.since});
            try w.writeAll(" |\n");
        }
        try w.writeAll(
            \\
            \\## `setting` のキー（setting.json に保存）
            \\
            \\| キー | 型 | 既定値 | 説明 |
            \\| --- | --- | --- | --- |
            \\
        );
        for (settings.schema) |e| {
            try w.print("| `{s}` | ", .{e.key});
            switch (e.kind) {
                .boolean => try w.writeAll("bool"),
                .integer => |i| try w.print("int {d}..{d}", .{ i.min, i.max }),
                .float => |f| try w.print("float {d}..{d}", .{ f.min, f.max }),
                .choice => |c| {
                    for (c.options, 0..) |o, i| try w.print("{s}`{s}`", .{ if (i > 0) " / " else "", o });
                },
                .color => try w.writeAll("color"),
                .string => try w.writeAll("string"),
            }
            try w.print(" | `{f}` | {s}", .{ settings.defaultValue(e), e.desc });
            if (e.since.len > 0) try w.print("（{s} で有効）", .{e.since});
            try w.writeAll(" |\n");
        }
    }
};
