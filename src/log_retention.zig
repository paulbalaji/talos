const std = @import("std");
const builtin = @import("builtin");
const io = @import("io.zig");
const posix = std.posix;
const c = std.c;

pub const filename = "launchd.log";
const archive_prefix = filename ++ ".";
const staging_name = ".launchd.log.pending";
const day_ns = @as(i128, std.time.s_per_day) * std.time.ns_per_s;
const max_age_ns = 30 * day_ns;
const max_bytes = 10 * 1024 * 1024;
const segment_bytes = 1024 * 1024;

fn regularStat(dir: std.Io.Dir, name: []const u8) !?std.Io.File.Stat {
    const stat = dir.statFile(io.system(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return if (stat.kind == .file) stat else null;
}

const LogIdentity = struct {
    inode: std.Io.File.INode,
    device: if (builtin.os.tag == .linux) u64 else c.dev_t,
};

fn descriptorIdentity(file: std.Io.File) !LogIdentity {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var result: linux.Statx = undefined;
        if (linux.errno(linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &result)) != .SUCCESS or
            !result.mask.INO) return error.DiagnosticLogStatFailed;
        return .{ .inode = result.ino, .device = (@as(u64, result.dev_major) << 32) | result.dev_minor };
    }
    var result: c.Stat = undefined;
    if (c.fstat(file.handle, &result) != 0) return error.DiagnosticLogStatFailed;
    return .{ .inode = result.ino, .device = result.dev };
}

fn seek(file: std.Io.File, offset: u64) !void {
    if (c.lseek(file.handle, @intCast(offset), c.SEEK.SET) < 0) return error.DiagnosticLogSeekFailed;
}

fn writeArchive(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const pending = try dir.createFile(io.system(), staging_name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer pending.close(io.system());
    errdefer dir.deleteFile(io.system(), staging_name) catch {};
    try pending.writeStreamingAll(io.system(), bytes);
    try pending.sync(io.system());
    try dir.rename(staging_name, dir, name, io.system());
}

fn rotate(a: io.A, dir: std.Io.Dir, now: i128) !void {
    if (try regularStat(dir, filename) == null) return;
    const fd = try posix.openat(dir.handle, filename, .{
        .ACCMODE = .RDWR,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io.system());
    const stat = try file.stat(io.system());
    if (stat.kind != .file or stat.nlink != 1) return;
    const stderr = std.Io.File.stderr();
    const writes_log = check: {
        const inherited = descriptorIdentity(stderr) catch break :check false;
        if (inherited.inode != stat.inode) break :check false;
        const current = try descriptorIdentity(file);
        break :check inherited.device == current.device;
    };
    if (writes_log) try seek(stderr, stat.size);
    const mtime = stat.mtime.nanoseconds;
    if (stat.size == 0 or (stat.size < segment_bytes and @divFloor(mtime, day_ns) >= @divFloor(now, day_ns))) return;

    const tail = try readTail(a, file, stat.size, @intCast(@min(stat.size, max_bytes)));
    defer a.free(tail);
    var name_buffer: [96]u8 = undefined;
    const archive = try std.fmt.bufPrint(&name_buffer, archive_prefix ++ "{d}.{x:0>16}", .{
        // Retrying an interrupted archive write uses the same destination.
        mtime, std.hash.Wyhash.hash(stat.size, tail),
    });
    try writeArchive(dir, archive, tail);
    // launchd opens stderr before Talos obtains its lock. Preserve the inode
    // so an inherited descriptor continues writing to the active log.
    try file.setLength(io.system(), 0);
    if (writes_log) try seek(stderr, 0);
}

const Archive = struct {
    name: []const u8,
    time: i128,
    size: u64,

    fn newestFirst(_: void, left: Archive, right: Archive) bool {
        if (left.time != right.time) return left.time > right.time;
        return std.mem.order(u8, left.name, right.name) == .gt;
    }
};

fn archiveTime(name: []const u8) ?i128 {
    if (!std.mem.startsWith(u8, name, archive_prefix)) return null;
    const fields = name[archive_prefix.len..];
    const dot = std.mem.indexOfScalar(u8, fields, '.') orelse return null;
    const time = fields[0..dot];
    const digits = if (std.mem.startsWith(u8, time, "-")) time[1..] else time;
    if (digits.len == 0) return null;
    if (digits[0] == '0' and !std.mem.eql(u8, time, "0")) return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    const suffix = fields[dot + 1 ..];
    if (suffix.len != 16) return null;
    for (suffix) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return null;
    }
    return std.fmt.parseInt(i128, time, 10) catch null;
}

fn readTail(a: io.A, file: std.Io.File, size: u64, bytes: usize) ![]u8 {
    const tail = try a.alloc(u8, bytes);
    errdefer a.free(tail);
    if (try file.readPositionalAll(io.system(), tail, size - bytes) != bytes) return error.DiagnosticLogChanged;
    return tail;
}

fn keepTail(a: io.A, dir: std.Io.Dir, archive: Archive, bytes: usize) !void {
    const fd = try posix.openat(dir.handle, archive.name, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io.system());
    const stat = try file.stat(io.system());
    if (stat.kind != .file or stat.size <= bytes) return;
    const tail = try readTail(a, file, stat.size, bytes);
    defer a.free(tail);
    try writeArchive(dir, archive.name, tail);
}

fn prune(a: io.A, dir: std.Io.Dir, now: i128, cap: u64) !void {
    const active_size = if (try regularStat(dir, filename)) |stat| stat.size else 0;
    var archives: std.ArrayList(Archive) = .empty;
    defer {
        for (archives.items) |archive| a.free(archive.name);
        archives.deinit(a);
    }
    var iter = dir.iterate();
    while (try iter.next(io.system())) |entry| {
        const time = archiveTime(entry.name) orelse continue;
        const stat = (try regularStat(dir, entry.name)) orelse continue;
        const name = try a.dupe(u8, entry.name);
        errdefer a.free(name);
        try archives.append(a, .{ .name = name, .time = time, .size = stat.size });
    }
    std.mem.sort(Archive, archives.items, {}, Archive.newestFirst);
    var remaining = cap -| active_size;
    const cutoff = now -| max_age_ns;
    var trim: ?struct { archive: Archive, bytes: usize } = null;
    var failure: ?anyerror = null;
    for (archives.items) |archive| {
        if (archive.time <= cutoff or remaining == 0) {
            dir.deleteFile(io.system(), archive.name) catch |err| {
                if (err != error.FileNotFound and failure == null) failure = err;
            };
        } else if (archive.size > remaining) {
            trim = .{ .archive = archive, .bytes = @intCast(remaining) };
            remaining = 0;
        } else {
            remaining -= archive.size;
        }
    }
    if (trim) |item| try keepTail(a, dir, item.archive, item.bytes);
    if (failure) |err| return err;
}

pub fn maintain(a: io.A, dir: std.Io.Dir, now: i128) !void {
    if (try regularStat(dir, staging_name) != null) try dir.deleteFile(io.system(), staging_name);
    const rotation = rotate(a, dir, now);
    const pruning = prune(a, dir, now, max_bytes);
    try rotation;
    try pruning;
}

test "rotation archives an earlier UTC day and keeps today's log in place" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Clock.real.now(io.system()).nanoseconds;
    const yesterday = now - day_ns;
    try io.write(tmp.dir, filename, "old diagnostic");
    {
        const file = try tmp.dir.openFile(io.system(), filename, .{ .mode = .read_write });
        defer file.close(io.system());
        try file.setTimestamps(io.system(), .{
            .access_timestamp = .{ .new = .fromNanoseconds(@intCast(yesterday)) },
            .modify_timestamp = .{ .new = .fromNanoseconds(@intCast(yesterday)) },
        });
    }
    const inode = (try tmp.dir.statFile(io.system(), filename, .{})).inode;
    try rotate(t.allocator, tmp.dir, now);
    const active = try tmp.dir.statFile(io.system(), filename, .{});
    try t.expectEqual(inode, active.inode);
    try t.expectEqual(@as(u64, 0), active.size);
    var iter = tmp.dir.iterate();
    var archives: usize = 0;
    while (try iter.next(io.system())) |entry| {
        const time = archiveTime(entry.name) orelse continue;
        try t.expectEqual(yesterday, time);
        const data = try tmp.dir.readFileAlloc(io.system(), entry.name, t.allocator, .limited(65));
        defer t.allocator.free(data);
        try t.expectEqualStrings("old diagnostic", data);
        archives += 1;
    }
    try t.expectEqual(@as(usize, 1), archives);
    try io.write(tmp.dir, filename, "new diagnostic");
    try io.write(tmp.dir, staging_name, "interrupted archive");
    try maintain(t.allocator, tmp.dir, now);
    try t.expectError(error.FileNotFound, tmp.dir.access(io.system(), staging_name, .{}));
    try tmp.dir.access(io.system(), filename, .{});
}

test "pruning keeps the newest tail within the cap and only touches managed regular logs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = 40 * day_ns;
    var old_buffer: [96]u8 = undefined;
    var tail_buffer: [96]u8 = undefined;
    var fresh_buffer: [96]u8 = undefined;
    const old = try std.fmt.bufPrint(&old_buffer, archive_prefix ++ "{d}.0000000000000001", .{now - max_age_ns});
    const tail = try std.fmt.bufPrint(&tail_buffer, archive_prefix ++ "{d}.0000000000000002", .{now - 2 * day_ns});
    const fresh = try std.fmt.bufPrint(&fresh_buffer, archive_prefix ++ "{d}.0000000000000003", .{now - day_ns});
    try io.write(tmp.dir, old, "expired");
    try io.write(tmp.dir, tail, "discardXYZ");
    try io.write(tmp.dir, fresh, "fresh");
    try io.write(tmp.dir, filename, "now");
    try io.write(tmp.dir, "state.json", "evidence");
    try io.write(tmp.dir, "launchd.log.custom", "operator archive");
    try io.write(tmp.dir, "launchd.log.01.0000000000000004", "operator archive");
    try io.write(tmp.dir, "launchd.log.1.000000000000000A", "operator archive");
    try tmp.dir.symLink(io.system(), "state.json", "launchd.log.1.0000000000000004", .{});
    try prune(t.allocator, tmp.dir, now, 11);
    try t.expectError(error.FileNotFound, tmp.dir.access(io.system(), old, .{}));
    const data = try tmp.dir.readFileAlloc(io.system(), tail, t.allocator, .limited(65));
    defer t.allocator.free(data);
    try t.expectEqualStrings("XYZ", data);
    for ([_][]const u8{
        filename,                          fresh,                            "state.json",                     "launchd.log.custom",
        "launchd.log.01.0000000000000004", "launchd.log.1.000000000000000A", "launchd.log.1.0000000000000004",
    }) |name|
        try tmp.dir.access(io.system(), name, .{});
}
