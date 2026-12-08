const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

pub var process_io: std.Io = undefined;

pub fn system() std.Io {
    return if (builtin.is_test) std.testing.io else process_io;
}

pub fn timestamp() i64 {
    return std.Io.Clock.real.now(system()).toSeconds();
}

pub fn sleep(ns: u64) void {
    std.Io.sleep(system(), .fromNanoseconds(ns), .awake) catch unreachable;
}

pub const Timer = struct {
    pub const clock: std.Io.Clock = if (builtin.os.tag == .linux) .boot else .awake;

    started: std.Io.Timestamp,

    pub fn start() !Timer {
        return .{ .started = clock.now(system()) };
    }

    pub fn read(self: *const Timer) u64 {
        return @intCast(@max(0, self.started.untilNow(system(), clock).nanoseconds));
    }

    pub fn reset(self: *Timer) void {
        self.started = clock.now(system());
    }
};

pub fn repeat(comptime pattern: []const u8, comptime count: usize) *const [pattern.len * count]u8 {
    const repeated: [count][pattern.len]u8 = @splat(pattern[0..pattern.len].*);
    const bytes: [pattern.len * count]u8 = @bitCast(repeated);
    return &bytes;
}

pub const A = std.mem.Allocator;
pub const eq = std.mem.eql;
pub const trim = std.mem.trim;
const default_output_limit = 32 * 1024 * 1024;
const output_check_ns = 50 * std.time.ns_per_ms;

// Wake on child exit while still checking output growth and the deadline
// on a timer. Kernels without exit notification use the regular poll loop.
const ExitWatch = struct {
    fd: c.fd_t,

    fn open(pid: c_int) ?ExitWatch {
        switch (builtin.os.tag) {
            .macos => {
                const fd = c.kqueue();
                if (fd < 0) return null;
                const event: c.Kevent = .{
                    .ident = @intCast(pid),
                    .filter = std.c.EVFILT.PROC,
                    .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                    .fflags = std.c.NOTE.EXIT,
                    .data = 0,
                    .udata = 0,
                };
                if (c.kevent(fd, &.{event}, 1, &.{}, 0, null) < 0) {
                    _ = c.close(fd);
                    return null;
                }
                return .{ .fd = fd };
            },
            .linux => {
                const result = std.os.linux.pidfd_open(pid, 0);
                if (std.os.linux.errno(result) != .SUCCESS) return null;
                return .{ .fd = @intCast(result) };
            },
            else => return null,
        }
    }

    fn wait(self: ExitWatch, ns: u64) void {
        // Both kqueue descriptors and pidfds are readable when the child exits.
        var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.IN, .revents = 0 }};
        const ms = @divCeil(ns, std.time.ns_per_ms);
        if (c.poll(&fds, 1, @intCast(ms)) < 0) sleep(ns);
    }
};

pub fn fmt(a: A, comptime pattern: []const u8, args: anytype) ![]const u8 {
    return a.print(pattern, args);
}

pub fn json(a: A, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

pub fn parse(a: A, comptime T: type, input: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, a, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn out(comptime pattern: []const u8, args: anytype) !void {
    return print(std.Io.File.stdout(), pattern, args);
}

pub fn print(file: std.Io.File, comptime pattern: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(system(), &buffer);
    try writer.interface.print(pattern, args);
    try writer.interface.flush();
}

pub fn temp(a: A) ![:0]const u8 {
    const template = try a.dupeSentinel(u8, "/tmp/talos-XXXXXX", 0);
    if (mkdtemp(template.ptr) == null) return error.TempDirectory;
    return template;
}

pub fn tempIn(a: A, path: []const u8) ![:0]const u8 {
    const template = try std.fs.path.joinZ(a, &.{ path, "pass-XXXXXX" });
    if (mkdtemp(template.ptr) == null) return error.TempDirectory;
    return template;
}

pub fn write(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    const io = system();
    var file = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try commitWrite(&file);
}

pub fn writeJson(dir: std.Io.Dir, name: []const u8, value: anytype) !void {
    const io = system();
    var file = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writerStreaming(io, &buffer);
    std.json.Stringify.value(value, .{}, &writer.interface) catch return writer.err orelse error.WriteFailed;
    try writer.interface.flush();
    try commitWrite(&file);
}

fn commitWrite(file: *std.Io.File.Atomic) !void {
    const io = system();
    try file.file.sync(io);
    try file.replace(io);
    // macOS filesystems can reject fsync on directory handles.
    _ = c.fsync(file.dir.handle);
}

pub fn readFile(dir: std.Io.Dir, a: A, name: []const u8, limit: usize) ![]u8 {
    const file = try dir.openFile(system(), name, .{});
    defer file.close(system());
    return readFileOutput(file, a, limit);
}

pub fn readFileOutput(file: std.Io.File, a: A, limit: usize) ![]u8 {
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(system(), &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(limit +| 1));
    if (bytes.len > limit) {
        a.free(bytes);
        return error.StreamTooLong;
    }
    return bytes;
}

test "streamed JSON preserves bytes and atomically replaces private files" {
    const t = std.testing;
    const a = t.allocator;
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const payload = .{ .text = repeat("quoted \"value\"\n", 768), .complete = true };
    const expected = try json(a, payload);
    defer a.free(expected);

    try write(temporary.dir, "state.json", "previous");
    try writeJson(temporary.dir, "state.json", payload);
    const written_file = try temporary.dir.openFile(system(), "state.json", .{});
    defer written_file.close(system());
    const written = try readFileOutput(written_file, a, expected.len);
    defer a.free(written);
    try t.expectError(error.StreamTooLong, readFileOutput(written_file, a, expected.len - 1));
    try t.expectEqualStrings(expected, written);
    const stat = try temporary.dir.statFile(system(), "state.json", .{});
    try t.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    const Incomplete = struct {
        pub fn jsonStringify(_: @This(), writer: anytype) !void {
            try writer.beginArray();
            try writer.write(repeat("partial", 1000));
            return error.WriteFailed;
        }
    };
    try t.expectError(error.WriteFailed, writeJson(temporary.dir, "state.json", Incomplete{}));
    const retained = try readFile(temporary.dir, a, "state.json", expected.len);
    defer a.free(retained);
    try t.expectEqualStrings(expected, retained);
}

pub fn executable(a: A, path: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (!std.fs.path.isAbsolute(name)) return error.ExecutableMustBeAbsolute;
        if (c.access(try a.dupeSentinel(u8, name, 0), c.X_OK) != 0) return error.ExecutableNotFound;
        return name;
    }
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const file = try std.fs.path.join(a, &.{ dir, name });
        if (c.access(try a.dupeSentinel(u8, file, 0), c.X_OK) == 0) return file;
    }
    std.log.err("executable not found on PATH: {s}", .{name});
    return error.ExecutableNotFound;
}

pub const Transport = enum {
    github,
    codex,
    claude,
    kimi,

    fn timeoutClock(transport: ?Transport) std.Io.Clock {
        // On macOS, charge reviewers only for time the Mac is awake.
        return switch (transport orelse .github) {
            .github => .boot,
            .codex, .claude, .kimi => Timer.clock,
        };
    }

    fn rateLimit(self: Transport, diagnostic: []const u8) ?anyerror {
        var lines = std.mem.tokenizeScalar(u8, diagnostic, '\n');
        while (lines.next()) |line| {
            const message = std.mem.trim(u8, line, " \r");
            // Recognize launcher diagnostics, never content on model stdout.
            switch (self) {
                .github => {
                    const detail = if (std.mem.startsWith(u8, message, "gh: "))
                        message["gh: ".len..]
                    else if (std.mem.startsWith(u8, message, "GraphQL: "))
                        message["GraphQL: ".len..]
                    else
                        continue;
                    if (std.ascii.startsWithIgnoreCase(detail, "API rate limit") or
                        std.ascii.startsWithIgnoreCase(detail, "You have exceeded a secondary rate limit") or
                        std.mem.startsWith(u8, detail, "HTTP 429:") or
                        std.mem.endsWith(u8, detail, "(HTTP 429)")) return error.GitHubRateLimited;
                },
                .codex => if (std.mem.startsWith(u8, message, "ERROR: unexpected status 429 Too Many Requests:") or
                    std.mem.startsWith(u8, message, "ERROR: Hit your usage limit.")) return error.CodexRateLimited,
                .claude => if (std.mem.startsWith(u8, message, "Error: API Error: 429 ") or
                    std.mem.startsWith(u8, message, "API Error: 429 ")) return error.ClaudeRateLimited,
                .kimi => if (std.mem.startsWith(u8, message, "error: failed to run prompt: provider.rate_limit_error:"))
                    return error.KimiRateLimited,
            }
        }
        return null;
    }
};

// Only inspect the CLI's terminal envelope. A model response containing
// the text "429" is still ordinary review data.
pub fn claudeRateLimit(a: A, output: []const u8) bool {
    const envelope = std.json.parseFromSlice(struct {
        type: []const u8,
        is_error: bool,
        api_error_status: ?u16 = null,
    }, a, output, .{ .ignore_unknown_fields = true }) catch return false;
    defer envelope.deinit();
    return eq(u8, envelope.value.type, "result") and envelope.value.is_error and envelope.value.api_error_status == 429;
}

pub const FailureOutput = struct {
    context: *anyopaque,
    observe: *const fn (*anyopaque, std.Io.File) void,
};

pub const Command = struct {
    a: A,
    env: *const std.process.Environ.Map,
    cwd: [:0]const u8,
    dir: std.Io.Dir,
    transport: ?Transport = null,
    failure_stdout: ?FailureOutput = null,
    output_limit: usize = default_output_limit,
    // Another exit code that still carries a result, such as git grep's 1 for no match.
    accept_exit: ?u8 = null,

    // Unlinked files bound memory usage and avoid stdin/stdout pipe deadlocks.
    fn stream(self: Command, name: []const u8) !std.Io.File {
        const file = try self.dir.createFile(system(), name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        errdefer file.close(system());
        try self.dir.deleteFile(system(), name);
        return file;
    }

    pub fn run(self: Command, args: []const []const u8, input: []const u8, seconds: u32) ![]const u8 {
        const a = self.a;
        const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
        var initialized: usize = 0;
        defer {
            for (argv[0..initialized]) |arg| a.free(std.mem.span(arg.?));
            a.free(argv);
        }
        for (args, argv) |arg, *ptr| {
            ptr.* = try a.dupeSentinel(u8, arg, 0);
            initialized += 1;
        }
        const envp = try self.env.createPosixBlock(a, .{});
        defer envp.deinit(a);
        const stdin = try self.stream("stdin");
        defer stdin.close(system());
        const stdout = try self.stream("stdout");
        defer stdout.close(system());
        // The subprocess cleanup below runs first, so an observer can safely
        // extract a terminal protocol event from an otherwise failed run.
        errdefer if (self.failure_stdout) |observer| observer.observe(observer.context, stdout);
        const stderr = try self.stream("stderr");
        defer stderr.close(system());
        try stdin.writePositionalAll(system(), input, 0);

        const clock = Transport.timeoutClock(self.transport);
        const started = clock.now(system());
        const pid = c.fork();
        if (pid < 0) return error.SpawnFailed;
        if (pid == 0) {
            while (c.setpgid(0, 0) != 0) if (std.posix.errno(-1) != .INTR) c._exit(126);
            if (c.chdir(self.cwd) != 0 or
                c.dup2(stdin.handle, 0) < 0 or c.dup2(stdout.handle, 1) < 0 or
                c.dup2(stderr.handle, 2) < 0) c._exit(126);
            _ = c.execve(argv[0].?, argv.ptr, envp.slice.ptr);
            c._exit(127);
        }
        const watch = ExitWatch.open(pid);
        defer if (watch) |event| {
            _ = c.close(event.fd);
        };
        var status: c_int = 0;
        var reaped = false;
        defer {
            // The leader might still be setting up its group on early failure.
            if (!reaped) _ = c.kill(pid, .KILL);
            _ = c.kill(-pid, .KILL);
            if (!reaped) {
                while (c.waitpid(pid, &status, 0) < 0 and std.posix.errno(-1) == .INTR) {}
            }
        }
        const deadline = @as(u64, seconds) * std.time.ns_per_s;
        while (true) {
            const result = c.waitpid(pid, &status, c.W.NOHANG);
            if (result == pid) {
                reaped = true;
                break;
            }
            if (result < 0 and std.posix.errno(-1) != .INTR) return error.WaitFailed;
            const elapsed: u64 = @intCast(@max(0, started.untilNow(system(), clock).nanoseconds));
            if (elapsed >= deadline) return error.SubprocessTimeout;
            if (try stdout.length(system()) > self.output_limit or try stderr.length(system()) > self.output_limit)
                return error.SubprocessOutputLimit;
            const duration = @min(output_check_ns, deadline - elapsed);
            if (watch) |event| event.wait(duration) else sleep(duration);
        }
        const accepted = if (self.accept_exit) |code|
            c.W.IFEXITED(@bitCast(status)) and c.W.EXITSTATUS(@bitCast(status)) == code
        else
            false;
        // The wrappers identify the failed step. Child diagnostics can contain credentials or PR text.
        if (status != 0 and !accepted) {
            if (self.transport) |transport| {
                // Read only the tail and discard the diagnostic after classification.
                var tail: [8192]u8 = undefined;
                const size = stderr.length(system()) catch 0;
                const offset = size -| tail.len;
                const count = stderr.readPositionalAll(system(), &tail, offset) catch 0;
                if (transport.rateLimit(tail[0..count])) |err| return err;
                if (transport == .claude and (stdout.length(system()) catch 0) <= 256 * 1024) {
                    const output = try readFileOutput(stdout, a, 256 * 1024);
                    defer a.free(output);
                    if (claudeRateLimit(a, output)) return error.ClaudeRateLimited;
                }
            }
            return error.SubprocessFailed;
        }
        if (try stdout.length(system()) > self.output_limit or try stderr.length(system()) > self.output_limit)
            return error.SubprocessOutputLimit;
        return readFileOutput(stdout, a, self.output_limit);
    }
};

test "macOS reviewer deadlines exclude sleep while GitHub and utility deadlines include it" {
    const t = std.testing;
    for ([_]Transport{ .codex, .claude, .kimi }) |transport| {
        try t.expectEqual(if (builtin.os.tag == .linux) std.Io.Clock.boot else .awake, Transport.timeoutClock(transport));
    }
    try t.expectEqual(std.Io.Clock.boot, Transport.timeoutClock(.github));
    try t.expectEqual(std.Io.Clock.boot, Transport.timeoutClock(null));
}

test "transport rate limits use terminal diagnostics and preserve generic failures" {
    const t = std.testing;
    try t.expectEqual(error.GitHubRateLimited, Transport.github.rateLimit("gh: API rate limit exceeded for user (HTTP 403)\n").?);
    try t.expectEqual(error.ClaudeRateLimited, Transport.claude.rateLimit("Error: API Error: 429 rate_limit_error\n").?);
    try t.expectEqual(error.CodexRateLimited, Transport.codex.rateLimit("ERROR: unexpected status 429 Too Many Requests: limit reached\n").?);
    try t.expectEqual(error.KimiRateLimited, Transport.kimi.rateLimit("error: failed to run prompt: provider.rate_limit_error: 429\n").?);
    try t.expect(Transport.github.rateLimit("gh: Permission denied (HTTP 403)\n") == null);
    try t.expect(Transport.kimi.rateLimit("note: provider.rate_limit_error: 429\n") == null);
    try t.expect(Transport.codex.rateLimit("review output: unexpected status 429 Too Many Requests:\n") == null);
}

test "only a terminal Claude API error is a provider rate limit" {
    const t = std.testing;
    const limited = "{\"type\":\"result\",\"is_error\":true,\"api_error_status\":429}";
    try t.expect(claudeRateLimit(t.allocator, limited));
    try t.expect(!claudeRateLimit(t.allocator, "{\"type\":\"result\",\"is_error\":false,\"api_error_status\":429}"));
    try t.expect(!claudeRateLimit(t.allocator, "{\"type\":\"result\",\"is_error\":true,\"result\":\"HTTP 429\"}"));

    var scratch = t.tmpDir(.{});
    defer scratch.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try scratch.dir.realPathFileAlloc(system(), ".", a);
    const env = std.process.Environ.Map.init(a);
    const command: Command = .{ .a = a, .env = &env, .cwd = cwd, .dir = scratch.dir, .transport = .claude };
    try t.expectError(error.ClaudeRateLimited, command.run(&.{ "/bin/sh", "-c", "/bin/cat; exit 1" }, limited, 2));
}

test "command timeout kills descendants in its process group" {
    const t = std.testing;
    var scratch = t.tmpDir(.{});
    defer scratch.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try scratch.dir.realPathFileAlloc(system(), ".", a);
    const env = std.process.Environ.Map.init(a);
    const command: Command = .{ .a = a, .env = &env, .cwd = cwd, .dir = scratch.dir };
    const script =
        \\(
        \\    printf started > descendant-started
        \\    /bin/sleep 1.25
        \\    printf survived > descendant-survived
        \\) &
        \\wait
    ;
    try t.expectError(error.SubprocessTimeout, command.run(&.{ "/bin/sh", "-c", script }, "", 1));
    try scratch.dir.access(system(), "descendant-started", .{});
    sleep(500 * std.time.ns_per_ms);
    try t.expectError(error.FileNotFound, scratch.dir.access(system(), "descendant-survived", .{}));
}
