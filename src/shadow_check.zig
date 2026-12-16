//! Shadow checks: a person marks each shadow would-approve right or wrong, so
//! the shadow approval gate has labelled examples before it can go live. Items
//! are live verdicts the gate would have approved, including the configured
//! account's own PRs, and replay candidates imported from a file. Nothing here
//! posts to GitHub.
const std = @import("std");
const core = @import("core.zig");
const io = @import("io.zig");
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");
const review_queue = @import("review_queue.zig");
const A = io.A;
const eqi = std.ascii.eqlIgnoreCase;

/// Checked would-approves needed before the shadow gate can go live.
pub const goal = 30;
const max_file_bytes = 16 * 1024 * 1024;
// The page limits a note to 500 characters, at most four bytes each.
const max_note_bytes = 2000;

pub const Source = enum { live, replay };
pub const Gap = struct { engine: core.Engine, blocking: []const []const u8, nonblocking: []const []const u8 };
pub const Delivery = struct { path: []const u8, state: enum { whole, partial, unseen } };

/// One would-approve, in the shape `talos shadow-candidates import` reads.
/// Every field but `note` is required. Unknown fields are rejected.
pub const Candidate = struct {
    repo: []const u8,
    number: u32,
    head: []const u8,
    title: []const u8,
    author: []const u8,
    url: []const u8,
    // The Talos commit that produced the verdict. Empty for a live verdict,
    // which records no build.
    build: []const u8,
    event: core.Event,
    blockers: []const review_queue.Blocker,
    causes: []const core.InsufficientCause,
    shadow_material_complete: bool,
    shadow_clean: bool,
    shadow_would_approve: bool,
    own_pr_would_approve: bool,
    gaps: []const Gap,
    findings: []const store.Store.PostedFinding,
    delivery: []const Delivery,
    note: ?[]const u8 = null,
};

pub const Check = struct { right: bool, note: ?[]const u8, at: i64 };

pub const Item = struct {
    source: Source,
    // When Talos saved a live verdict. Zero for a replay.
    at: i64,
    // A live verdict keeps its gap text only while the PR's saved result
    // still holds it.
    gaps_stored: bool = true,
    candidate: Candidate,
    check: ?Check = null,
    evidence: []const u8 = "",

    // Title changes and missing author lookups do not change a verdict.
    fn fingerprint(self: Item, a: A) ![]const u8 {
        var candidate = self.candidate;
        candidate.title = "";
        candidate.author = "";
        const bytes = try io.json(a, .{ .source = self.source, .at = self.at, .gaps_stored = self.gaps_stored, .candidate = candidate });
        defer a.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return io.fmt(a, "{x}", .{&digest});
    }
};

pub const Snapshot = struct { at: i64, goal: usize, checked: usize, right: usize, wrong: usize, items: []const Item };

fn pullUrl(a: A, repo: []const u8, number: u32) ![]const u8 {
    return io.fmt(a, "https://github.com/{s}/pull/{d}", .{ repo, number });
}

/// What a check answers: one would-approve from one source and build.
const Key = struct {
    source: Source,
    repo: []const u8,
    number: u32,
    head: []const u8,
    build: []const u8,

    fn of(source: Source, candidate: Candidate) Key {
        return .{ .source = source, .repo = candidate.repo, .number = candidate.number, .head = candidate.head, .build = candidate.build };
    }

    fn eql(self: Key, other: Key) bool {
        return self.source == other.source and self.number == other.number and eqi(self.repo, other.repo) and
            std.mem.eql(u8, self.head, other.head) and std.mem.eql(u8, self.build, other.build);
    }
};

/// Why `candidate` cannot be imported, or null when it can.
fn invalid(a: A, candidate: Candidate) !?[]const u8 {
    if (!core.validRepoName(candidate.repo)) return "repo is not OWNER/REPO";
    if (candidate.number == 0 or candidate.number > std.math.maxInt(i32)) return "number is not a PR number";
    if (!core.validOid(candidate.head)) return "head is not a 40-character lowercase commit sha";
    if (!core.validOid(candidate.build)) return "build is not a 40-character lowercase commit sha";
    if (!std.mem.eql(u8, candidate.url, try pullUrl(a, candidate.repo, candidate.number))) return "url is not https://github.com/REPO/pull/NUMBER";
    if (candidate.title.len == 0 or candidate.author.len == 0) return "title and author must not be empty";
    if (!candidate.shadow_would_approve and !candidate.own_pr_would_approve) return "neither shadow_would_approve nor own_pr_would_approve is true";
    return null;
}

pub const Parsed = union(enum) { candidates: []const Candidate, invalid: []const u8 };

/// Read a JSON array of candidates. Any invalid candidate rejects the file.
pub fn parseCandidates(a: A, bytes: []const u8) !Parsed {
    const strict: std.json.ParseOptions = .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always };
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, strict) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .invalid = try io.fmt(a, "the file is not strict JSON ({s})", .{@errorName(err)}) },
    };
    if (root != .array) return .{ .invalid = "the file must hold a JSON array of candidates" };
    const fields = std.meta.fieldNames(Candidate);
    const candidates = try a.alloc(Candidate, root.array.items.len);
    for (root.array.items, candidates, 0..) |value, *candidate, index| {
        if (value != .object) return .{ .invalid = try io.fmt(a, "candidate {d}: not an object", .{index}) };
        var keys = value.object.iterator();
        while (keys.next()) |field| {
            for (fields) |name| {
                if (std.mem.eql(u8, name, field.key_ptr.*)) break;
            } else return .{ .invalid = try io.fmt(a, "candidate {d}: unknown field \"{s}\"", .{ index, field.key_ptr.* }) };
        }
        for (fields) |name| {
            if (!std.mem.eql(u8, name, "note") and !value.object.contains(name))
                return .{ .invalid = try io.fmt(a, "candidate {d}: missing field \"{s}\"", .{ index, name }) };
        }
        candidate.* = std.json.parseFromValueLeaky(Candidate, a, value, strict) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{ .invalid = try io.fmt(a, "candidate {d}: {s}", .{ index, @errorName(err) }) },
        };
        if (try invalid(a, candidate.*)) |reason| return .{ .invalid = try io.fmt(a, "candidate {d} ({s} #{d}): {s}", .{ index, candidate.repo, candidate.number, reason }) };
        for (candidates[0..index], 0..) |earlier, other| {
            if (Key.of(.replay, earlier).eql(.of(.replay, candidate.*)))
                return .{ .invalid = try io.fmt(a, "candidates {d} and {d} share repo, number, head and build", .{ other, index }) };
        }
    }
    return .{ .candidates = candidates };
}

/// Import a candidate file. The CLI is the only writer of the candidate table.
pub fn importFile(a: A, db: store.Store, path: []const u8, now: i64) !Parsed {
    const bytes = try io.readFile(std.Io.Dir.cwd(), a, path, max_file_bytes);
    const parsed = try parseCandidates(a, bytes);
    const candidates = switch (parsed) {
        .candidates => |list| list,
        .invalid => return parsed,
    };
    const rows = try a.alloc(store.ShadowCandidate, candidates.len);
    for (rows, candidates) |*row, candidate| {
        row.* = .{ .repo = candidate.repo, .pr = candidate.number, .head = candidate.head, .build = candidate.build, .payload = try io.json(a, candidate) };
    }
    try db.importShadowCandidates(rows, now);
    return parsed;
}

const Counted = struct { key: Key, shown: []const u8, evidence: []const u8, check: Check };

/// The latest check per item, from every shadow check ever recorded.
fn latestChecks(a: A, rows: []const store.ShadowCheck) ![]const Counted {
    var latest: std.ArrayList(Counted) = .empty;
    const Shown = struct { source: Source, candidate: struct { build: []const u8 }, evidence: ?[]const u8 = null };
    var remaining = rows.len;
    next: while (remaining != 0) {
        remaining -= 1;
        const row = rows[remaining];
        const shown = io.parse(a, Shown, row.shown) catch continue;
        const key: Key = .{ .source = shown.source, .repo = row.repo, .number = row.pr, .head = row.head, .build = shown.candidate.build };
        for (latest.items) |seen| {
            if (seen.key.eql(key)) continue :next;
        }
        // Only checks saved before evidence IDs need the full item again.
        const evidence = shown.evidence orelse try (io.parse(a, Item, row.shown) catch continue).fingerprint(a);
        try latest.append(a, .{
            .key = key,
            .shown = row.shown,
            .evidence = evidence,
            .check = .{ .right = row.right, .note = row.note, .at = row.at },
        });
    }
    return latest.items;
}

fn savedExplanation(saved: core.Result, head: []const u8, at: i64) ?core.Explanation {
    if (std.mem.eql(u8, saved.commit_id, head)) if (saved.explanation) |detail| {
        if (detail.at == at) return detail;
    };
    for (saved.history) |prior| {
        const detail = prior.explanation orelse continue;
        if (std.mem.eql(u8, prior.commit_id, head) and detail.at == at) return detail;
    }
    return null;
}

fn liveItems(a: A, state: store.State, reviews: []const store.Store.ShadowReview) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    for (reviews) |review| {
        const verdict = review.verdict;
        const detail = if (review.saved) |saved| savedExplanation(saved, verdict.head, verdict.at) else null;
        var gaps: []const Gap = &.{};
        if (detail) |found| {
            const split = try a.alloc(Gap, found.coverage.reviewers.len);
            for (split, found.coverage.reviewers) |*gap, reviewer| {
                gap.* = .{ .engine = reviewer.engine, .blocking = try review_queue.blockingGaps(a, reviewer.gaps, reviewer.nonblocking_gaps), .nonblocking = reviewer.nonblocking_gaps };
            }
            gaps = split;
        }
        var author: []const u8 = "";
        for (state.entries) |entry| {
            if (!eqi(entry.repo.name, verdict.repo)) continue;
            for (entry.seen) |pull| {
                if (pull.number == verdict.pr) author = pull.author;
            }
            // Only the configured account's own PRs can set this flag.
            if (author.len == 0 and verdict.own_pr_would_approve) author = entry.repo.login;
        }
        try items.append(a, .{
            .source = .live,
            .at = verdict.at,
            .gaps_stored = detail != null,
            .candidate = .{
                .repo = verdict.repo,
                .number = verdict.pr,
                .head = verdict.head,
                .title = if (verdict.title.len != 0) verdict.title else if (detail) |found| found.title else "",
                .author = author,
                .url = try pullUrl(a, verdict.repo, verdict.pr),
                .build = "",
                .event = verdict.event,
                .blockers = if (detail) |found| found.blockers else &.{},
                .causes = verdict.insufficient_causes,
                .shadow_material_complete = verdict.shadow_material_complete,
                .shadow_clean = verdict.shadow_clean,
                .shadow_would_approve = verdict.shadow_would_approve,
                .own_pr_would_approve = verdict.own_pr_would_approve,
                .gaps = gaps,
                .findings = review.findings,
                .delivery = &.{},
            },
        });
    }
    return items.items;
}

/// Unchecked items first. Then live verdicts newest first, then replays.
fn order(_: void, left: Item, right: Item) bool {
    if ((left.check == null) != (right.check == null)) return left.check == null;
    if (left.at != right.at) return left.at > right.at;
    return switch (std.mem.order(u8, left.candidate.repo, right.candidate.repo)) {
        .lt => true,
        .gt => false,
        .eq => left.candidate.number < right.candidate.number,
    };
}

pub fn snapshot(a: A, db: store.Store, now: i64) !Snapshot {
    const conn = try sqlite.Db.open(a, db.dir);
    defer conn.close();
    try conn.beginRead();
    errdefer conn.rollback();
    const data = try db.shadowData(conn);
    try conn.commit();
    return assemble(a, data, now);
}

fn assemble(a: A, data: store.Store.ShadowData, now: i64) !Snapshot {
    const live = try liveItems(a, data.state, data.reviews);
    var items: std.ArrayList(Item) = .empty;
    try items.appendSlice(a, live);
    // Import was strict. A payload written by another build is read leniently
    // or skipped, so one row never takes the list down.
    for (data.candidates) |payload| {
        const candidate = io.parse(a, Candidate, payload) catch continue;
        try items.append(a, .{ .source = .replay, .at = 0, .candidate = candidate });
    }
    const checks = try latestChecks(a, data.checks);
    for (items.items) |*item| item.evidence = try item.fingerprint(a);
    var checked: usize = 0;
    var right: usize = 0;
    // Retain historical checks when the verdict ages out, but a replacement
    // under the same key needs a new check if the evidence changed.
    count: for (checks) |counted| {
        for (items.items) |*item| {
            if (!counted.key.eql(.of(item.source, item.candidate))) continue;
            // Saved review history is bounded. Recover only the missing
            // explanation from the same verdict, never its later findings.
            if (item.source == .live and !item.gaps_stored) {
                const prior = io.parse(a, Item, counted.shown) catch continue :count;
                if (prior.at == item.at and prior.gaps_stored) {
                    item.candidate.gaps = prior.candidate.gaps;
                    item.candidate.blockers = prior.candidate.blockers;
                    item.gaps_stored = true;
                    item.evidence = try item.fingerprint(a);
                }
            }
            if (!std.mem.eql(u8, counted.evidence, item.evidence)) continue :count;
            item.check = counted.check;
            break;
        }
        checked += 1;
        if (counted.check.right) right += 1;
    }
    std.mem.sort(Item, items.items, {}, order);
    return .{ .at = now, .goal = goal, .checked = checked, .right = right, .wrong = checked - right, .items = items.items };
}

/// A dashboard request to mark one listed would-approve right or wrong.
pub const Request = struct {
    evidence: []const u8,
    verdict: enum { right, wrong },
    note: ?[]const u8 = null,

    pub fn parse(a: A, body: []const u8) !Request {
        const input = std.json.parseFromSliceLeaky(Request, a, body, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch
            return error.BadShadowCheckRequest;
        if (input.evidence.len != 64) return error.BadShadowCheckRequest;
        if (input.note) |note| if (note.len > max_note_bytes) return error.BadShadowCheckRequest;
        return input;
    }
};

/// Record a person's check on a listed item, with the item as shown. Takes no
/// GitHub client: a shadow check is local only.
pub fn record(a: A, db: store.Store, input: Request, now: i64) !Item {
    // An import or a fresh verdict must not replace the item between
    // checking its evidence and saving the decision.
    const conn = try sqlite.Db.open(a, db.dir);
    defer conn.close();
    try conn.beginWrite();
    errdefer conn.rollback();
    var item = for ((try assemble(a, try db.shadowData(conn), now)).items) |item| {
        if (std.mem.eql(u8, item.evidence, input.evidence)) break item;
    } else return error.NotAShadowCandidate;
    item.check = null;
    const trimmed = if (input.note) |note| std.mem.trim(u8, note, " \t\r\n") else "";
    try store.Store.recordShadowCheck(conn, .{
        .repo = item.candidate.repo,
        .pr = item.candidate.number,
        .head = item.candidate.head,
        .right = input.verdict == .right,
        .note = if (trimmed.len != 0) trimmed else null,
        .build = review_queue.build,
        .shown = try io.json(a, item),
        .at = now,
    });
    try conn.commit();
    return item;
}

const t = std.testing;
const epoch: i64 = 1_765_000_000;
const head_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const head_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const build_a = "1111111111111111111111111111111111111111";
const build_b = "2222222222222222222222222222222222222222";
const test_repo: core.Repo = .{ .name = "example/repo", .login = "reviewer", .comments = true, .approvals = true };

fn candidateJson(a: A, build: []const u8, title: []const u8) ![]const u8 {
    return io.fmt(a,
        \\{{"repo":"example/repo","number":42,"head":"{s}","title":"{s}","author":"author",
        \\"url":"https://github.com/example/repo/pull/42","build":"{s}","event":"APPROVE",
        \\"blockers":[],"causes":[],"shadow_material_complete":true,"shadow_clean":true,
        \\"shadow_would_approve":true,"own_pr_would_approve":false,
        \\"gaps":[{{"engine":"codex","blocking":[],"nonblocking":["Docs not shown."]}}],
        \\"findings":[{{"severity":"P3","path":"src/retry.zig","line":12,"body":"Name the bound."}}],
        \\"delivery":[{{"path":"src/retry.zig","state":"whole"}},{{"path":"src/caller.zig","state":"unseen"}}],
        \\"note":"replayed on the current build"}}
    , .{ head_a, title, build });
}

fn wouldApprove(at: i64, shadow: bool, own: bool) core.Explanation {
    return .{
        .at = at,
        .title = "Retry the cursor",
        .followup_id = null,
        .base = .{ .oid = head_b, .ref = "main" },
        .merge_base = head_b,
        .route = .regular,
        .blockers = if (own) &.{.own_pr} else &.{.approvals_disabled},
        .coverage = .{
            .complete = true,
            .snapshot_limited = false,
            .snapshot_reasons = &.{},
            .supplemental_limited = false,
            .truncated_threads = 0,
            .omitted_findings = 0,
            .reviewers = &.{.{ .engine = .codex, .complete = true, .gaps = &.{ "Caller not shown.", "Docs not shown." }, .nonblocking_gaps = &.{"Docs not shown."} }},
            .material_complete = shadow or own,
            .shadow_clean = shadow or own,
            .shadow_would_approve = shadow,
            .own_pr_would_approve = own,
        },
        .synthesis_provider = null,
        .synthesis_summary = null,
        .evidence_requests = &.{},
        .onchain_observations = &.{},
        .publication = .local,
        .disposition = .repository_policy,
    };
}

const Fixture = struct {
    a: A,
    root: []const u8,
    db: store.Store,
    state: store.State,

    fn init(a: A) !Fixture {
        const root = try io.temp(a);
        const db = try store.Store.open(a, root);
        const seen = try a.dupe(core.Seen, &.{.{ .number = 42, .head = head_a, .title = "Retry the cursor", .author = "author" }});
        const entries = try a.dupe(core.Entry, &.{.{ .repo = test_repo, .seen = seen }});
        return .{ .a = a, .root = root, .db = db, .state = .{ .entries = entries } };
    }

    fn deinit(self: *Fixture) void {
        self.db.dir.close(io.system());
        std.Io.Dir.cwd().deleteTree(io.system(), self.root) catch {};
    }

    fn save(self: *Fixture, number: u32, head: []const u8, detail: core.Explanation, findings: []const core.LoggedFinding) !void {
        const result: core.Result = .{ .commit_id = head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = detail };
        try self.db.saveResultAndState(test_repo.name, number, result, &self.state, .{ .head = head, .findings = findings });
    }

    fn import(self: *Fixture, json: []const u8) !Parsed {
        const path = try std.fs.path.join(self.a, &.{ self.root, "candidates.json" });
        try io.write(self.db.dir, "candidates.json", json);
        return importFile(self.a, self.db, path, epoch);
    }

    fn snap(self: *Fixture) !Snapshot {
        return snapshot(self.a, self.db, epoch + 500);
    }

    fn check(self: *Fixture, body: []const u8, now: i64) !Item {
        return record(self.a, self.db, try Request.parse(self.a, body), now);
    }
};

test "candidate import rejects unknown, missing, and malformed fields and replaces by key" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    const valid = try candidateJson(a, build_a, "Retry the cursor");

    const Case = struct { from: []const u8, to: []const u8, reason: []const u8 };
    for ([_]Case{
        .{ .from = "\"note\":", .to = "\"extra\":true,\"note\":", .reason = "candidate 0: unknown field \"extra\"" },
        .{ .from = "\"author\":\"author\",", .to = "", .reason = "candidate 0: missing field \"author\"" },
        .{ .from = "\"state\":\"whole\"", .to = "\"state\":\"whole\",\"seen\":true", .reason = "candidate 0: UnknownField" },
        .{ .from = "\"engine\":\"codex\"", .to = "\"engine\":\"gpt\"", .reason = "candidate 0: InvalidEnumTag" },
        .{ .from = "\"severity\":\"P3\"", .to = "\"severity\":\"P9\"", .reason = "candidate 0: InvalidEnumTag" },
        .{ .from = head_a, .to = "abc", .reason = "candidate 0 (example/repo #42): head is not a 40-character lowercase commit sha" },
        .{ .from = build_a, .to = "unknown", .reason = "candidate 0 (example/repo #42): build is not a 40-character lowercase commit sha" },
        .{ .from = "pull/42", .to = "pull/43", .reason = "candidate 0 (example/repo #42): url is not https://github.com/REPO/pull/NUMBER" },
        .{ .from = "\"shadow_would_approve\":true", .to = "\"shadow_would_approve\":false", .reason = "candidate 0 (example/repo #42): neither shadow_would_approve nor own_pr_would_approve is true" },
        .{ .from = "\"title\":\"Retry the cursor\",", .to = "\"title\":\"Retry the cursor\",\"title\":\"Again\",", .reason = "the file is not strict JSON (DuplicateField)" },
    }) |case| {
        const broken = try std.mem.replaceOwned(u8, a, valid, case.from, case.to);
        const parsed = try fixture.import(try io.fmt(a, "[{s}]", .{broken}));
        try t.expectEqualStrings(case.reason, parsed.invalid);
    }
    try t.expectEqualStrings("the file must hold a JSON array of candidates", (try fixture.import(valid)).invalid);
    try t.expectEqualStrings("candidates 0 and 1 share repo, number, head and build", (try fixture.import(try io.fmt(a, "[{s},{s}]", .{ valid, valid }))).invalid);
    // One bad candidate rejects the whole file.
    const bad = try std.mem.replaceOwned(u8, a, valid, "pull/42", "pull/1");
    try t.expect((try fixture.import(try io.fmt(a, "[{s},{s}]", .{ try candidateJson(a, build_b, "Other"), bad }))) == .invalid);
    try t.expectEqual(@as(usize, 0), (try fixture.snap()).items.len);

    try t.expectEqual(@as(usize, 1), (try fixture.import(try io.fmt(a, "[{s}]", .{valid}))).candidates.len);
    var items = (try fixture.snap()).items;
    try t.expectEqual(@as(usize, 1), items.len);
    const item = items[0];
    try t.expectEqual(.replay, item.source);
    try t.expectEqualStrings(build_a, item.candidate.build);
    try t.expectEqualStrings("Docs not shown.", item.candidate.gaps[0].nonblocking[0]);
    try t.expectEqual(.P3, item.candidate.findings[0].severity);
    try t.expectEqual(.unseen, item.candidate.delivery[1].state);
    try t.expectEqualStrings("replayed on the current build", item.candidate.note.?);

    // Same repo, number, head and build replaces. Another build is another candidate.
    _ = try fixture.import(try io.fmt(a, "[{s},{s}]", .{ try candidateJson(a, build_a, "Retitled"), try candidateJson(a, build_b, "Retry the cursor") }));
    items = (try fixture.snap()).items;
    try t.expectEqual(@as(usize, 2), items.len);
    for (items) |listed| {
        if (std.mem.eql(u8, listed.candidate.build, build_a)) try t.expectEqualStrings("Retitled", listed.candidate.title);
    }
}

test "live would-approves list once per head with stored gaps and posted findings" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    const posted: core.LoggedFinding = .{ .severity = .P3, .path = "src/retry.zig", .line = 9, .body = "Name the bound.", .published = .@"inline" };
    const local: core.LoggedFinding = .{ .severity = .P2, .path = "src/retry.zig", .line = 20, .body = "Kept local.", .published = .local };
    try fixture.save(42, head_a, wouldApprove(epoch + 10, true, false), &.{ posted, local });
    try fixture.save(42, head_a, wouldApprove(epoch + 20, true, false), &.{});
    // A later verdict that would not approve leaves the call the gate made.
    try fixture.save(42, head_a, wouldApprove(epoch + 30, false, false), &.{});
    // Neither flag: never listed.
    try fixture.save(7, head_b, wouldApprove(epoch + 40, false, false), &.{});
    // The configured account's own PR: checkable, never approvable.
    try fixture.save(9, head_b, wouldApprove(epoch + 50, false, true), &.{});

    const snap = try fixture.snap();
    try t.expectEqual(@as(usize, 2), snap.items.len);
    const own = snap.items[0];
    try t.expectEqual(@as(u32, 9), own.candidate.number);
    try t.expect(own.candidate.own_pr_would_approve and !own.candidate.shadow_would_approve);
    try t.expectEqualStrings("reviewer", own.candidate.author);
    const item = snap.items[1];
    try t.expectEqual(.live, item.source);
    try t.expectEqual(epoch + 20, item.at);
    try t.expectEqualStrings("", item.candidate.build);
    try t.expectEqualStrings("author", item.candidate.author);
    try t.expectEqualStrings("https://github.com/example/repo/pull/42", item.candidate.url);
    try t.expect(item.gaps_stored);
    try t.expectEqualStrings("Caller not shown.", item.candidate.gaps[0].blocking[0]);
    try t.expectEqualStrings("Docs not shown.", item.candidate.gaps[0].nonblocking[0]);
    try t.expectEqual(@as(usize, 1), item.candidate.findings.len);
    try t.expectEqualStrings("Name the bound.", item.candidate.findings[0].body);
    try t.expectEqual(@as(usize, 0), item.candidate.delivery.len);

    _ = try record(a, fixture.db, .{ .evidence = item.evidence, .verdict = .right }, epoch + 60);
    // Checked evidence survives eviction. Unchecked verdicts retain only their flags.
    for (0..8) |index| try fixture.save(42, head_b, wouldApprove(epoch + 100 + @as(i64, @intCast(index)), false, false), &.{});
    for (0..8) |index| try fixture.save(9, head_a, wouldApprove(epoch + 100 + @as(i64, @intCast(index)), false, false), &.{});
    const aged = try fixture.snap();
    try t.expectEqual(@as(usize, 1), aged.checked);
    for (aged.items) |listed| {
        if (listed.candidate.number == 42) {
            try t.expect(listed.check.?.right);
            try t.expectEqualStrings(item.evidence, listed.evidence);
            try t.expectEqualStrings("Caller not shown.", listed.candidate.gaps[0].blocking[0]);
        } else try t.expect(!listed.gaps_stored);
    }
}

test "shadow checks store the item shown, count toward 30, and stay out of the queue" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.deinit();
    try fixture.save(42, head_a, wouldApprove(epoch + 10, true, false), &.{});
    _ = try fixture.import(try io.fmt(a, "[{s},{s}]", .{ try candidateJson(a, build_a, "Retry the cursor"), try candidateJson(a, build_b, "Retry the cursor") }));
    try t.expectEqual(@as(usize, 3), (try fixture.snap()).items.len);

    var live_body: []const u8 = "";
    var replay_a: []const u8 = "";
    var replay_b: []const u8 = "";
    for ((try fixture.snap()).items) |item| {
        if (item.source == .live) {
            live_body = try io.json(a, .{ .evidence = item.evidence, .verdict = "wrong", .note = "  Missed the caller.  " });
        } else {
            const body = try io.json(a, .{ .evidence = item.evidence, .verdict = "right" });
            if (std.mem.eql(u8, item.candidate.build, build_a)) replay_a = body else replay_b = body;
        }
    }
    const shown = try fixture.check(live_body, epoch + 600);
    try t.expectEqual(.live, shown.source);
    _ = try fixture.check(replay_a, epoch + 601);
    _ = try fixture.check(replay_b, epoch + 602);

    const rows = try fixture.db.shadowChecks();
    try t.expectEqual(@as(usize, 3), rows.len);
    try t.expect(!rows[0].right);
    try t.expectEqualStrings("Missed the caller.", rows[0].note.?);
    try t.expectEqualStrings(review_queue.build, rows[0].build);
    try t.expectEqual(epoch + 600, rows[0].at);
    const saved = try io.parse(a, Item, rows[0].shown);
    try t.expectEqual(.live, saved.source);
    try t.expectEqualStrings("Caller not shown.", saved.candidate.gaps[0].blocking[0]);
    try t.expect(saved.check == null);
    try t.expectEqualStrings(build_a, (try io.parse(a, Item, rows[1].shown)).candidate.build);

    var snap = try fixture.snap();
    try t.expectEqual(@as(usize, 3), snap.checked);
    try t.expectEqual(@as(usize, 2), snap.right);
    try t.expectEqual(@as(usize, 1), snap.wrong);
    try t.expectEqual(@as(usize, goal), snap.goal);
    for (snap.items) |item| try t.expect(item.check != null);

    // A second call on the same item replaces the first in the count.
    _ = try fixture.check(try std.mem.replaceOwned(u8, a, live_body, "wrong", "right"), epoch + 700);
    snap = try fixture.snap();
    try t.expectEqual(@as(usize, 3), snap.checked);
    try t.expectEqual(@as(usize, 3), snap.right);
    // Prior builds stored the displayed item without an evidence ID.
    var legacy = rows[1];
    legacy.shown = try std.mem.replaceOwned(u8, a, legacy.shown, try io.fmt(a, ",\"evidence\":\"{s}\"", .{(try io.parse(a, Item, legacy.shown)).evidence}), "");
    try t.expect(std.mem.indexOf(u8, legacy.shown, "\"evidence\"") == null);
    {
        const conn = try sqlite.Db.open(a, fixture.db.dir);
        defer conn.close();
        try store.Store.recordShadowCheck(conn, legacy);
    }
    try t.expectEqual(@as(usize, 3), (try fixture.snap()).checked);

    // Re-importing a checked candidate keeps its check.
    _ = try fixture.import(try io.fmt(a, "[{s}]", .{try candidateJson(a, build_a, "Retitled")}));
    snap = try fixture.snap();
    try t.expectEqual(@as(usize, 3), snap.checked);
    for (snap.items) |item| try t.expect(item.check.?.right);

    // A stale page cannot label a replacement replay or a new verdict on the same head.
    const changed = try std.mem.replaceOwned(u8, a, try candidateJson(a, build_a, "Retitled"), "Name the bound.", "Handle the error.");
    _ = try fixture.import(try io.fmt(a, "[{s}]", .{changed}));
    try fixture.save(42, head_a, wouldApprove(epoch + 800, true, false), &.{});
    snap = try fixture.snap();
    try t.expectEqual(@as(usize, 1), snap.checked);
    try t.expectEqual(@as(usize, 1), snap.right);
    try t.expectEqual(@as(usize, 0), snap.wrong);
    for (snap.items) |item| try t.expectEqual(std.mem.eql(u8, item.candidate.build, build_b), item.check != null);
    try t.expectError(error.NotAShadowCandidate, fixture.check(replay_a, epoch + 900));
    try t.expectError(error.NotAShadowCandidate, fixture.check(live_body, epoch + 900));

    const prefix = "{\"evidence\":\"" ++ io.repeat("a", 64) ++ "\",";
    for ([_][]const u8{
        "{\"verdict\":\"right\"}",
        prefix ++ "\"verdict\":\"approve\"}",
        prefix ++ "\"verdict\":\"right\",\"post\":true}",
        prefix ++ "\"verdict\":\"right\",\"note\":\"" ++ io.repeat("x", 2001) ++ "\"}",
    }) |body| try t.expectError(error.BadShadowCheckRequest, Request.parse(a, body));

    // Queue reads skip shadow checks, and a queue decision on the same head is still allowed.
    try t.expectEqual(@as(usize, 0), (try fixture.db.decisions(0)).len);
    try t.expectEqual(@as(usize, 0), (try fixture.db.dueApprovals()).len);
    _ = try fixture.db.recordDecision(.{ .repo = test_repo.name, .pr = 42, .head = head_a, .kind = .coverage, .decision = .hold, .status = .recorded, .build = review_queue.build, .shown = "{}", .at = epoch + 900 }, null);
    try t.expectEqual(@as(usize, 1), (try fixture.db.decisions(0)).len);
}
