const std = @import("std");
const io = @import("io.zig");
const eq = io.eq;
const A = io.A;

pub const repo = "hyperlane-xyz/hyperlane-registry";
pub const name = "check-warp-deploy";
pub const workflow = ".github/workflows/" ++ name ++ ".yaml";
pub const step = "Check Warp Deploy";
pub const max_routes = 16;
pub const log_limit = 1024 * 1024;

pub const Job = struct {
    run: u64,
    job: u64,

    pub fn fromUrl(url: []const u8) ?Job {
        const prefix = "https://github.com/" ++ repo ++ "/actions/runs/";
        if (!std.mem.startsWith(u8, url, prefix)) return null;
        const ids = url[prefix.len..];
        const separator = std.mem.indexOf(u8, ids, "/job/") orelse return null;
        return .{
            .run = decimal(ids[0..separator]) orelse return null,
            .job = decimal(ids[separator + "/job/".len ..]) orelse return null,
        };
    }
};

fn decimal(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    for (text) |char| if (!std.ascii.isDigit(char)) return null;
    const value = std.fmt.parseInt(u64, text, 10) catch return null;
    return if (value != 0) value else null;
}

pub const Observation = struct {
    head: []const u8,
    base: []const u8,
    run_id: u64,
    job_id: u64,
    passed_onchain_and_config_sync: []const []const u8,

    pub fn matches(self: Observation, head: []const u8, base: []const u8, job: ?Job) bool {
        const current = job orelse return false;
        return current.run == self.run_id and current.job == self.job_id and
            eq(u8, head, self.head) and eq(u8, base, self.base);
    }
};

pub fn changedRoute(filename: []const u8) ?[]const u8 {
    const prefix = "deployments/warp_routes/";
    if (!std.mem.startsWith(u8, filename, prefix)) return null;
    const suffix = for ([_][]const u8{ "-deploy.yaml", "-config.yaml" }) |candidate| {
        if (std.mem.endsWith(u8, filename, candidate)) break candidate;
    } else return null;
    const route = filename[prefix.len .. filename.len - suffix.len];
    if (route.len == 0 or route.len > 128) return null;
    var parts = std.mem.splitScalar(u8, route, '/');
    for (0..2) |_| {
        const part = parts.next() orelse return null;
        if (part.len == 0) return null;
        for (part) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_' and char != '.') return null;
        }
    }
    return if (parts.next() == null) route else null;
}

pub const Interval = struct {
    start: []const u8,
    end: []const u8,

    pub fn contains(self: Interval, timestamp: []const u8) bool {
        if (self.start.len != 20 or self.end.len != 20 or timestamp.len != 20) return false;
        return std.mem.order(u8, self.start, timestamp) != .gt and std.mem.order(u8, timestamp, self.end) != .gt;
    }
};

pub const Comment = struct {
    id: u64,
    user: struct { login: []const u8, type: []const u8 },
    issue_url: []const u8,
    created_at: []const u8,
    updated_at: []const u8,
    body: []const u8,

    pub fn matches(self: Comment, issue_url: []const u8, interval: Interval) bool {
        return self.id != 0 and eq(u8, self.user.login, "hyper-gonk[bot]") and eq(u8, self.user.type, "Bot") and
            eq(u8, self.issue_url, issue_url) and interval.contains(self.updated_at);
    }
};

pub const Receipt = union(enum) {
    updated: Comment,
    created: u64,
};

pub fn receipt(a: A, logs: []const u8, number: u32, base: []const u8, head: []const u8, interval: Interval) !?Receipt {
    const invocation = try io.fmt(a, "##[group]Run ./scripts/check-warp-deploy.sh {s} {s}", .{ base, head });
    const issue_url = try io.fmt(a, "https://api.github.com/repos/" ++ repo ++ "/issues/{d}", .{number});
    const comment_url = try io.fmt(a, "https://github.com/" ++ repo ++ "/pull/{d}#issuecomment-", .{number});
    var lines = std.mem.tokenizeScalar(u8, logs, '\n');
    var expected_step = false;
    var summary_written = false;
    var found: ?Receipt = null;
    while (lines.next()) |line| {
        const separator = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        // GitHub logs use fractional UTC seconds. The API step timestamps are in whole seconds.
        if (separator < 20 or line[19] != '.' or line[separator - 1] != 'Z') continue;
        var second: [20]u8 = undefined;
        @memcpy(second[0..19], line[0..19]);
        second[19] = 'Z';
        if (!interval.contains(&second)) continue;
        const message = io.trim(u8, line[separator + 1 ..], "\r");
        if (std.mem.startsWith(u8, message, "##[group]Run ")) {
            expected_step = eq(u8, message, invocation);
            summary_written = false;
            continue;
        }
        if (!expected_step) continue;
        if (eq(u8, message, "Writing job summary to check_warp_deploy_summary.txt")) {
            summary_written = true;
            continue;
        }
        if (!summary_written) continue;
        const item: Receipt = if (std.mem.startsWith(u8, message, comment_url)) .{
            .created = decimal(message[comment_url.len..]) orelse continue,
        } else if (std.mem.startsWith(u8, message, "{")) updated: {
            // The runner may redact the GitHub App ID as bare asterisks in
            // the trailing metadata. The receipt fields precede that field.
            const app = std.mem.indexOf(u8, message, ",\"performed_via_github_app\":");
            const json = if (app) |index|
                try std.mem.concat(a, u8, &.{ message[0..index], "}" })
            else
                message;
            const comment = io.parse(a, Comment, json) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (!comment.matches(issue_url, interval) or std.mem.order(u8, comment.updated_at, &second) == .gt) continue;
            break :updated .{ .updated = comment };
        } else continue;
        if (found != null) return null;
        found = item;
    }
    return found;
}

pub fn passedRoutes(a: A, body: []const u8, expected: []const []const u8) ![]const []const u8 {
    if (body.len > 4096 or expected.len == 0 or expected.len > max_routes) return &.{};
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    var line = lines.next() orelse return &.{};
    if (eq(u8, line, "Check Warp Deploy Summary")) line = lines.next() orelse return &.{};
    if (!eq(u8, line, "## Check Warp Deploy Summary") or
        !eq(u8, lines.next() orelse "", "| Warp Route ID | On-Chain | Config Sync |") or
        !eq(u8, lines.next() orelse "", "|-|-|-|")) return &.{};
    var seen: std.StaticBitSet(max_routes) = .empty;
    var passed: [max_routes][]const u8 = undefined;
    var count: usize = 0;
    while (lines.next()) |row| {
        if (std.mem.startsWith(u8, row, "*Last updated: ")) break;
        var fields = std.mem.splitScalar(u8, row, '|');
        if (!eq(u8, fields.next() orelse return &.{}, "")) return &.{};
        const route = io.trim(u8, fields.next() orelse return &.{}, " ");
        const index = for (expected, 0..) |known, i| {
            if (eq(u8, known, route)) break i;
        } else return &.{};
        if (seen.isSet(index)) return &.{};
        seen.set(index);
        const onchain = io.trim(u8, fields.next() orelse return &.{}, " ");
        const sync = io.trim(u8, fields.next() orelse return &.{}, " ");
        if (!eq(u8, fields.next() orelse return &.{}, "") or fields.next() != null) return &.{};
        if (eq(u8, onchain, "✅") and eq(u8, sync, "✅")) {
            passed[count] = expected[index];
            count += 1;
        } else if (!((eq(u8, onchain, "N/A (skipped)") or eq(u8, onchain, "N/A (M0 exempt)")) and eq(u8, onchain, sync))) {
            // A failed route or an unknown format cannot match a successful job receipt.
            return &.{};
        }
    }
    if (seen.count() != expected.len or lines.next() != null) return &.{};
    return a.dupe([]const u8, passed[0..count]);
}

test "a logged comment receipt survives GitHub App redaction" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const interval: Interval = .{ .start = "2026-12-01T20:01:52Z", .end = "2026-12-01T20:08:43Z" };
    const log =
        \\2026-12-01T20:01:52.3854817Z ##[group]Run ./scripts/check-warp-deploy.sh base head
        \\2026-12-01T20:08:41.5716190Z Writing job summary to check_warp_deploy_summary.txt
        \\2026-12-01T20:08:43.3309084Z {"id":123,"user":{"login":"hyper-gonk[bot]","type":"Bot"},"issue_url":"https://api.github.com/repos/hyperlane-xyz/hyperlane-registry/issues/7","created_at":"2026-11-20T22:40:14Z","updated_at":"2026-12-01T20:08:42Z","body":"report","performed_via_github_app":{"id":***}}
    ;
    const observed = (try receipt(a, log, 7, "base", "head", interval)).?.updated;
    try t.expectEqual(@as(u64, 123), observed.id);
    try t.expectEqualStrings("report", observed.body);
    try t.expectEqual(null, try receipt(a, log, 8, "base", "head", interval));
    try t.expectEqual(null, try receipt(a, log, 7, "base", "new-head", interval));
    try t.expectEqual(null, try receipt(a, log, 7, "new-base", "head", interval));
    try t.expectEqual(null, try receipt(a, log, 7, "base", "head", .{
        .start = interval.start,
        .end = "2026-12-01T20:08:42Z",
    }));
}

test "a new comment ID comes from the pinned deployment check step" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const interval: Interval = .{ .start = "2026-12-01T20:01:52Z", .end = "2026-12-01T20:08:43Z" };
    const log =
        \\2026-12-01T20:01:52.3854817Z ##[group]Run ./scripts/check-warp-deploy.sh base head
        \\2026-12-01T20:08:41.5716190Z Writing job summary to check_warp_deploy_summary.txt
        \\2026-12-01T20:08:43.3309084Z https://github.com/hyperlane-xyz/hyperlane-registry/pull/7#issuecomment-123
    ;
    try t.expectEqual(@as(u64, 123), (try receipt(a, log, 7, "base", "head", interval)).?.created);
    const duplicate = log ++ "\n2026-12-01T20:08:43.6309084Z https://github.com/hyperlane-xyz/hyperlane-registry/pull/7#issuecomment-124";
    try t.expectEqual(null, try receipt(a, duplicate, 7, "base", "head", interval));
}

test "deployment evidence is restricted to exact reported routes with both checks" {
    const t = std.testing;
    const heading = "## Check Warp Deploy Summary\n| Warp Route ID | On-Chain | Config Sync |\n|-|-|-|\n";
    const end = "*Last updated: 2026-12-01 20:08:41 UTC*\n";
    const expected = &.{ "USDC/aevo", "WETH/aevo" };
    const success = "| USDC/aevo | ✅ | ✅ |\n";
    const skipped = "| WETH/aevo | N/A (skipped) | N/A (skipped) |\n";
    const result = try passedRoutes(t.allocator, heading ++ success ++ skipped ++ end, expected);
    defer t.allocator.free(result);
    try t.expectEqual(@as(usize, 1), result.len);
    try t.expectEqualStrings("USDC/aevo", result[0]);
    try t.expectEqual(@as(usize, 0), (try passedRoutes(t.allocator, heading ++ success ++ end, expected)).len);
    try t.expectEqual(@as(usize, 0), (try passedRoutes(t.allocator, heading ++ success ++ success ++ end, expected)).len);
    try t.expectEqual(@as(usize, 0), (try passedRoutes(t.allocator, heading ++ success ++ "| WETH/aevo | ❌ | ✅ |\n" ++ end, expected)).len);
    try t.expectEqual(@as(usize, 0), (try passedRoutes(t.allocator, heading ++ success ++ "| WETH/other | ✅ | ✅ |\n" ++ end, expected)).len);
}

test "only canonical workflow job links and route paths are accepted" {
    const t = std.testing;
    const url = "https://github.com/hyperlane-xyz/hyperlane-registry/actions/runs/12/job/34";
    try t.expectEqual(Job{ .run = 12, .job = 34 }, Job.fromUrl(url).?);
    try t.expectEqual(null, Job.fromUrl(url ++ "?query=1"));
    try t.expectEqual(null, Job.fromUrl("https://github.com/other/repo/actions/runs/12/job/34"));
    try t.expectEqualStrings("USDC/aevo-staging", changedRoute("deployments/warp_routes/USDC/aevo-staging-deploy.yaml").?);
    try t.expectEqual(null, changedRoute("deployments/warp_routes/USDC/other/aevo-deploy.yaml"));
    try t.expectEqual(null, changedRoute("scripts/check-warp-deploy.sh"));
}
