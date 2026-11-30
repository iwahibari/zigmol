//! Pseudo-terminal + shell process (docs/SPEC.md §5 terminalタブ):
//! Linux uses /dev/ptmx and raw syscalls (fork-safe in a multithreaded host),
//! Windows uses ConPTY. A reader thread moves the shell's output into a
//! mutex-protected buffer that the main thread drains once per frame.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ OpenPty, Fork, Spawn, Unsupported, OutOfMemory };

pub const Pty = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    impl: Impl,
    reader: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    inbox: std.ArrayList(u8) = .empty,
    exited: std.atomic.Value(bool) = .init(false),
    /// Called from the reader thread after new output arrived (wake the UI).
    wake: ?*const fn () void = null,

    const Impl = if (builtin.os.tag == .windows) WinImpl else PosixImpl;

    pub const Options = struct {
        shell: []const u8,
        cwd: []const u8,
        cols: u16,
        rows: u16,
        /// Extra environment, "KEY=VALUE" strings, appended to the inherited environment.
        env: []const []const u8 = &.{},
        environ: ?*const std.process.Environ.Map = null,
        /// Arguments after the program (empty for an interactive shell).
        args: []const []const u8 = &.{},
    };

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, opts: Options) Error!*Pty {
        const self = try gpa.create(Pty);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .impl = undefined };
        self.impl = try Impl.spawn(gpa, io, opts);
        self.reader = std.Thread.spawn(.{}, readLoop, .{self}) catch {
            self.impl.close();
            return error.Spawn;
        };
        return self;
    }

    fn readLoop(self: *Pty) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = self.impl.read(&buf) catch break;
            if (n == 0) break;
            self.mutex.lockUncancelable(self.io);
            self.inbox.appendSlice(self.gpa, buf[0..n]) catch {};
            self.mutex.unlock(self.io);
            if (self.wake) |w| w();
        }
        self.exited.store(true, .release);
        if (self.wake) |w| w();
    }

    /// Main thread: move pending output into `out`.
    pub fn drain(self: *Pty, out: *std.ArrayList(u8)) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try out.appendSlice(self.gpa, self.inbox.items);
        self.inbox.clearRetainingCapacity();
    }

    pub fn write(self: *Pty, bytes: []const u8) void {
        self.impl.write(bytes);
    }

    pub fn resize(self: *Pty, cols: u16, rows: u16) void {
        self.impl.resize(cols, rows);
    }

    pub fn hasExited(self: *const Pty) bool {
        return self.exited.load(.acquire);
    }

    /// Terminate the shell, join the reader and free.
    pub fn deinit(self: *Pty) void {
        self.impl.close();
        if (self.reader) |t| t.join();
        self.inbox.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

// ---------------------------------------------------------------- Linux

const PosixImpl = struct {
    master: std.posix.fd_t,
    pid: std.posix.pid_t,

    const linux = std.os.linux;

    fn spawn(gpa: std.mem.Allocator, io_for_access: std.Io, opts: Pty.Options) Error!PosixImpl {
        // master: /dev/ptmx, unlock, find the slave name
        const master_rc = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
        if (linux.errno(master_rc) != .SUCCESS) return error.OpenPty;
        const master: std.posix.fd_t = @intCast(master_rc);
        errdefer _ = linux.close(master);
        var unlock: c_int = 0;
        if (linux.errno(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) return error.OpenPty;
        var num: c_uint = 0;
        if (linux.errno(linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&num))) != .SUCCESS) return error.OpenPty;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "/dev/pts/{d}", .{num}, 0) catch return error.OpenPty;
        const slave_rc = linux.open(name.ptr, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
        if (linux.errno(slave_rc) != .SUCCESS) return error.OpenPty;
        const slave: std.posix.fd_t = @intCast(slave_rc);
        defer _ = linux.close(slave);
        const ws: std.posix.winsize = .{ .row = opts.rows, .col = opts.cols, .xpixel = 0, .ypixel = 0 };
        _ = linux.ioctl(master, linux.T.IOCSWINSZ, @intFromPtr(&ws));

        // argv / envp blocks (built before fork: only async-signal-safe calls after)
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const shell_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{opts.shell}, 0);
        const cwd_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{opts.cwd}, 0);
        const argv = try arena.alloc(?[*:0]const u8, opts.args.len + 2);
        argv[0] = shell_z.ptr;
        for (opts.args, 0..) |a, i| argv[i + 1] = (try std.fmt.allocPrintSentinel(arena, "{s}", .{a}, 0)).ptr;
        argv[opts.args.len + 1] = null;
        // resolve the program on PATH (execve does not search it)
        const resolved: [*:0]const u8 = blk: {
            if (std.mem.indexOfScalar(u8, opts.shell, '/') != null) break :blk shell_z.ptr;
            const path_env = if (opts.environ) |env| (env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin") else "/usr/local/bin:/usr/bin:/bin";
            var it = std.mem.splitScalar(u8, path_env, ':');
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                const cand = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, opts.shell }, 0) catch continue;
                std.Io.Dir.cwd().access(io_for_access, cand, .{}) catch continue;
                break :blk cand.ptr;
            }
            break :blk shell_z.ptr;
        };
        var env_list: std.ArrayList(?[*:0]const u8) = .empty;
        var skip = std.StringHashMapUnmanaged(void){};
        for (opts.env) |kv| {
            try env_list.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}", .{kv}, 0)).ptr);
            if (std.mem.indexOfScalar(u8, kv, '=')) |eq| try skip.put(arena, kv[0..eq], {});
        }
        if (opts.environ) |env| {
            for (env.keys(), env.values()) |k, v| {
                if (skip.contains(k)) continue;
                const kv = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ k, v }, 0);
                try env_list.append(arena, kv.ptr);
            }
        }
        try env_list.append(arena, null);
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(env_list.items.ptr);
        const argv_p: [*:null]const ?[*:0]const u8 = @ptrCast(argv.ptr);

        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
        if (pid_rc == 0) {
            // child
            _ = linux.setsid();
            _ = linux.ioctl(slave, linux.T.IOCSCTTY, 0);
            _ = linux.dup2(slave, 0);
            _ = linux.dup2(slave, 1);
            _ = linux.dup2(slave, 2);
            if (slave > 2) _ = linux.close(slave);
            _ = linux.close(master);
            _ = linux.chdir(cwd_z.ptr);
            _ = linux.execve(resolved, argv_p, envp);
            linux.exit(127);
        }
        return .{ .master = master, .pid = @intCast(pid_rc) };
    }

    fn read(self: *PosixImpl, buf: []u8) !usize {
        while (true) {
            const rc = linux.read(self.master, buf.ptr, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc,
                .INTR => continue, // a signal interrupted the read: try again
                else => return error.Closed, // EIO when the slave side is gone
            }
        }
    }

    fn write(self: *PosixImpl, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = linux.write(self.master, rest.ptr, rest.len);
            if (linux.errno(rc) != .SUCCESS) return;
            rest = rest[rc..];
        }
    }

    fn resize(self: *PosixImpl, cols: u16, rows: u16) void {
        const ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = linux.ioctl(self.master, linux.T.IOCSWINSZ, @intFromPtr(&ws));
    }

    fn close(self: *PosixImpl) void {
        _ = linux.kill(self.pid, linux.SIG.HUP);
        _ = linux.close(self.master);
        var status: i32 = 0;
        _ = linux.waitpid(self.pid, &status, 0);
    }
};

// ---------------------------------------------------------------- Windows (ConPTY)

const WinImpl = struct {
    const win = std.os.windows;
    const HPCON = *anyopaque;
    const COORD = extern struct { X: i16, Y: i16 };
    const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x20016;
    const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x00080000;
    const CREATE_UNICODE_ENVIRONMENT: u32 = 0x00000400;

    const PROCESS_INFORMATION = extern struct {
        hProcess: win.HANDLE,
        hThread: win.HANDLE,
        dwProcessId: u32,
        dwThreadId: u32,
    };

    const STARTUPINFOEXW = extern struct {
        StartupInfo: win.STARTUPINFOW,
        lpAttributeList: ?*anyopaque,
    };

    extern "kernel32" fn CreatePipe(hReadPipe: *win.HANDLE, hWritePipe: *win.HANDLE, lpPipeAttributes: ?*anyopaque, nSize: u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreatePseudoConsole(size: COORD, hInput: win.HANDLE, hOutput: win.HANDLE, dwFlags: u32, phPC: *HPCON) callconv(.winapi) c_long;
    extern "kernel32" fn ResizePseudoConsole(hPC: HPCON, size: COORD) callconv(.winapi) c_long;
    extern "kernel32" fn ClosePseudoConsole(hPC: HPCON) callconv(.winapi) void;
    extern "kernel32" fn InitializeProcThreadAttributeList(lpAttributeList: ?*anyopaque, dwAttributeCount: u32, dwFlags: u32, lpSize: *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(lpAttributeList: *anyopaque, dwFlags: u32, Attribute: usize, lpValue: *anyopaque, cbSize: usize, lpPreviousValue: ?*anyopaque, lpReturnSize: ?*usize) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ReadFile(hFile: win.HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: ?*u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: ?*u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(hObject: win.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: u32) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn CreateProcessW(lpApplicationName: ?[*:0]const u16, lpCommandLine: ?[*:0]u16, lpProcessAttributes: ?*anyopaque, lpThreadAttributes: ?*anyopaque, bInheritHandles: c_int, dwCreationFlags: u32, lpEnvironment: ?*anyopaque, lpCurrentDirectory: ?[*:0]const u16, lpStartupInfo: *win.STARTUPINFOW, lpProcessInformation: *PROCESS_INFORMATION) callconv(.winapi) c_int;

    hpc: HPCON,
    in_write: win.HANDLE,
    out_read: win.HANDLE,
    process: win.HANDLE,
    thread: win.HANDLE,
    attr_list: []u8,
    gpa: std.mem.Allocator,

    fn spawn(gpa: std.mem.Allocator, _: std.Io, opts: Pty.Options) Error!WinImpl {
        var in_read: win.HANDLE = undefined;
        var in_write: win.HANDLE = undefined;
        var out_read: win.HANDLE = undefined;
        var out_write: win.HANDLE = undefined;
        if (CreatePipe(&in_read, &in_write, null, 0) == 0) return error.OpenPty;
        if (CreatePipe(&out_read, &out_write, null, 0) == 0) return error.OpenPty;
        var hpc: HPCON = undefined;
        if (CreatePseudoConsole(.{ .X = @intCast(opts.cols), .Y = @intCast(opts.rows) }, in_read, out_write, 0, &hpc) != 0) return error.OpenPty;
        _ = CloseHandle(in_read);
        _ = CloseHandle(out_write);
        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        const attr_list = try gpa.alloc(u8, size);
        errdefer gpa.free(attr_list);
        if (InitializeProcThreadAttributeList(attr_list.ptr, 1, 0, &size) == 0) return error.Spawn;
        if (UpdateProcThreadAttribute(attr_list.ptr, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hpc, @sizeOf(HPCON), null, null) == 0) return error.Spawn;
        var si: STARTUPINFOEXW = std.mem.zeroes(STARTUPINFOEXW);
        si.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);
        si.lpAttributeList = attr_list.ptr;
        var pi: PROCESS_INFORMATION = undefined;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var cmdline: std.ArrayList(u8) = .empty;
        cmdline.appendSlice(arena, opts.shell) catch return error.OutOfMemory;
        for (opts.args) |a| {
            cmdline.append(arena, ' ') catch return error.OutOfMemory;
            cmdline.appendSlice(arena, a) catch return error.OutOfMemory;
        }
        const cmd = std.unicode.utf8ToUtf16LeAllocZ(arena, cmdline.items) catch return error.Spawn;
        const cwd = std.unicode.utf8ToUtf16LeAllocZ(arena, opts.cwd) catch return error.Spawn;
        // environment block: inherited map + extras, UTF-16, double NUL terminated
        var env_block: std.ArrayList(u16) = .empty;
        for (opts.env) |kv| {
            const w16 = std.unicode.utf8ToUtf16LeAlloc(arena, kv) catch return error.Spawn;
            env_block.appendSlice(arena, w16) catch return error.OutOfMemory;
            env_block.append(arena, 0) catch return error.OutOfMemory;
        }
        if (opts.environ) |env| {
            for (env.keys(), env.values()) |k, v| {
                const kv = std.fmt.allocPrint(arena, "{s}={s}", .{ k, v }) catch return error.OutOfMemory;
                const w16 = std.unicode.utf8ToUtf16LeAlloc(arena, kv) catch return error.Spawn;
                env_block.appendSlice(arena, w16) catch return error.OutOfMemory;
                env_block.append(arena, 0) catch return error.OutOfMemory;
            }
        }
        env_block.append(arena, 0) catch return error.OutOfMemory;
        if (CreateProcessW(null, cmd.ptr, null, null, 0, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT, env_block.items.ptr, cwd.ptr, &si.StartupInfo, &pi) == 0) return error.Spawn;
        return .{ .hpc = hpc, .in_write = in_write, .out_read = out_read, .process = pi.hProcess, .thread = pi.hThread, .attr_list = attr_list, .gpa = gpa };
    }

    fn read(self: *WinImpl, buf: []u8) !usize {
        var n: u32 = 0;
        if (ReadFile(self.out_read, buf.ptr, @intCast(buf.len), &n, null) == 0) return error.Closed;
        return n;
    }

    fn write(self: *WinImpl, bytes: []const u8) void {
        var n: u32 = 0;
        _ = WriteFile(self.in_write, bytes.ptr, @intCast(bytes.len), &n, null);
    }

    fn resize(self: *WinImpl, cols: u16, rows: u16) void {
        _ = ResizePseudoConsole(self.hpc, .{ .X = @intCast(cols), .Y = @intCast(rows) });
    }

    fn close(self: *WinImpl) void {
        _ = TerminateProcess(self.process, 0);
        _ = WaitForSingleObject(self.process, 2000);
        ClosePseudoConsole(self.hpc);
        _ = CloseHandle(self.in_write);
        _ = CloseHandle(self.out_read);
        _ = CloseHandle(self.process);
        _ = CloseHandle(self.thread);
        DeleteProcThreadAttributeList(self.attr_list.ptr);
        self.gpa.free(self.attr_list);
    }
};

test "spawn a shell, run a command, read its output" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const pty = try Pty.spawn(gpa, io, .{ .shell = "/bin/sh", .cwd = "/", .cols = 80, .rows = 24, .env = &.{"TERM=dumb"} });
    defer pty.deinit();
    pty.write("echo zigmol-$((40+2)); exit\n");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var waited: usize = 0;
    while (!pty.hasExited() and waited < 5000) : (waited += 10) {
        std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }, io) catch {};
    }
    try pty.drain(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "zigmol-42") != null);
}
