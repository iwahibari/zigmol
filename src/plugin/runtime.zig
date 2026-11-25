//! WAMR embedding: load a .wasm module into a sandboxed instance, call its
//! exports with an instruction budget, read/write its linear memory with bounds
//! checks (docs/SPEC.md §9). All wasm_* calls live in src/plugin.
const std = @import("std");
const c = @import("c");
const log = @import("../log.zig");

pub const Error = error{ RuntimeInit, LoadFailed, InstantiateFailed, ExecEnv, NoSuchExport, Trap, OutOfMemory, BadPointer };

/// Native functions the plugins may import, registered once under module name "zigmol".
pub const NativeSymbol = c.NativeSymbol;

var runtime_inited = false;

/// WAMR's own stderr log (its warnings are mostly about memory limits of modules without a max size).
pub const LogLevel = enum { err, warning, verbose };

/// Initialize the runtime once per process. `natives` must stay valid forever (WAMR keeps the array).
pub fn init(natives: []NativeSymbol, level: LogLevel) Error!void {
    if (runtime_inited) return;
    var args: c.RuntimeInitArgs = std.mem.zeroes(c.RuntimeInitArgs);
    args.mem_alloc_type = c.Alloc_With_System_Allocator;
    if (!c.wasm_runtime_full_init(&args)) return error.RuntimeInit;
    c.wasm_runtime_set_log_level(switch (level) {
        .err => c.WASM_LOG_LEVEL_ERROR,
        .warning => c.WASM_LOG_LEVEL_WARNING,
        .verbose => c.WASM_LOG_LEVEL_VERBOSE,
    });
    if (natives.len > 0) {
        if (!c.wasm_runtime_register_natives("zigmol", natives.ptr, @intCast(natives.len))) {
            c.wasm_runtime_destroy();
            return error.RuntimeInit;
        }
    }
    runtime_inited = true;
}

pub const Limits = struct {
    /// Linear memory cap in MB (plugin.toml memory_limit_mb).
    memory_mb: u32 = 64,
    /// Wasm operand stack bytes.
    stack_size: u32 = 256 * 1024,
    /// Host-managed heap inside the instance (for module_malloc).
    heap_size: u32 = 1024 * 1024,
    /// Interpreter instruction budget per call; the call traps when exceeded.
    instruction_limit: i32 = 2_000_000_000,
};

/// One loaded and instantiated module. Not thread-safe: use from the thread that created it.
pub const Instance = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    module: c.wasm_module_t,
    inst: c.wasm_module_inst_t,
    exec_env: c.wasm_exec_env_t,
    limits: Limits,
    /// Last trap / error message (static or gpa-owned buffer).
    err_buf: [256]u8 = @splat(0),

    pub fn load(gpa: std.mem.Allocator, wasm: []const u8, limits: Limits, user_data: ?*anyopaque) Error!*Instance {
        const self = try gpa.create(Instance);
        errdefer gpa.destroy(self);
        // WAMR keeps referencing the buffer (and may patch it), so it gets its own copy
        const bytes = try gpa.dupe(u8, wasm);
        errdefer gpa.free(bytes);
        self.* = .{ .gpa = gpa, .bytes = bytes, .module = null, .inst = null, .exec_env = null, .limits = limits };
        self.module = c.wasm_runtime_load(bytes.ptr, @intCast(bytes.len), &self.err_buf, self.err_buf.len) orelse {
            log.err("plugin: load failed: {s}", .{self.lastError()});
            return error.LoadFailed;
        };
        errdefer c.wasm_runtime_unload(self.module);
        var iargs: c.InstantiationArgs = .{
            .default_stack_size = limits.stack_size,
            .host_managed_heap_size = limits.heap_size,
            .max_memory_pages = @max(limits.memory_mb * 16, 1), // 64 KiB pages
        };
        self.inst = c.wasm_runtime_instantiate_ex(self.module, &iargs, &self.err_buf, self.err_buf.len) orelse {
            log.err("plugin: instantiate failed: {s}", .{self.lastError()});
            return error.InstantiateFailed;
        };
        errdefer c.wasm_runtime_deinstantiate(self.inst);
        if (user_data) |ud| c.wasm_runtime_set_custom_data(self.inst, ud);
        self.exec_env = c.wasm_runtime_create_exec_env(self.inst, limits.stack_size) orelse return error.ExecEnv;
        return self;
    }

    pub fn deinit(self: *Instance) void {
        c.wasm_runtime_destroy_exec_env(self.exec_env);
        c.wasm_runtime_deinstantiate(self.inst);
        c.wasm_runtime_unload(self.module);
        self.gpa.free(self.bytes);
        self.gpa.destroy(self);
    }

    /// Ask running plugin code to stop (safe from another thread; the call then traps).
    pub fn terminate(self: *Instance) void {
        c.wasm_runtime_terminate(self.inst);
    }

    pub fn lastError(self: *const Instance) []const u8 {
        return std.mem.sliceTo(&self.err_buf, 0);
    }

    pub fn hasExport(self: *Instance, name: [:0]const u8) bool {
        return c.wasm_runtime_lookup_function(self.inst, name.ptr) != null;
    }

    /// Call an exported function with i32 arguments; returns the first i32 result (0 for void).
    pub fn call(self: *Instance, name: [:0]const u8, args: []const u32) Error!u32 {
        const func = c.wasm_runtime_lookup_function(self.inst, name.ptr) orelse return error.NoSuchExport;
        var argv: [8]u32 = @splat(0);
        for (args, 0..) |a, i| if (i < argv.len) {
            argv[i] = a;
        };
        c.wasm_runtime_set_instruction_count_limit(self.exec_env, self.limits.instruction_limit);
        c.wasm_runtime_clear_exception(self.inst);
        if (!c.wasm_runtime_call_wasm(self.exec_env, func, @intCast(args.len), &argv)) {
            const ex = c.wasm_runtime_get_exception(self.inst);
            const msg = if (ex != null) std.mem.span(ex) else "unknown trap";
            const n = @min(msg.len, self.err_buf.len - 1);
            @memcpy(self.err_buf[0..n], msg[0..n]);
            self.err_buf[n] = 0;
            c.wasm_runtime_clear_exception(self.inst);
            return error.Trap;
        }
        return argv[0];
    }

    /// Allocate `size` bytes inside the instance; returns the wasm address and a host view.
    pub fn alloc(self: *Instance, size: usize) Error!struct { addr: u32, host: []u8 } {
        var native: ?*anyopaque = null;
        const off = c.wasm_runtime_module_malloc(self.inst, @intCast(size), &native);
        if (off == 0 or native == null) return error.OutOfMemory;
        return .{ .addr = @intCast(off), .host = @as([*]u8, @ptrCast(native.?))[0..size] };
    }

    pub fn free(self: *Instance, addr: u32) void {
        c.wasm_runtime_module_free(self.inst, addr);
    }

    /// Host view of the wasm range [addr, addr+len) after a bounds check.
    pub fn slice(self: *Instance, addr: u32, len: u32) Error![]u8 {
        if (!c.wasm_runtime_validate_app_addr(self.inst, addr, len)) return error.BadPointer;
        const p = c.wasm_runtime_addr_app_to_native(self.inst, addr) orelse return error.BadPointer;
        return @as([*]u8, @ptrCast(p))[0..len];
    }
};

/// Bounds-checked host view for native functions (exec_env → instance).
pub fn sliceFromExecEnv(exec_env: c.wasm_exec_env_t, addr: u32, len: u32) ?[]u8 {
    const inst = c.wasm_runtime_get_module_inst(exec_env);
    if (len == 0) return &.{};
    if (!c.wasm_runtime_validate_app_addr(inst, addr, len)) return null;
    const p = c.wasm_runtime_addr_app_to_native(inst, addr) orelse return null;
    return @as([*]u8, @ptrCast(p))[0..len];
}

pub fn userData(exec_env: c.wasm_exec_env_t) ?*anyopaque {
    return c.wasm_runtime_get_custom_data(c.wasm_runtime_get_module_inst(exec_env));
}

// ---------------------------------------------------------------- tests

/// (module (memory 1) (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
///         (func (export "spin") (loop br 0)))
const test_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic + version
    0x01, 0x0a, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, 0x60, 0x00, 0x00, // types
    0x03, 0x03, 0x02, 0x00, 0x01, // functions
    0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1 page
    0x07, 0x0e, 0x02, 0x03, 'a',  'd',  'd',  0x00, 0x00, 0x04, 's',  'p',  'i',  'n', 0x00, 0x01, // exports
    0x0a, 0x11, 0x02, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b, 0x07, 0x00, 0x03, 0x40, 0x0c, 0x00, 0x0b, 0x0b, // code
};

test "wamr runs a module, traps on the instruction budget, bounds-checks memory" {
    const gpa = std.testing.allocator;
    try init(&.{}, .err);
    const inst = try Instance.load(gpa, &test_wasm, .{ .instruction_limit = 1_000_000, .memory_mb = 4, .heap_size = 64 * 1024 }, null);
    defer inst.deinit();
    try std.testing.expect(inst.hasExport("add"));
    try std.testing.expect(!inst.hasExport("nope"));
    try std.testing.expectEqual(@as(u32, 7), try inst.call("add", &.{ 3, 4 }));
    try std.testing.expectError(error.NoSuchExport, inst.call("nope", &.{}));
    // the infinite loop is cut off by the instruction count limit instead of hanging
    try std.testing.expectError(error.Trap, inst.call("spin", &.{}));
    try std.testing.expect(inst.lastError().len > 0);
    // the instance keeps working afterwards
    try std.testing.expectEqual(@as(u32, 9), try inst.call("add", &.{ 4, 5 }));
    // memory access
    const m = try inst.alloc(16);
    defer inst.free(m.addr);
    @memset(m.host, 0xab);
    const view = try inst.slice(m.addr, 16);
    try std.testing.expectEqual(@as(u8, 0xab), view[15]);
    try std.testing.expectError(error.BadPointer, inst.slice(0x7fff_fff0, 64));
}
