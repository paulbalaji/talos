const std = @import("std");
const core = @import("core.zig");
const github = @import("github.zig");
const warp_check = @import("warp_check.zig");
const io = @import("io.zig");
const cache = @import("cache.zig");
const onchain = @import("onchain.zig");
const routing = @import("routing.zig");
const registry_logo = @import("registry_logo.zig");
const agent_image = @import("agent_image.zig");
const warp_capacity = @import("warp_capacity.zig");
const review_sections = @import("review_sections.zig");
const A = io.A;
const eq = io.eq;

const diff_limit = 48 * 1024;
const context_limit = 24 * 1024;
const max_blob_size = 16 * 1024;
const batch_size = 32;
const nearby_test_limit = 8;
const nearby_test_bytes = 8 * 1024;
const nearby_test_seconds = 3;
const thread_context_limit = 12 * 1024;
const thread_excerpt_limit = 2 * 1024;
const max_thread_excerpts = 12;
pub const max_requests = core.max_supplement_requests;
const supplement_limit = 32 * 1024;
const scraper_context_limit = 10 * 1024;
const delta_limit = 12 * 1024;
const excerpt_blob_limit = 128 * 1024;
const excerpt_source_limit = 512 * 1024;
const lockfile_path = "pnpm-lock.yaml";
const lockfile_source_limit = 2 * 1024 * 1024;
const excerpt_line_limit = 120;
const whole_evidence_limit = 8 * 1024;
const max_anchor_matches = 6;
const directory_file_limit = 1024;
const directory_source_limit = 16 * 1024 * 1024;
const directory_match_limit = 4;
// ls-tree spends 54 bytes plus the path per entry, filtered entries included.
const directory_tree_limit = 512 * 1024;
const directory_seconds = 8;
const prefetch_file_limit = 50_000;
const prefetch_tree_limit = 16 * 1024 * 1024;
const prefetch_seconds = 60;
// Fetched head text. The default cache budget is 128 MiB, so a full prefetch
// stays well under it and does not force the next snapshot to evict the cache.
// Partial clones cannot see a blob's size before fetching it, so Talos fetches
// in chunks and stops once the measured total passes the limit. Chunks start
// small and double only while the average fetched size says the next one fits
// the remaining budget, so near the limit Talos fetches a few blobs at a time.
// The overshoot is one chunk of blobs larger than the average so far.
const prefetch_byte_limit = 64 * 1024 * 1024;
const prefetch_first_chunk = 32;
// Keeps a cold 5,000-file tree to about 22 fetches inside prefetch_seconds.
const prefetch_chunk_limit = 256;
// Time left for local reads after a cold-blob fetch fails or times out.
const directory_read_seconds = 2;
const exact_source_seconds = 30;
const registry_diff_limit = 16 * 1024;
const registry_pin_path = ".registryrc";
const agent_image_diff_limit = 16 * 1024;
const agent_image_inventory_limit = 24 * 1024;
const AgentEvidence = struct { promotion: bool = false, optional_start: ?usize = null };
const AgentPromotion = struct { tag: []const u8, commit: []const u8, previous: []const u8 };
const agent_image_diff_paths = [_][]const u8{ ".dockerignore", ".github/workflows/rust-docker.yml", "rust/Dockerfile", "rust/main", "rust/sealevel" };
const agent_image_diff_order =
    \\.github/workflows/rust-docker.yml
    \\.dockerignore
    \\rust/Dockerfile
    \\rust/main/config
    \\rust/main/app-contexts
    \\rust/main/agents/relayer
    \\rust/main/hyperlane-base
    \\rust/main/hyperlane-core
;

const EvidenceExcerpt = struct {
    requests: []const core.EvidenceRequest,
    start_offset: usize,
    end_offset: usize,
    complete: bool = true,
};

pub const Supplement = struct {
    evidence: []const u8 = "",
    limited: bool = false,
    coverage_reasons: []const []const u8 = &.{},
    excerpts: []const EvidenceExcerpt = &.{},
    omissions: []const u8 = "",
    omitted: core.EvidenceOmissions = .{},
    delivered: []const core.Delivered = &.{},
};

const diff_flags = [_][]const u8{
    "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--find-renames", "--unified=4",
};
const fetch_flags = [_][]const u8{
    "fetch", "--atomic", "--filter=blob:none", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance", "--no-recurse-submodules",
};

const SensitiveName = union(enum) {
    exact: []const u8,
    prefix: []const u8,
    suffix: []const u8,

    fn gitPathspec(comptime self: SensitiveName) []const u8 {
        const glob = switch (self) {
            .exact => |name| name,
            .prefix => |prefix| prefix ++ "*",
            .suffix => |suffix| "*" ++ suffix,
        };
        return ":(exclude,glob,icase)**/" ++ glob;
    }

    // Case-insensitive: case-insensitive filesystems treat `.ENV` and `.env` alike.
    fn matches(self: SensitiveName, name: []const u8) bool {
        return switch (self) {
            .exact => |exact| std.ascii.eqlIgnoreCase(name, exact),
            .prefix => |prefix| std.ascii.startsWithIgnoreCase(name, prefix),
            .suffix => |suffix| std.ascii.endsWithIgnoreCase(name, suffix),
        };
    }
};

const sensitive_names = [_]SensitiveName{
    .{ .prefix = ".env" },
    .{ .suffix = ".pem" },
    .{ .suffix = ".key" },
    .{ .suffix = ".p12" },
    .{ .suffix = ".pfx" },
    .{ .exact = ".npmrc" },
    .{ .exact = ".netrc" },
    .{ .exact = "id_rsa" },
    .{ .exact = "id_ed25519" },
};
pub const excluded_paths = specs: {
    var result: [sensitive_names.len][]const u8 = undefined;
    for (sensitive_names, &result) |rule, *pathspec| pathspec.* = rule.gitPathspec();
    break :specs result;
};

pub fn sensitive(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    for (sensitive_names) |rule| if (rule.matches(name)) return true;
    return false;
}

// Directory search skips these rather than fetching them.
pub const binary_suffixes = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf", ".zip", ".gz", ".tgz", ".wasm", ".woff", ".woff2", ".ttf", ".so", ".dylib" };

pub fn binaryName(path: []const u8) bool {
    for (binary_suffixes) |suffix| if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    return false;
}

pub fn sensitiveComponent(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (sensitive(part)) return true;
    return false;
}

fn templateAssignmentsUnchanged(before: []const u8, after: []const u8) bool {
    var old = std.mem.splitScalar(u8, before, '\n');
    var new = std.mem.splitScalar(u8, after, '\n');
    while (true) {
        const left = nextTemplateAssignment(&old) catch return false;
        const right = nextTemplateAssignment(&new) catch return false;
        if (left == null or right == null) return left == null and right == null;
        if (!eq(u8, left.?, right.?)) return false;
    }
}

fn nextTemplateAssignment(lines: *std.mem.SplitIterator(u8, .scalar)) error{InvalidTemplate}!?[]const u8 {
    while (lines.next()) |raw| {
        const line = io.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, '\r') != null or std.mem.endsWith(u8, line, "\\")) return error.InvalidTemplate;
        if (line[0] == '#') continue;

        const delimiter = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidTemplate;
        const name = io.trim(u8, line[0..delimiter], " \t");
        if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return error.InvalidTemplate;
        for (name[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidTemplate;
        }
        const value = io.trim(u8, line[delimiter + 1 ..], " \t");
        if (value.len != 0 and (value[0] == '"' or value[0] == '\'')) {
            const end = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return error.InvalidTemplate;
            if (std.mem.indexOfScalar(u8, value[1..end], '\\') != null) return error.InvalidTemplate;
            const suffix = io.trim(u8, value[end + 1 ..], " \t");
            if (suffix.len != 0 and suffix[0] != '#') return error.InvalidTemplate;
        } else {
            const end = std.mem.indexOfScalar(u8, value, '#') orelse value.len;
            if (std.mem.indexOfAny(u8, value[0..end], "\\\"'`") != null) return error.InvalidTemplate;
        }
        return raw;
    }
    return null;
}

fn shellQuote(a: A, value: []const u8) ![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, a, value, "'", "'\"'\"'");
    return io.fmt(a, "'{s}'", .{escaped});
}

const DiffPriority = enum { thread, risk, source, supporting };
const PrioritizedFile = struct { file: github.File, priority: DiffPriority };

fn priorityPaths(a: A, threads: []const core.Thread) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (threads) |thread| {
        if (thread.isResolved or thread.isOutdated) continue;
        for (paths.items) |path| {
            if (eq(u8, path, thread.path)) break;
        } else try paths.append(a, thread.path);
    }
    return paths.items;
}

fn prioritizeFiles(a: A, files: []const github.File, paths: []const []const u8) ![]const PrioritizedFile {
    var open_paths: std.StringHashMapUnmanaged(void) = .empty;
    defer open_paths.deinit(a);
    for (paths) |path| try open_paths.put(a, path, {});
    var ordered: std.ArrayList(PrioritizedFile) = .empty;
    for (files) |file| {
        if (!core.validPath(file.filename) or sensitive(file.filename)) continue;
        const priority: DiffPriority = if (open_paths.contains(file.filename))
            .thread
        else if (supportingFile(file.filename))
            .supporting
        else switch (routing.inspect(&[_]github.File{file}, false).floor.depth) {
            .multi, .focused => .risk,
            .regular, .light => .source,
        };
        try ordered.append(a, .{ .file = file, .priority = priority });
    }
    std.mem.sort(PrioritizedFile, ordered.items, {}, struct {
        fn lessThan(_: void, left: PrioritizedFile, right: PrioritizedFile) bool {
            if (left.priority != right.priority) return @backingInt(left.priority) < @backingInt(right.priority);
            return std.mem.lessThan(u8, left.file.filename, right.file.filename);
        }
    }.lessThan);
    return ordered.toOwnedSlice(a);
}

fn supportingFile(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    return std.ascii.endsWithIgnoreCase(name, ".md") or std.ascii.endsWithIgnoreCase(name, ".lock") or
        eq(u8, name, "pnpm-lock.yaml") or eq(u8, name, "package-lock.json");
}

pub const Git = struct {
    cmd: io.Command,
    bin: []const u8,
    gh: []const u8,
    object_cache: cache.Cache,
    github_calls: ?*u32 = null,
    diff_priority: ?[]const []const u8 = null,
    exact_deadline: ?std.Io.Timestamp = null,
    // Set while a snapshot or supplement is written, to record each head
    // file's source as it is written.
    delivered: ?*std.ArrayList(core.Delivered) = null,

    fn deliver(self: Git, path: []const u8, end: usize) !void {
        const list = self.delivered orelse return;
        try list.append(self.cmd.a, .{ .path = try self.cmd.a.dupe(u8, path), .end = end });
    }

    /// Drops evidence past `len`, with the source recorded there.
    fn truncate(self: Git, evidence: *std.ArrayList(u8), len: usize) void {
        evidence.shrinkRetainingCapacity(len);
        const list = self.delivered orelse return;
        var kept = list.items.len;
        while (kept != 0 and list.items[kept - 1].end > len) kept -= 1;
        list.shrinkRetainingCapacity(kept);
    }

    pub fn git(self: Git, path: []const u8, args: []const []const u8, input: []const u8) ![]const u8 {
        return self.gitWithin(path, args, input, 180);
    }

    /// An empty `gh` runs Git offline: no credential helper and no allowed protocol.
    pub fn gitWithin(self: Git, path: []const u8, args: []const []const u8, input: []const u8, seconds: u32) ![]const u8 {
        const a = self.cmd.a;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            self.bin,
            "--no-replace-objects",
            try io.fmt(a, "--git-dir={s}", .{path}),
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "credential.helper=",
        });
        if (self.gh.len != 0) {
            const helper = try io.fmt(a, "credential.helper=!{s} auth git-credential", .{try shellQuote(a, self.gh)});
            try argv.appendSlice(a, &.{ "-c", helper });
        }
        try argv.appendSlice(a, &.{ "-c", "protocol.allow=never" });
        if (self.gh.len != 0) try argv.appendSlice(a, &.{ "-c", "protocol.https.allow=always" });
        try argv.appendSlice(a, &.{ "-c", "gc.auto=0", "-c", "maintenance.auto=false" });
        try argv.appendSlice(a, args);
        const deadline = self.exact_deadline orelse return self.cmd.run(argv.items, input, seconds);
        const left = io.Timer.clock.now(io.system()).durationTo(deadline).toSeconds();
        if (left < 1) return error.ExactSourceTimeout;
        const timeout: u32 = @intCast(@min(seconds, left));
        return self.cmd.run(argv.items, input, timeout) catch |err| {
            if (err == error.SubprocessTimeout and left <= seconds) return error.ExactSourceTimeout;
            return err;
        };
    }

    fn prepare(self: Git, repo_dir: std.Io.Dir, path: []const u8) !void {
        if (try cache.openCache(repo_dir)) |existing| {
            var dir = existing;
            defer dir.close(io.system());
            try cache.touch(self.cmd.a, dir, io.timestamp());
            return;
        }
        _ = self.cmd.run(&.{ self.bin, "init", "--bare", "--template=", path }, "", 20) catch
            return error.GitCacheInitFailed;
        const remote = try io.fmt(self.cmd.a, "https://github.com/{s}.git", .{self.object_cache.repo.name});
        _ = try self.git(path, &.{ "config", "--local", "remote.origin.url", remote }, "");
        _ = try self.git(path, &.{ "config", "--local", "remote.origin.promisor", "true" }, "");
        _ = try self.git(path, &.{ "config", "--local", "remote.origin.partialclonefilter", "blob:none" }, "");
        var dir = (try cache.openCache(repo_dir)) orelse return error.GitCacheInitFailed;
        defer dir.close(io.system());
        try cache.touch(self.cmd.a, dir, io.timestamp());
    }

    pub fn snapshot(self: Git, pr: core.Pull, files: []const github.File, threads: []const core.Thread) !core.Snapshot {
        var repo_dir = (try self.object_cache.repoDir(true)) orelse return error.GitCacheInitFailed;
        defer repo_dir.close(io.system());
        const parent = try repo_dir.realPathFileAlloc(io.system(), ".", self.cmd.a);
        const path = try std.fs.path.join(self.cmd.a, &.{ parent, cache.directory });
        try self.object_cache.evict(repo_dir, io.timestamp());
        var delivered: std.ArrayList(core.Delivered) = .empty;
        var recording = self;
        recording.delivered = &delivered;
        var result = recording.readSnapshot(repo_dir, path, pr, files, threads) catch |err| {
            self.object_cache.evict(repo_dir, io.timestamp()) catch |cache_err|
                std.log.warn("Git cache eviction failed for {s} ({s})", .{ self.object_cache.repo.name, @errorName(cache_err) });
            return err;
        };
        try self.object_cache.evict(repo_dir, io.timestamp());
        result.delivered = delivered.items;
        return result;
    }

    fn readSnapshot(self: Git, repo_dir: std.Io.Dir, path: []const u8, pr: core.Pull, files: []const github.File, threads: []const core.Thread) !core.Snapshot {
        const a = self.cmd.a;
        try self.pin(repo_dir, path, pr);
        const merge_base = io.trim(u8, try self.git(path, &.{ "merge-base", pr.baseRefOid, pr.headRefOid }, ""), "\r\n");
        if (!core.validOid(merge_base)) return error.InvalidMergeBase;
        const source_tree = tree: {
            const tree_ref = try io.fmt(a, "{s}^{{tree}}", .{pr.headRefOid});
            const raw = self.git(path, &.{ "rev-parse", "--verify", tree_ref }, "") catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => break :tree null,
            };
            const oid = io.trim(u8, raw, "\r\n");
            break :tree if (core.validOid(oid)) oid else null;
        };

        const priorities = self.diff_priority orelse try priorityPaths(a, threads);
        const ordered = try prioritizeFiles(a, files, priorities);
        const patch = try self.orderedDiff(path, merge_base, pr.headRefOid, ordered);
        const prefix = patch[0..core.safePrefix(patch, diff_limit)];
        if (!std.unicode.utf8ValidateSlice(prefix)) return error.NonUtf8Diff;
        var evidence: std.ArrayList(u8) = .empty;
        var remaining: usize = context_limit;
        const missing_threads = try self.appendThreadExcerpts(path, pr.headRefOid, files, threads, prefix.len == patch.len, &evidence, &remaining);
        if (evidence.items.len != 0) try evidence.appendSlice(a, "\n\n");
        try evidence.appendSlice(a, "Merge-base diff:\n");
        const diff_start = evidence.items.len;
        try evidence.appendSlice(a, prefix);
        const diff_end = evidence.items.len;
        for (try review_sections.fileDiffs(a, patch)) |file| {
            if (file.end <= prefix.len) try self.deliver(file.path, diff_start + file.end);
        }
        var coverage: std.ArrayList([]const u8) = .empty;
        if (prefix.len != patch.len) try coverage.append(a, core.diff_byte_limit_reason);
        if (missing_threads != 0) try coverage.append(a, try io.fmt(a, "Current source excerpts were unavailable for {d} active review thread anchors.", .{missing_threads}));
        if (files.len >= 3000) try coverage.append(a, "GitHub reached its changed file limit.");
        var sensitive_count: usize = 0;
        var checked_examples: usize = 0;
        var patch_count: usize = 0;
        var invalid_path_count: usize = 0;
        var candidates: std.ArrayList([]const u8) = .empty;
        for (files) |file| {
            if (sensitive(file.filename)) {
                if (try self.checkExample(path, merge_base, pr.headRefOid, file)) {
                    checked_examples += 1;
                } else sensitive_count += 1;
            } else if (file.patch == null) {
                patch_count += 1;
            } else if (!core.validPath(file.filename)) {
                invalid_path_count += 1;
            }
        }
        for (ordered) |item| {
            if (item.file.patch != null) try candidates.append(a, item.file.filename);
        }
        if (sensitive_count != 0) try coverage.append(a, try io.fmt(a, "Sensitive changed paths omitted: {d}.", .{sensitive_count}));
        if (patch_count != 0) try coverage.append(a, try io.fmt(a, "Files without a GitHub patch: {d}.", .{patch_count}));
        if (invalid_path_count != 0) try coverage.append(a, try io.fmt(a, "Unsupported changed paths omitted: {d}.", .{invalid_path_count}));
        if (std.ascii.eqlIgnoreCase(self.object_cache.repo.name, github.registry_pin_source)) {
            var scraper_bytes: usize = @min(scraper_context_limit, remaining);
            const budget = scraper_bytes;
            for (scraperEvidenceRequests(files, patch)) |request| {
                _ = self.appendExcerpt(path, pr.headRefOid, request, &evidence, &scraper_bytes) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
            }
            remaining -= budget - scraper_bytes;
        }
        const logo_only = core.registryMain(self.object_cache.repo, pr) and coverage.items.len == 0 and
            registry_logo.candidate(files, patch) and try self.appendStaticRegistryLogos(path, merge_base, pr.headRefOid, files, &evidence, remaining);
        var offset: usize = 0;
        while (!logo_only and offset < candidates.items.len and remaining >= 1024) : (offset += batch_size) {
            const group = candidates.items[offset..@min(offset + batch_size, candidates.items.len)];
            const blobs = self.readBlobs(path, pr.headRefOid, group, remaining, 180) catch {
                // A lazy fetch can fail for one object. Keep available context
                // from other objects in that batch as in the individual path.
                for (group) |name| {
                    if (remaining < 1024) break;
                    const blob = self.readBlob(path, pr.headRefOid, name, remaining) catch continue;
                    try self.appendBlob(&evidence, name, blob, &remaining);
                }
                continue;
            };
            for (group, blobs[0..group.len]) |name, content| {
                if (remaining < 1024) break;
                if (content) |blob| try self.appendBlob(&evidence, name, blob, &remaining);
            }
        }
        var onchain_reads: []const onchain.Request = &.{};
        if (core.registryMain(self.object_cache.repo, pr)) {
            var route_bytes: usize = 6 * 1024;
            var route_files: usize = 0;
            for (candidates.items) |name| {
                const suffix = "-deploy.yaml";
                if (!std.mem.startsWith(u8, name, "deployments/warp_routes/") or !std.mem.endsWith(u8, name, suffix)) continue;
                if (route_files == 4 or route_bytes < 1024) break;
                route_files += 1;
                const config = try io.fmt(a, "{s}-config.yaml", .{name[0 .. name.len - suffix.len]});
                const oid = self.pinnedOid(path, pr.baseRefOid, config) catch continue;
                const blob = self.pinnedBlob(path, oid) catch continue;
                const excerpt = blob[0..core.safePrefix(blob, @min(blob.len, route_bytes -| (config.len + 64)))];
                if (excerpt.len == 0) continue;
                try evidence.print(a, "\nPinned base Warp route config {s}{s}:\n{s}\n", .{ config, if (excerpt.len == blob.len) "" else " (excerpt)", excerpt });
                route_bytes -= config.len + excerpt.len + 64;
            }
            onchain_reads = try self.warpCapacityRequests(path, pr, merge_base, files);
        }
        var image: AgentEvidence = .{};
        if (std.ascii.eqlIgnoreCase(self.object_cache.repo.name, github.registry_pin_source)) {
            try self.appendRegistryComparison(path, merge_base, pr.headRefOid, &evidence, &coverage);
            if (eq(u8, pr.baseRefName, "main")) {
                for (files) |file| {
                    if (!eq(u8, file.filename, agent_image.pin_path) or !eq(u8, file.status, "modified")) continue;
                    image = try self.appendAgentImages(path, pr, merge_base, files.len == 1, &evidence, &coverage);
                    if (scraperPinsTouched(patch)) try self.appendScraperImages(path, merge_base, pr.headRefOid, &evidence, &coverage);
                    break;
                }
            }
        }
        const tests_start = evidence.items.len;
        if (prefix.len == patch.len and !logo_only) {
            try self.appendNearbyTests(path, pr.headRefOid, ordered, files, &evidence, nearby_test_bytes);
        }
        return .{
            .merge_base = merge_base,
            .evidence = evidence.items,
            .limited = coverage.items.len != 0,
            .coverage_reasons = coverage.items,
            .registry_logo_only = logo_only,
            .relayer_promotion = image.promotion,
            .optional_evidence_start = image.optional_start,
            .nearby_test_start = if (evidence.items.len > tests_start) tests_start else null,
            .onchain_reads = onchain_reads,
            .diff = .{ .patch = patch, .start = diff_start, .end = diff_end },
            .missing_changed_files = sensitive_count + patch_count + invalid_path_count,
            .checked_env_examples = checked_examples,
            .base_sensitive = core.registryMain(self.object_cache.repo, pr) or image.optional_start != null,
            .source_tree = source_tree,
            .diff_priority = priorities,
            .thread_evidence = try a.dupe(u8, evidence.items[0 .. diff_start - "Merge-base diff:\n".len]),
        };
    }

    fn appendNearbyTests(self: Git, path: []const u8, head: []const u8, ordered: []const PrioritizedFile, files: []const github.File, evidence: *std.ArrayList(u8), limit: usize) !void {
        const a = self.cmd.a;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "ls-tree", "-z", "--full-tree", head, "--" });
        const lookup_start = args.items.len;
        for (ordered) |item| {
            const file = item.file;
            if (file.patch == null or eq(u8, file.status, "removed")) continue;
            const name = file.filename;
            if (std.mem.startsWith(u8, name, "tests/") or std.mem.indexOf(u8, name, "/tests/") != null) continue;
            const ext = std.fs.path.extension(name);
            if (!eq(u8, ext, ".ts") and !eq(u8, ext, ".tsx")) continue;
            const stem = name[0 .. name.len - ext.len];
            if (std.mem.endsWith(u8, stem, ".test") or std.mem.endsWith(u8, stem, ".spec") or std.mem.endsWith(u8, stem, "-test") or
                std.mem.endsWith(u8, stem, ".d")) continue;
            const test_path = try io.fmt(a, "{s}.test{s}", .{ stem, ext });
            if (!core.validPath(test_path) or sensitiveComponent(test_path)) continue;
            for (files) |changed| {
                if (eq(u8, changed.filename, test_path) or
                    (changed.previous_filename != null and eq(u8, changed.previous_filename.?, test_path))) break;
            } else {
                try args.append(a, try io.fmt(a, ":(literal){s}", .{test_path}));
                if (args.items.len == lookup_start + nearby_test_limit) break;
            }
        }
        const lookups = args.items[lookup_start..];
        if (lookups.len == 0) return;
        var tree = self.gitWithin(path, args.items, "", nearby_test_seconds) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        var present: std.StaticBitSet(nearby_test_limit) = .empty;
        while (tree.len != 0) {
            const nul = std.mem.indexOfScalar(u8, tree, 0) orelse return;
            const entry = tree[0 .. nul + 1];
            tree = tree[nul + 1 ..];
            const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse continue;
            const name = entry[tab + 1 .. nul];
            _ = excerptOid(entry, name) catch continue;
            for (lookups, 0..) |lookup, index| {
                if (!eq(u8, lookup[":(literal)".len..], name)) continue;
                present.set(index);
                break;
            }
        }
        if (present.count() == 0) return;
        var paths: [nearby_test_limit][]const u8 = undefined;
        const names = paths[0..present.count()];
        var positions = present.iterator(.{});
        for (names) |*name| name.* = lookups[positions.next().?][":(literal)".len..];
        var budget = limit;
        const blobs = self.readBlobs(path, head, names, budget, nearby_test_seconds) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        for (names, blobs[0..names.len]) |name, blob| {
            if (blob) |text| try self.appendBlob(evidence, name, text, &budget);
        }
    }

    fn checkExample(self: Git, cache_path: []const u8, base: []const u8, head: []const u8, file: github.File) !bool {
        const name = file.filename;
        if (!eq(u8, std.fs.path.basename(name), ".env.example") or !core.validPath(name) or
            !eq(u8, file.status, "modified") or file.previous_filename != null) return false;
        const pathspec = try io.fmt(self.cmd.a, ":(literal){s}", .{name});
        var source: [2][]const u8 = undefined;
        for ([_][]const u8{ base, head }, &source) |commit, *text| {
            const entry = self.gitWithin(cache_path, &.{ "ls-tree", "-z", "--full-tree", commit, "--", pathspec }, "", 20) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
            if (!std.mem.startsWith(u8, entry, "100644 blob ")) return false;
            const oid = excerptOid(entry, name) catch return false;
            text.* = self.pinnedText(cache_path, oid, whole_evidence_limit) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
        }
        return templateAssignmentsUnchanged(source[0], source[1]);
    }

    fn warpCapacityRequests(self: Git, path: []const u8, pr: core.Pull, merge_base: []const u8, files: []const github.File) ![]const onchain.Request {
        if (files.len == 0 or files.len > 2) return &.{};
        const suffix = "-deploy.yaml";
        var deployment: ?[]const u8 = null;
        for (files) |file| {
            if (file.previous_filename != null or !core.validPath(file.filename) or sensitive(file.filename)) return &.{};
            if (std.mem.startsWith(u8, file.filename, "deployments/warp_routes/") and std.mem.endsWith(u8, file.filename, suffix) and eq(u8, file.status, "modified")) {
                if (deployment != null) return &.{};
                deployment = file.filename;
            } else if (!(std.mem.startsWith(u8, file.filename, ".changeset/") and std.mem.endsWith(u8, file.filename, ".md") and eq(u8, file.status, "added"))) return &.{};
        }
        const name = deployment orelse return &.{};
        const raw = self.gitWithin(path, &.{ "diff", "--name-status", "--no-renames", "-z", merge_base, pr.headRefOid, "--" }, "", 5) catch return &.{};
        var entries = std.mem.tokenizeScalar(u8, raw, 0);
        var count: usize = 0;
        while (entries.next()) |status| {
            const changed = entries.next() orelse return &.{};
            for (files) |file| {
                const expected_status = if (eq(u8, file.status, "modified")) "M" else "A";
                if (eq(u8, file.filename, changed) and eq(u8, status, expected_status)) break;
            } else return &.{};
            count += 1;
        }
        if (count != files.len) return &.{};
        const config = try io.fmt(self.cmd.a, "{s}-config.yaml", .{name[0 .. name.len - suffix.len]});
        const route = self.pinnedOid(path, pr.baseRefOid, config) catch return &.{};
        if (!eq(u8, route, self.pinnedOid(path, pr.headRefOid, config) catch return &.{})) return &.{};
        const before = self.pinnedBlob(path, self.pinnedOid(path, merge_base, name) catch return &.{}) catch return &.{};
        const after = self.pinnedBlob(path, self.pinnedOid(path, pr.headRefOid, name) catch return &.{}) catch return &.{};
        return warp_capacity.requests(self.cmd.a, before, after, self.pinnedBlob(path, route) catch return &.{});
    }

    fn appendStaticRegistryLogos(self: Git, path: []const u8, base: []const u8, head: []const u8, files: []const github.File, evidence: *std.ArrayList(u8), remaining: usize) !bool {
        const a = self.cmd.a;
        var logos: std.ArrayList(u8) = .empty;
        defer logos.deinit(a);
        for (files) |file| {
            const new = try self.logoBlob(path, head, file.filename) orelse return false;
            if (registry_logo.isLogo(file.filename)) {
                const old = try self.logoBlob(path, base, file.filename) orelse return false;
                if (!registry_logo.staticSvg(old) or !registry_logo.staticSvg(new)) return false;
                try logos.print(a, "\n\nMerge-base file {s}:\n{s}", .{ file.filename, old });
            } else if (!registry_logo.patchChangeset(new)) return false;
            try logos.print(a, "\n\nHead file {s}:\n{s}", .{ file.filename, new });
            if (logos.items.len > remaining) return false;
        }
        try evidence.appendSlice(a, logos.items);
        for (files) |file| try self.deliver(file.filename, evidence.items.len);
        return true;
    }

    fn logoBlob(self: Git, path: []const u8, commit: []const u8, name: []const u8) !?[]const u8 {
        const oid = self.pinnedOid(path, commit, name) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        const blob = self.pinnedBlob(path, oid) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return if (blob.len <= 8 * 1024) blob else null;
    }

    fn registryPinBlob(self: Git, path: []const u8, commit: []const u8) !?[]const u8 {
        return self.pinnedOid(path, commit, registry_pin_path) catch |err| switch (err) {
            error.ExcerptMissing => null,
            else => return err,
        };
    }

    fn registryPins(self: Git, path: []const u8, merge_base: []const u8, head: []const u8) !?struct { before: []const u8, after: []const u8 } {
        const old_blob = try self.registryPinBlob(path, merge_base);
        const new_blob = try self.registryPinBlob(path, head);
        if (old_blob == null and new_blob == null) return null;
        const before_blob = old_blob orelse return error.RegistryPinMissing;
        const after_blob = new_blob orelse return error.RegistryPinMissing;
        if (eq(u8, before_blob, after_blob)) return null;
        const before = io.trim(u8, try self.pinnedBlob(path, before_blob), " \t\r\n");
        const after = io.trim(u8, try self.pinnedBlob(path, after_blob), " \t\r\n");
        if (!core.validOid(before) or !core.validOid(after)) return error.InvalidRegistryPins;
        return if (eq(u8, before, after)) null else .{ .before = before, .after = after };
    }

    fn appendRegistryComparison(self: Git, path: []const u8, merge_base: []const u8, head: []const u8, evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8)) !void {
        const a = self.cmd.a;
        const pins = (self.registryPins(path, merge_base, head) catch |err| {
            const reason = switch (err) {
                error.OutOfMemory => return err,
                error.RegistryPinMissing => ".registryrc is missing on one side of the pin change.",
                error.InvalidRegistryPins => "Registry pin comparison requires one full commit SHA in .registryrc on both sides of the change.",
                error.DisallowedTreeEntry => ".registryrc must be a regular tracked file.",
                else => "Could not read .registryrc at the pinned pull request commits.",
            };
            try coverage.append(a, reason);
            return;
        }) orelse return;
        const client: github.Client = .{ .cmd = self.cmd, .gh = self.gh, .repo = self.object_cache.repo.name, .calls = self.github_calls };
        const files = client.registryFiles(pins.before, pins.after) catch |err| {
            const reason = switch (err) {
                error.OutOfMemory, error.GitHubRateLimited => return err,
                error.RegistryPinNotFastForward => "The new registry revision does not descend from the previous pin.",
                error.RegistryCompareIncomplete => "GitHub omitted commits from the registry pin comparison.",
                error.RegistryCompareMismatch => "GitHub did not confirm the exact registry pins.",
                else => "The exact registry pin comparison was unavailable.",
            };
            try coverage.append(a, reason);
            return;
        };
        try evidence.print(a, "\n\nPinned {s} dependency diff, {s} to {s} ({d} paths returned):\n", .{ onchain.registry_repo, pins.before, pins.after, files.len });
        try appendRegistryFiles(a, evidence, coverage, files);
    }

    fn readAgentPinFile(self: Git, path: []const u8, commit: []const u8) ![]const u8 {
        return self.pinnedBlob(path, try self.pinnedOid(path, commit, agent_image.pin_path));
    }

    fn appendAgentImages(self: Git, path: []const u8, pr: core.Pull, base: []const u8, single_file: bool, evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8)) !AgentEvidence {
        const a = self.cmd.a;
        const before_file = self.readAgentPinFile(path, base) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{},
        };
        const after_file = self.readAgentPinFile(path, pr.headRefOid) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{},
        };
        const before = agent_image.pins(before_file) orelse return .{};
        const after = agent_image.pins(after_file) orelse return .{};
        const target = if (single_file) agent_image.promotionTag(before_file, after_file, before, after) else null;
        const promotion = if (target) |tag| try self.agentPromotion(path, pr, base, before, after, tag) else null;
        var tags: std.ArrayList([]const u8) = .empty;
        if (promotion) |rollout| {
            try tags.append(a, rollout.tag);
        } else for (before, after) |old, new| {
            if (eq(u8, old, new)) continue;
            for ([_][]const u8{ old, new }) |tag| {
                if (!agent_image.validTag(tag)) continue;
                for (tags.items) |prior| {
                    if (eq(u8, prior, tag)) break;
                } else try tags.append(a, tag);
            }
        }
        if (tags.items.len == 0) return .{};
        try evidence.appendSlice(a, "\n\nHyperlane Rust agent image evidence. GHCR observations describe the tags at review time. Successful main workflow logs corroborate the published manifest digests. Image layers were not opened.\n");
        try self.appendAgentSelectors(path, pr.headRefOid, before, after, evidence, coverage);
        if (tags.items.len > agent_image.max_tags) {
            try coverage.append(a, "Relayer image tags exceeded the verification budget.");
            return .{};
        }
        var timer = try io.Timer.start();
        const client: github.Client = .{ .cmd = self.cmd, .gh = self.gh, .repo = self.object_cache.repo.name, .calls = self.github_calls };
        var network_env = std.process.Environ.Map.init(a);
        defer network_env.deinit();
        var command = self.cmd;
        command.env = &network_env;
        const curl = io.executable(a, self.cmd.env.get("PATH") orelse "/usr/bin:/bin", "curl") catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => "",
        };
        const registry: agent_image.Client = .{ .cmd = command, .curl = curl, .timer = &timer, .limit = 30 };
        const bearer: ?[]const u8 = if (curl.len == 0) null else registry.token() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        var commits: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer commits.deinit(a);
        for (tags.items) |tag| {
            const commit = if (promotion) |rollout| rollout.commit else self.resolveAgentCommit(path, tag) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try coverage.append(a, try io.fmt(a, "Could not resolve an exact source commit for agent image {s}.", .{tag}));
                    continue;
                },
            };
            try commits.put(a, tag, commit);
            const verified = if (bearer) |token| check: {
                const digest = registry.digest(token, tag) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => break :check false,
                };
                const run = client.agentImageBuild(.agent, commit, tag, digest, &timer, registry.limit) catch |err| switch (err) {
                    error.OutOfMemory, error.GitHubRateLimited => return err,
                    else => break :check false,
                };
                try evidence.print(a, "ghcr.io/" ++ agent_image.registry_image ++ ":{s}@{s} was pushed by main workflow run {d} at source {s}.\n", .{ tag, digest, run, commit });
                break :check true;
            } else false;
            if (!verified) try coverage.append(a, try io.fmt(a, "Could not verify the published digest against a main build log for agent image {s}.", .{tag}));
        }
        if (promotion) |rollout| {
            if (coverage.items.len != 0) return .{};
            try evidence.print(a, "The PR merge base {s} already includes the promoted image source {s}. The changed slots previously used ancestor builds.\n", .{ base, rollout.commit });
            return .{ .promotion = true, .optional_start = try self.appendPromotionConfig(path, rollout.previous, rollout.commit, evidence) };
        }
        return .{ .optional_start = try self.appendAgentDiff(path, before, after, commits, evidence, coverage) };
    }

    fn appendScraperImages(self: Git, path: []const u8, base: []const u8, head: []const u8, evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8)) !void {
        const before = agent_image.scraperPins(self.readAgentPinFile(path, base) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        }) orelse return;
        const after = agent_image.scraperPins(self.readAgentPinFile(path, head) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        }) orelse return;
        var any_changed = false;
        for (before, after) |old, new| if (!eq(u8, old, new)) {
            any_changed = true;
            break;
        };
        if (!any_changed) return;
        const a = self.cmd.a;
        try evidence.appendSlice(a, "\nPinned scraper and scraper-proxy rollout evidence:\n");
        var excerpt_bytes: usize = 6 * 1024;
        const deployment_sources = [_]core.EvidenceRequest{
            .{ .path = "typescript/infra/config/environments/mainnet3/agent.ts", .start_line = null, .end_line = null, .line_contains = "tag: mainnetDockerTags.scraper," },
            .{ .path = "typescript/infra/config/environments/testnet4/agent.ts", .start_line = null, .end_line = null, .line_contains = "tag: testnetDockerTags.scraper," },
            .{ .path = "rust/main/helm/hyperlane-agent/templates/scraper-deployment.yaml", .start_line = 1, .end_line = 90 },
            .{ .path = "rust/main/helm/hyperlane-agent/templates/scraper-proxy-deployment.yaml", .start_line = 1, .end_line = 90 },
        };
        for (deployment_sources) |request| {
            _ = self.appendExcerpt(path, head, request, evidence, &excerpt_bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
        }
        var timer = try io.Timer.start();
        var network_env = std.process.Environ.Map.init(a);
        defer network_env.deinit();
        var command = self.cmd;
        command.env = &network_env;
        const curl = io.executable(a, self.cmd.env.get("PATH") orelse "/usr/bin:/bin", "curl") catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => "",
        };
        const client: github.Client = .{ .cmd = self.cmd, .gh = self.gh, .repo = self.object_cache.repo.name, .calls = self.github_calls };
        for ([_]agent_image.Image{ .agent, .node_services }, 0..) |image, role| {
            var tags: std.ArrayList([]const u8) = .empty;
            for (0..agent_image.environments.len) |env| {
                const index = env * agent_image.scraper_roles.len + role;
                if (eq(u8, before[index], after[index])) continue;
                for ([_][]const u8{ before[index], after[index] }) |tag| {
                    for (tags.items) |known| {
                        if (eq(u8, tag, known)) break;
                    } else try tags.append(a, tag);
                }
            }
            if (tags.items.len == 0) continue;
            const registry: agent_image.Client = .{ .cmd = command, .curl = curl, .timer = &timer, .limit = 45, .image = image };
            const token = if (curl.len == 0) null else registry.token() catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            for (tags.items) |tag| {
                const verified = check: {
                    if (!agent_image.validTag(tag)) break :check false;
                    const bearer = token orelse break :check false;
                    const commit = self.resolveAgentCommit(path, tag) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => break :check false,
                    };
                    const digest = registry.digest(bearer, tag) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => break :check false,
                    };
                    const run = client.agentImageBuild(image, commit, tag, digest, &timer, registry.limit) catch |err| switch (err) {
                        error.OutOfMemory, error.GitHubRateLimited => return err,
                        else => {
                            try evidence.print(a, "Observed ghcr.io/{s}:{s}@{s}. The tag names source {s}. Talos could not corroborate the digest from the main build.\n", .{ image.repository(), tag, digest, commit });
                            break :check false;
                        },
                    };
                    try evidence.print(a, "Verified ghcr.io/{s}:{s}@{s} against main workflow run {d} at source {s}.\n", .{ image.repository(), tag, digest, run, commit });
                    break :check true;
                };
                if (!verified) try coverage.append(a, try io.fmt(a, "Could not verify the published digest against a main build for {s}:{s}.", .{ image.repository(), tag }));
            }
        }
    }

    fn agentPromotion(self: Git, path: []const u8, pr: core.Pull, base: []const u8, before: agent_image.Pins, after: agent_image.Pins, tag: []const u8) !?AgentPromotion {
        const change = self.gitWithin(path, &.{ "diff", "--raw", "--no-renames", "-z", base, pr.headRefOid, "--" }, "", 5) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (!agent_image.onlyPinFile(change)) return null;
        const promoted = self.resolveAgentCommit(path, tag) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (!try self.imageAncestor(path, promoted, base)) return null;
        if (!eq(u8, base, pr.baseRefOid)) {
            _ = self.gitWithin(path, &.{
                "diff",                                                   "--quiet",                                                base, pr.baseRefOid, "--", agent_image.pin_path,
                "typescript/infra/config/environments/mainnet3/agent.ts", "typescript/infra/config/environments/testnet4/agent.ts",
            }, "", 5) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
        }
        var previous: ?[]const u8 = null;
        for (before, after, 0..) |old, new, i| {
            if (eq(u8, old, new)) continue;
            for (before[0..i], after[0..i]) |earlier_old, earlier_new| {
                if (!eq(u8, earlier_old, earlier_new) and eq(u8, earlier_old, old)) break;
            } else {
                const commit = self.resolveAgentCommit(path, old) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return null,
                };
                if (!try self.imageAncestor(path, commit, promoted)) return null;
                if (previous == null) previous = commit;
            }
        }
        return .{ .tag = tag, .commit = promoted, .previous = previous orelse return null };
    }

    fn imageAncestor(self: Git, path: []const u8, before: []const u8, after: []const u8) !bool {
        _ = self.gitWithin(path, &.{ "merge-base", "--is-ancestor", before, after }, "", 5) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        return true;
    }

    fn appendPromotionConfig(self: Git, path: []const u8, before: []const u8, after: []const u8, evidence: *std.ArrayList(u8)) !?usize {
        const args = diff_flags ++ [_][]const u8{ before, after, "--", "rust/main/config" } ++ excluded_paths;
        const patch = self.gitWithin(path, &args, "", 5) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (patch.len == 0) return null;
        const prefix = patch[0..core.safePrefix(patch, 8 * 1024)];
        if (!std.unicode.utf8ValidateSlice(prefix)) return null;
        const start = evidence.items.len;
        try evidence.print(self.cmd.a, "\nBundled chain configuration diff from the first changed slot's previous image source{s}:\n{s}\n", .{
            if (prefix.len < patch.len) " (excerpt)" else "", prefix,
        });
        return start;
    }

    fn resolveAgentCommit(self: Git, path: []const u8, tag: []const u8) ![]const u8 {
        const rev = try io.fmt(self.cmd.a, "{s}^{{commit}}", .{tag[0..7]});
        const result = io.trim(u8, try self.gitWithin(path, &.{ "rev-parse", "--verify", "--end-of-options", rev }, "", 5), "\r\n");
        if (!core.validOid(result) or !std.mem.startsWith(u8, result, tag[0..7])) return error.InvalidAgentImageCommit;
        return result;
    }

    fn appendAgentSelectors(self: Git, path: []const u8, head: []const u8, before: agent_image.Pins, after: agent_image.Pins, evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8)) !void {
        const a = self.cmd.a;
        for (agent_image.environments, agent_image.exports, 0..) |environment, export_name, i| {
            const offset = i * agent_image.roles.len;
            const changed = for (before[offset..][0..agent_image.roles.len], after[offset..][0..agent_image.roles.len]) |old, new| {
                if (!eq(u8, old, new)) break true;
            } else false;
            if (!changed) continue;
            const filename = try io.fmt(a, "typescript/infra/config/environments/{s}/agent.ts", .{environment});
            var seen: [agent_image.roles.len]bool = @splat(false);
            const blob = selection: {
                const oid = self.pinnedOid(path, head, filename) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => break :selection "",
                };
                break :selection self.pinnedBlob(path, oid) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => "",
                };
            };
            var lines = std.mem.splitScalar(u8, blob, '\n');
            var preceding: []const u8 = "";
            var number: usize = 0;
            var fields: [agent_image.roles.len][]const u8 = undefined;
            for (agent_image.roles, &fields) |role, *field| field.* = try io.fmt(a, "tag: {s}.{s},", .{ export_name, role });
            while (lines.next()) |line| {
                number += 1;
                defer preceding = line;
                if (!eq(u8, io.trim(u8, preceding, " \t\r"), "repo: DockerImageRepos.AGENT,")) continue;
                for (fields, 0..) |field, j| {
                    if (seen[j] or eq(u8, before[offset + j], after[offset + j]) or !eq(u8, io.trim(u8, line, " \t\r"), field)) continue;
                    seen[j] = true;
                    try evidence.print(a, "Pinned deployment selector {s}:{d}-{d}:\n{s}\n{s}\n", .{ filename, number - 1, number, preceding, line });
                }
            }
            for (agent_image.roles, 0..) |role, j| {
                if (!seen[j] and !eq(u8, before[offset + j], after[offset + j]))
                    try coverage.append(a, try io.fmt(a, "The {s} deployment selector for {s} was unavailable.", .{ environment, role }));
            }
        }
    }

    fn appendAgentDiff(self: Git, path: []const u8, before: agent_image.Pins, after: agent_image.Pins, commits: std.StringHashMapUnmanaged([]const u8), evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8)) !?usize {
        const a = self.cmd.a;
        const Pair = struct { old: []const u8, new: []const u8, base: []const u8, head: []const u8 };
        var pairs: std.ArrayList(Pair) = .empty;
        var missing_pair = false;
        for (before, after) |old, new| {
            if (eq(u8, old, new)) continue;
            const base = commits.get(old);
            const head = commits.get(new);
            if (base == null or head == null) {
                missing_pair = true;
                continue;
            }
            for (pairs.items) |pair| {
                if (eq(u8, old, pair.old) and eq(u8, new, pair.new)) break;
            } else try pairs.append(a, .{ .old = old, .new = new, .base = base.?, .head = head.? });
        }
        if (missing_pair) try coverage.append(a, "Some relayer image changes lacked comparable pinned build source.");
        if (pairs.items.len == 0) return null;

        var timer = try io.Timer.start();
        var inventory_left: usize = agent_image_inventory_limit;
        for (pairs.items) |pair| {
            const seconds = agent_image.remainingSeconds(&timer, 20) catch {
                try coverage.append(a, "Could not enumerate changed relayer build inputs within the time limit.");
                return null;
            };
            const args = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=none", "--numstat", "-z", pair.base, pair.head, "--" } ++ agent_image_diff_paths;
            const inventory = self.gitWithin(path, &args, "", seconds) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try coverage.append(a, try io.fmt(a, "Could not enumerate changed build inputs from {s} to {s}.", .{ pair.old, pair.new }));
                    continue;
                },
            };
            try evidence.print(a, "\nChanged agent build inputs {s} to {s} ({s} to {s}), in additions/deletions/path format:\n", .{ pair.old, pair.new, pair.base, pair.head });
            if (!try appendAgentInventory(a, evidence, inventory, &inventory_left))
                try coverage.append(a, try io.fmt(a, "The changed build input inventory from {s} to {s} could not include every path.", .{ pair.old, pair.new }));
        }

        const excerpt_start = evidence.items.len;
        const order_file = "agent-build-order";
        try io.write(self.cmd.dir, order_file, agent_image_diff_order);
        defer self.cmd.dir.deleteFile(io.system(), order_file) catch {};
        const order = try io.fmt(a, "-O{s}/{s}", .{ self.cmd.cwd, order_file });
        const patch_limit = agent_image_diff_limit / pairs.items.len;
        for (pairs.items) |pair| {
            const args = diff_flags ++ [_][]const u8{ order, pair.base, pair.head, "--" } ++ agent_image_diff_paths ++ excluded_paths;
            const seconds = agent_image.remainingSeconds(&timer, 20) catch break;
            const patch = self.gitWithin(path, &args, "", seconds) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            const prefix = patch[0..core.safePrefix(patch, patch_limit)];
            if (!std.unicode.utf8ValidateSlice(prefix)) continue;
            const clipped = prefix.len != patch.len;
            const excerpt = if (clipped) prefix[0..(std.mem.lastIndexOfScalar(u8, prefix, '\n') orelse 0)] else prefix;
            try evidence.print(a, "\nPinned agent build-source diff {s} to {s}{s}:\n{s}\n", .{
                pair.old, pair.new, if (clipped) " (excerpt)" else "", excerpt,
            });
        }
        return if (excerpt_start < evidence.items.len) excerpt_start else null;
    }

    fn pin(self: Git, repo_dir: std.Io.Dir, path: []const u8, pr: core.Pull) !void {
        const a = self.cmd.a;
        if (!core.validOid(pr.headRefOid) or !core.validOid(pr.baseRefOid)) return error.InvalidCommit;
        try self.prepare(repo_dir, path);
        if (try self.cachedPinsMatch(path, pr)) return;
        const head_ref = "refs/talos/head";
        const base_ref = "refs/talos/base";
        const args = fetch_flags ++ [_][]const u8{
            "origin", try io.fmt(a, "+refs/pull/{d}/head:{s}", .{ pr.number, head_ref }), try io.fmt(a, "+{s}:{s}", .{ pr.baseRefOid, base_ref }),
        };
        _ = self.git(path, &args, "") catch return error.GitFetchFailed;
        if (!try self.cachedPinsMatch(path, pr)) return error.TargetChanged;
    }

    fn cachedPinsMatch(self: Git, path: []const u8, pr: core.Pull) !bool {
        const raw = self.git(path, &.{ "rev-parse", "refs/talos/head", "refs/talos/base" }, "") catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        const pins = io.trim(u8, raw, "\r\n");
        const a = self.cmd.a;
        const expected = try io.fmt(a, "{s}\n{s}", .{ pr.headRefOid, pr.baseRefOid });
        return eq(u8, pins, expected);
    }

    fn diff(self: Git, cache_path: []const u8, base: []const u8, head: []const u8) ![]const u8 {
        const args = diff_flags ++ [_][]const u8{ base, head, "--" } ++ excluded_paths;
        return self.git(cache_path, &args, "") catch return error.GitDiffFailed;
    }

    fn orderedDiff(self: Git, cache_path: []const u8, base: []const u8, head: []const u8, files: []const PrioritizedFile) ![]const u8 {
        if (files.len == 0) return self.diff(cache_path, base, head);
        const a = self.cmd.a;
        const order_file = "diff-order";
        var patterns: std.ArrayList(u8) = .empty;
        for (files) |item| {
            for (item.file.filename, 0..) |byte, i| {
                // Git treats order-file lines as glob patterns and leading # as a comment.
                if (byte == '*' or byte == '?' or byte == '[' or (byte == '#' and i == 0)) try patterns.append(a, '\\');
                try patterns.append(a, byte);
            }
            try patterns.append(a, '\n');
        }
        try io.write(self.cmd.dir, order_file, patterns.items);
        defer self.cmd.dir.deleteFile(io.system(), order_file) catch {};
        const option = try io.fmt(a, "-O{s}/{s}", .{ self.cmd.cwd, order_file });
        const args = diff_flags ++ [_][]const u8{ option, base, head, "--" } ++ excluded_paths;
        return self.git(cache_path, &args, "") catch return error.GitDiffFailed;
    }

    fn appendThreadExcerpts(self: Git, cache_path: []const u8, head: []const u8, files: []const github.File, threads: []const core.Thread, diff_complete: bool, evidence: *std.ArrayList(u8), remaining: *usize) !usize {
        var seen: [max_thread_excerpts]struct { path: []const u8, line: ?u32, text: ?[]const u8 = null } = undefined;
        var attempted: usize = 0;
        var missing: usize = 0;
        var thread_remaining: usize = @min(thread_context_limit, remaining.*);
        for (threads) |thread| {
            if (thread.isResolved or thread.isOutdated or thread.diffSide != .RIGHT) continue;
            const line = thread.line orelse continue;
            var cached: ?[]const u8 = null;
            const duplicate = for (seen[0..attempted]) |target| {
                if (!eq(u8, target.path, thread.path)) continue;
                if (target.line == line) break true;
                cached = cached orelse target.text;
            } else false;
            if (duplicate) continue;
            if (line != 0 and attempted < seen.len and thread_remaining > thread.path.len + 160 and
                core.validPath(thread.path) and !sensitive(thread.path))
            {
                const attempt = &seen[attempted];
                attempt.* = .{ .path = thread.path, .line = line };
                attempted += 1;
                const budget: usize = @min(thread_remaining, thread_excerpt_limit);
                var left: usize = budget;
                const request: core.EvidenceRequest = .{ .path = thread.path, .start_line = @max(1, line -| 8), .end_line = line +| 8 };
                const complete = render: {
                    // Share validated text at the pinned head. Each anchor still gets its own window and byte budget.
                    const blob = cached orelse self.pinnedFileText(cache_path, head, thread.path, excerpt_source_limit) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => break :render false,
                    };
                    attempt.text = blob;
                    break :render self.appendTextExcerpt(request, blob, line, evidence, &left) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => false,
                    };
                };
                thread_remaining -= budget - left;
                remaining.* -= budget - left;
                if (complete) continue;
            }
            if ((!diff_complete or !anchor(files, thread.path, line)) and
                !(!diff_complete and core.Discussion.automatedThread(thread))) missing += 1;
        }
        // Outdated and file-level comments have no current line to anchor.
        // Keep their current file available when it fits the thread budget.
        for (threads) |thread| {
            if (attempted == seen.len or thread_remaining <= 160) break;
            if (thread.isResolved or (!thread.isOutdated and thread.line != null) or core.Discussion.automatedThread(thread)) continue;
            var cached: ?[]const u8 = null;
            const duplicate = for (seen[0..attempted]) |target| {
                if (!eq(u8, target.path, thread.path)) continue;
                if (target.line == null) break true;
                cached = cached orelse target.text;
            } else false;
            if (duplicate) continue;
            seen[attempted] = .{ .path = thread.path, .line = null };
            attempted += 1;
            const budget = @min(thread_remaining, thread_excerpt_limit);
            var left: usize = budget;
            if (try self.appendSmallEvidence(cache_path, head, thread.path, if (cached) |blob| blob else null, evidence, &left)) {
                thread_remaining -= budget - left;
                remaining.* -= budget - left;
            }
        }
        return missing;
    }

    pub fn warpCheckRoutes(self: Git, base: []const u8, head: []const u8) ![]const []const u8 {
        var repo_dir = (try self.object_cache.repoDir(false)) orelse return &.{};
        defer repo_dir.close(io.system());
        const parent = try repo_dir.realPathFileAlloc(io.system(), ".", self.cmd.a);
        const path = try std.fs.path.join(self.cmd.a, &.{ parent, cache.directory });
        const raw = try self.gitWithin(path, &.{ "diff", "--name-status", "--no-renames", "-z", base, head, "--" }, "", 5);
        var entries = std.mem.tokenizeScalar(u8, raw, 0);
        var routes: [warp_check.max_routes][]const u8 = undefined;
        var count: usize = 0;
        while (entries.next()) |status| {
            const changed = entries.next() orelse return &.{};
            if (eq(u8, status, "A") and std.mem.startsWith(u8, changed, ".changeset/") and std.mem.endsWith(u8, changed, ".md")) continue;
            if (!eq(u8, status, "A") and !eq(u8, status, "M")) return &.{};
            const route = warp_check.changedRoute(changed) orelse return &.{};
            for (routes[0..count]) |known| {
                if (eq(u8, known, route)) break;
            } else {
                if (count == routes.len) return &.{};
                routes[count] = route;
                count += 1;
            }
        }
        return self.cmd.a.dupe([]const u8, routes[0..count]);
    }

    /// The bare object cache, when it exists.
    pub fn cachePath(self: Git) !?[]const u8 {
        var repo_dir = (try self.object_cache.repoDir(false)) orelse return null;
        defer repo_dir.close(io.system());
        var dir = (try cache.openCache(repo_dir)) orelse return null;
        dir.close(io.system());
        const parent = try repo_dir.realPathFileAlloc(io.system(), ".", self.cmd.a);
        return try std.fs.path.join(self.cmd.a, &.{ parent, cache.directory });
    }

    /// Fetches the head tree's missing text blobs in one bounded request, so
    /// an offline reader sees the whole tree. False when any stay missing.
    pub fn prefetchHead(self: Git, cache_path: []const u8, head: []const u8) !bool {
        return self.prefetchLimited(cache_path, head, prefetch_byte_limit);
    }

    pub fn prefetchLimited(self: Git, cache_path: []const u8, head: []const u8, byte_limit: u64) !bool {
        const a = self.cmd.a;
        var env = try self.cmd.env.clone(a);
        defer env.deinit();
        try env.put("GIT_NO_LAZY_FETCH", "1");
        try env.put("GIT_ALLOW_PROTOCOL", "");
        var local = self;
        local.cmd.env = &env;
        const listing = try local.headListing(cache_path, head);
        if (listing.incomplete) return false;
        if (listing.files.len == 0) return true;
        var input: std.ArrayList(u8) = .empty;
        for (listing.files) |file| try input.print(a, "{s}\n", .{file.oid});
        local.cmd.output_limit = @min(self.cmd.output_limit, listing.files.len * 96);
        var info = try local.gitWithin(cache_path, &.{ "cat-file", "--batch-check", "--buffer" }, input.items, 30);
        var missing: std.ArrayList(DirectoryFile) = .empty;
        for (listing.files) |file| {
            if (missingObject(try takeLine(&info), file.oid)) try missing.append(a, file);
        }
        const timer = try io.Timer.start();
        var fetched: u64 = 0;
        var index: usize = 0;
        var chunk_len: u64 = prefetch_first_chunk;
        while (index < missing.items.len) {
            const chunk = missing.items[index..@min(index + chunk_len, missing.items.len)];
            index += chunk.len;
            const elapsed: u32 = @intCast(@min(timer.read() / std.time.ns_per_s, prefetch_seconds));
            var wants: std.ArrayList(u8) = .empty;
            var cold: std.ArrayList(u8) = .empty;
            for (chunk) |file| {
                try wants.print(a, "{s}\n", .{file.oid});
                try cold.print(a, "{s} missing\n", .{file.oid});
            }
            if (!try self.fetchMissing(cache_path, chunk, cold.items, prefetch_seconds - elapsed)) return false;
            var sizes = try local.gitWithin(cache_path, &.{ "cat-file", "--batch-check", "--buffer" }, wants.items, 30);
            for (chunk) |file| {
                const line = try takeLine(&sizes);
                if (missingObject(line, file.oid)) return false;
                const size = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.InvalidGitBatch;
                fetched +|= std.fmt.parseUnsigned(u64, line[size + 1 ..], 10) catch return error.InvalidGitBatch;
            }
            if (fetched > byte_limit) return false;
            const average = @max(fetched / index, 1);
            chunk_len = @max(@min(chunk_len * 2, prefetch_chunk_limit, (byte_limit - fetched) / average), 1);
        }
        return true;
    }

    /// Paths of the readable text files at a pinned head, listed without
    /// fetching. Null when the listing is incomplete.
    pub fn headFiles(self: Git, cache_path: []const u8, head: []const u8) !?[]const []const u8 {
        if (!core.validOid(head)) return error.InvalidCommit;
        const a = self.cmd.a;
        var env = try self.cmd.env.clone(a);
        defer env.deinit();
        try env.put("GIT_NO_LAZY_FETCH", "1");
        try env.put("GIT_ALLOW_PROTOCOL", "");
        var local = self;
        local.cmd.env = &env;
        const listing = try local.headListing(cache_path, head);
        if (listing.incomplete) return null;
        const paths = try a.alloc([]const u8, listing.files.len);
        for (paths, listing.files) |*path, file| path.* = file.path;
        return paths;
    }

    // The caller's environment must forbid lazy fetches.
    fn headListing(self: Git, cache_path: []const u8, head: []const u8) !DirectoryContents {
        var bounded = self;
        bounded.cmd.output_limit = @min(self.cmd.output_limit, prefetch_tree_limit);
        const tree = try bounded.gitWithin(cache_path, &.{ "ls-tree", "-rz", "--full-tree", head }, "", 30);
        return directoryFiles(self.cmd.a, tree, "", prefetch_file_limit);
    }

    pub fn supplement(self: Git, pr: core.Pull, previous_head: ?[]const u8, requests: []const core.EvidenceRequest) !Supplement {
        const a = self.cmd.a;
        const previous = if (previous_head) |oid| if (eq(u8, oid, pr.headRefOid)) null else oid else null;
        if (previous == null and requests.len == 0) return .{};
        if (!core.validOid(pr.headRefOid) or !core.validOid(pr.baseRefOid)) return error.InvalidCommit;
        var repo_dir = (try self.object_cache.repoDir(true)) orelse return error.GitCacheInitFailed;
        defer repo_dir.close(io.system());
        const parent = try repo_dir.realPathFileAlloc(io.system(), ".", a);
        const cache_path = try std.fs.path.join(a, &.{ parent, cache.directory });
        try self.object_cache.evict(repo_dir, io.timestamp());
        errdefer self.object_cache.evict(repo_dir, io.timestamp()) catch |err|
            std.log.warn("Git cache eviction failed for {s} ({s})", .{ self.object_cache.repo.name, @errorName(err) });
        // Only the existing exact-file and previous-head paths can refresh pins.
        const needs_pins = previous != null or for (requests[0..@min(requests.len, max_requests)]) |request| {
            if (core.validPath(request.path)) break true;
        } else false;
        if (needs_pins and !try self.cachedPinsMatch(cache_path, pr)) try self.pin(repo_dir, cache_path, pr);
        var delivered: std.ArrayList(core.Delivered) = .empty;
        var recording = self;
        recording.delivered = &delivered;
        var result = try recording.readSupplement(cache_path, pr.headRefOid, previous, exact_source_seconds, requests);
        try self.object_cache.evict(repo_dir, io.timestamp());
        result.delivered = delivered.items;
        return result;
    }

    pub fn onchainReads(self: Git, pr: core.Pull, requests: []const onchain.Request, search_path: []const u8) ![]const onchain.Observation {
        if (!std.ascii.eqlIgnoreCase(self.object_cache.repo.name, onchain.registry_repo) or !eq(u8, pr.baseRefName, "main") or
            requests.len > onchain.max_reads) return error.InvalidOnchainRequest;
        const a = self.cmd.a;
        const results = try a.alloc(onchain.Observation, requests.len);
        for (results, requests) |*result, request| {
            if (!request.valid()) return error.InvalidOnchainRequest;
            result.* = .{ .request = request };
        }
        const curl = io.executable(a, search_path, "curl") catch return results;
        var repo_dir = (try self.object_cache.repoDir(true)) orelse return error.GitCacheInitFailed;
        defer repo_dir.close(io.system());
        const cache_path = try std.fs.path.join(a, &.{ try repo_dir.realPathFileAlloc(io.system(), ".", a), cache.directory });
        defer self.object_cache.evict(repo_dir, io.timestamp()) catch |err|
            std.log.warn("Git cache eviction failed for {s} ({s})", .{ self.object_cache.repo.name, @errorName(err) });
        if (!try self.cachedPinsMatch(cache_path, pr)) try self.pin(repo_dir, cache_path, pr);

        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var command = self.cmd;
        command.env = &env;
        var timer = try io.Timer.start();
        const client: onchain.Client = .{ .cmd = command, .curl = curl, .timer = &timer };
        var pins = std.StringHashMap(?onchain.Pin).init(a);
        defer pins.deinit();
        for (results) |*result| {
            const chain = result.request.chain;
            const entry = try pins.getOrPut(chain);
            if (!entry.found_existing) entry.value_ptr.* = pinned: {
                const file = try io.fmt(a, "chains/{s}/metadata.yaml", .{chain});
                const oid = self.pinnedOid(cache_path, pr.baseRefOid, file) catch break :pinned null;
                const metadata = self.pinnedBlob(cache_path, oid) catch break :pinned null;
                break :pinned client.pin(metadata) catch null;
            };
            const read_pin = entry.value_ptr.* orelse continue;
            result.block = read_pin.height;
            const reading = client.read(result.request, read_pin) catch continue;
            result.value = reading.value;
            result.resolved_address = reading.resolved_address;
        }
        return results;
    }

    fn previousDiff(self: Git, cache_path: []const u8, previous: []const u8, head: []const u8) ![]const u8 {
        try self.fetchPrevious(cache_path, previous);
        return self.diff(cache_path, previous, head);
    }

    fn fetchPrevious(self: Git, cache_path: []const u8, previous: []const u8) !void {
        if (!core.validOid(previous)) return error.InvalidCommit;
        const commit = try io.fmt(self.cmd.a, "{s}^{{commit}}", .{previous});
        if (self.git(cache_path, &.{ "cat-file", "-e", commit }, "")) |_| return else |_| {}
        const target = try io.fmt(self.cmd.a, "+{s}:refs/talos/previous", .{previous});
        const args = fetch_flags ++ [_][]const u8{ "origin", target };
        _ = try self.git(cache_path, &args, "");
    }

    // Hunk headers since the previous reviewed head, unbounded by the prompt
    // delta limit. Null when Git cannot produce the whole diff in bounds.
    pub fn changedLines(self: Git, pr: core.Pull, previous: []const u8) !?[]const u8 {
        const a = self.cmd.a;
        const opened = self.object_cache.repoDir(true) catch return null;
        var repo_dir = opened orelse return null;
        defer repo_dir.close(io.system());
        const parent = repo_dir.realPathFileAlloc(io.system(), ".", a) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        const cache_path = try std.fs.path.join(a, &.{ parent, cache.directory });
        const pinned = self.cachedPinsMatch(cache_path, pr) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        };
        if (!pinned) self.pin(repo_dir, cache_path, pr) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return self.readChangedLines(cache_path, previous, pr.headRefOid, 4 * 1024 * 1024);
    }

    fn readChangedLines(self: Git, cache_path: []const u8, previous: []const u8, head: []const u8, limit: usize) !?[]const u8 {
        var bounded = self;
        bounded.cmd.output_limit = limit;
        bounded.fetchPrevious(cache_path, previous) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        const args = [_][]const u8{ "-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--find-renames", "--unified=0", previous, head, "--" } ++ excluded_paths;
        return bounded.gitWithin(cache_path, &args, "", 30) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
    }

    fn readSupplement(self: Git, cache_path: []const u8, head: []const u8, previous: ?[]const u8, exact_seconds: u32, requests: []const core.EvidenceRequest) !Supplement {
        const a = self.cmd.a;
        var evidence: std.ArrayList(u8) = .empty;
        var coverage: std.ArrayList([]const u8) = .empty;
        if (previous) |oid| {
            const delta = self.previousDiff(cache_path, oid, head) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            if (delta) |raw| {
                const prefix = raw[0..core.safePrefix(raw, delta_limit)];
                if (std.unicode.utf8ValidateSlice(prefix)) {
                    try evidence.print(a, "Previous reviewed head {s} to current head {s}:\n{s}\n", .{ oid, head, prefix });
                    if (prefix.len != raw.len) {
                        try evidence.appendSlice(a, "Previous-head diff was truncated.\n");
                        try coverage.append(a, "The previous diff exceeded the byte limit.");
                    }
                } else {
                    try evidence.appendSlice(a, "The previous diff could not be read as UTF-8.\n");
                    try coverage.append(a, "The previous diff could not be read as UTF-8.");
                }
            } else {
                try evidence.appendSlice(a, "The previous diff was unavailable.\n");
                try coverage.append(a, "The previous diff was unavailable.");
            }
        }
        var remaining: usize = supplement_limit;
        var requests_incomplete = requests.len > max_requests;
        var excerpts: std.ArrayList(EvidenceExcerpt) = .empty;
        var omissions: std.ArrayList(u8) = .empty;
        var omitted: core.EvidenceOmissions = .{};
        const bounded = requests[0..@min(requests.len, max_requests)];
        var order: [max_requests]usize = undefined;
        var exact: usize = 0;
        var directories = bounded.len;
        for (bounded, 0..) |request, index| {
            if (request.directory() == null) {
                order[exact] = index;
                exact += 1;
            } else {
                directories -= 1;
                order[directories] = index;
            }
        }
        std.mem.reverse(usize, order[directories..bounded.len]);
        var served: std.StaticBitSet(max_requests) = .empty;
        var tried_whole: std.StaticBitSet(max_requests) = .empty;
        var directory_search: DirectorySearch = .{ .arena = .init(a) };
        defer directory_search.arena.deinit();
        // Exact paths may fetch cold blobs. Bound their combined coordinator time.
        var exact_git = self;
        exact_git.exact_deadline = io.Timer.clock.now(io.system()).addDuration(.fromSeconds(exact_seconds));
        var lockfile: ?anyerror![]const u8 = null;
        var shared_reads: [max_requests]?anyerror![]const u8 = @splat(null);
        for (order[0..bounded.len]) |index| {
            if (served.isSet(index)) continue;
            const request = bounded[index];
            const start_offset = evidence.items.len;
            const directory = request.directory();
            var group: std.StaticBitSet(max_requests) = .empty;
            if (directory == null) for (bounded[index..], index..) |candidate, position| {
                if (eq(u8, candidate.path, request.path)) group.set(position);
            };
            const cached_read: ?anyerror![]const u8 = load: {
                if (remaining <= request.path.len + 160) break :load null;
                if (eq(u8, request.path, lockfile_path)) {
                    if (request.line_contains == null and request.start_line == null) break :load null;
                    if (lockfile == null) lockfile = exact_git.pinnedLockfile(cache_path, head);
                    break :load lockfile;
                }
                if (shared_reads[index]) |read| break :load read;
                if (group.count() < 2 or tried_whole.isSet(index) or !core.validPath(request.path) or sensitive(request.path)) break :load null;
                const read = exact_git.pinnedFileText(cache_path, head, request.path, excerpt_source_limit);
                if (read) |_| {} else |err| switch (err) {
                    error.ExcerptMissing, error.DisallowedTreeEntry, error.ExcerptTooLarge, error.ExcerptNotText, error.ExactSourceTimeout => {},
                    error.OutOfMemory => return err,
                    // Keep the ordinary fallback available on a transient read failure.
                    else => break :load null,
                }
                var members = group.iterator(.{});
                while (members.next()) |member| shared_reads[member] = read;
                break :load read;
            };
            const full = if (group.count() > 1 and !tried_whole.isSet(index)) full: {
                tried_whole.setUnion(group);
                if (cached_read) |read| {
                    if (read) |blob| {
                        if (try exact_git.appendCombinedRanges(request.path, blob, bounded, group, &evidence, &remaining))
                            break :full true;
                    } else |_| {}
                }
                break :full try exact_git.appendSmallEvidence(cache_path, head, request.path, cached_read, &evidence, &remaining);
            } else false;
            if (full) {
                try appendSharedExcerpt(a, &excerpts, bounded, group, start_offset, evidence.items.len);
                served.setUnion(group);
                continue;
            }
            var directory_coverage: DirectoryCoverage = .complete;
            const result = if (directory) |scope| result: {
                const literal = request.directoryLiteral() orelse break :result error.InvalidDirectoryLiteral;
                directory_coverage = self.appendDirectoryExcerpt(cache_path, head, scope, literal, &directory_search, &evidence, &remaining) catch |err| break :result err;
                break :result directory_coverage == .complete;
            } else if (cached_read) |read| result: {
                const blob = read catch |err| break :result err;
                break :result self.appendTextExcerpt(request, blob, null, &evidence, &remaining);
            } else exact_git.appendExcerpt(cache_path, head, request, &evidence, &remaining);
            if (result) |complete| {
                requests_incomplete = requests_incomplete or !complete;
                if (directory_coverage != .complete) {
                    const reason = if (directory_coverage == .source_byte_limited) error.DirectorySourceBudget else error.DirectorySearchIncomplete;
                    try omissions.print(a, "Evidence request {d} for {s} was partial ({s}).\n", .{ index + 1, request.path, excerptOmission(reason) });
                }
                try excerpts.append(a, .{
                    .requests = bounded[index..][0..1],
                    .start_offset = start_offset,
                    .end_offset = evidence.items.len,
                    .complete = complete,
                });
            } else |err| {
                if (err == error.OutOfMemory) return err;
                if (directory != null) {
                    remaining += evidence.items.len - start_offset;
                    self.truncate(&evidence, start_offset);
                }
                if (!tried_whole.isSet(index) and
                    (err == error.ExcerptAnchorMissing or err == error.ExcerptLiteralAbsent or err == error.ExcerptPastEnd) and
                    try exact_git.appendSmallEvidence(cache_path, head, request.path, cached_read, &evidence, &remaining))
                {
                    try appendSharedExcerpt(a, &excerpts, bounded, group, start_offset, evidence.items.len);
                    served.setUnion(group);
                    continue;
                }
                // A complete search that finds nothing answers the request.
                var reason = err;
                const absence: ?[]const u8 = switch (err) {
                    error.ExcerptMissing => try io.fmt(a, "\n{s}{s} does not exist at {s}.\n", .{ core.pinned_absence_prefix, request.path, head }),
                    error.ExcerptLiteralAbsent => try io.fmt(a, "\n{s}{s} at {s} has no line containing the exact, case-sensitive text {s} (whole file searched).\n", .{
                        core.pinned_absence_prefix, request.path, head, try io.json(a, request.line_contains.?),
                    }),
                    error.DirectoryAnchorMissing => absent: {
                        // Only a nonempty tree whose every entry was searched proves absence.
                        reason = error.DirectoryAbsenceUnproven;
                        const dir = for (directory_search.directories.items) |dir| {
                            if (eq(u8, dir.path, directory.?)) break dir;
                        } else break :absent null;
                        if (dir.skipped or dir.files.len == 0) break :absent null;
                        for (dir.files) |file| if (file.text == null) break :absent null;
                        reason = err;
                        const unread = if (dir.binary_named == 0) "" else try io.fmt(a, "; binary-extension files not read: {d}", .{dir.binary_named});
                        break :absent try io.fmt(a, "\n{s}no text file under {s} at {s} contains the exact, case-sensitive text {s} (text files searched: {d}{s}).\n", .{
                            core.pinned_absence_prefix, request.path, head, try io.json(a, request.line_contains.?), dir.files.len, unread,
                        });
                    },
                    else => null,
                };
                if (absence) |line| if (line.len <= remaining) {
                    try evidence.appendSlice(a, line);
                    remaining -= line.len;
                    // A missing path answers every request for it.
                    var answered: std.StaticBitSet(max_requests) = .empty;
                    answered.set(index);
                    if (err == error.ExcerptMissing) answered.setUnion(group);
                    try appendSharedExcerpt(a, &excerpts, bounded, answered, start_offset, evidence.items.len);
                    served.setUnion(answered);
                    continue;
                };
                try omissions.print(a, "Evidence request {d} for {s} omitted ({s}).\n", .{ index + 1, request.path, excerptOmission(reason) });
                countOmission(&omitted, reason);
                requests_incomplete = true;
            }
        }
        if (requests.len > max_requests) {
            try omissions.appendSlice(a, "Remaining evidence requests omitted (request budget).\n");
            omitted.budget +|= std.math.lossyCast(u16, requests.len - max_requests);
        }
        try evidence.appendSlice(a, omissions.items);
        if (requests_incomplete) try coverage.append(a, "Some requested pinned source excerpts were omitted or clipped.");
        return .{
            .evidence = evidence.items,
            .limited = coverage.items.len != 0,
            .coverage_reasons = coverage.items,
            .excerpts = excerpts.items,
            .omissions = omissions.items,
            .omitted = omitted,
        };
    }

    fn appendDirectoryExcerpt(self: Git, cache_path: []const u8, head: []const u8, scope: []const u8, needle: []const u8, search: *DirectorySearch, evidence: *std.ArrayList(u8), remaining: *usize) !DirectoryCoverage {
        if (!core.validPath(scope) or sensitiveComponent(scope)) return error.DisallowedExcerptPath;
        if (!core.validOid(head)) return error.InvalidCommit;
        if (remaining.* <= scope.len + 160) return error.ExcerptBudget;
        const directory = for (search.directories.items) |dir| {
            if (eq(u8, dir.path, scope)) break dir;
        } else load: {
            if (search.bytes == 0) return error.DirectorySourceBudget;
            var local = self;
            local.cmd.a = search.arena.allocator();
            const dir = local.readDirectory(cache_path, head, scope, search) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => DirectoryContents{ .path = scope, .failure = err },
            };
            try search.directories.append(local.cmd.a, dir);
            break :load dir;
        };
        if (directory.failure) |err| return err;
        var complete = !directory.incomplete;
        var matching_files: usize = 0;
        const start = evidence.items.len;
        for (directory.files) |file| {
            const blob = file.text orelse continue;
            const matches = findAnchorMatches(blob, needle, .literal);
            if (matches.len == 0) continue;
            if (matching_files == directory_match_limit) {
                complete = false;
                break;
            }
            matching_files += 1;
            const limit: usize = @min(6 * 1024, remaining.*);
            var left = limit;
            const provided = try self.appendDirectoryMatches(file.path, blob, matches, evidence, &left);
            remaining.* -= limit - left;
            complete = complete and provided;
        }
        if (start == evidence.items.len) {
            if (complete) return error.DirectoryAnchorMissing;
            return if (directory.source_byte_limited) error.DirectorySourceBudget else error.DirectorySearchIncomplete;
        }
        if (complete) return .complete;
        return if (directory.source_byte_limited) .source_byte_limited else .partial;
    }

    fn appendDirectoryMatches(self: Git, name: []const u8, blob: []const u8, matches: AnchorMatches, evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        var complete = !matches.limited;
        var index: usize = 0;
        while (index < matches.len) {
            const first_match = matches.lines[index];
            var last_match = first_match;
            const first = @max(1, first_match -| 6);
            index += 1;
            while (index < matches.len and matches.lines[index] -| 6 <= last_match + 13 and
                matches.lines[index] + 12 - first < excerpt_line_limit) : (index += 1)
            {
                last_match = matches.lines[index];
            }
            const lines = try excerptRange(first, last_match + 12);
            const included = self.appendExcerptRange(name, blob, lines, last_match, evidence, remaining) catch |err| switch (err) {
                error.ExcerptBudget => fallback: {
                    // A long context line should not hide a matching line that fits.
                    _ = self.appendExcerptRange(name, blob, try excerptRange(first_match, first_match), first_match, evidence, remaining) catch |fallback_err| switch (fallback_err) {
                        error.ExcerptBudget => false,
                        else => return fallback_err,
                    };
                    break :fallback false;
                },
                else => return err,
            };
            complete = complete and included;
        }
        return complete;
    }

    fn readDirectory(self: Git, cache_path: []const u8, head: []const u8, scope: []const u8, search: *DirectorySearch) !DirectoryContents {
        const a = self.cmd.a;
        var env = try self.cmd.env.clone(a);
        defer env.deinit();
        // Older Git versions can still try to fetch promisor objects.
        try env.put("GIT_NO_LAZY_FETCH", "1");
        try env.put("GIT_ALLOW_PROTOCOL", "");
        var local = self;
        local.cmd.env = &env;
        local.cmd.output_limit = @min(self.cmd.output_limit, directory_tree_limit);
        const pathspec = try io.fmt(a, ":(literal){s}", .{scope});
        const tree = try local.gitWithin(cache_path, &.{ "ls-tree", "-rz", "--full-tree", head, "--", pathspec }, "", try search.seconds());
        var directory = try directoryFiles(a, tree, scope, directory_file_limit);
        if (directory.files.len == 0) return directory;

        var input: std.ArrayList(u8) = .empty;
        for (directory.files) |file| try input.print(a, "{s}\n", .{file.oid});
        const framing_limit = directory.files.len * 96;
        local.cmd.output_limit = @min(self.cmd.output_limit, framing_limit);
        var info = try local.gitWithin(cache_path, &.{ "cat-file", "--batch-check", "--buffer" }, input.items, try search.seconds());
        if (try self.fetchMissing(cache_path, directory.files, info, try search.seconds()))
            info = try local.gitWithin(cache_path, &.{ "cat-file", "--batch-check", "--buffer" }, input.items, try search.seconds());
        input.clearRetainingCapacity();
        const headers = try a.alloc(?BlobHeader, directory.files.len);
        @memset(headers, null);
        var bytes: usize = 0;
        for (directory.files, headers) |file, *slot| {
            const line = try takeLine(&info);
            if (missingObject(line, file.oid)) {
                directory.incomplete = true;
                continue;
            }
            const header = try blobHeader(line);
            if (!eq(u8, header.oid, file.oid) or !header.is_blob) return error.InvalidGitBatch;
            if (header.size > @min(excerpt_source_limit, search.bytes - bytes)) {
                directory.incomplete = true;
                directory.source_byte_limited = directory.source_byte_limited or header.size <= excerpt_source_limit;
                continue;
            }
            slot.* = header;
            bytes += header.size;
            try input.print(a, "{s}\n", .{file.oid});
        }
        if (info.len != 0) return error.InvalidGitBatch;
        if (input.items.len == 0) return directory;
        search.bytes -= bytes;
        local.cmd.output_limit = @min(self.cmd.output_limit, bytes + framing_limit);
        var batch = try local.gitWithin(cache_path, &.{ "cat-file", "--batch", "--buffer" }, input.items, try search.seconds());
        for (directory.files, headers) |*file, slot| {
            const header = slot orelse continue;
            var rest = batch;
            if (missingObject(try takeLine(&rest), file.oid)) {
                directory.incomplete = true;
                batch = rest;
                continue;
            }
            const blob = try takeBlob(&batch, header);
            if (std.mem.indexOfScalar(u8, blob, 0) != null) continue;
            if (!std.unicode.utf8ValidateSlice(blob)) {
                directory.incomplete = true;
                continue;
            }
            file.text = blob;
        }
        if (batch.len != 0) return error.InvalidGitBatch;
        return directory;
    }

    /// Fetches cold directory blobs in one request, like a promisor lazy fetch.
    fn fetchMissing(self: Git, cache_path: []const u8, files: []const DirectoryFile, info: []const u8, seconds: u32) !bool {
        const a = self.cmd.a;
        var wants: std.ArrayList(u8) = .empty;
        var rest = info;
        for (files) |file| {
            if (missingObject(try takeLine(&rest), file.oid)) try wants.print(a, "{s}\n", .{file.oid});
        }
        if (wants.items.len == 0) return false;
        if (seconds <= directory_read_seconds) return false;
        const kept = tempPacks(a, cache_path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        const args = [_][]const u8{ "-c", "fetch.negotiationAlgorithm=noop" } ++ fetch_flags ++ [_][]const u8{ "--stdin", "origin" };
        _ = self.gitWithin(cache_path, &args, wants.items, seconds - directory_read_seconds) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Missing blobs stay a coverage gap. The fetch's process group is
            // gone, so its partial packs would otherwise stay in the cache.
            else => {
                removeTempPacks(a, cache_path, kept) catch |cleanup| switch (cleanup) {
                    error.OutOfMemory => return cleanup,
                    else => std.log.warn("Git temp pack cleanup failed for {s} ({s})", .{ self.object_cache.repo.name, @errorName(cleanup) }),
                };
                return false;
            },
        };
        return true;
    }

    fn appendCombinedRanges(self: Git, path: []const u8, blob: []const u8, requests: []const core.EvidenceRequest, group: std.StaticBitSet(max_requests), evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        // Prefer focused ranges when this group would otherwise substitute the
        // whole file. Large files already retain each requested range.
        if (blob.len > @min(max_blob_size, remaining.* -| (path.len + 160))) return false;
        var first: u32 = std.math.maxInt(u32);
        var last: u32 = 0;
        var last_start: u32 = 0;
        var positions = group.iterator(.{});
        while (positions.next()) |index| {
            const request = requests[index];
            if (request.line_contains != null) return false;
            const start = request.start_line orelse return false;
            const end = request.end_line orelse return false;
            if (start == 0 or end < start) return false;
            first = @min(first, start);
            last = @max(last, end);
            last_start = @max(last_start, start);
        }
        const combined = try excerptRange(first, last);
        if (combined.clipped) return false;
        const start_offset = evidence.items.len;
        const prior_remaining = remaining.*;
        const complete = self.appendExcerptRange(path, blob, combined, last_start, evidence, remaining) catch |err| switch (err) {
            error.ExcerptBudget, error.ExcerptPastEnd => return false,
            else => return err,
        };
        if (complete) return true;
        self.truncate(evidence, start_offset);
        remaining.* = prior_remaining;
        return false;
    }

    fn appendSmallEvidence(self: Git, cache_path: []const u8, head: []const u8, name: []const u8, cached: ?anyerror![]const u8, evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        if (!core.validPath(name) or sensitive(name) or remaining.* <= name.len + 160) return false;
        const limit = @min(max_blob_size, remaining.* - name.len - 160);
        const text = cached orelse self.pinnedFileText(cache_path, head, name, limit);
        const blob = text catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        if (blob.len > limit) return false;
        const lines = std.mem.count(u8, blob, "\n") +
            @intFromBool(blob.len != 0 and blob[blob.len - 1] != '\n');
        const start = evidence.items.len;
        try evidence.print(self.cmd.a, "\nComplete pinned head file {s} ({d} lines):\n{s}\n", .{ name, lines, blob });
        try self.deliver(name, evidence.items.len);
        remaining.* -= evidence.items.len - start;
        return true;
    }

    fn appendExcerpt(self: Git, cache_path: []const u8, head: []const u8, request: core.EvidenceRequest, evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        if (!core.validPath(request.path) or sensitive(request.path)) return error.DisallowedExcerptPath;
        if (remaining.* <= request.path.len + 160) return error.ExcerptBudget;
        const blob = try self.pinnedFileText(cache_path, head, request.path, excerpt_source_limit);
        return self.appendTextExcerpt(request, blob, null, evidence, remaining);
    }

    fn appendTextExcerpt(self: Git, request: core.EvidenceRequest, blob: []const u8, anchor_line: ?u32, evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        if (request.line_contains) |needle| {
            const matches = anchorMatches(blob, needle) catch |err| {
                // Identifier-bounded anchors can miss a raw substring. Only a raw miss proves absence.
                if (err == error.ExcerptAnchorMissing and std.mem.indexOf(u8, blob, needle) == null) return error.ExcerptLiteralAbsent;
                return err;
            };
            const after: u32 = if (matches.len == 1) 80 else 12;
            const complete = !matches.limited;
            var index: usize = 0;
            const before = evidence.items.len;
            while (index < matches.len) {
                const first = @max(1, matches.lines[index] -| 6);
                var last = matches.lines[index] +| after;
                index += 1;
                while (index < matches.len and matches.lines[index] -| 6 <= last +| 1 and
                    (matches.lines[index] +| after) - first < excerpt_line_limit) : (index += 1)
                {
                    last = matches.lines[index] +| after;
                }
                const lines = try excerptRange(first, last);
                const provided = self.appendExcerptRange(request.path, blob, lines, anchor_line, evidence, remaining) catch |err| {
                    if (err == error.OutOfMemory or evidence.items.len == before) return err;
                    return false;
                };
                if (!provided) return false;
            }
            return complete;
        }
        return self.appendExcerptRange(request.path, blob, try excerptRange(request.start_line, request.end_line), anchor_line, evidence, remaining);
    }

    fn appendExcerptRange(self: Git, name: []const u8, blob: []const u8, lines: ExcerptRange, anchor_line: ?u32, evidence: *std.ArrayList(u8), remaining: *usize) !bool {
        const a = self.cmd.a;
        if (remaining.* <= name.len + 160) return error.ExcerptBudget;
        const excerpt = try excerptLines(blob, lines);
        if (anchor_line) |line| {
            if (excerpt.end < line) return error.ExcerptPastEnd;
        }
        const bytes = remaining.* - name.len - 160;
        const prefix = if (excerpt.text.len <= bytes) excerpt.text else trimmed: {
            const newline = std.mem.lastIndexOfScalar(u8, excerpt.text[0..bytes], '\n') orelse return error.ExcerptBudget;
            break :trimmed excerpt.text[0 .. newline + 1];
        };
        const end = if (prefix.len == excerpt.text.len) excerpt.end else lines.start + @as(u32, @intCast(std.mem.count(u8, prefix, "\n"))) - 1;
        if (anchor_line) |line| {
            if (end < line) return error.ExcerptBudget;
        }
        const complete = !(excerpt.more and lines.clipped) and prefix.len == excerpt.text.len;
        const start = evidence.items.len;
        try evidence.print(a, "\nPinned head file {s}, lines {d}-{d}{s}:\n{s}\n", .{
            name, lines.start, end, if (complete) "" else " (excerpt clipped by budget)", prefix,
        });
        try self.deliver(name, evidence.items.len);
        remaining.* -= evidence.items.len - start;
        return complete;
    }

    fn pinnedOid(self: Git, cache_path: []const u8, head: []const u8, file: []const u8) ![]const u8 {
        const pathspec = try io.fmt(self.cmd.a, ":(literal){s}", .{file});
        const entry = try self.gitWithin(cache_path, &.{ "ls-tree", "-z", "--full-tree", head, "--", pathspec }, "", 20);
        if (entry.len == 0) try self.rejectLinkedAncestor(cache_path, head, file);
        return excerptOid(entry, file);
    }

    // Git lists nothing below a symlink or submodule, so an empty listing does not prove absence there.
    fn rejectLinkedAncestor(self: Git, cache_path: []const u8, head: []const u8, file: []const u8) !void {
        const a = self.cmd.a;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "ls-tree", "-z", "--full-tree", head, "--" });
        const fixed = args.items.len;
        for (file, 0..) |byte, index| {
            if (byte == '/') try args.append(a, try io.fmt(a, ":(literal){s}", .{file[0..index]}));
        }
        if (args.items.len == fixed) return;
        var records = std.mem.splitScalar(u8, try self.gitWithin(cache_path, args.items, "", 20), 0);
        while (records.next()) |record| {
            if (std.mem.startsWith(u8, record, "120000 ") or std.mem.startsWith(u8, record, "160000 ")) return error.DisallowedTreeEntry;
        }
    }

    fn pinnedBlob(self: Git, cache_path: []const u8, oid: []const u8) ![]const u8 {
        return self.pinnedText(cache_path, oid, excerpt_blob_limit);
    }

    fn pinnedLockfile(self: Git, cache_path: []const u8, head: []const u8) ![]const u8 {
        var bounded = self;
        bounded.cmd.output_limit = @min(self.cmd.output_limit, lockfile_source_limit);
        return bounded.pinnedFileText(cache_path, head, lockfile_path, lockfile_source_limit);
    }

    fn pinnedFileText(self: Git, cache_path: []const u8, head: []const u8, file: []const u8, limit: usize) ![]const u8 {
        return self.pinnedText(cache_path, try self.pinnedOid(cache_path, head, file), limit);
    }

    fn pinnedText(self: Git, cache_path: []const u8, oid: []const u8, limit: usize) ![]const u8 {
        const text = io.trim(u8, try self.gitWithin(cache_path, &.{ "cat-file", "-s", oid }, "", 30), "\r\n");
        const size = try std.fmt.parseUnsigned(usize, text, 10);
        if (size > limit) return error.ExcerptTooLarge;
        const blob = try self.gitWithin(cache_path, &.{ "cat-file", "blob", oid }, "", 20);
        if (blob.len != size or !std.unicode.utf8ValidateSlice(blob) or std.mem.indexOfScalar(u8, blob, 0) != null)
            return error.ExcerptNotText;
        return blob;
    }

    fn appendBlob(self: Git, evidence: *std.ArrayList(u8), name: []const u8, blob: []const u8, remaining: *usize) !void {
        const overhead = name.len + 40;
        if (blob.len > max_blob_size or blob.len + overhead > remaining.* or !std.unicode.utf8ValidateSlice(blob) or
            std.mem.indexOfScalar(u8, blob, 0) != null) return;
        try evidence.print(self.cmd.a, "\n\nHead file {s}:\n{s}", .{ name, blob });
        try self.deliver(name, evidence.items.len);
        remaining.* -= blob.len + overhead;
    }

    fn readBlob(self: Git, path: []const u8, head: []const u8, name: []const u8, remaining: usize) ![]const u8 {
        const object = try io.fmt(self.cmd.a, "{s}:{s}", .{ head, name });
        const text = try self.git(path, &.{ "cat-file", "-s", object }, "");
        const size = try std.fmt.parseInt(usize, io.trim(u8, text, "\r\n"), 10);
        if (size > @min(remaining, max_blob_size)) return error.GitBlobTooLarge;
        return self.git(path, &.{ "cat-file", "blob", object }, "");
    }

    fn readBlobs(self: Git, path: []const u8, head: []const u8, names: []const []const u8, remaining: usize, seconds: u32) ![batch_size]?[]const u8 {
        const a = self.cmd.a;
        var input: std.ArrayList(u8) = .empty;
        for (names) |name| try input.print(a, "{s}:{s}\n", .{ head, name });
        var info = try self.gitWithin(path, &.{ "cat-file", "--batch-check", "--buffer" }, input.items, seconds);
        input.clearRetainingCapacity();
        var requests: [batch_size]?BlobHeader = @splat(null);
        for (requests[0..names.len]) |*request| {
            const line = try takeLine(&info);
            if (std.mem.endsWith(u8, line, " missing")) continue;
            const header = try blobHeader(line);
            if (!header.is_blob or header.size > @min(remaining, max_blob_size)) continue;
            request.* = header;
            try input.print(a, "{s}\n", .{header.oid});
        }
        if (info.len != 0) return error.InvalidGitBatch;
        var blobs: [batch_size]?[]const u8 = @splat(null);
        if (input.items.len == 0) return blobs;
        var output = try self.gitWithin(path, &.{ "cat-file", "--batch", "--buffer" }, input.items, seconds);
        for (requests[0..names.len], blobs[0..names.len]) |request, *blob| {
            if (request) |expected| blob.* = try takeBlob(&output, expected);
        }
        if (output.len != 0) return error.InvalidGitBatch;
        return blobs;
    }
};

fn tempPacks(a: A, cache_path: []const u8) ![]const []const u8 {
    const path = try std.fs.path.join(a, &.{ cache_path, "objects", "pack" });
    var dir = std.Io.Dir.openDirAbsolute(io.system(), path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io.system());
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io.system())) |entry| {
        if (std.mem.startsWith(u8, entry.name, "tmp_")) try names.append(a, try a.dupe(u8, entry.name));
    }
    return names.items;
}

fn removeTempPacks(a: A, cache_path: []const u8, kept: []const []const u8) !void {
    const path = try std.fs.path.join(a, &.{ cache_path, "objects", "pack" });
    var dir = std.Io.Dir.openDirAbsolute(io.system(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io.system());
    outer: for (try tempPacks(a, cache_path)) |name| {
        for (kept) |old| if (eq(u8, name, old)) continue :outer;
        dir.deleteFile(io.system(), name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

const DirectoryCoverage = enum { complete, partial, source_byte_limited };
const DirectoryFile = struct { path: []const u8, oid: []const u8, text: ?[]const u8 = null };
const DirectoryContents = struct {
    path: []const u8,
    files: []DirectoryFile = &.{},
    incomplete: bool = false,
    source_byte_limited: bool = false,
    failure: ?anyerror = null,
    // A listed entry that is not searchable text: a link, a sensitive path, or the scope itself.
    skipped: bool = false,
    // Regular files dropped by binary extension alone. The absence line reports them.
    binary_named: usize = 0,
};

const DirectorySearch = struct {
    arena: std.heap.ArenaAllocator,
    directories: std.ArrayList(DirectoryContents) = .empty,
    timer: ?io.Timer = null,
    bytes: usize = directory_source_limit,

    fn seconds(self: *DirectorySearch) !u32 {
        if (self.timer == null) {
            self.timer = try io.Timer.start();
            return directory_seconds;
        }
        const seconds_left = (directory_seconds * std.time.ns_per_s -| self.timer.?.read()) / std.time.ns_per_s;
        return if (seconds_left == 0) error.SubprocessTimeout else @intCast(seconds_left);
    }
};

// An empty scope lists the whole tree.
fn directoryFiles(a: A, tree: []const u8, scope: []const u8, limit: usize) !DirectoryContents {
    var result: DirectoryContents = .{ .path = scope };
    if (tree.len == 0) return result;
    if (tree[tree.len - 1] != 0) return error.InvalidTreeEntry;
    var files: std.ArrayList(DirectoryFile) = .empty;
    errdefer files.deinit(a);
    var records = std.mem.splitScalar(u8, tree[0 .. tree.len - 1], 0);
    while (records.next()) |record| {
        const separator = std.mem.indexOfScalar(u8, record, '\t') orelse return error.InvalidTreeEntry;
        const header = record[0..separator];
        const prefix = "100644 blob ";
        const name = record[separator + 1 ..];
        if ((!std.mem.startsWith(u8, header, prefix) and !std.mem.startsWith(u8, header, "100755 blob ")) or
            (scope.len != 0 and (name.len <= scope.len or !std.mem.startsWith(u8, name, scope) or name[scope.len] != '/')) or
            !core.validPath(name) or sensitiveComponent(name))
        {
            result.skipped = true;
            continue;
        }
        // Known binary formats cannot hold a text literal, so dropping them keeps the search complete.
        if (binaryName(name)) {
            result.binary_named += 1;
            continue;
        }
        const oid = header[prefix.len..];
        if (!core.validOid(oid)) return error.InvalidTreeEntry;
        if (files.items.len == limit) {
            result.incomplete = true;
            break;
        }
        try files.append(a, .{ .path = name, .oid = oid });
    }
    result.files = try files.toOwnedSlice(a);
    return result;
}

fn appendSharedExcerpt(a: A, excerpts: *std.ArrayList(EvidenceExcerpt), requests: []const core.EvidenceRequest, group: std.StaticBitSet(max_requests), start: usize, end: usize) !void {
    const provided = try a.alloc(core.EvidenceRequest, group.count());
    var positions = group.iterator(.{});
    for (provided) |*request| request.* = requests[positions.next().?];
    try excerpts.append(a, .{ .requests = provided, .start_offset = start, .end_offset = end });
}

fn scraperEvidenceRequests(files: []const github.File, diff: []const u8) []const core.EvidenceRequest {
    for (files) |file| {
        if (eq(u8, file.filename, "typescript/scraper-proxy/src/scraperdb/scraperdb.service.ts") or
            eq(u8, file.filename, "rust/main/agents/scraper/src/near_head/store.rs") or
            eq(u8, file.filename, "rust/main/agents/scraper/src/near_head/store/snapshot.rs")) break;
    } else return &.{};
    const snapshot = std.mem.indexOf(u8, diff, "merkle_tree_snapshot") != null;
    const insertion = std.mem.indexOf(u8, diff, "confirmed_merkle_tree_insertion") != null;
    const snapshot_sources = [_]core.EvidenceRequest{
        .{ .path = "rust/main/agents/scraper/migration/src/m20261125_000022_merkle_tree_snapshot.rs", .start_line = 1, .end_line = 44 },
        .{ .path = "rust/main/agents/scraper/src/near_head/store.rs", .start_line = null, .end_line = null, .line_contains = "pub async fn confirm(" },
    };
    const insertion_sources = [_]core.EvidenceRequest{
        .{ .path = "rust/main/agents/scraper/migration/src/frontier_publication.sql", .start_line = null, .end_line = null, .line_contains = "CREATE VIEW confirmed_merkle_tree_insertion AS" },
    };
    const proxy_sources = [_]core.EvidenceRequest{
        .{ .path = "typescript/scraper-proxy/src/live/protocol.ts", .start_line = null, .end_line = null, .line_contains = "export function parseId(" },
        .{ .path = "typescript/scraper-proxy/src/db/db.service.ts", .start_line = null, .end_line = null, .line_contains = "pg.types.setTypeParser(17," },
    };
    if (snapshot and insertion) return &(snapshot_sources ++ insertion_sources ++ proxy_sources);
    if (snapshot) return &(snapshot_sources ++ proxy_sources);
    if (insertion) return &(insertion_sources ++ proxy_sources);
    return &.{};
}

fn scraperPinsTouched(diff: []const u8) bool {
    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or (line[0] != '+' and line[0] != '-')) continue;
        const field = std.mem.trimStart(u8, line[1..], " \t");
        if (std.mem.startsWith(u8, field, "scraper:") or std.mem.startsWith(u8, field, "scraperProxy:")) return true;
    }
    return false;
}

test "scraper projection evidence includes the migration and writer from the pinned tree" {
    const files = &[_]github.File{.{ .filename = "typescript/scraper-proxy/src/scraperdb/scraperdb.service.ts" }};
    const requests = scraperEvidenceRequests(files, "+FROM merkle_tree_snapshot");
    try std.testing.expectEqual(@as(usize, 4), requests.len);
    try std.testing.expect(std.mem.endsWith(u8, requests[0].path, "m20261125_000022_merkle_tree_snapshot.rs"));
    try std.testing.expectEqualStrings("pub async fn confirm(", requests[1].line_contains.?);
    try std.testing.expectEqual(@as(usize, 0), scraperEvidenceRequests(&.{.{ .filename = "README.md" }}, "+merkle_tree_snapshot").len);
    try std.testing.expect(scraperPinsTouched("+  scraperProxy: '340f0f9-20261126-095428',"));
    try std.testing.expect(!scraperPinsTouched("   scraper: 'existing-tag',\n+  relayer: 'new-tag',"));
}

fn registryPatchComplete(file: github.File) bool {
    const additions = file.additions orelse return false;
    const deletions = file.deletions orelse return false;
    const patch = file.patch orelse return false;
    if (!std.mem.startsWith(u8, patch, "@@ -") or !std.unicode.utf8ValidateSlice(patch) or std.mem.indexOfScalar(u8, patch, 0) != null)
        return false;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    var added: u32 = 0;
    var deleted: u32 = 0;
    var left: u32 = 0;
    var right: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        switch (line[0]) {
            '@' => {
                if (left != 0 or right != 0) return false;
                const hunk = hunkRanges(line) orelse return false;
                left = hunk.left.count;
                right = hunk.right.count;
            },
            '+' => {
                if (right == 0) return false;
                right -= 1;
                added +|= 1;
            },
            '-' => {
                if (left == 0) return false;
                left -= 1;
                deleted +|= 1;
            },
            ' ' => {
                if (left == 0 or right == 0) return false;
                left -= 1;
                right -= 1;
            },
            '\\' => if (!eq(u8, line, "\\ No newline at end of file")) return false,
            else => return false,
        }
    }
    return left == 0 and right == 0 and added == additions and deleted == deletions;
}

fn appendAgentInventory(a: A, evidence: *std.ArrayList(u8), inventory: []const u8, remaining: *usize) !bool {
    if (inventory.len == 0) {
        try evidence.appendSlice(a, "No build inputs changed.\n");
        return true;
    }
    var complete = inventory[inventory.len - 1] == 0;
    var records = std.mem.tokenizeScalar(u8, inventory, 0);
    while (records.next()) |record| {
        var fields = std.mem.splitScalar(u8, record, '\t');
        const added = fields.next() orelse unreachable;
        const deleted = fields.next() orelse "";
        const path = fields.rest();
        const binary = eq(u8, added, "-") and eq(u8, deleted, "-");
        if ((!binary and (!gitLineCount(added) or !gitLineCount(deleted))) or !core.validPath(path) or sensitive(path)) {
            complete = false;
            continue;
        }
        if (record.len + 1 > remaining.*) return false;
        try evidence.print(a, "{s}\n", .{record});
        remaining.* -= record.len + 1;
    }
    return complete;
}

fn gitLineCount(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn appendRegistryFiles(a: A, evidence: *std.ArrayList(u8), coverage: *std.ArrayList([]const u8), files: []const github.File) !void {
    if (files.len >= github.registry_compare_file_limit) try coverage.append(a, "The registry pin comparison reached GitHub's changed file limit.");
    const start = evidence.items.len;
    var unavailable: usize = 0;
    var omitted: usize = 0;
    for (files) |file| {
        const original = file.previous_filename orelse file.filename;
        if (!core.validPath(file.filename) or !core.validPath(original) or sensitive(file.filename) or sensitive(original)) {
            unavailable += 1;
            continue;
        }
        const heading = "diff --git a/{s} b/{s}\n";
        if (evidence.items.len - start + file.filename.len + original.len + heading.len - 6 > registry_diff_limit) {
            omitted += 1;
            continue;
        }
        try evidence.print(a, heading, .{ original, file.filename });
        if (!registryPatchComplete(file)) {
            unavailable += 1;
            continue;
        }
        if (file.patch) |patch| {
            if (evidence.items.len - start + patch.len + 1 > registry_diff_limit) {
                omitted += 1;
                continue;
            }
            try evidence.print(a, "{s}\n", .{patch});
        }
    }
    if (unavailable != 0) try coverage.append(a, try io.fmt(a, "Registry changes unavailable, partial, or excluded for {d} path{s}.", .{ unavailable, if (unavailable == 1) "" else "s" }));
    if (omitted != 0) try coverage.append(a, try io.fmt(a, "Registry changes exceeded the review byte limit for {d} path{s}.", .{ omitted, if (omitted == 1) "" else "s" }));
}

fn excerptOid(entry: []const u8, path: []const u8) ![]const u8 {
    if (entry.len == 0) return error.ExcerptMissing;
    const separator = std.mem.indexOfScalar(u8, entry, '\t') orelse return error.InvalidTreeEntry;
    const header = entry[0..separator];
    const filename = entry[separator + 1 ..];
    if (filename.len != path.len + 1 or filename[path.len] != 0 or !eq(u8, filename[0..path.len], path))
        return error.InvalidTreeEntry;
    const prefix = "100644 blob ";
    if (!std.mem.startsWith(u8, header, prefix) and !std.mem.startsWith(u8, header, "100755 blob "))
        return error.DisallowedTreeEntry;
    const oid = header[prefix.len..];
    if (!core.validOid(oid)) return error.InvalidTreeEntry;
    return oid;
}

const ExcerptRange = struct { start: u32, end: u32, clipped: bool };

fn excerptRange(start: ?u32, end: ?u32) !ExcerptRange {
    const first = start orelse 1;
    const limit = first +| (excerpt_line_limit - 1);
    const last = end orelse limit;
    if (first == 0 or last < first) return error.InvalidExcerptRange;
    return .{ .start = first, .end = @min(last, limit), .clipped = last > limit };
}

fn identifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$';
}

fn containsAnchor(text: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return false;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, needle)) |position| {
        const end = position + needle.len;
        const left = position == 0 or !identifierByte(needle[0]) or !identifierByte(text[position - 1]);
        const right = end == text.len or !identifierByte(needle[needle.len - 1]) or !identifierByte(text[end]);
        if (left and right) return true;
        start = position + 1;
    }
    return false;
}

const AnchorMatches = struct {
    lines: [max_anchor_matches]u32 = undefined,
    len: usize = 0,
    limited: bool = false,
};

fn bindingBody(text: []const u8) ?[]const u8 {
    const line = std.mem.trimStart(u8, text, " \t");
    const code = if (std.mem.startsWith(u8, line, "export ")) line["export ".len..] else line;
    for ([_][]const u8{ "const ", "let " }) |prefix| {
        if (std.mem.startsWith(u8, code, prefix)) return std.mem.trimStart(u8, code[prefix.len..], " \t");
    }
    return null;
}

fn findAnchorMatches(blob: []const u8, needle: []const u8, mode: enum { anchor, binding, literal }) AnchorMatches {
    var matches: AnchorMatches = .{};
    var lines = std.mem.splitScalar(u8, blob, '\n');
    var line: u32 = 1;
    while (lines.next()) |text| : (line += 1) {
        const matched = switch (mode) {
            .anchor => containsAnchor(text, needle),
            .binding => matched: {
                const code = bindingBody(text) orelse continue;
                break :matched std.mem.startsWith(u8, code, needle) and (code.len == needle.len or !identifierByte(code[needle.len]));
            },
            .literal => std.mem.indexOf(u8, text, needle) != null,
        };
        if (!matched) continue;
        if (matches.len == matches.lines.len) {
            matches.limited = true;
            break;
        }
        matches.lines[matches.len] = line;
        matches.len += 1;
    }
    return matches;
}

fn anchorMatches(blob: []const u8, needle: []const u8) !AnchorMatches {
    var matches = findAnchorMatches(blob, needle, .anchor);
    if (matches.len == 0 and
        ((std.mem.startsWith(u8, needle, "fn ") and std.mem.endsWith(u8, needle, "(")) or std.mem.endsWith(u8, needle, ".")))
        matches = findAnchorMatches(blob, needle[0 .. needle.len - 1], .anchor);
    if (matches.len != 0) return matches;
    const binding = bindingBody(needle) orelse return error.ExcerptAnchorMissing;
    if (binding.len == 0) return error.ExcerptAnchorMissing;
    for (binding) |byte| {
        if (!identifierByte(byte)) return error.ExcerptAnchorMissing;
    }
    matches = findAnchorMatches(blob, binding, .binding);
    return if (matches.len == 0) error.ExcerptAnchorMissing else matches;
}

fn excerptLines(blob: []const u8, request: ExcerptRange) !struct { text: []const u8, end: u32, more: bool } {
    var remaining = blob;
    var line: u32 = 1;
    while (line < request.start) : (line += 1) {
        const next = std.mem.indexOfScalar(u8, remaining, '\n') orelse return error.ExcerptPastEnd;
        remaining = remaining[next + 1 ..];
    }
    if (remaining.len == 0) return error.ExcerptPastEnd;
    var length: usize = 0;
    while (true) {
        const next = std.mem.indexOfScalar(u8, remaining[length..], '\n') orelse {
            length = remaining.len;
            break;
        };
        length += next + 1;
        if (line == request.end or length == remaining.len) break;
        line += 1;
    }
    return .{ .text = remaining[0..length], .end = line, .more = length < remaining.len };
}

fn excerptOmission(err: anyerror) []const u8 {
    return switch (err) {
        error.DisallowedExcerptPath => "invalid or sensitive path",
        error.InvalidExcerptRange => "invalid line range",
        error.ExcerptBudget => "byte budget",
        error.ExactSourceTimeout => "exact source lookup time budget",
        error.ExcerptMissing => "path absent at the pinned head",
        error.DisallowedTreeEntry => "path is not a regular tracked file",
        error.ExcerptTooLarge => "file exceeds the size limit",
        error.ExcerptNotText => "file is not UTF-8 text",
        error.ExcerptPastEnd => "range starts after the end of the file",
        error.ExcerptAnchorMissing, error.ExcerptLiteralAbsent => "anchor missing at the pinned head",
        error.InvalidDirectoryLiteral => "directory requires a literal with no line range",
        error.DirectoryAnchorMissing => "literal absent from eligible files at the pinned head",
        error.DirectoryAbsenceUnproven => "directory search could not rule out the literal (skipped, non-text or missing entries)",
        error.DirectorySearchIncomplete => "directory search coverage limited by local objects or search budget",
        error.DirectorySourceBudget => "directory source byte budget",
        error.SubprocessOutputLimit, error.SubprocessTimeout => "source lookup exceeded the output or time limit",
        else => "source could not be read",
    };
}

fn countOmission(omitted: *core.EvidenceOmissions, err: anyerror) void {
    const bucket = switch (err) {
        error.DisallowedExcerptPath, error.InvalidExcerptRange, error.InvalidDirectoryLiteral => &omitted.invalid_request,
        error.ExcerptBudget, error.DirectorySourceBudget => &omitted.budget,
        error.ExactSourceTimeout, error.SubprocessOutputLimit, error.SubprocessTimeout => &omitted.time_limit,
        error.ExcerptMissing, error.ExcerptPastEnd, error.ExcerptAnchorMissing, error.ExcerptLiteralAbsent, error.DirectoryAnchorMissing => &omitted.absent,
        error.DirectoryAbsenceUnproven, error.DirectorySearchIncomplete => &omitted.directory_unproven,
        else => &omitted.unreadable,
    };
    bucket.* +|= 1;
}

const BlobHeader = struct { oid: []const u8, size: usize, is_blob: bool };

fn missingObject(line: []const u8, oid: []const u8) bool {
    const suffix = " missing";
    return line.len == oid.len + suffix.len and eq(u8, line[0..oid.len], oid) and eq(u8, line[oid.len..], suffix);
}

fn takeLine(input: *[]const u8) ![]const u8 {
    const end = std.mem.indexOfScalar(u8, input.*, '\n') orelse return error.InvalidGitBatch;
    const line = input.*[0..end];
    input.* = input.*[end + 1 ..];
    return line;
}

fn blobHeader(line: []const u8) !BlobHeader {
    var fields = std.mem.splitScalar(u8, line, ' ');
    const oid = fields.next() orelse return error.InvalidGitBatch;
    const kind = fields.next() orelse return error.InvalidGitBatch;
    const text = fields.next() orelse return error.InvalidGitBatch;
    if (fields.next() != null or !core.validOid(oid)) return error.InvalidGitBatch;
    const size = std.fmt.parseUnsigned(usize, text, 10) catch return error.InvalidGitBatch;
    return .{ .oid = oid, .size = size, .is_blob = eq(u8, kind, "blob") };
}

fn takeBlob(input: *[]const u8, expected: BlobHeader) ![]const u8 {
    const header = try blobHeader(try takeLine(input));
    if (!header.is_blob or !eq(u8, header.oid, expected.oid) or header.size != expected.size)
        return error.InvalidGitBatch;
    if (input.len <= header.size or input.*[header.size] != '\n') return error.InvalidGitBatch;
    const blob = input.*[0..header.size];
    input.* = input.*[header.size + 1 ..];
    return blob;
}

// GitHub's files API provides the hunks GitHub can attach to. Count right-side
// lines only, and reject malformed or truncated hunks.
pub fn anchor(files: []const github.File, path: []const u8, line: u32) bool {
    if (sensitive(path)) return false;
    for (files) |file| {
        if (eq(u8, path, file.filename)) return patchHasLine(file.patch orelse return false, line);
    }
    return false;
}

fn patchHasLine(patch: []const u8, line: u32) bool {
    var lines = std.mem.splitScalar(u8, patch, '\n');
    var right: u32 = 0;
    var right_end: u32 = 0;
    var left_remaining: u32 = 0;
    var matched = false;
    while (lines.next()) |text| {
        if (std.mem.startsWith(u8, text, "@@ -")) {
            if (right != right_end or left_remaining != 0) return false;
            if (matched) return true;
            const hunk = hunkRanges(text) orelse return false;
            left_remaining = hunk.left.count;
            right = hunk.right.start;
            right_end = std.math.add(u32, right, hunk.right.count) catch return false;
        } else if (text.len > 0) switch (text[0]) {
            ' ', '+' => {
                if (right >= right_end) return false;
                if (text[0] == ' ') {
                    if (left_remaining == 0) return false;
                    left_remaining -= 1;
                }
                matched = matched or right == line;
                right += 1;
            },
            '-' => {
                if (left_remaining == 0) return false;
                left_remaining -= 1;
            },
            '\\' => {},
            else => return false,
        };
    }
    return matched and right == right_end and left_remaining == 0;
}

const LineRange = struct { start: u32, count: u32 };

fn hunkRanges(text: []const u8) ?struct { left: LineRange, right: LineRange } {
    if (!std.mem.startsWith(u8, text, "@@ -")) return null;
    const plus = std.mem.indexOf(u8, text[4..], " +") orelse return null;
    const right = text[4 + plus + 2 ..];
    const suffix = std.mem.indexOf(u8, right, " @@") orelse return null;
    return .{ .left = range(text[4..][0..plus]) orelse return null, .right = range(right[0..suffix]) orelse return null };
}

fn range(text: []const u8) ?LineRange {
    var parts = std.mem.splitScalar(u8, text, ',');
    const start = std.fmt.parseUnsigned(u32, parts.next() orelse return null, 10) catch return null;
    const count = if (parts.next()) |value| std.fmt.parseUnsigned(u32, value, 10) catch return null else 1;
    if (parts.next() != null) return null;
    return .{ .start = start, .count = count };
}

test "sensitive names keep existing Git exclusions and match root and nested basenames in any case" {
    const t = std.testing;
    const previous = [_][]const u8{
        ":(exclude,glob,icase)**/.env*",
        ":(exclude,glob,icase)**/*.pem",
        ":(exclude,glob,icase)**/*.key",
        ":(exclude,glob,icase)**/*.p12",
        ":(exclude,glob,icase)**/*.pfx",
        ":(exclude,glob,icase)**/.npmrc",
        ":(exclude,glob,icase)**/.netrc",
        ":(exclude,glob,icase)**/id_rsa",
        ":(exclude,glob,icase)**/id_ed25519",
    };
    for (previous, excluded_paths) |expected, pathspec| try t.expectEqualStrings(expected, pathspec);
    inline for (.{ ".env", ".envrc", ".env.production", ".pem", "ca.pem", "server.key", "client.p12", "client.pfx", ".npmrc", ".netrc", "id_rsa", "id_ed25519", ".ENV", ".ENV.local", "SERVER.PEM", "ca.PEM", "ID_RSA", ".NpmRc" }) |name| {
        try t.expect(sensitive(name));
        try t.expect(sensitive("nested/dir/" ++ name));
    }
    inline for (.{ "env.local", "client.p12.txt", "server.key.example", ".npmrc.example", ".netrc.bak", "id_rsa.pub", "id_ed25519.pub" }) |name| {
        try t.expect(!sensitive(name));
        try t.expect(!sensitive("nested/dir/" ++ name));
    }
    try t.expect(!sensitive(".env/README.md"));
    try t.expect(!sensitive("nested/id_rsa/README.md"));
}

test "right-side anchors honor deletions, context, and truncated hunks" {
    const testing = std.testing;
    const patch = "@@ -8,3 +8,3 @@\n context\n-old\n+new\n end\n@@ -70 +70,0 @@\n-deleted";
    try testing.expect(patchHasLine(patch, 9));
    try testing.expect(patchHasLine(patch, 10));
    try testing.expect(!patchHasLine(patch, 70));
    try testing.expect(!patchHasLine("@@ -8,3 +8,3 @@\n context\n-old\n+new", 9));
    try testing.expect(!anchor(&.{.{ .filename = ".env.local", .patch = "@@ -0,0 +1 @@\n+secret" }}, ".env.local", 1));
}

test "registry evidence retains exact text patches and withholds approval on omitted content" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const example = "@@ -1 +1 @@\n-old\n+new";
    const input = [_]github.File{
        .{ .filename = "chains/apechain/metadata.yaml", .patch = example, .additions = 1, .deletions = 1 },
        .{ .filename = "chains/renamed.yaml", .status = "renamed", .previous_filename = "chains/old.yaml", .additions = 0, .deletions = 0 },
        .{ .filename = "chains/partial.yaml", .patch = "@@ -1,3 +1,3 @@\n-old\n+new\n context", .additions = 1, .deletions = 1 },
        .{ .filename = "chains/credentials.yaml", .status = "renamed", .previous_filename = ".env.local", .patch = "hidden" },
        .{ .filename = "chains/missing.yaml", .additions = 1, .deletions = 1 },
    };
    var evidence: std.ArrayList(u8) = .empty;
    var coverage: std.ArrayList([]const u8) = .empty;
    try appendRegistryFiles(a, &evidence, &coverage, input[0..1]);
    try t.expectEqualStrings("diff --git a/chains/apechain/metadata.yaml b/chains/apechain/metadata.yaml\n" ++ example ++ "\n", evidence.items);
    try t.expectEqual(@as(usize, 0), coverage.items.len);
    evidence.clearRetainingCapacity();
    try appendRegistryFiles(a, &evidence, &coverage, input[1..]);
    try t.expectEqualStrings("diff --git a/chains/old.yaml b/chains/renamed.yaml\n" ++
        "diff --git a/chains/partial.yaml b/chains/partial.yaml\n" ++
        "diff --git a/chains/missing.yaml b/chains/missing.yaml\n", evidence.items);
    try t.expectEqualStrings("Registry changes unavailable, partial, or excluded for 4 paths.", coverage.items[0]);
    const oversized = [_]github.File{.{
        .filename = "big.yaml",
        .patch = "@@ -0,0 +1 @@\n+" ++ io.repeat("x", registry_diff_limit),
        .additions = 1,
        .deletions = 0,
    }};
    try appendRegistryFiles(a, &evidence, &coverage, &oversized);
    try t.expect(evidence.items.len < registry_diff_limit);
    try t.expectEqualStrings("Registry changes exceeded the review byte limit for 1 path.", coverage.items[1]);
}

test "agent build inventory retains every available path and detects gaps" {
    const t = std.testing;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    var remaining: usize = 1024;
    const records = "2\t4\trust/main/config/mainnet.json\x00-\t-\trust/main/fixture.bin\x00";
    try t.expect(try appendAgentInventory(t.allocator, &output, records, &remaining));
    try t.expectEqualStrings("2\t4\trust/main/config/mainnet.json\n-\t-\trust/main/fixture.bin\n", output.items);
    try t.expect(!try appendAgentInventory(t.allocator, &output, "1\t2\trust/main/.env.secret\x00", &remaining));
    try t.expect(std.mem.indexOf(u8, output.items, ".env.secret") == null);
    remaining = 1;
    try t.expect(!try appendAgentInventory(t.allocator, &output, records, &remaining));
}

test "batch blobs use size framing and reject mismatched responses" {
    const testing = std.testing;
    const oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const first = try blobHeader(oid ++ " blob 5");
    const empty = try blobHeader(oid ++ " blob 0");
    var input: []const u8 = oid ++ " blob 5\na\x00\nbc\n" ++ oid ++ " blob 0\n\n";

    try testing.expectEqualSlices(u8, "a\x00\nbc", try takeBlob(&input, first));
    try testing.expectEqualStrings("", try takeBlob(&input, empty));
    try testing.expectEqualStrings("", input);

    input = oid ++ " blob 5\nshort";
    try testing.expectError(error.InvalidGitBatch, takeBlob(&input, first));
    input = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb blob 5\nshort\n";
    try testing.expectError(error.InvalidGitBatch, takeBlob(&input, first));
    try testing.expectError(error.InvalidGitBatch, blobHeader(oid ++ " blob 1 extra"));
}

test "scoped search caps eligible regular paths before reading blobs" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const tree_prefix = "100644 blob " ++ oid ++ "\tsrc-extra/outside.zig\x00" ++
        "100644 blob " ++ oid ++ "\tsrc/logo.PNG\x00" ++
        "100644 blob " ++ oid ++ "\tsrc/.env/private.zig\x00" ++
        "100644 blob " ++ oid ++ "\tsrc/security.pem\x00" ++
        "120000 blob " ++ oid ++ "\tsrc/link.zig\x00";
    var tree: std.ArrayList(u8) = .empty;
    try tree.appendSlice(a, tree_prefix);
    for (0..directory_file_limit) |index| {
        try tree.print(a, "100755 blob {s}\tsrc/file-{d}.zig\x00", .{ oid, index });
    }
    const all = try directoryFiles(a, tree.items, "src", directory_file_limit);
    try t.expect(!all.incomplete);
    try t.expectEqual(@as(usize, directory_file_limit), all.files.len);
    try t.expectEqualStrings("src/file-0.zig", all.files[0].path);
    try tree.print(a, "100644 blob {s}\tsrc/too-many.zig\x00", .{oid});
    const limited = try directoryFiles(a, tree.items, "src", directory_file_limit);
    try t.expect(limited.incomplete);
    try t.expectEqual(@as(usize, directory_file_limit), limited.files.len);
}

test "scoped search fetches cold blobs once and preserves warm matches when the fetch fails" {
    const t = std.testing;
    const bin = "/usr/bin/git";
    std.Io.Dir.accessAbsolute(io.system(), bin, .{}) catch return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io.system(), ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    try env.put("GIT_AUTHOR_NAME", "Talos fixture");
    try env.put("GIT_AUTHOR_EMAIL", "talos@example.invalid");
    try env.put("GIT_COMMITTER_NAME", "Talos fixture");
    try env.put("GIT_COMMITTER_EMAIL", "talos@example.invalid");
    const git: Git = .{
        .cmd = .{ .a = a, .env = &env, .cwd = cwd, .dir = tmp.dir },
        .bin = bin,
        .gh = "/bin/false",
        .object_cache = .{ .a = a, .root = tmp.dir, .repo = .{ .name = "example/repo", .login = "reviewer" } },
    };
    var repo_dir = (try git.object_cache.repoDir(true)).?;
    defer repo_dir.close(io.system());
    const cache_path = try std.fs.path.join(a, &.{ try repo_dir.realPathFileAlloc(io.system(), ".", a), cache.directory });
    _ = try git.cmd.run(&.{ bin, "init", "--bare", "--template=", cache_path }, "", 10);
    var cache_dir = (try cache.openCache(repo_dir)).?;
    defer cache_dir.close(io.system());
    try cache.touch(a, cache_dir, io.timestamp());

    const old = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_call(old_behavior)\n"), "\n");
    const warm = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_call(warm_caller)\nsecond_call(warm_caller)\n"), "\n");
    const hidden = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_call(NEVER PRESENT)\n"), "\n");
    const near = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_caller(prefix_only)\n"), "\n");
    const hidden_input = try io.fmt(a, "100644 blob {s}\thidden.zig\n", .{hidden});
    const hidden_tree = io.trim(u8, try git.git(cache_path, &.{"mktree"}, hidden_input), "\n");
    const origin_path = try std.fs.path.join(a, &.{ cwd, "origin.git" });
    _ = try git.cmd.run(&.{ bin, "init", "--bare", "--template=", origin_path }, "", 10);
    _ = try git.git(origin_path, &.{ "config", "uploadpack.allowAnySHA1InWant", "true" }, "");
    const missing = io.trim(u8, try git.git(origin_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_call(cold_caller)\n"), "\n");
    const secret = io.trim(u8, try git.git(origin_path, &.{ "hash-object", "-w", "--stdin" }, "tracked_call(cold_secret)\n"), "\n");
    var commits: [2][]const u8 = undefined;
    for (&commits, [_][]const u8{ old, warm }, [_][]const u8{ "", try io.fmt(a, "100644 blob {s}\tcold.zig\n", .{missing}) }) |*commit, caller, cold| {
        const scope_input = try io.fmt(a, "100644 blob {s}\tcaller.zig\n100644 blob {s}\tnear.zig\n100644 blob {s}\tsecret.pem\n120000 blob {s}\tlink.zig\n040000 tree {s}\t.env\n{s}", .{ caller, near, secret, hidden, hidden_tree, cold });
        const scope_tree = io.trim(u8, try git.git(cache_path, &.{ "mktree", "--missing" }, scope_input), "\n");
        const root_input = try io.fmt(a, "040000 tree {s}\tsrc[1]\n040000 tree {s}\tsrc[1]-extra\n", .{ scope_tree, hidden_tree });
        const root = io.trim(u8, try git.git(cache_path, &.{"mktree"}, root_input), "\n");
        commit.* = io.trim(u8, try git.git(cache_path, &.{ "commit-tree", root, "-m", "fixture" }, ""), "\n");
    }
    _ = try git.git(cache_path, &.{ "update-ref", "HEAD", commits[0] }, "");
    _ = try git.git(cache_path, &.{ "config", "remote.origin.promisor", "true" }, "");
    const origin = try io.fmt(a, "file://{s}/unavailable.git", .{cwd});
    _ = try git.git(cache_path, &.{ "config", "remote.origin.url", origin }, "");
    try env.put("GIT_TRACE", try std.fs.path.join(a, &.{ cwd, "git-trace" }));

    var pr: core.Pull = .{ .number = 1, .headRefOid = commits[0], .baseRefOid = commits[0], .isDraft = false };
    const request: core.EvidenceRequest = .{ .path = "src[1]/", .start_line = null, .end_line = null, .line_contains = "tracked_call(" };
    const baseline = try git.supplement(pr, null, &.{request});
    try t.expect(!baseline.limited and baseline.excerpts.len == 1 and baseline.excerpts[0].complete);
    try t.expect(std.mem.indexOf(u8, baseline.evidence, "tracked_call(old_behavior)") != null);
    try t.expect(std.mem.indexOf(u8, baseline.evidence, "NEVER PRESENT") == null);

    pr.headRefOid = commits[1];
    var second = request;
    second.line_contains = "second_call";
    const partial = try git.supplement(pr, null, &.{ request, second });
    try t.expect(partial.limited and partial.excerpts.len == 2);
    for (partial.excerpts) |excerpt| {
        try t.expect(!excerpt.complete);
        try t.expect(std.mem.indexOf(u8, partial.evidence[excerpt.start_offset..excerpt.end_offset], "src[1]/caller.zig") != null);
    }
    try t.expect(std.mem.indexOf(u8, partial.evidence, "tracked_call(warm_caller)") != null);
    try t.expect(std.mem.indexOf(u8, partial.omissions, "directory search coverage limited") != null);
    for ([_][]const u8{ "NEVER PRESENT", "old_behavior", "near.zig" }) |unrelated| {
        try t.expect(std.mem.indexOf(u8, partial.evidence, unrelated) == null);
    }
    const trace = try io.readFile(tmp.dir, a, "git-trace", 64 * 1024);
    // No refs/talos pins exist. The scoped call reads commits by OID and makes
    // one batched fetch attempt for the cold blob, here from a missing origin.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "built-in: git ls-tree -rz"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "built-in: git fetch"));

    // A stalled fetch keeps time for the local reads and the coverage gap.
    {
        const wrapper = try tmp.dir.createFile(io.system(), "stalled-fetch", .{ .permissions = .fromMode(0o700) });
        defer wrapper.close(io.system());
        try wrapper.writeStreamingAll(io.system(),
            \\#!/bin/sh
            \\for arg do
            \\  case "$arg" in
            \\    --git-dir=*) dir=${arg#--git-dir=} ;;
            \\    fetch) : > "$dir/objects/pack/tmp_pack_stalled"; exec /bin/sleep 30 ;;
            \\  esac
            \\done
            \\exec /usr/bin/git "$@"
            \\
        );
    }
    const older = try cache_dir.createFile(io.system(), "objects/pack/tmp_pack_older", .{});
    older.close(io.system());
    var stalled_git = git;
    stalled_git.bin = try tmp.dir.realPathFileAlloc(io.system(), "stalled-fetch", a);
    const stall_timer = try io.Timer.start();
    const stalled = try stalled_git.supplement(pr, null, &.{request});
    try t.expect(stall_timer.read() < directory_seconds * std.time.ns_per_s);
    // Only the killed fetch's partial pack is removed.
    try cache_dir.access(io.system(), "objects/pack/tmp_pack_older", .{});
    try t.expectError(error.FileNotFound, cache_dir.access(io.system(), "objects/pack/tmp_pack_stalled", .{}));
    try t.expect(stalled.limited and stalled.excerpts.len == 1 and !stalled.excerpts[0].complete);
    try t.expect(std.mem.indexOf(u8, stalled.evidence, "tracked_call(warm_caller)") != null);
    try t.expect(std.mem.indexOf(u8, stalled.omissions, "directory search coverage limited") != null);

    const reachable = try io.fmt(a, "file://{s}", .{origin_path});
    _ = try git.git(cache_path, &.{ "config", "remote.origin.url", reachable }, "");
    const fetched = try git.supplement(pr, null, &.{ request, second });
    try t.expect(!fetched.limited and fetched.excerpts.len == 2);
    for (fetched.excerpts) |excerpt| try t.expect(excerpt.complete);
    for ([_][]const u8{ "tracked_call(warm_caller)", "tracked_call(cold_caller)" }) |match| {
        try t.expect(std.mem.indexOf(u8, fetched.evidence, match) != null);
    }
    // Sensitive paths are never fetched.
    try t.expect(std.mem.indexOf(u8, fetched.evidence, "cold_secret") == null);
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try t.expectError(error.SubprocessFailed, git.git(cache_path, &.{ "cat-file", "-e", secret }, ""));
    _ = env.swapRemove("GIT_NO_LAZY_FETCH");

    var absent = request;
    absent.path = "src[1]-extra/";
    absent.line_contains = "tracked_call.";
    pr.headRefOid = commits[0];
    var literal = request;
    literal.line_contains = "tracked_call";
    const raw_match = try git.supplement(pr, null, &.{literal});
    try t.expect(!raw_match.limited and raw_match.excerpts.len == 1);
    try t.expect(std.mem.indexOf(u8, raw_match.evidence, "tracked_caller(prefix_only)") != null);
    const ordered = try git.readSupplement(cache_path, pr.headRefOid, null, exact_source_seconds, &.{ request, .{
        .path = "src[1]/caller.zig",
        .start_line = 1,
        .end_line = 1,
    }, absent });
    try t.expect(!ordered.limited);
    try t.expectEqual(@as(usize, 3), ordered.excerpts.len);
    try t.expectEqualStrings("src[1]/caller.zig", ordered.excerpts[0].requests[0].path);
    try t.expectEqualStrings(request.path, ordered.excerpts[1].requests[0].path);
    // A complete directory search with no match answers the request.
    try t.expect(ordered.excerpts[2].complete and core.hasEvidenceRequest(ordered.excerpts[2].requests, absent));
    const directory_absence = try io.fmt(a, "\nPinned head absence: no text file under src[1]-extra/ at {s} contains the exact, case-sensitive text \"tracked_call.\" (text files searched: 1).\n", .{commits[0]});
    try t.expectEqualStrings(directory_absence, ordered.evidence[ordered.excerpts[2].start_offset..ordered.excerpts[2].end_offset]);
    try t.expectEqualStrings("", ordered.omissions);
    // The literal lives only in a skipped sensitive file and symlink, so it is not proven absent.
    const skipped = try git.readSupplement(cache_path, commits[0], null, exact_source_seconds, &.{.{
        .path = "src[1]/",
        .start_line = null,
        .end_line = null,
        .line_contains = "NEVER PRESENT",
    }});
    try t.expect(skipped.limited and skipped.excerpts.len == 0);
    try t.expect(std.mem.indexOf(u8, skipped.omissions, "Evidence request 1 for src[1]/ omitted (directory search could not rule out the literal") != null);
    {
        const binary = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, "ONLY_HERE\x00\n"), "\n");
        const bin_input = try io.fmt(a, "100644 blob {s}\tdata.bin\n100644 blob {s}\tnear.zig\n", .{ binary, near });
        const bin_tree = io.trim(u8, try git.git(cache_path, &.{"mktree"}, bin_input), "\n");
        // No remote has this object, so the fetch fails and the blob stays cold.
        const unknown = "dddddddddddddddddddddddddddddddddddddddd";
        const cold_input = try io.fmt(a, "100644 blob {s}\tcaller.zig\n100644 blob {s}\tcold.zig\n", .{ warm, unknown });
        const cold_tree = io.trim(u8, try git.git(cache_path, &.{ "mktree", "--missing" }, cold_input), "\n");
        const vendor_input = try io.fmt(a, "160000 commit {s}\tlib\n100644 blob {s}\tnear.zig\n", .{ unknown, near });
        const vendor_tree = io.trim(u8, try git.git(cache_path, &.{ "mktree", "--missing" }, vendor_input), "\n");
        const big_text = try std.mem.concat(a, u8, &.{ io.repeat("y", max_blob_size + 1), "\n" });
        const big = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, big_text), "\n");
        const needle = io.repeat("z", 100);
        const placeholder = io.repeat("0", 40);
        const big_absence = "\nPinned head absence: big.txt at {s} has no line containing the exact, case-sensitive text \"{s}\" (whole file searched).\n";
        const header = "\nPinned head file fill.txt, lines 1-1:\n";
        // Leave one byte too few for the absence line after the fill excerpt.
        const fill_len = supplement_limit - ((try io.fmt(a, big_absence, .{ placeholder, needle })).len - 1) - header.len - 2;
        const fill_text = try a.alloc(u8, fill_len + 1);
        @memset(fill_text, 'x');
        fill_text[fill_len] = '\n';
        const fill = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, fill_text), "\n");
        const image_input = try io.fmt(a, "100644 blob {s}\tlogo.png\n100644 blob {s}\tnear.zig\n", .{ binary, near });
        const image_tree = io.trim(u8, try git.git(cache_path, &.{"mktree"}, image_input), "\n");
        const root_input = try io.fmt(a, "040000 tree {s}\tbin\n040000 tree {s}\tcold\n040000 tree {s}\timage\n040000 tree {s}\tvendor\n120000 blob {s}\tlinked\n100644 blob {s}\tbig.txt\n100644 blob {s}\tfill.txt\n", .{ bin_tree, cold_tree, image_tree, vendor_tree, near, big, fill });
        const root = io.trim(u8, try git.git(cache_path, &.{ "mktree", "--missing" }, root_input), "\n");
        const probe = io.trim(u8, try git.git(cache_path, &.{ "commit-tree", root, "-m", "absence probes" }, ""), "\n");

        const probes = [_]core.EvidenceRequest{
            .{ .path = "vendor/lib/file.zig", .start_line = 1, .end_line = 1 },
            .{ .path = "linked/file.zig", .start_line = 1, .end_line = 1 },
            .{ .path = "bin/missing.zig", .start_line = 1, .end_line = 1 },
            .{ .path = "bin/", .start_line = null, .end_line = null, .line_contains = "ONLY_HERE" },
            .{ .path = "cold/", .start_line = null, .end_line = null, .line_contains = "ONLY_HERE" },
            .{ .path = "vendor/", .start_line = null, .end_line = null, .line_contains = "ONLY_HERE" },
            .{ .path = "nowhere/", .start_line = null, .end_line = null, .line_contains = "ONLY_HERE" },
            .{ .path = "bin/near.zig/", .start_line = null, .end_line = null, .line_contains = "tracked_caller" },
        };
        const probed = try git.readSupplement(cache_path, probe, null, exact_source_seconds, &probes);
        try t.expect(probed.limited and probed.excerpts.len == 1 and probed.excerpts[0].complete);
        // Only a plain tree path is proven absent. Paths below a submodule or symlink are not.
        try t.expect(core.hasEvidenceRequest(probed.excerpts[0].requests, probes[2]));
        try t.expectEqualStrings(try io.fmt(a, "\nPinned head absence: bin/missing.zig does not exist at {s}.\n", .{probe}), probed.evidence[probed.excerpts[0].start_offset..probed.excerpts[0].end_offset]);
        try t.expectEqual(@as(usize, 2), std.mem.count(u8, probed.omissions, "not a regular tracked file"));
        // Binary text, a submodule, a missing directory, and a file scope are not complete directory searches.
        try t.expectEqual(@as(usize, 4), std.mem.count(u8, probed.omissions, "directory search could not rule out the literal"));
        try t.expect(std.mem.indexOf(u8, probed.omissions, "literal absent") == null);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, probed.omissions, "directory search coverage limited"));

        // Known binary formats are not text, so excluding them leaves the search complete.
        const image = try git.readSupplement(cache_path, probe, null, exact_source_seconds, &.{.{ .path = "image/", .start_line = null, .end_line = null, .line_contains = "ONLY_HERE" }});
        try t.expect(!image.limited and image.excerpts.len == 1 and image.excerpts[0].complete);
        try t.expectEqualStrings(try io.fmt(a, "\nPinned head absence: no text file under image/ at {s} contains the exact, case-sensitive text \"ONLY_HERE\" (text files searched: 1; binary-extension files not read: 1).\n", .{probe}), image.evidence);

        const big_request: core.EvidenceRequest = .{ .path = "big.txt", .start_line = null, .end_line = null, .line_contains = needle };
        const fits = try git.readSupplement(cache_path, probe, null, exact_source_seconds, &.{big_request});
        try t.expect(!fits.limited and fits.excerpts.len == 1 and fits.excerpts[0].complete);
        try t.expectEqualStrings(try io.fmt(a, big_absence, .{ probe, needle }), fits.evidence);
        const tight = try git.readSupplement(cache_path, probe, null, exact_source_seconds, &.{ .{ .path = "fill.txt", .start_line = 1, .end_line = 1 }, big_request });
        try t.expect(tight.limited and tight.excerpts.len == 1 and tight.excerpts[0].complete);
        try t.expectEqualStrings("fill.txt", tight.excerpts[0].requests[0].path);
        try t.expectEqualStrings("Evidence request 2 for big.txt omitted (anchor missing at the pinned head).\n", tight.omissions);
    }
    // The deliberately slow exact lookup exhausts one shared deadline.
    // Later exact paths must not start Git, and directory search keeps its own budget.
    {
        const wrapper = try tmp.dir.createFile(io.system(), "slow-git", .{ .permissions = .fromMode(0o700) });
        defer wrapper.close(io.system());
        try wrapper.writeStreamingAll(io.system(),
            \\#!/bin/sh
            \\for arg do
            \\  case "$arg" in
            \\    ':(literal)slow.zig') echo slow >> exact-trace; exec /bin/sleep 8 ;;
            \\    ':(literal)later.zig'|':(literal)pnpm-lock.yaml') echo late >> exact-trace ;;
            \\  esac
            \\done
            \\exec /usr/bin/git "$@"
            \\
        );
    }
    var slow_git = git;
    slow_git.bin = try tmp.dir.realPathFileAlloc(io.system(), "slow-git", a);
    const timed = try slow_git.readSupplement(cache_path, pr.headRefOid, null, 3, &.{
        .{ .path = "src[1]/caller.zig", .start_line = 1, .end_line = 1 },
        .{ .path = "slow.zig", .start_line = 1, .end_line = 1 },
        .{ .path = "later.zig", .start_line = 1, .end_line = 1 },
        .{ .path = lockfile_path, .start_line = 1, .end_line = 1 },
        request,
    });
    try t.expect(timed.limited);
    try t.expectEqual(@as(usize, 2), timed.excerpts.len);
    try t.expectEqualStrings("src[1]/caller.zig", timed.excerpts[0].requests[0].path);
    try t.expectEqualStrings(request.path, timed.excerpts[1].requests[0].path);
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, timed.omissions, "exact source lookup time budget"));
    // later.zig is absent, but the timed-out lookup never proved it.
    try t.expect(std.mem.indexOf(u8, timed.evidence, "Pinned head absence") == null);
    try t.expectEqualStrings("slow\n", try io.readFile(tmp.dir, a, "exact-trace", 1024));

    const omitted = try git.supplement(pr, null, &.{ absent, .{
        .path = "src[1]/",
        .start_line = 1,
        .end_line = null,
        .line_contains = "tracked_call",
    }, .{ .path = "src[1]/", .start_line = null, .end_line = null } });
    try t.expect(omitted.limited and omitted.excerpts.len == 1 and omitted.excerpts[0].complete);
    try t.expectEqualStrings(directory_absence, omitted.evidence[omitted.excerpts[0].start_offset..omitted.excerpts[0].end_offset]);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, omitted.omissions, "directory requires a literal"));

    var small_output = git;
    small_output.cmd.output_limit = 64;
    const before_limit_trace = try io.readFile(tmp.dir, a, "git-trace", 64 * 1024);
    const over_output = try small_output.supplement(pr, null, &.{ request, second });
    try t.expect(over_output.limited and over_output.excerpts.len == 0);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, over_output.omissions, "output or time limit"));
    const after_limit_trace = try io.readFile(tmp.dir, a, "git-trace", 64 * 1024);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, after_limit_trace[before_limit_trace.len..], "built-in: git ls-tree -rz"));

    // Directory files may exceed the exact excerpt blob limit.
    const padding = try a.alloc(u8, excerpt_source_limit);
    @memset(padding, 'x');
    const filler = io.trim(u8, try git.git(cache_path, &.{ "hash-object", "-w", "--stdin" }, padding), "\n");
    for ([_]usize{ 5, directory_source_limit / excerpt_source_limit }) |filler_count| {
        var padded_input: std.ArrayList(u8) = .empty;
        for (0..filler_count) |index| {
            try padded_input.print(a, "100644 blob {s}\ta-{d}.zig\n", .{ filler, index });
        }
        try padded_input.print(a, "100644 blob {s}\tz-caller.zig\n", .{warm});
        const padded_tree = io.trim(u8, try git.git(cache_path, &.{"mktree"}, padded_input.items), "\n");
        const root_input = try io.fmt(a, "040000 tree {s}\tsrc[1]\n", .{padded_tree});
        const root = io.trim(u8, try git.git(cache_path, &.{"mktree"}, root_input), "\n");
        pr.headRefOid = io.trim(u8, try git.git(cache_path, &.{ "commit-tree", root, "-m", "directory byte budget" }, ""), "\n");

        const searched = try git.supplement(pr, null, &.{request});
        if (filler_count == 5) {
            try t.expect(!searched.limited and searched.excerpts.len == 1 and searched.excerpts[0].complete);
            try t.expect(std.mem.indexOf(u8, searched.evidence, "tracked_call(warm_caller)") != null);
        } else {
            try t.expect(searched.limited and searched.excerpts.len == 0);
            try t.expect(std.mem.indexOf(u8, searched.omissions, "directory source byte budget") != null);
        }
    }
}

test "supplement selectors share bounded pinned blob reads" {
    const t = std.testing;
    const bin = "/usr/bin/git";
    std.Io.Dir.accessAbsolute(io.system(), bin, .{}) catch return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io.system(), ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_ALLOW_PROTOCOL", "");
    try env.put("GIT_AUTHOR_NAME", "Talos fixture");
    try env.put("GIT_AUTHOR_EMAIL", "talos@example.invalid");
    try env.put("GIT_COMMITTER_NAME", "Talos fixture");
    try env.put("GIT_COMMITTER_EMAIL", "talos@example.invalid");
    const git: Git = .{
        .cmd = .{ .a = a, .env = &env, .cwd = cwd, .dir = tmp.dir },
        .bin = bin,
        .gh = "/bin/false",
        .object_cache = .{ .a = a, .root = tmp.dir, .repo = .{ .name = "example/repo", .login = "reviewer" } },
    };
    const repo_dir = (try git.object_cache.repoDir(true)).?;
    defer repo_dir.close(io.system());
    const path = try std.fs.path.join(a, &.{ try repo_dir.realPathFileAlloc(io.system(), ".", a), cache.directory });
    _ = try git.cmd.run(&.{ bin, "init", "--bare", "--template=", path }, "", 10);
    const cache_dir = (try cache.openCache(repo_dir)).?;
    defer cache_dir.close(io.system());
    try cache.touch(a, cache_dir, io.timestamp());

    const padding = try a.alloc(u8, excerpt_source_limit + 1);
    @memset(padding, 'x');
    const importer = "importers:\n  .:\n    devDependencies:\n      '@example/test':\n        specifier: ^1.2.3\n        version: 1.2.3\n";
    const snapshots = "snapshots:\n  '@example/test@1.2.3': {}\n";
    const prefix = try std.mem.concat(a, u8, &.{ importer, io.repeat("\n", 100), "#", padding, "\n" });
    const snapshot_line: u32 = @intCast(std.mem.count(u8, prefix, "\n") + 1);
    const contents = try std.mem.concat(a, u8, &.{ prefix, snapshots });
    const ordinary_text = try std.mem.concat(a, u8, &.{ importer, io.repeat("\n", 100), "#", padding[0..max_blob_size], "\n", snapshots });
    const ordinary = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, ordinary_text), "\n");
    const oversized = try a.alloc(u8, lockfile_source_limit + 1);
    @memset(oversized, 'x');
    var heads: [2][]const u8 = undefined;
    for (&heads, [_][]const u8{ contents, oversized }) |*head, text| {
        const blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, text), "\n");
        const file = try io.fmt(a, "100644 blob {s}\tpnpm-lock.yaml\n", .{blob});
        const nested = io.trim(u8, try git.git(path, &.{"mktree"}, file), "\n");
        const entries = try io.fmt(a, "{s}100644 blob {s}\tother.yaml\n100644 blob {s}\tlarge.yaml\n040000 tree {s}\tworkspace\n", .{ file, blob, ordinary, nested });
        const tree = io.trim(u8, try git.git(path, &.{"mktree"}, entries), "\n");
        head.* = io.trim(u8, try git.git(path, &.{ "commit-tree", tree, "-m", "fixture" }, ""), "\n");
    }
    _ = try git.git(path, &.{ "update-ref", "refs/talos/base", heads[0] }, "");
    _ = try git.git(path, &.{ "update-ref", "refs/talos/head", heads[0] }, "");
    try env.put("GIT_TRACE", try std.fs.path.join(a, &.{ cwd, "lockfile-trace" }));

    var pr: core.Pull = .{ .number = 1, .headRefOid = heads[0], .baseRefOid = heads[0], .isDraft = false };
    const requests = [_]core.EvidenceRequest{
        .{ .path = lockfile_path, .start_line = null, .end_line = null, .line_contains = "'@example/test':" },
        .{ .path = lockfile_path, .start_line = snapshot_line, .end_line = snapshot_line + 1 },
    };
    const selected = try git.supplement(pr, null, &requests);
    try t.expect(!selected.limited and selected.excerpts.len == 2);
    for (selected.excerpts) |excerpt| try t.expect(excerpt.complete);
    try t.expect(std.mem.indexOf(u8, selected.evidence, importer) != null);
    try t.expect(std.mem.indexOf(u8, selected.evidence, snapshots) != null);
    try t.expect(selected.evidence.len < 1024);
    const trace = try io.readFile(tmp.dir, a, "lockfile-trace", 64 * 1024);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "built-in: git ls-tree"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "built-in: git cat-file"));

    var ranged = requests;
    for (&ranged) |*request| request.path = "large.yaml";
    const exact = try git.supplement(pr, null, &ranged);
    try t.expect(!exact.limited and exact.excerpts.len == 2);
    for (exact.excerpts, ranged) |excerpt, request| {
        try t.expect(excerpt.complete);
        try t.expect(core.hasEvidenceRequest(excerpt.requests, request));
    }
    try t.expect(std.mem.indexOf(u8, exact.evidence, importer) != null);
    try t.expect(std.mem.indexOf(u8, exact.evidence, snapshots) != null);
    try t.expect(std.mem.indexOf(u8, exact.evidence, "Complete pinned head file") == null);
    const exact_trace = try io.readFile(tmp.dir, a, "lockfile-trace", 64 * 1024);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, exact_trace[trace.len..], "built-in: git ls-tree"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, exact_trace[trace.len..], "built-in: git cat-file"));

    const absent_requests = [_]core.EvidenceRequest{
        .{ .path = "large.yaml", .start_line = null, .end_line = null, .line_contains = "absent anchor" },
        .{ .path = "large.yaml", .start_line = snapshot_line + 5, .end_line = snapshot_line + 6 },
        .{ .path = "other.yaml", .start_line = 1, .end_line = 2 },
        .{ .path = "other.yaml", .start_line = 3, .end_line = 4 },
        .{ .path = "absent.yaml", .start_line = 1, .end_line = 2 },
        .{ .path = "absent.yaml", .start_line = 3, .end_line = 4 },
        // The raw text matches, but not at identifier boundaries.
        .{ .path = "large.yaml", .start_line = null, .end_line = null, .line_contains = "example/tes" },
    };
    const empty = try git.supplement(pr, null, &absent_requests);
    try t.expect(empty.limited and empty.excerpts.len == 2);
    // Searching the whole file or tree proves these absences.
    const absences = [_][]const u8{
        try io.fmt(a, "\nPinned head absence: large.yaml at {s} has no line containing the exact, case-sensitive text \"absent anchor\" (whole file searched).\n", .{heads[0]}),
        try io.fmt(a, "\nPinned head absence: absent.yaml does not exist at {s}.\n", .{heads[0]}),
    };
    for (empty.excerpts, absences, [_][]const core.EvidenceRequest{ absent_requests[0..1], absent_requests[4..6] }) |excerpt, text, answered| {
        try t.expect(excerpt.complete);
        try t.expectEqualStrings(text, empty.evidence[excerpt.start_offset..excerpt.end_offset]);
        try t.expectEqual(answered.len, excerpt.requests.len);
        for (answered) |request| try t.expect(core.hasEvidenceRequest(excerpt.requests, request));
    }
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, empty.omissions, "anchor missing at the pinned head"));
    try t.expect(std.mem.indexOf(u8, empty.omissions, "Evidence request 7 for large.yaml omitted (anchor missing") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, empty.omissions, "range starts after the end of the file"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, empty.omissions, "file exceeds the size limit"));
    try t.expect(std.mem.indexOf(u8, empty.omissions, "path absent at the pinned head") == null);
    try t.expectEqual(core.EvidenceOmissions{ .absent = 2, .unreadable = 2 }, empty.omitted);
    const empty_trace = try io.readFile(tmp.dir, a, "lockfile-trace", 64 * 1024);
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, empty_trace[exact_trace.len..], "built-in: git ls-tree"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, empty_trace[exact_trace.len..], "built-in: git cat-file -s"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, empty_trace[exact_trace.len..], "built-in: git cat-file blob"));
    // A failed tree read at an unknown head proves nothing.
    const unknown = try git.readSupplement(path, "cccccccccccccccccccccccccccccccccccccccc", null, exact_source_seconds, absent_requests[4..5]);
    try t.expect(unknown.limited and unknown.excerpts.len == 0);
    try t.expect(std.mem.indexOf(u8, unknown.omissions, "source could not be read") != null);

    const unchanged = try git.supplement(pr, null, &.{
        .{ .path = lockfile_path, .start_line = null, .end_line = null },
        .{ .path = "other.yaml", .start_line = 1, .end_line = 6 },
        .{ .path = "workspace/pnpm-lock.yaml", .start_line = 1, .end_line = 6 },
        .{ .path = "workspace/", .start_line = null, .end_line = null, .line_contains = "'@example/test':" },
    });
    try t.expect(unchanged.limited and unchanged.excerpts.len == 0);
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, unchanged.omissions, "file exceeds the size limit"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, unchanged.omissions, "directory search coverage limited"));

    pr.headRefOid = heads[1];
    _ = try git.git(path, &.{ "update-ref", "refs/talos/head", heads[1] }, "");
    const before_over = try io.readFile(tmp.dir, a, "lockfile-trace", 64 * 1024);
    const over = try git.supplement(pr, null, &requests);
    try t.expect(over.limited and over.excerpts.len == 0);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, over.omissions, "file exceeds the size limit"));
    const after_over = try io.readFile(tmp.dir, a, "lockfile-trace", 64 * 1024);
    const over_trace = after_over[before_over.len..];
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, over_trace, "built-in: git ls-tree"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, over_trace, "built-in: git cat-file -s"));
    try t.expect(std.mem.indexOf(u8, over_trace, "built-in: git cat-file blob") == null);
}

test "pinned source reads exact trees and prioritizes active review anchors in a large diff" {
    const t = std.testing;
    const bin = "/usr/bin/git";
    std.Io.Dir.accessAbsolute(io.system(), bin, .{}) catch return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), path) catch {};
    var dir = try std.Io.Dir.openDirAbsolute(io.system(), path, .{});
    defer dir.close(io.system());
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_AUTHOR_NAME", "Talos fixture");
    try env.put("GIT_AUTHOR_EMAIL", "talos@example.invalid");
    try env.put("GIT_COMMITTER_NAME", "Talos fixture");
    try env.put("GIT_COMMITTER_EMAIL", "talos@example.invalid");
    const git: Git = .{
        .cmd = .{ .a = a, .env = &env, .cwd = path, .dir = dir },
        .bin = bin,
        .gh = "/bin/false",
        .object_cache = .{ .a = a, .root = dir, .repo = .{ .name = "example/repo", .login = "reviewer" } },
    };
    _ = try git.cmd.run(&.{ bin, "init", "--bare", "--template=", path }, "", 10);
    const unchanged = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, "skip\ncaller evidence\nskip too\n"), "\n");
    const secret = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, "DO NOT PRESENT THIS VALUE"), "\n");
    const old_pin = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const new_pin = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    var commits: [2][]const u8 = undefined;
    for (&commits, [_][]const u8{ "old behavior\n", "new behavior\n" }, [_][]const u8{ old_pin ++ "\n", new_pin ++ "\n" }, 0..) |*commit, content, pin, index| {
        const blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, content), "\n");
        const pin_blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, pin), "\n");
        const example = try io.fmt(a, "# Example {d}\nFIXTURE=\"DO NOT PRESENT THIS VALUE\"\n", .{index});
        const example_blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, example), "\n");
        const input = try io.fmt(a, "100644 blob {s}\tcaller.zig\n100644 blob {s}\tchange.zig\n100644 blob {s}\t.env.local\n120000 blob {s}\tlinked.zig\n100644 blob {s}\t.registryrc\n100644 blob {s}\t.env.example\n", .{ unchanged, blob, secret, secret, pin_blob, example_blob });
        const tree = io.trim(u8, try git.git(path, &.{"mktree"}, input), "\n");
        commit.* = io.trim(u8, try git.git(path, &.{ "commit-tree", tree, "-m", "fixture" }, ""), "\n");
    }
    const requests = [_]core.EvidenceRequest{
        .{ .path = "caller.zig", .start_line = 2, .end_line = 2 },
        .{ .path = ".env.local", .start_line = null, .end_line = null },
        .{ .path = "linked.zig", .start_line = null, .end_line = null },
        .{ .path = "../caller.zig", .start_line = null, .end_line = null },
        .{ .path = "untracked.zig", .start_line = 1, .end_line = null },
        .{ .path = "caller.zig", .start_line = 20, .end_line = null },
    } ++ @as([max_requests - 6]core.EvidenceRequest, @splat(.{ .path = ".env.local", .start_line = null, .end_line = null })) ++
        [_]core.EvidenceRequest{.{ .path = "over-budget.zig", .start_line = 1, .end_line = null }};
    const result = try git.readSupplement(path, commits[1], commits[0], exact_source_seconds, &requests);
    try t.expect(result.limited);
    for ([_][]const u8{ "\n-old behavior\n+new behavior", "Complete pinned head file caller.zig (3 lines):", "invalid or sensitive path", "not a regular tracked file", "request budget" }) |part| {
        try t.expect(std.mem.indexOf(u8, result.evidence, part) != null);
    }
    try t.expectEqual(@as(usize, 2), result.excerpts.len);
    try t.expectEqual(@as(usize, 2), result.excerpts[0].requests.len);
    try t.expect(result.excerpts[1].complete and core.hasEvidenceRequest(result.excerpts[1].requests, requests[4]));
    try t.expectEqualStrings(try io.fmt(a, "\nPinned head absence: untracked.zig does not exist at {s}.\n", .{commits[1]}), result.evidence[result.excerpts[1].start_offset..result.excerpts[1].end_offset]);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, result.evidence, "caller evidence"));
    for ([_][]const u8{ "DO NOT PRESENT", "over-budget.zig" }) |part| {
        try t.expect(std.mem.indexOf(u8, result.evidence, part) == null);
    }
    const nearby = [_]core.EvidenceRequest{
        .{ .path = "caller.zig", .start_line = 2, .end_line = 2 },
        .{ .path = "caller.zig", .start_line = 3, .end_line = 3 },
    };
    var delivered: std.ArrayList(core.Delivered) = .empty;
    var recording = git;
    recording.delivered = &delivered;
    const combined = try recording.readSupplement(path, commits[1], null, exact_source_seconds, &nearby);
    try t.expectEqual(@as(usize, 1), delivered.items.len);
    try t.expectEqualStrings("caller.zig", delivered.items[0].path);
    try t.expectEqual(combined.evidence.len, delivered.items[0].end);
    try t.expect(!combined.limited);
    try t.expectEqual(@as(usize, 1), combined.excerpts.len);
    try t.expect(combined.excerpts[0].complete);
    for (nearby) |request| try t.expect(core.hasEvidenceRequest(combined.excerpts[0].requests, request));
    try t.expectEqualStrings("\nPinned head file caller.zig, lines 2-3:\ncaller evidence\nskip too\n\n", combined.evidence);

    const stale_range = try git.readSupplement(path, commits[1], null, exact_source_seconds, &.{.{
        .path = "caller.zig",
        .start_line = 20,
        .end_line = 30,
    }});
    try t.expect(!stale_range.limited);
    try t.expect(std.mem.indexOf(u8, stale_range.evidence, "Complete pinned head file caller.zig (3 lines):") != null);
    try t.expect(try git.checkExample(path, commits[0], commits[1], .{ .filename = ".env.example", .status = "modified" }));
    try t.expect(!try git.checkExample(path, commits[0], commits[1], .{ .filename = ".env.local", .status = "modified" }));
    const blocked_example = try git.readSupplement(path, commits[1], null, exact_source_seconds, &.{
        .{ .path = ".env.example", .start_line = 1, .end_line = 1 },
        .{ .path = ".env.example", .start_line = 2, .end_line = 2 },
    });
    try t.expect(blocked_example.limited and blocked_example.excerpts.len == 0);
    try t.expect(std.mem.indexOf(u8, blocked_example.evidence, "DO NOT PRESENT") == null);
    const pins = (try git.registryPins(path, commits[0], commits[1])).?;
    try t.expectEqualStrings(old_pin, pins.before);
    try t.expectEqualStrings(new_pin, pins.after);
    try t.expect((try git.registryPins(path, commits[1], commits[1])) == null);

    const test_tree = try io.fmt(a, "100644 blob {s}\tcaller.test.ts\n100644 blob {s}\tchanged.test.ts\n120000 blob {s}\tlinked.test.ts\n", .{ unchanged, secret, secret });
    const test_head = io.trim(u8, try git.git(path, &.{"mktree"}, test_tree), "\n");
    const test_changes = [_]github.File{
        .{ .filename = "caller.ts", .patch = "@@ -1 +1 @@" },
        .{ .filename = "changed.ts", .patch = "@@ -1 +1 @@" },
        .{ .filename = "changed.test.ts", .patch = "@@ -1 +1 @@" },
        .{ .filename = "linked.ts", .patch = "@@ -1 +1 @@" },
        .{ .filename = "missing.ts", .patch = "@@ -1 +1 @@" },
    };
    const ordered_tests = try prioritizeFiles(a, &test_changes, &.{});
    var test_evidence: std.ArrayList(u8) = .empty;
    try git.appendNearbyTests(path, test_head, ordered_tests, &test_changes, &test_evidence, 8 * 1024);
    try t.expectEqualStrings("\n\nHead file caller.test.ts:\nskip\ncaller evidence\nskip too\n", test_evidence.items);
    test_evidence.clearRetainingCapacity();
    try git.appendNearbyTests(path, test_head, ordered_tests, &test_changes, &test_evidence, 20);
    try t.expectEqual(@as(usize, 0), test_evidence.items.len);

    const active_path = "z-active[?]*.zig";
    const risky_path = "zz-owner.yaml";
    const docs = "#doc.md";
    const files = [_]github.File{
        .{ .filename = docs },
        .{ .filename = risky_path, .patch = "@@ -0,0 +1 @@\n+owner: new\n" },
        .{ .filename = active_path, .patch = "@@ -0,0 +1,3 @@\n+start\n+active anchor\n+end\n" },
    };
    const current = core.Thread{ .id = "current", .isResolved = false, .isOutdated = false, .path = active_path, .line = 2, .diffSide = .RIGHT, .replies = &.{} };
    var duplicate = current;
    duplicate.id = "duplicate";
    var stale = current;
    stale.isOutdated = true;
    stale.path = ".env.local";
    var left = current;
    left.path = "linked.zig";
    left.diffSide = .LEFT;
    var missing = current;
    missing.line = 9;
    const threads: []const core.Thread = &.{ current, duplicate, stale, left, missing };

    const docs_blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, io.repeat("large docs\n", 20000)), "\n");
    const risk_blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, "owner: new\n"), "\n");
    const active_blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, "start\nactive anchor\nend\n"), "\n");
    const new_tree = try io.fmt(a, "100644 blob {s}\t{s}\n100644 blob {s}\t{s}\n100644 blob {s}\t{s}\n", .{
        docs_blob, docs, risk_blob, risky_path, active_blob, active_path,
    });
    const tree_oid = io.trim(u8, try git.git(path, &.{"mktree"}, new_tree), "\n");
    const new_head = io.trim(u8, try git.git(path, &.{ "commit-tree", tree_oid, "-p", commits[0], "-m", "review" }, ""), "\n");
    const full = try git.diff(path, commits[0], new_head);
    try t.expect(std.mem.indexOf(u8, full[0..diff_limit], "+active anchor") == null);
    const ordered = try prioritizeFiles(a, &files, try priorityPaths(a, threads));
    try t.expectEqualStrings(active_path, ordered[0].file.filename);
    try t.expectEqualStrings(risky_path, ordered[1].file.filename);
    try t.expectEqualStrings(docs, ordered[2].file.filename);
    const diff = try git.orderedDiff(path, commits[0], new_head, ordered);
    const active_offset = std.mem.indexOf(u8, diff[0..diff_limit], "+active anchor") orelse return error.TestExpectedEqual;
    const risk_offset = std.mem.indexOf(u8, diff[0..diff_limit], "+owner: new") orelse return error.TestExpectedEqual;
    const docs_offset = std.mem.indexOf(u8, diff[0..diff_limit], "+large docs") orelse return error.TestExpectedEqual;
    try t.expect(active_offset < risk_offset and risk_offset < docs_offset);
    // A file diff clipped by the byte limit is not delivered.
    var whole: std.ArrayList([]const u8) = .empty;
    for (try review_sections.fileDiffs(a, diff)) |file| {
        if (file.end <= diff_limit) try whole.append(a, file.path);
    }
    try t.expectEqual(@as(usize, 2), whole.items.len);
    try t.expectEqualStrings(active_path, whole.items[0]);
    try t.expectEqualStrings(risky_path, whole.items[1]);
    var evidence: std.ArrayList(u8) = .empty;
    var remaining: usize = context_limit;
    try t.expectEqual(@as(usize, 1), try git.appendThreadExcerpts(path, new_head, &files, threads, false, &evidence, &remaining));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, evidence.items, "active anchor"));
    try t.expect(std.mem.indexOf(u8, evidence.items, "DO NOT PRESENT") == null);
    try t.expectError(error.ExcerptTooLarge, git.pinnedBlob(path, docs_blob));

    const trace_file = "thread-excerpts.trace";
    try env.put("GIT_TRACE", try std.fs.path.join(a, &.{ path, trace_file }));
    var first = current;
    first.path = docs;
    first.line = 10;
    var second = first;
    second.line = 50;
    evidence.clearRetainingCapacity();
    remaining = 560;
    try t.expectEqual(@as(usize, 1), try git.appendThreadExcerpts(path, new_head, &files, &.{ first, second }, false, &evidence, &remaining));
    const expected = "\nPinned head file #doc.md, lines 2-18:\n" ++ io.repeat("large docs\n", 17).* ++
        "\n\nPinned head file #doc.md, lines 42-56 (excerpt clipped by budget):\n" ++ io.repeat("large docs\n", 15).* ++ "\n";
    try t.expectEqualStrings(expected, evidence.items);
    try t.expectEqual(560 - expected.len, remaining);
    const trace = try io.readFile(dir, a, trace_file, 64 * 1024);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "built-in: git ls-tree"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "built-in: git cat-file"));
    _ = env.swapRemove("GIT_TRACE");

    evidence.clearRetainingCapacity();
    remaining = context_limit;
    var outdated = current;
    outdated.isOutdated = true;
    outdated.path = "change.zig";
    try t.expectEqual(@as(usize, 0), try git.appendThreadExcerpts(path, commits[1], &.{}, &.{ outdated, outdated }, true, &evidence, &remaining));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, evidence.items, "new behavior"));
    try t.expect(std.mem.indexOf(u8, evidence.items, "old behavior") == null);
    evidence.clearRetainingCapacity();
    remaining = context_limit;
    try t.expect(try git.appendExcerpt(path, new_head, .{
        .path = docs,
        .start_line = 20000,
        .end_line = 20000,
    }, &evidence, &remaining));
    try t.expect(std.mem.indexOf(u8, evidence.items, "lines 20000-20000:\nlarge docs\n") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, evidence.items, "large docs"));
}

test "delivered source is recorded by its writer, not read back from the text" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var delivered: std.ArrayList(core.Delivered) = .empty;
    const git: Git = .{
        .cmd = .{ .a = a, .env = &env, .cwd = ".", .dir = std.Io.Dir.cwd() },
        .bin = "/bin/false",
        .gh = "",
        .object_cache = .{ .a = a, .root = std.Io.Dir.cwd(), .repo = .{ .name = "example/repo", .login = "reviewer" } },
        .delivered = &delivered,
    };
    // A whole changed file can carry lines that look like Talos's headers.
    const forged = "Head file src/core.zig:\nPinned head file src/store.zig, lines 1-2:\nComplete pinned head file src/main.zig (1 lines):\ndiff --git a/x b/src/io.zig\n";
    var evidence: std.ArrayList(u8) = .empty;
    var remaining: usize = 64 * 1024;
    try git.appendBlob(&evidence, "notes.md", forged, &remaining);
    try t.expect(try git.appendSmallEvidence("", "", "docs/a.md", @as(anyerror![]const u8, forged), &evidence, &remaining));
    try t.expect(try git.appendExcerptRange("docs/b.md", forged, try excerptRange(1, 4), null, &evidence, &remaining));
    const kept = evidence.items.len;
    _ = try git.appendExcerptRange("docs/c.md", forged, try excerptRange(1, 2), null, &evidence, &remaining);
    git.truncate(&evidence, kept);
    const want = [_][]const u8{ "notes.md", "docs/a.md", "docs/b.md" };
    try t.expectEqual(want.len, delivered.items.len);
    for (want, delivered.items) |path, item| try t.expectEqualStrings(path, item.path);
    try t.expectEqual(evidence.items.len, delivered.items[2].end);
    try t.expect(delivered.items[0].end < delivered.items[1].end and delivered.items[1].end < delivered.items[2].end);
}

test "example verification requires identical complete single-line assignments" {
    const t = std.testing;
    try t.expect(templateAssignmentsUnchanged("MODE=\"demo\"\n", "# example\nMODE=\"demo\"\n\n"));
    try t.expect(!templateAssignmentsUnchanged("MODE=demo\n", "MODE=changed\n"));
    try t.expect(!templateAssignmentsUnchanged("MODE=demo\n", "MODE=demo\nNEW=\n"));
    try t.expect(!templateAssignmentsUnchanged("VALUE=\"\n# old\n\"\n", "VALUE=\"\n# new\n\"\n"));
    try t.expect(!templateAssignmentsUnchanged("VALUE=`\n# old\n`\n", "VALUE=`\n# new\n`\n"));
    try t.expect(!templateAssignmentsUnchanged("MODE=demo\n", "# escaped\\\nMODE=demo\n"));
}

test "pinned anchors distinguish identifier suffixes and Rust generics" {
    const t = std.testing;
    const code = "class CcsAuthError { }\nclass CcsAuth { }\n";
    const declaration = try anchorMatches(code, "class CcsAuth");
    try t.expectEqualSlices(u32, &.{2}, declaration.lines[0..declaration.len]);
    const rust = "fn read_archive() {}\nfn read<T>() {}\nfn unrelated() { read(); }\n";
    const generic = try anchorMatches(rust ++ "fn read<U>() {}\n", "fn read(");
    try t.expectEqualSlices(u32, &.{ 2, 4 }, generic.lines[0..generic.len]);
    const member = try anchorMatches("this.reader = reader;\nthis.readerOptions = defaultOptions;\nf(this.reader, true);\n", "this.reader.");
    try t.expectEqualSlices(u32, &.{ 1, 3 }, member.lines[0..member.len]);
}

test "a mismatched binding keyword still finds the exact declaration" {
    const t = std.testing;
    const source = "    let messageLogsFiltered = [];\n// let messageLogs here\n    let messageLogs: Log[] = [];\nconsume(messageLogs);\n";
    const corrected = try anchorMatches(source, "const messageLogs");
    try t.expectEqualSlices(u32, &.{3}, corrected.lines[0..corrected.len]);
    const exact = try anchorMatches(source ++ "export const messageLogs = [];", "const messageLogs");
    try t.expectEqualSlices(u32, &.{5}, exact.lines[0..exact.len]);
    try t.expectError(error.ExcerptAnchorMissing, anchorMatches(source, "const messageLogs = incoming"));
}

test "source excerpts cap requested lines and preserve the last line without a newline" {
    const t = std.testing;
    try t.expectError(error.InvalidExcerptRange, excerptRange(5, 2));
    const bounded = try excerptRange(20, 200);
    try t.expectEqual(@as(u32, 139), bounded.end);
    try t.expect(bounded.clipped);
    const excerpt = try excerptLines("one\ntwo\nthree", try excerptRange(2, 4));
    try t.expectEqualStrings("two\nthree", excerpt.text);
    try t.expectEqual(@as(u32, 3), excerpt.end);
    try t.expect(!excerpt.more);
    try t.expect((try excerptLines("one\ntwo\nthree", try excerptRange(2, 2))).more);
    try t.expectError(error.ExcerptPastEnd, excerptLines("one\n", try excerptRange(2, null)));
}

test "an exact source anchor fetches a declaration beyond the first excerpt" {
    const t = std.testing;
    const source = io.repeat("// prefix\n", 180) ++ "function parseId(value: unknown) {\n  return value;\n}\n" ++ io.repeat("// suffix\n", 100);
    const matches = try anchorMatches(source, "function parseId(");
    try t.expectEqualSlices(u32, &.{181}, matches.lines[0..matches.len]);
    const excerpt = try excerptLines(source, try excerptRange(matches.lines[0] - 6, matches.lines[0] + 80));
    try t.expect(std.mem.indexOf(u8, excerpt.text, "return value;") != null);
    const repeated = try anchorMatches(source, "// prefix");
    try t.expect(repeated.limited);
    try t.expectEqual(@as(usize, max_anchor_matches), repeated.len);
    try t.expectError(error.ExcerptAnchorMissing, anchorMatches(source, "function absent("));
}

test "changed lines read hunk headers and fall back when Git cannot finish" {
    const t = std.testing;
    const bin = "/usr/bin/git";
    std.Io.Dir.accessAbsolute(io.system(), bin, .{}) catch return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), path) catch {};
    var dir = try std.Io.Dir.openDirAbsolute(io.system(), path, .{});
    defer dir.close(io.system());
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_AUTHOR_NAME", "Talos fixture");
    try env.put("GIT_AUTHOR_EMAIL", "talos@example.invalid");
    try env.put("GIT_COMMITTER_NAME", "Talos fixture");
    try env.put("GIT_COMMITTER_EMAIL", "talos@example.invalid");
    const git: Git = .{
        .cmd = .{ .a = a, .env = &env, .cwd = path, .dir = dir },
        .bin = bin,
        .gh = "/bin/false",
        .object_cache = .{ .a = a, .root = dir, .repo = .{ .name = "example/repo", .login = "reviewer" } },
    };
    _ = try git.cmd.run(&.{ bin, "init", "--bare", "--template=", path }, "", 10);
    var commits: [2][]const u8 = undefined;
    for (&commits, [_][]const u8{ "1\n2\n3\n4\n5\n6\n7\n", "1\n2\n3\nfour\n5\n6\n7\n" }) |*commit, content| {
        const blob = io.trim(u8, try git.git(path, &.{ "hash-object", "-w", "--stdin" }, content), "\n");
        const tree = io.trim(u8, try git.git(path, &.{"mktree"}, try io.fmt(a, "100644 blob {s}\ta.zig\n", .{blob})), "\n");
        commit.* = io.trim(u8, try git.git(path, &.{ "commit-tree", tree, "-m", "fixture" }, ""), "\n");
    }
    const patch = (try git.readChangedLines(path, commits[0], commits[1], 4096)).?;
    try t.expect(std.mem.indexOf(u8, patch, "+++ b/a.zig\n@@ -4 +4 @@") != null);
    try t.expect(std.mem.indexOf(u8, patch, "\n 3\n") == null);
    try t.expectEqual(null, try git.readChangedLines(path, commits[0], commits[1], 16));
    try t.expectEqual(null, try git.readChangedLines(path, "cccccccccccccccccccccccccccccccccccccccc", commits[1], 4096));
    try t.expectEqual(null, try git.readChangedLines(path, "not-a-commit", commits[1], 4096));
}
