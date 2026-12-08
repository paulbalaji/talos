const std = @import("std");
const core = @import("core.zig");
const io = @import("io.zig");

pub const directory = "objects.git";
const marker = "talos-cache-v1";
// An evidence job holds this shared from its head prefetch to its last reviewer.
pub const session_lock = "evidence-session.lock";
pub const check_interval = 60 * 60;
const day_seconds = 24 * 60 * 60;

pub const Cache = struct {
    a: io.A,
    root: std.Io.Dir,
    repo: core.Repo,

    // Walk the private state directory one component at a time. A symlink to
    // a worktree or another object store must never become an eviction target.
    pub fn repoDir(self: Cache, create: bool) !?std.Io.Dir {
        if (!core.validRepoName(self.repo.name)) return error.InvalidRepository;
        var parts = std.mem.splitScalar(u8, self.repo.name, '/');
        var repos = (try openChild(self.root, "repos", create)) orelse return null;
        defer repos.close(io.system());
        var owner = (try openChild(repos, parts.next().?, create)) orelse return null;
        defer owner.close(io.system());
        return openChild(owner, parts.next().?, create);
    }

    pub fn maintain(self: Cache, now: i64) !void {
        var dir = (try self.repoDir(false)) orelse return;
        defer dir.close(io.system());
        try self.evict(dir, now);
    }

    // Call only while holding the watcher lock and no Git child is using
    // this cache. Talos retains a whole bare cache or rebuilds it as needed.
    pub fn evict(self: Cache, repo_dir: std.Io.Dir, now: i64) !void {
        var dir = (try openCache(repo_dir)) orelse return;
        const remove = self.shouldEvict(dir, now) catch |err| {
            dir.close(io.system());
            return err;
        };
        dir.close(io.system());
        if (!remove) return;
        // Keep the cache while a live evidence session reads it. A later check evicts it.
        const lock = repo_dir.createFile(io.system(), session_lock, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        defer lock.close(io.system());
        try repo_dir.deleteTree(io.system(), directory);
    }

    fn shouldEvict(self: Cache, dir: std.Io.Dir, now: i64) !bool {
        if (self.repo.cache_mib == 0) return true;
        const used = (try lastUse(dir)) orelse return true;
        if (now -| used >= @as(i64, self.repo.cache_idle_days) * day_seconds) return true;
        // A v0 binary may have reopened this cache during a rollback.
        if (dir.access(io.system(), "objects/info/alternates", .{})) |_| {
            return true;
        } else |err| if (err != error.FileNotFound) return err;
        return try size(self.a, dir) > @as(u64, self.repo.cache_mib) * 1024 * 1024;
    }

    pub fn measure(self: Cache) !u64 {
        var repo_dir = (try self.repoDir(false)) orelse return 0;
        defer repo_dir.close(io.system());
        var dir = (try openCache(repo_dir)) orelse return 0;
        defer dir.close(io.system());
        return size(self.a, dir);
    }
};

fn openChild(parent: std.Io.Dir, name: []const u8, create: bool) !?std.Io.Dir {
    if (create) parent.createDir(io.system(), name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return parent.openDir(io.system(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn openCache(repo_dir: std.Io.Dir) !?std.Io.Dir {
    return repo_dir.openDir(io.system(), directory, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn touch(a: io.A, dir: std.Io.Dir, now: i64) !void {
    try io.write(dir, marker, try io.fmt(a, "{d}\n", .{now}));
}

fn lastUse(dir: std.Io.Dir) !?i64 {
    var bytes: [32]u8 = undefined;
    const input = dir.readFile(io.system(), marker, &bytes) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const timestamp = std.fmt.parseInt(i64, io.trim(u8, input, "\n"), 10) catch return null;
    return if (timestamp >= 0) timestamp else null;
}

fn size(a: io.A, dir: std.Io.Dir) !u64 {
    var walker = try dir.walk(a);
    defer {
        // On early exit, Zig 0.17.1 deinit frees buffers without closing
        // descendants. The caller still owns the root directory.
        while (walker.inner.stack.items.len > 1) walker.leave(io.system());
        walker.deinit();
    }
    var bytes: u64 = 0;
    while (try walker.next(io.system())) |entry| {
        if (entry.kind == .sym_link) return error.GitCacheContainsSymlink;
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io.system(), entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue, // status can race with eviction
            else => return err,
        };
        bytes +|= stat.size;
    }
    return bytes;
}

test "size eviction preserves other state and an in-budget cache stays warm" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const object_cache: Cache = .{
        .a = a,
        .root = tmp.dir,
        .repo = .{ .name = "example/repo", .login = "reviewer", .cache_mib = 1 },
    };
    var repo_dir = (try object_cache.repoDir(true)).?;
    defer repo_dir.close(io.system());
    try io.write(tmp.dir, "state.json", "ledger");
    try repo_dir.createDir(io.system(), "results", .default_dir);
    try io.write(repo_dir, "results/42.json", "review");
    try repo_dir.createDir(io.system(), directory, .default_dir);
    {
        var dir = (try openCache(repo_dir)).?;
        defer dir.close(io.system());
        try touch(a, dir, 10);
        try io.write(dir, "pack", "objects");
    }
    const bytes = try object_cache.measure();
    try testing.expect(bytes > 0);
    try object_cache.maintain(20);
    try testing.expectEqual(bytes, try object_cache.measure());

    {
        var dir = (try openCache(repo_dir)).?;
        defer dir.close(io.system());
        const pack = try dir.openFile(io.system(), "pack", .{ .mode = .read_write });
        defer pack.close(io.system());
        try pack.setLength(io.system(), 1024 * 1024);
    }
    try object_cache.maintain(20);
    try testing.expectEqual(@as(u64, 0), try object_cache.measure());
    try tmp.dir.access(io.system(), "state.json", .{});
    try repo_dir.access(io.system(), "results/42.json", .{});
}

test "idle and v0 caches are evicted and zero size leaves no retained cache" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var object_cache: Cache = .{ .a = a, .root = tmp.dir, .repo = .{ .name = "example/repo", .login = "reviewer" } };
    var repo_dir = (try object_cache.repoDir(true)).?;
    defer repo_dir.close(io.system());

    try repo_dir.createDirPath(io.system(), directory ++ "/objects/info");
    try io.write(repo_dir, directory ++ "/objects/info/alternates", "/unrelated/repository/.git/objects\n");
    try object_cache.maintain(50);
    try testing.expect((try openCache(repo_dir)) == null);

    try repo_dir.createDir(io.system(), directory, .default_dir);
    {
        var dir = (try openCache(repo_dir)).?;
        defer dir.close(io.system());
        try touch(a, dir, 50);
    }
    try object_cache.maintain(50 + 7 * day_seconds - 1);
    try testing.expect((try object_cache.measure()) > 0);
    try object_cache.maintain(50 + 7 * day_seconds);
    try testing.expect((try openCache(repo_dir)) == null);

    try repo_dir.createDir(io.system(), directory, .default_dir);
    {
        var dir = (try openCache(repo_dir)).?;
        defer dir.close(io.system());
        try touch(a, dir, 50);
    }
    object_cache.repo.cache_mib = 0;
    try object_cache.maintain(50);
    try testing.expect((try openCache(repo_dir)) == null);
}

test "eviction never follows symlinks to another checkout" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const object_cache: Cache = .{ .a = a, .root = tmp.dir, .repo = .{ .name = "example/repo", .login = "reviewer" } };
    var repo_dir = (try object_cache.repoDir(true)).?;
    defer repo_dir.close(io.system());

    try tmp.dir.createDir(io.system(), "checkout", .default_dir);
    try io.write(tmp.dir, "checkout/keep", "existing work");
    const external = try tmp.dir.realPathFileAlloc(io.system(), "checkout", a);
    try repo_dir.symLink(io.system(), external, directory, .{ .is_directory = true });
    if (object_cache.maintain(50)) |_| {
        return error.ExpectedSymlinkRejection;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
    try tmp.dir.access(io.system(), "checkout/keep", .{});

    try repo_dir.deleteFile(io.system(), directory);
    try repo_dir.createDir(io.system(), directory, .default_dir);
    {
        var dir = (try openCache(repo_dir)).?;
        defer dir.close(io.system());
        try touch(a, dir, 50);
        try dir.createDir(io.system(), "objects", .default_dir);
        try dir.symLink(io.system(), external, "objects/linked", .{ .is_directory = true });
        const probe = try dir.openDir(io.system(), "objects", .{});
        const expected_handle = probe.handle;
        probe.close(io.system());

        try testing.expectError(error.GitCacheContainsSymlink, size(a, dir));
        const reopened = try dir.openDir(io.system(), "objects", .{});
        defer reopened.close(io.system());
        try testing.expectEqual(expected_handle, reopened.handle);
    }
    try testing.expectError(error.GitCacheContainsSymlink, object_cache.maintain(50));
    try object_cache.maintain(50 + 7 * day_seconds);
    try testing.expect((try openCache(repo_dir)) == null);
    try tmp.dir.access(io.system(), "checkout/keep", .{});
}
