//! Sample plugin "hello": registers `hello`, shows a panel with a button and a
//! slider, and offers `hello crash` / `hello hang` to demonstrate that a
//! misbehaving plugin cannot take zigmol down.
const std = @import("std");
const zm = @import("zigmol");

var cmd_hello: i32 = -1;
var clicks: u32 = 0;
var scratch: [256]u8 = undefined;

export fn zm_init() i32 {
    cmd_hello = zm.registerCommand("hello", "say hello (hello crash / hello hang test the sandbox)");
    zm.panelClear();
    zm.panelLabel("hello plugin: click the button or run `hello` in the command tab");
    zm.panelButton(1, "count atoms");
    zm.panelSlider(2, "demo slider", 0, 100, 50);
    zm.logf(&scratch, "hello loaded (API v{d})", .{zm.zm_api_version()});
    return 0;
}

export fn zm_run(cmd: i32, args_ptr: [*]const u8, args_len: i32) i32 {
    const args = args_ptr[0..@intCast(args_len)];
    if (cmd != cmd_hello) return -1;
    if (std.mem.eql(u8, args, "crash")) {
        zm.warn("hello: trapping on purpose (unreachable)");
        unreachable;
    }
    if (std.mem.eql(u8, args, "hang")) {
        zm.warn("hello: spinning on purpose (the instruction budget stops it)");
        var x: u32 = 0;
        while (true) x +%= 1;
    }
    zm.logf(&scratch, "hello{s}{s}! {d} atoms open", .{ if (args.len > 0) ", " else "", args, zm.atomCount() });
    _ = zm.runCommand("select :1");
    return 0;
}

export fn zm_event(id: i32, value: f32) i32 {
    switch (id) {
        1 => {
            clicks += 1;
            zm.logf(&scratch, "button clicked {d} time(s); {d} atoms, {d} residues", .{ clicks, zm.atomCount(), zm.residueCount() });
            zm.panelClear();
            zm.panelLabel("hello plugin");
            zm.panelButton(1, "count atoms");
            zm.panelSlider(2, "demo slider", 0, 100, 50);
            var row: [96]u8 = undefined;
            const text = std.fmt.bufPrint(&row, "clicks\t{d}\natoms\t{d}\nresidues\t{d}", .{ clicks, zm.atomCount(), zm.residueCount() }) catch return -1;
            zm.panelTable(text);
        },
        2 => zm.logf(&scratch, "slider = {d:.1}", .{value}),
        else => {},
    }
    return 0;
}
