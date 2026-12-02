//! The agent guide (AGENTS.md) embedded in the binary, so the chat tab's system prompt and
//! the MCP server's `instructions` tell every agent the same things the document does.
const std = @import("std");

pub const full: []const u8 = @import("agents_doc").text;

/// AGENTS.md from "## Tools" on (the set-up section is about shells, not about driving the
/// viewer): tools, specifiers, recipes and the habits that save turns.
pub const essentials: []const u8 = blk: {
    const start = std.mem.indexOf(u8, full, "## Tools") orelse 0;
    break :blk full[start..];
};

test "the essentials cover tools, specifiers and recipes" {
    try std.testing.expect(std.mem.indexOf(u8, essentials, "## Tools") == 0);
    try std.testing.expect(std.mem.indexOf(u8, essentials, "## Specifiers") != null);
    try std.testing.expect(std.mem.indexOf(u8, essentials, "## Recipes") != null);
    try std.testing.expect(std.mem.indexOf(u8, essentials, "claude mcp add") == null);
}
