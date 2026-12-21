const std = @import("std");
const io = @import("io.zig");
const core = @import("core.zig");
const queue = @import("queue.zig");
const followup = @import("followup.zig");
const telemetry = @import("telemetry.zig");
const sqlite = @import("sqlite.zig");
const usage = @import("usage.zig");
const A = io.A;

pub const State = struct {
    version: u32 = 1,
    default_engines: []const core.Engine = &.{.codex},
    queue_budget: queue.Budget = .{},
    entries: []core.Entry = &.{},
    followups: []followup.Job = &.{},

    pub fn find(self: *State, repo: []const u8) ?*core.Entry {
        for (self.entries) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.repo.name, repo)) return entry;
        }
        return null;
    }

    pub fn add(self: *State, a: A, entry: core.Entry) !void {
        const entries = try a.alloc(core.Entry, self.entries.len + 1);
        @memcpy(entries[0..self.entries.len], self.entries);
        entries[self.entries.len] = entry;
        self.entries = entries;
    }
};

const StateSettings = struct {
    version: u32 = 1,
    default_engines: []const core.Engine = &.{.codex},
    queue_budget: queue.Budget = .{},
    followups: []followup.Job = &.{},

    fn validate(self: StateSettings, entries: []const core.Entry) !void {
        if (self.version != 1) return error.UnsupportedStateVersion;
        try core.validateEngines(self.default_engines);
        try self.queue_budget.validate(entries);
    }
};

const migration_key = "legacy_state_imported";
const state_key = "scheduler_state";
const pass_ttl = 7 * std.time.s_per_day;
const decision_columns = "id,repo,pr,head,kind,decision,thread_id,status,detail,github_review_id,build,shown,at,updated_at";

/// A person's call on a head in the human review queue. An approval moves
/// from requested to pending before the watcher posts it, then to verified,
/// refused, or unconfirmed. Every other decision is recorded locally.
pub const HumanDecision = struct {
    id: i64 = 0,
    repo: []const u8,
    pr: u32,
    head: []const u8,
    kind: Class,
    decision: Choice,
    thread_id: ?[]const u8 = null,
    status: Status,
    detail: ?[]const u8 = null,
    github_review_id: ?u64 = null,
    build: []const u8,
    // The queue item as the dashboard showed it, as JSON.
    shown: []const u8,
    at: i64,
    updated_at: i64 = 0,

    pub const Class = enum { coverage, threads };
    pub const Choice = enum { approve, hold, accept_decline, keep_open };
    pub const Status = enum { recorded, requested, pending, verified, refused, unconfirmed };

    /// Whether this decision still takes its head or thread out of the queue.
    pub fn settles(self: HumanDecision) bool {
        return self.status != .refused and self.status != .unconfirmed;
    }
};

/// A person's call on whether a shadow would-approve was right. Stored as a
/// `human_decision` row of kind `shadow_check`, which queue reads skip. Never
/// posted.
pub const ShadowCheck = struct {
    id: i64 = 0,
    repo: []const u8,
    pr: u32,
    head: []const u8,
    right: bool,
    // What Talos missed, in the person's words.
    note: ?[]const u8 = null,
    build: []const u8,
    // The shadow check item as the dashboard showed it, as JSON.
    shown: []const u8,
    at: i64,
};

/// An imported replay candidate, keyed by repo, PR, head and build.
pub const ShadowCandidate = struct { repo: []const u8, pr: u32, head: []const u8, build: []const u8, payload: []const u8 };

pub const PassClaim = union(enum) {
    cached: []const u8,
    claimed: [16]u8,
    busy: i64,
};

const RecentResults = struct {
    db: sqlite.Db,
    rows: sqlite.Statement,

    const Row = struct {
        repo: []const u8,
        number: u32,
        changed_at: i64,
        payload: []const u8,
    };

    /// The returned slices are valid until the next step or close.
    pub fn next(self: RecentResults) !?Row {
        if (!try self.rows.step()) return null;
        return .{
            .repo = self.rows.bytes(0),
            .number = std.math.cast(u32, self.rows.int(1)) orelse return error.InvalidDatabase,
            .changed_at = self.rows.int(2),
            .payload = self.rows.bytes(3),
        };
    }

    pub fn close(self: RecentResults) void {
        self.rows.close();
        self.db.close();
    }
};

pub const Store = struct {
    a: A,
    path: []const u8,
    dir: std.Io.Dir,

    pub fn open(a: A, path: []const u8) !Store {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfAny(u8, path, "\r\n") != null)
            return error.InvalidTalosHome;
        std.Io.Dir.createDirAbsolute(io.system(), path, .default_dir) catch |err| switch (err) {
            error.FileNotFound => {
                try std.Io.Dir.cwd().createDirPath(io.system(), std.fs.path.dirname(path) orelse return err);
                try std.Io.Dir.createDirAbsolute(io.system(), path, .default_dir);
            },
            error.PathAlreadyExists => {},
            else => return err,
        };
        var dir = try std.Io.Dir.openDirAbsolute(io.system(), path, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io.system());
        const stat = try dir.stat(io.system());
        if (stat.permissions.toMode() & 0o077 != 0) return error.TalosHomeMustBePrivate;
        const real_path = try dir.realPathFileAlloc(io.system(), ".", a);
        errdefer a.free(real_path);
        const store: Store = .{ .a = a, .path = real_path, .dir = dir };
        try store.migrate();
        return store;
    }

    fn migrate(self: Store) !void {
        const db = try self.connect();
        defer db.close();
        if (try db.hasSetting(migration_key)) return;
        try db.beginWrite();
        errdefer db.rollback();
        if (!try db.hasSetting(migration_key)) {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (try readLegacy(self.dir, a, "state.json", 16 * 1024 * 1024)) |data| {
                const state = try io.parse(a, State, data);
                try saveState(db, &state);
            }
            try importRepositories(db, self.dir);
            try telemetry.migrate(db, self.dir);
            try usage.migrate(db, self.dir);
            try db.setSetting(migration_key, "1");
        }
        try db.commit();
    }

    pub fn connect(self: Store) !sqlite.Db {
        return sqlite.Db.open(self.a, self.dir);
    }

    pub fn lock(self: Store) !std.Io.File {
        return self.exclusive("watch.lock");
    }

    pub fn batchLock(self: Store) !std.Io.File {
        return self.exclusive("review-batch.lock");
    }

    fn exclusive(self: Store, name: []const u8) !std.Io.File {
        const file = try self.dir.createFile(io.system(), name, .{ .truncate = false, .permissions = .fromMode(0o600) });
        errdefer file.close(io.system());
        if (!try file.tryLock(io.system(), .exclusive)) return error.AlreadyRunning;
        return file;
    }

    pub fn load(self: Store) !State {
        const db = try self.connect();
        defer db.close();
        return self.loadFrom(db);
    }

    pub fn loadFrom(self: Store, db: sqlite.Db) !State {
        try db.beginRead();
        errdefer db.rollback();
        const state = try loadState(db, self.a);
        try db.commit();
        return state;
    }

    pub fn readSettings(self: Store) !StateSettings {
        const db = try self.connect();
        defer db.close();
        const settings = (try loadSettings(db, self.a)) orelse return .{};
        try settings.validate(&.{});
        return settings;
    }

    pub fn save(self: Store, state: *const State) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        try saveState(db, state);
        try db.commit();
    }

    pub fn paused(self: Store, repo: []const u8) !bool {
        const db = try self.connect();
        defer db.close();
        return isPaused(db, repo);
    }

    pub fn pausedRepos(self: Store) ![]const []const u8 {
        const db = try self.connect();
        defer db.close();
        return self.pausedReposFrom(db);
    }

    pub fn pausedReposFrom(self: Store, db: sqlite.Db) ![]const []const u8 {
        const rows = try db.prepare("SELECT name FROM paused_repository");
        defer rows.close();
        var names: std.ArrayList([]const u8) = .empty;
        while (try rows.step()) try names.append(self.a, try self.a.dupe(u8, rows.bytes(0)));
        return names.toOwnedSlice(self.a);
    }

    fn isPaused(db: sqlite.Db, repo: []const u8) !bool {
        const row = try db.prepare("SELECT 1 FROM paused_repository WHERE name=?");
        defer row.close();
        try row.bind(.{repo});
        return row.step();
    }

    pub fn setPaused(self: Store, repo: []const u8, pause: bool) !void {
        const db = try self.connect();
        defer db.close();
        return db.run(if (pause) "INSERT OR IGNORE INTO paused_repository VALUES (?)" else "DELETE FROM paused_repository WHERE name=?", .{repo});
    }

    pub fn readResult(self: Store, repo: []const u8, number: u32) ![]const u8 {
        const db = try self.connect();
        defer db.close();
        const row = try db.prepare("SELECT payload FROM review_result WHERE repo=? AND number=?");
        defer row.close();
        try row.bind(.{ repo, number });
        if (!try row.step()) return error.NoLocalReview;
        return self.a.dupe(u8, row.bytes(0));
    }

    pub fn recentResults(self: Store, since: i64, limit: usize) !RecentResults {
        const db = try self.connect();
        errdefer db.close();
        const rows = try db.prepare(
            "SELECT repo, number, changed_at, payload FROM review_result WHERE changed_at>=? ORDER BY changed_at DESC, repo, number LIMIT ?",
        );
        errdefer rows.close();
        try rows.bind(.{ since, limit });
        return .{ .db = db, .rows = rows };
    }

    pub const PullTitle = struct { repo: []const u8, number: u32, title: []const u8 };

    pub fn seenPullTitles(self: Store) ![]const PullTitle {
        const db = try self.connect();
        defer db.close();
        const rows = try db.prepare(
            \\SELECT repository.name, seen.value ->> '$.number', seen.value ->> '$.title'
            \\FROM repository, json_each(repository.payload, '$.seen') AS seen
            \\WHERE length(seen.value ->> '$.title') > 0
        );
        defer rows.close();
        var titles: std.ArrayList(PullTitle) = .empty;
        while (try rows.step()) try titles.append(self.a, .{
            .repo = try self.a.dupe(u8, rows.bytes(0)),
            .number = std.math.cast(u32, rows.int(1)) orelse return error.InvalidDatabase,
            .title = try self.a.dupe(u8, rows.bytes(2)),
        });
        return titles.items;
    }

    pub fn loadResult(self: Store, repo: []const u8, number: u32) !?core.Result {
        const db = try self.connect();
        defer db.close();
        return readResultRow(db, self.a, repo, number);
    }

    fn result(self: Store, repo: []const u8, number: u32, candidate: core.Result) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        try saveReview(db, self.a, repo, number, candidate);
        try db.commit();
    }

    pub fn saveResultAndState(self: Store, repo: []const u8, number: u32, candidate: core.Result, state: *const State, findings: core.FindingLog) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        if (candidate.explanation) |detail| {
            if (detail.publication == .pending and try isPaused(db, repo)) return error.RepoPaused;
        }
        try saveReview(db, self.a, repo, number, candidate);
        try recordFindings(db, repo, number, findings, io.timestamp());
        try saveState(db, state);
        try db.commit();
    }

    fn confirmResult(self: Store, repo: []const u8, number: u32, head: []const u8, followup_id: []const u8, event: core.Event, id: u64) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        try confirmReview(db, self.a, repo, number, head, followup_id, event, id);
        try db.commit();
    }

    pub fn confirmResultAndState(self: Store, repo: []const u8, number: u32, head: []const u8, followup_id: []const u8, event: core.Event, id: u64, state: *const State) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        try confirmReview(db, self.a, repo, number, head, followup_id, event, id);
        try saveState(db, state);
        try db.commit();
    }

    /// Record a decision and, for thread decisions, the state carrying it, in one
    /// transaction. Refuses a second active decision on the same head or thread.
    pub fn recordDecision(self: Store, decision: HumanDecision, state: ?*const State) !i64 {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        const active = try db.prepare(
            \\SELECT 1 FROM human_decision WHERE repo=? AND pr=? AND head=? AND thread_id IS ?
            \\AND status NOT IN ('refused','unconfirmed') AND kind!='shadow_check'
        );
        defer active.close();
        try active.bind(.{ decision.repo, decision.pr, decision.head, decision.thread_id });
        if (try active.step()) return error.DecisionRecorded;
        const insert = try db.prepare(
            \\INSERT INTO human_decision(repo,pr,head,kind,decision,thread_id,status,detail,build,shown,at,updated_at)
            \\VALUES (?,?,?,?,?,?,?,?,?,?,?,?) RETURNING id
        );
        defer insert.close();
        try insert.bind(.{
            decision.repo,               decision.pr,        decision.head,             @tagName(decision.kind),
            @tagName(decision.decision), decision.thread_id, @tagName(decision.status), decision.detail,
            decision.build,              decision.shown,     decision.at,               decision.at,
        });
        if (!try insert.step()) return error.DatabaseFailure;
        const id = insert.int(0);
        // An unfinished statement would keep COMMIT from completing.
        try insert.reset();
        if (state) |value| try saveState(db, value);
        try db.commit();
        return id;
    }

    /// The newest 5000 decisions made at or after `since`, oldest first.
    pub fn decisions(self: Store, since: i64) ![]const HumanDecision {
        const db = try self.connect();
        defer db.close();
        return self.decisionsFrom(db, since);
    }

    pub fn decisionsFrom(self: Store, db: sqlite.Db, since: i64) ![]const HumanDecision {
        return self.readDecisions(db, "SELECT * FROM (SELECT " ++ decision_columns ++ " FROM human_decision WHERE at>=? ORDER BY id DESC LIMIT 5000) ORDER BY id", .{since});
    }

    /// Approvals the watcher still has to post or confirm.
    pub fn dueApprovals(self: Store) ![]const HumanDecision {
        const db = try self.connect();
        defer db.close();
        return self.readDecisions(db, "SELECT " ++ decision_columns ++ " FROM human_decision WHERE status IN ('requested','pending') ORDER BY id", .{});
    }

    /// Move an approval from `from` to `to`. False when another writer moved it first.
    pub fn moveApproval(self: Store, id: i64, from: HumanDecision.Status, to: HumanDecision.Status, detail: ?[]const u8, review_id: ?u64) !bool {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        try db.run("UPDATE human_decision SET status=?, detail=?, updated_at=? WHERE id=? AND status=?", .{ @tagName(to), detail, io.timestamp(), id, @tagName(from) });
        const moved = db.changed();
        if (moved) if (review_id) |value| try db.run("UPDATE human_decision SET github_review_id=? WHERE id=?", .{ value, id });
        try db.commit();
        return moved;
    }

    /// Record a shadow check. A later check on the same item replaces this one.
    pub fn recordShadowCheck(db: sqlite.Db, check: ShadowCheck) !void {
        try db.run(
            \\INSERT INTO human_decision(repo,pr,head,kind,decision,status,detail,build,shown,at,updated_at)
            \\VALUES (?,?,?,'shadow_check',?,'recorded',?,?,?,?,?)
        , .{ check.repo, check.pr, check.head, if (check.right) "right" else "wrong", check.note, check.build, check.shown, check.at, check.at });
    }

    /// Every shadow check, oldest first.
    pub fn shadowChecks(self: Store) ![]const ShadowCheck {
        const db = try self.connect();
        defer db.close();
        return self.readShadowChecks(db);
    }

    fn readShadowChecks(self: Store, db: sqlite.Db) ![]const ShadowCheck {
        const rows = try db.prepare("SELECT id,repo,pr,head,decision,detail,build,shown,at FROM human_decision WHERE kind='shadow_check' ORDER BY id");
        defer rows.close();
        var list: std.ArrayList(ShadowCheck) = .empty;
        const a = self.a;
        while (try rows.step()) {
            const decision = rows.bytes(4);
            if (!io.eq(u8, decision, "right") and !io.eq(u8, decision, "wrong")) continue;
            try list.append(a, .{
                .id = rows.int(0),
                .repo = try a.dupe(u8, rows.bytes(1)),
                .pr = std.math.cast(u32, rows.int(2)) orelse continue,
                .head = try a.dupe(u8, rows.bytes(3)),
                .right = io.eq(u8, decision, "right"),
                .note = if (rows.isNull(5)) null else try a.dupe(u8, rows.bytes(5)),
                .build = try a.dupe(u8, rows.bytes(6)),
                .shown = try a.dupe(u8, rows.bytes(7)),
                .at = rows.int(8),
            });
        }
        return list.items;
    }

    /// Insert or replace candidates by (repo, PR, head, build), all or none.
    pub fn importShadowCandidates(self: Store, candidates: []const ShadowCandidate, now: i64) !void {
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        const upsert = try db.prepare(
            \\INSERT INTO shadow_candidate(repo,pr,head,build,payload,imported_at) VALUES (?,?,?,?,?,?)
            \\ON CONFLICT(repo,pr,head,build) DO UPDATE SET payload=excluded.payload, imported_at=excluded.imported_at
        );
        defer upsert.close();
        for (candidates) |candidate| try upsert.run(.{ candidate.repo, candidate.pr, candidate.head, candidate.build, candidate.payload, now });
        try db.commit();
    }

    /// Imported candidate payloads, newest import first.
    fn shadowCandidates(self: Store, db: sqlite.Db) ![]const []const u8 {
        const rows = try db.prepare("SELECT payload FROM shadow_candidate ORDER BY imported_at DESC, repo, pr, head, build");
        defer rows.close();
        var list: std.ArrayList([]const u8) = .empty;
        while (try rows.step()) try list.append(self.a, try self.a.dupe(u8, rows.bytes(0)));
        return list.items;
    }

    pub const ShadowReview = struct {
        verdict: telemetry.Verdict,
        saved: ?core.Result,
        findings: []const PostedFinding,
    };

    pub const ShadowData = struct {
        state: State,
        reviews: []const ShadowReview,
        candidates: []const []const u8,
        checks: []const ShadowCheck,
    };

    pub fn shadowData(self: Store, db: sqlite.Db) !ShadowData {
        return .{
            .state = try loadState(db, self.a),
            .reviews = try self.shadowReviews(db),
            .candidates = try self.shadowCandidates(db),
            .checks = try self.readShadowChecks(db),
        };
    }

    fn shadowReviews(self: Store, db: sqlite.Db) ![]const ShadowReview {
        const rows = try db.prepare(
            \\SELECT payload FROM review_verdict WHERE json_extract(payload,'$.shadow_would_approve')=1
            \\OR json_extract(payload,'$.own_pr_would_approve')=1 ORDER BY at DESC, rowid DESC
        );
        defer rows.close();
        var list: std.ArrayList(ShadowReview) = .empty;
        next: while (try rows.step()) {
            const verdict = io.parse(self.a, telemetry.Verdict, rows.bytes(0)) catch continue;
            // Keep the newest would-approve per head, even after a later hold.
            for (list.items) |item| {
                const prior = item.verdict;
                if (prior.pr == verdict.pr and std.ascii.eqlIgnoreCase(prior.repo, verdict.repo) and io.eq(u8, prior.head, verdict.head)) continue :next;
            }
            try list.append(self.a, .{
                .verdict = verdict,
                .saved = try readResultRow(db, self.a, verdict.repo, verdict.pr),
                .findings = try self.postedFindings(db, verdict.repo, verdict.pr, verdict.head),
            });
        }
        return list.items;
    }

    pub const PostedFinding = struct { severity: @FieldType(core.LoggedFinding, "severity"), path: []const u8, line: u32, body: []const u8 };

    /// Findings Talos posted on this head, inline or in the review body.
    fn postedFindings(self: Store, db: sqlite.Db, repo: []const u8, pr: u32, head: []const u8) ![]const PostedFinding {
        const rows = try db.prepare("SELECT severity, path, line, body FROM finding WHERE repo=? AND pr=? AND head=? AND published!='local' ORDER BY id");
        defer rows.close();
        try rows.bind(.{ repo, pr, head });
        var list: std.ArrayList(PostedFinding) = .empty;
        while (try rows.step()) try list.append(self.a, .{
            .severity = std.meta.stringToEnum(@FieldType(PostedFinding, "severity"), rows.bytes(0)) orelse continue,
            .path = try self.a.dupe(u8, rows.bytes(1)),
            .line = std.math.cast(u32, rows.int(2)) orelse 0,
            .body = try self.a.dupe(u8, rows.bytes(3)),
        });
        return list.items;
    }

    pub const ThreadFinding = struct { thread_id: []const u8, path: []const u8, line: u32, body: []const u8 };

    /// Talos findings that started a thread on this PR.
    pub fn threadFindings(db: sqlite.Db, a: A, repo: []const u8, pr: u32) ![]const ThreadFinding {
        const rows = try db.prepare("SELECT thread_id, path, line, body FROM finding WHERE repo=? AND pr=? AND published='inline' AND thread_id IS NOT NULL ORDER BY id");
        defer rows.close();
        try rows.bind(.{ repo, pr });
        var list: std.ArrayList(ThreadFinding) = .empty;
        while (try rows.step()) try list.append(a, .{
            .thread_id = try a.dupe(u8, rows.bytes(0)),
            .path = try a.dupe(u8, rows.bytes(1)),
            .line = std.math.cast(u32, rows.int(2)) orelse 0,
            .body = try a.dupe(u8, rows.bytes(3)),
        });
        return list.items;
    }

    fn readDecisions(self: Store, db: sqlite.Db, comptime sql: [:0]const u8, parameters: anytype) ![]const HumanDecision {
        const rows = try db.prepare(sql);
        defer rows.close();
        try rows.bind(parameters);
        var list: std.ArrayList(HumanDecision) = .empty;
        while (try rows.step()) {
            const a = self.a;
            // A newer binary may store values this one does not know.
            try list.append(a, .{
                .id = rows.int(0),
                .repo = try a.dupe(u8, rows.bytes(1)),
                .pr = std.math.cast(u32, rows.int(2)) orelse continue,
                .head = try a.dupe(u8, rows.bytes(3)),
                .kind = std.meta.stringToEnum(HumanDecision.Class, rows.bytes(4)) orelse continue,
                .decision = std.meta.stringToEnum(HumanDecision.Choice, rows.bytes(5)) orelse continue,
                .thread_id = if (rows.isNull(6)) null else try a.dupe(u8, rows.bytes(6)),
                .status = std.meta.stringToEnum(HumanDecision.Status, rows.bytes(7)) orelse continue,
                .detail = if (rows.isNull(8)) null else try a.dupe(u8, rows.bytes(8)),
                .github_review_id = if (rows.isNull(9)) null else std.math.cast(u64, rows.int(9)),
                .build = try a.dupe(u8, rows.bytes(10)),
                .shown = try a.dupe(u8, rows.bytes(11)),
                .at = rows.int(12),
                .updated_at = rows.int(13),
            });
        }
        return list.items;
    }

    /// Only call after taking the provider batch lock, when no prior worker
    /// could still be finishing one of these leases.
    pub fn recoverPasses(self: Store, now: i64) !void {
        const db = try self.connect();
        defer db.close();
        try db.run(
            \\DELETE FROM reviewer_pass WHERE key IN (
            \\    SELECT key FROM reviewer_pass WHERE lease IS NOT NULL
            \\    UNION ALL
            \\    SELECT key FROM reviewer_pass WHERE finished_at<?
            \\)
        , .{now -| pass_ttl});
    }

    // Active leases follow the subprocess clock within a batch. Cached
    // responses survive restarts, so their retention uses wall time.
    pub fn claimPass(self: Store, key: [32]u8, now: i64, lease_now: i64, lease_seconds: u32) !PassClaim {
        if (lease_seconds == 0) return error.InvalidPassLease;
        const db = try self.connect();
        defer db.close();
        try db.beginWrite();
        errdefer db.rollback();
        const encoded: sqlite.Blob = .{ .bytes = &key };
        if (try self.readPass(db, encoded, now, lease_now)) |claim| {
            try db.commit();
            return claim;
        }
        var lease: [16]u8 = undefined;
        io.system().random(&lease);
        const token: sqlite.Blob = .{ .bytes = &lease };
        try db.run(
            \\INSERT INTO reviewer_pass(key, lease, lease_until) VALUES (?,?,?) ON CONFLICT(key) DO UPDATE SET
            \\lease=excluded.lease, lease_until=excluded.lease_until, payload=NULL, finished_at=NULL
        , .{ encoded, token, lease_now + lease_seconds });
        try db.commit();
        return .{ .claimed = lease };
    }

    fn readPass(self: Store, db: sqlite.Db, key: sqlite.Blob, now: i64, lease_now: i64) !?PassClaim {
        const row = try db.prepare("SELECT payload, lease_until, finished_at FROM reviewer_pass WHERE key=?");
        defer row.close();
        try row.bind(.{key});
        if (!try row.step()) return null;
        if (!row.isNull(0)) {
            if (row.int(2) < now -| pass_ttl) return null;
            return .{ .cached = try self.a.dupe(u8, row.bytes(0)) };
        }
        const until = row.int(1);
        return if (until > lease_now) .{ .busy = until } else null;
    }

    pub fn finishPass(self: Store, key: [32]u8, lease: [16]u8, accepted: ?[]const u8, now: i64) !bool {
        const db = try self.connect();
        defer db.close();
        const encoded: sqlite.Blob = .{ .bytes = &key };
        const token: sqlite.Blob = .{ .bytes = &lease };
        if (accepted) |payload| {
            if (payload.len > 128 * 1024) return error.PassPayloadTooLarge;
            try db.run(
                "UPDATE reviewer_pass SET payload=?, finished_at=?, lease=NULL, lease_until=0 WHERE key=? AND lease=?",
                .{ payload, now, encoded, token },
            );
        } else {
            try db.run("DELETE FROM reviewer_pass WHERE key=? AND lease=?", .{ encoded, token });
        }
        return db.changed();
    }
};

fn loadSettings(db: sqlite.Db, a: A) !?StateSettings {
    const raw = (try db.setting(a, state_key)) orelse return null;
    defer a.free(raw);
    return try io.parse(a, StateSettings, raw);
}

fn loadState(db: sqlite.Db, a: A) !State {
    const settings = (try loadSettings(db, a)) orelse return .{};
    var entries: std.ArrayList(core.Entry) = .empty;
    const repos = try db.prepare("SELECT name, payload FROM repository ORDER BY position");
    defer repos.close();
    const jobs = try db.prepare("SELECT payload FROM review_job WHERE repo=? ORDER BY position");
    defer jobs.close();
    while (try repos.step()) {
        var entry = try io.parse(a, core.Entry, repos.bytes(1));
        var list: std.ArrayList(core.Job) = .empty;
        try jobs.bind(.{repos.bytes(0)});
        while (try jobs.step()) try list.append(a, try io.parse(a, core.Job, jobs.bytes(0)));
        try jobs.reset();
        entry.jobs = try list.toOwnedSlice(a);
        try entries.append(a, entry);
    }
    const state: State = .{
        .version = settings.version,
        .default_engines = settings.default_engines,
        .queue_budget = settings.queue_budget,
        .followups = settings.followups,
        .entries = try entries.toOwnedSlice(a),
    };
    try settings.validate(state.entries);
    return state;
}

fn saveState(db: sqlite.Db, state: *const State) !void {
    const settings: StateSettings = .{
        .version = state.version,
        .default_engines = state.default_engines,
        .queue_budget = state.queue_budget,
        .followups = state.followups,
    };
    try settings.validate(state.entries);
    var json: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer json.deinit();
    std.json.Stringify.value(settings, .{}, &json.writer) catch return error.OutOfMemory;
    try db.setSetting(state_key, json.written());

    // Preserve queue order and remove only missing keys. Unchanged rows are
    // not rewritten, even when the coordinator saves a full in-memory view.
    try db.exec(
        \\CREATE TEMP TABLE live_repo (name TEXT PRIMARY KEY COLLATE NOCASE);
        \\CREATE TEMP TABLE live_job (repo TEXT COLLATE NOCASE, number INTEGER, head TEXT, PRIMARY KEY(repo,number,head));
    );
    const live_repo = try db.prepare("INSERT INTO live_repo VALUES (?)");
    defer live_repo.close();
    const live_job = try db.prepare("INSERT INTO live_job VALUES (?,?,?)");
    defer live_job.close();
    const repo_stmt = try db.prepare(
        \\INSERT INTO repository VALUES (?,?,?) ON CONFLICT(name) DO UPDATE SET position=excluded.position,payload=excluded.payload
        \\WHERE repository.position<>excluded.position OR repository.payload<>excluded.payload
    );
    defer repo_stmt.close();
    const job_stmt = try db.prepare(
        \\INSERT INTO review_job VALUES (?,?,?,?,?) ON CONFLICT(repo,number,head) DO UPDATE SET position=excluded.position,payload=excluded.payload
        \\WHERE review_job.position<>excluded.position OR review_job.payload<>excluded.payload
    );
    defer job_stmt.close();
    for (state.entries, 0..) |entry, index| {
        try live_repo.run(.{entry.repo.name});
        var repo = entry;
        repo.jobs = &.{};
        json.clearRetainingCapacity();
        std.json.Stringify.value(repo, .{}, &json.writer) catch return error.OutOfMemory;
        try repo_stmt.run(.{ entry.repo.name, index, json.written() });
        for (entry.jobs, 0..) |job, position| {
            try live_job.run(.{ entry.repo.name, job.number, job.head });
            json.clearRetainingCapacity();
            std.json.Stringify.value(job, .{}, &json.writer) catch return error.OutOfMemory;
            try job_stmt.run(.{ entry.repo.name, job.number, job.head, position, json.written() });
        }
    }
    try db.exec(
        \\DELETE FROM review_job WHERE NOT EXISTS (SELECT 1 FROM live_job
        \\    WHERE repo=review_job.repo AND number=review_job.number AND head=review_job.head);
        \\DELETE FROM repository WHERE NOT EXISTS (SELECT 1 FROM live_repo WHERE name=repository.name);
    );
}

fn readLegacy(dir: std.Io.Dir, a: A, path: []const u8, max_bytes: usize) !?[]const u8 {
    const fd = std.posix.openat(dir.handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io.system());
    const stat = try file.stat(io.system());
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidLegacyStateFile;
    return try io.readFileOutput(file, a, max_bytes);
}

fn openLegacy(parent: std.Io.Dir, path: []const u8) !?std.Io.Dir {
    return parent.openDir(io.system(), path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn importRepositories(db: sqlite.Db, root: std.Io.Dir) !void {
    var repos = (try openLegacy(root, "repos")) orelse return;
    defer repos.close(io.system());
    var owners = repos.iterate();
    while (try owners.next(io.system())) |owner| {
        if (owner.kind != .directory) continue;
        var owner_dir = (try openLegacy(repos, owner.name)) orelse continue;
        defer owner_dir.close(io.system());
        var children = owner_dir.iterate();
        while (try children.next(io.system())) |child| {
            if (child.kind != .directory) continue;
            var name_buffer: [152]u8 = undefined;
            const repo = std.fmt.bufPrint(&name_buffer, "{s}/{s}", .{ owner.name, child.name }) catch continue;
            if (!core.validRepoName(repo)) continue;
            var repo_dir = (try openLegacy(owner_dir, child.name)) orelse continue;
            defer repo_dir.close(io.system());
            if (repo_dir.access(io.system(), "paused", .{})) |_| {
                try db.run("INSERT OR IGNORE INTO paused_repository VALUES (?)", .{repo});
            } else |err| if (err != error.FileNotFound) return err;
            try importResults(db, repo_dir, repo);
        }
    }
}

fn importResults(db: sqlite.Db, repo_dir: std.Io.Dir, repo: []const u8) !void {
    var dir = (try openLegacy(repo_dir, "results")) orelse return;
    defer dir.close(io.system());
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var results = dir.iterate();
    while (try results.next(io.system())) |file| {
        const suffix = ".json";
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, suffix)) continue;
        const number = std.fmt.parseInt(u32, file.name[0 .. file.name.len - suffix.len], 10) catch continue;
        if (number == 0) continue;
        defer _ = scratch.reset(.retain_capacity);
        const data = (try readLegacy(dir, a, file.name, 4 * 1024 * 1024)) orelse continue;
        const stat = try dir.statFile(io.system(), file.name, .{});
        try putResult(db, repo, number, @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s)), data);
        const record = try io.parse(a, core.Result, data);
        if (record.explanation) |detail| try saveIntent(db, a, repo, number, record.commit_id, record.event, detail);
        for (record.history) |old| if (old.explanation) |detail| try saveIntent(db, a, repo, number, old.commit_id, old.event, detail);
    }
}

fn putResult(db: sqlite.Db, repo: []const u8, number: u32, changed_at: i64, data: []const u8) !void {
    try db.run(
        \\INSERT INTO review_result VALUES (?,?,?,?) ON CONFLICT(repo,number) DO UPDATE SET
        \\changed_at=excluded.changed_at,payload=excluded.payload
    , .{ repo, number, changed_at, data });
}

pub fn readResultRow(db: sqlite.Db, a: A, repo: []const u8, number: u32) !?core.Result {
    const row = try db.prepare("SELECT payload FROM review_result WHERE repo=? AND number=?");
    defer row.close();
    try row.bind(.{ repo, number });
    return if (try row.step()) try io.parse(a, core.Result, row.bytes(0)) else null;
}

fn saveReview(db: sqlite.Db, a: A, repo: []const u8, number: u32, candidate: core.Result) !void {
    var saved = candidate;
    var history: [7]core.PastResult = undefined;
    if (try readResultRow(db, a, repo, number)) |prior| {
        var count: usize = 0;
        const same_pending = prior.explanation != null and prior.explanation.?.publication == .pending and
            candidate.explanation != null and candidate.explanation.?.publication == .pending and
            prior.event == candidate.event and io.eq(u8, prior.commit_id, candidate.commit_id) and
            io.eq(u8, prior.followupId(), candidate.followupId());
        if (!same_pending) {
            history[0] = .{ .commit_id = prior.commit_id, .event = prior.event, .explanation = prior.explanation };
            count += 1;
        }
        const retained = @min(prior.history.len, history.len - count);
        @memcpy(history[count..][0..retained], prior.history[0..retained]);
        saved.history = history[0 .. count + retained];
    }
    const encoded = try io.json(a, saved);
    defer a.free(encoded);
    try putResult(db, repo, number, io.timestamp(), encoded);
    if (saved.explanation) |detail| {
        try saveIntent(db, a, repo, number, saved.commit_id, saved.event, detail);
        if (detail.publication == .local) try recordVerdict(db, a, repo, number, saved.commit_id, saved.event, detail);
    }
}

fn saveIntent(db: sqlite.Db, a: A, repo: []const u8, number: u32, head: []const u8, event: core.Event, detail: core.Explanation) !void {
    if (detail.publication != .pending) return;
    const encoded = try io.json(a, detail);
    defer a.free(encoded);
    try db.run(
        \\INSERT INTO publication_intent VALUES (?,?,?,?,?,?) ON CONFLICT(repo,number,head,event,review_key)
        \\DO UPDATE SET payload=excluded.payload
    , .{ repo, number, head, @tagName(event), detail.followup_id orelse "", encoded });
}

fn confirmReview(db: sqlite.Db, a: A, repo: []const u8, number: u32, head: []const u8, followup_id: []const u8, event: core.Event, id: u64) !void {
    if (try readResultRow(db, a, repo, number)) |original| {
        var saved = original;
        if (try confirmRecent(a, &saved, head, followup_id, event, id)) |detail| {
            const encoded = try io.json(a, saved);
            defer a.free(encoded);
            try putResult(db, repo, number, io.timestamp(), encoded);
            try recordVerdict(db, a, repo, number, head, event, detail);
            try removeIntent(db, repo, number, head, event, followup_id);
            return;
        }
    }
    // Reconciliation is independent of the bounded display history.
    const intent = try db.prepare("SELECT payload FROM publication_intent WHERE repo=? AND number=? AND head=? AND event=? AND review_key=?");
    defer intent.close();
    try intent.bind(.{ repo, number, head, @tagName(event), followup_id });
    if (!try intent.step()) return;
    var detail: ?core.Explanation = try io.parse(a, core.Explanation, intent.bytes(0));
    try intent.reset();
    if (!confirmExplanation(&detail, followup_id, id)) return;
    try recordVerdict(db, a, repo, number, head, event, detail.?);
    try removeIntent(db, repo, number, head, event, followup_id);
}

fn confirmRecent(a: A, saved: *core.Result, head: []const u8, followup_id: []const u8, event: core.Event, id: u64) !?core.Explanation {
    if (saved.event == event and io.eq(u8, saved.commit_id, head) and confirmExplanation(&saved.explanation, followup_id, id))
        return saved.explanation.?;
    for (saved.history, 0..) |prior, index| {
        if (prior.event != event or !io.eq(u8, prior.commit_id, head)) continue;
        var updated = prior;
        if (!confirmExplanation(&updated.explanation, followup_id, id)) continue;
        const history = try a.dupe(core.PastResult, saved.history);
        history[index] = updated;
        saved.history = history;
        return updated.explanation.?;
    }
    return null;
}

fn removeIntent(db: sqlite.Db, repo: []const u8, number: u32, head: []const u8, event: core.Event, followup_id: []const u8) !void {
    try db.run("DELETE FROM publication_intent WHERE repo=? AND number=? AND head=? AND event=? AND review_key=?", .{ repo, number, head, @tagName(event), followup_id });
}

/// Append this review's findings, after linking Talos's earlier inline findings
/// to their threads and recording any outcome the reviewers agreed on.
fn recordFindings(db: sqlite.Db, repo: []const u8, number: u32, log: core.FindingLog, now: i64) !void {
    for (log.threads) |thread| {
        try db.run(
            \\UPDATE finding SET thread_id=?1 WHERE id=(
            \\    SELECT id FROM finding WHERE repo=?2 AND pr=?3 AND path=?4 AND body=?5 AND published='inline' AND thread_id IS NULL
            \\    ORDER BY id LIMIT 1
            \\) AND NOT EXISTS (SELECT 1 FROM finding WHERE repo=?2 AND pr=?3 AND thread_id=?1)
        , .{ thread.id, repo, number, thread.path, thread.body });
        const outcome = thread.outcome orelse continue;
        try db.run(
            "UPDATE finding SET outcome=?1, outcome_at=?2 WHERE repo=?3 AND pr=?4 AND thread_id=?5 AND published='inline' AND outcome IS NOT ?1",
            .{ outcome, now, repo, number, thread.id },
        );
    }
    for (log.findings) |entry| {
        try db.run(
            \\INSERT INTO finding(repo,pr,head,path,line,severity,body,published,thread_id,created_at) VALUES (?,?,?,?,?,?,?,?,?,?)
            \\ON CONFLICT(repo,pr,head,path,line,body) DO NOTHING
        , .{ repo, number, log.head, entry.path, entry.line, @tagName(entry.severity), entry.body, @tagName(entry.published), entry.thread_id, now });
    }
}

fn recordVerdict(db: sqlite.Db, a: A, repo: []const u8, number: u32, head: []const u8, event: core.Event, detail: core.Explanation) !void {
    if (detail.at <= 0) return;
    const reviewer_gaps = try a.alloc(telemetry.ReviewerGaps, detail.coverage.reviewers.len);
    for (reviewer_gaps, detail.coverage.reviewers) |*entry, reviewer| {
        entry.* = .{ .engine = reviewer.engine, .gaps = reviewer.gaps.len, .nonblocking = reviewer.nonblocking_gaps.len };
    }
    try telemetry.putVerdict(db, a, .{
        .repo = repo,
        .pr = number,
        .head = head,
        .title = detail.title,
        .event = event,
        .at = detail.at,
        .review_id = detail.followup_id,
        .route = detail.route,
        .complete = detail.coverage.complete,
        .insufficient_causes = detail.coverage.insufficient_causes,
        .evidence_omitted = detail.coverage.evidence_omitted,
        .folds = detail.coverage.folds,
        .shadow_material_complete = detail.coverage.material_complete,
        .shadow_clean = detail.coverage.shadow_clean,
        .shadow_would_approve = detail.coverage.shadow_would_approve,
        .own_pr_would_approve = detail.coverage.own_pr_would_approve,
        .approval_lost_to_nonblocking = detail.coverage.approval_lost_to_nonblocking,
        .nonblocking_unseen = detail.coverage.nonblocking_unseen,
        .reviewer_gaps = reviewer_gaps,
        .publication = if (detail.publication == .verified) .verified else .local,
        .disposition = detail.disposition,
        .github_review_id = detail.github_review_id,
    });
}

fn confirmExplanation(explanation: *?core.Explanation, followup_id: []const u8, id: u64) bool {
    const detail = if (explanation.*) |*value| value else return false;
    if (detail.publication != .pending or !io.eq(u8, detail.followup_id orelse "", followup_id)) return false;
    detail.publication = .verified;
    detail.disposition = .posted;
    detail.github_review_id = id;
    return true;
}

test "settings reads validate the scheduler without loading unrelated queue rows" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), root) catch {};
    var store = try Store.open(a, root);
    defer store.dir.close(io.system());
    const db = try store.connect();
    defer db.close();

    try t.expectEqual(core.Engine.codex, (try store.readSettings()).default_engines[0]);
    try db.exec("INSERT INTO repository VALUES ('example/repo', 0, 'null')");
    try db.setSetting(state_key, "{\"default_engines\":[\"claude\"]}");
    try t.expectEqual(core.Engine.claude, (try store.readSettings()).default_engines[0]);
    try t.expectError(error.UnexpectedToken, store.load());
    try db.setSetting(state_key, "{\"version\":2}");
    try t.expectError(error.UnsupportedStateVersion, store.readSettings());
    try db.setSetting(state_key, "{\"default_engines\":[]}");
    try t.expectError(error.UnknownReviewer, store.readSettings());
    try db.setSetting(state_key, "{\"queue_budget\":{\"limit\":0}}");
    try t.expectError(error.InvalidReviewBudget, store.readSettings());
}

test "only the posted thread root appears in the queue and receives the outcome" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), root) catch {};
    var store = try Store.open(a, root);
    defer store.dir.close(io.system());
    const db = try store.connect();
    defer db.close();
    const repo = "example/repo";
    try recordFindings(db, repo, 42, .{ .head = "first", .findings = &.{
        .{ .severity = .P2, .path = "src/watch.rs", .line = 20, .body = "Posted", .published = .@"inline" },
    } }, 1);
    var thread: core.ThreadOutcome = .{ .id = "PRRT_open", .path = "src/watch.rs", .body = "Posted", .outcome = null };
    try recordFindings(db, repo, 42, .{ .head = "second", .threads = &.{thread}, .findings = &.{
        .{ .severity = .P2, .path = "src/watch.rs", .line = 21, .body = "Folded", .published = .local, .thread_id = thread.id },
    } }, 2);
    thread.outcome = "fixed";
    try recordFindings(db, repo, 42, .{ .threads = &.{thread} }, 3);
    const roots = try Store.threadFindings(db, a, repo, 42);
    try t.expectEqual(@as(usize, 1), roots.len);
    try t.expectEqualStrings("Posted", roots[0].body);
    const rows = try db.prepare("SELECT outcome FROM finding ORDER BY id");
    defer rows.close();
    try t.expect(try rows.step());
    try t.expectEqualStrings("fixed", rows.bytes(0));
    try t.expect(try rows.step());
    try t.expect(rows.isNull(0));
}

test "results preserve legacy reads and bound same-head history by review identity" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), root) catch {};
    const repo = "example/repo";
    const head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const base = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const legacy = "{\"commit_id\":\"" ++ head ++ "\",\"event\":\"COMMENT\",\"body\":\"Legacy verdict\",\"comments\":[]}";
    const legacy_path = "repos/example/repo/results/42.json";
    {
        var dir = try std.Io.Dir.openDirAbsolute(io.system(), root, .{});
        defer dir.close(io.system());
        try dir.createDirPath(io.system(), "repos/example/repo/results");
        try io.write(dir, legacy_path, legacy);
    }
    var db = try Store.open(a, root);
    defer db.dir.close(io.system());
    try db.confirmResult(repo, 42, head, "", .COMMENT, 54);
    try t.expectEqualStrings(legacy, try db.readResult(repo, 42));
    {
        const imported = try db.recentResults(0, 2);
        defer imported.close();
        const row = (try imported.next()).?;
        try t.expectEqual(@as(u32, 42), row.number);
        try t.expectEqualStrings(legacy, row.payload);
        try t.expect((try imported.next()) == null);
    }

    var record: core.Result = .{
        .commit_id = head,
        .event = .COMMENT,
        .body = "New verdict",
        .comments = &.{},
        .explanation = .{
            .at = 0,
            .followup_id = null,
            .base = .{ .oid = base, .ref = "main" },
            .merge_base = base,
            .route = .regular,
            .blockers = &.{.limited_coverage},
            .coverage = .{ .complete = false, .snapshot_limited = true, .snapshot_reasons = &.{"Missing current source"}, .supplemental_limited = false, .truncated_threads = 0, .omitted_findings = 0, .reviewers = &.{} },
            .synthesis_provider = null,
            .synthesis_summary = null,
            .evidence_requests = &.{},
            .onchain_observations = &.{},
            .publication = .pending,
        },
    };
    for (0..9) |index| {
        record.explanation.?.followup_id = try io.fmt(a, "{d}", .{index});
        try db.result(repo, 42, record);
    }
    try db.result(repo, 42, record);
    try db.confirmResult(repo, 42, head, "7", .COMMENT, 55);
    var saved = (try db.loadResult(repo, 42)).?;
    try t.expectEqual(.pending, saved.explanation.?.publication);
    try t.expectEqual(@as(usize, 7), saved.history.len);
    try t.expectEqualStrings("7", saved.history[0].explanation.?.followup_id.?);
    try t.expectEqual(.verified, saved.history[0].explanation.?.publication);
    try t.expectEqual(@as(?u64, 55), saved.history[0].explanation.?.github_review_id);
    try t.expectEqualStrings("1", saved.history[6].explanation.?.followup_id.?);
    try db.confirmResult(repo, 42, head, "8", .COMMENT, 56);
    try db.confirmResult(repo, 42, head, "8", .COMMENT, 57);
    saved = (try db.loadResult(repo, 42)).?;
    try t.expectEqual(.verified, saved.explanation.?.publication);
    try t.expectEqual(@as(?u64, 56), saved.explanation.?.github_review_id);
    try t.expectEqual(@as(?u64, 55), saved.history[0].explanation.?.github_review_id);

    record.explanation.?.followup_id = null;
    record.explanation.?.publication = .local;
    try db.result(repo, 42, record);
    record.explanation.?.at = 1;
    try db.result(repo, 42, record);
    saved = (try db.loadResult(repo, 42)).?;
    try t.expectEqual(.local, saved.history[0].explanation.?.publication);
    try t.expectEqual(@as(i64, 0), saved.history[0].explanation.?.at);
    try t.expectEqual(.verified, saved.history[1].explanation.?.publication);

    record.explanation.?.publication = .pending;
    try db.result(repo, 42, record);
    const newer = "cccccccccccccccccccccccccccccccccccccccc";
    record.commit_id = newer;
    try db.result(repo, 42, record);
    try db.confirmResult(repo, 42, head, "", .COMMENT, 58);
    saved = (try db.loadResult(repo, 42)).?;
    try t.expectEqualStrings(newer, saved.commit_id);
    try t.expectEqual(.pending, saved.explanation.?.publication);
    try t.expectEqualStrings(head, saved.history[0].commit_id);
    try t.expectEqual(.verified, saved.history[0].explanation.?.publication);
    try t.expectEqual(@as(?u64, 58), saved.history[0].explanation.?.github_review_id);

    try db.confirmResult(repo, 42, newer, "", .COMMENT, 59);
    record.explanation.?.publication = .local;
    try db.result(repo, 42, record);
    saved = (try db.loadResult(repo, 42)).?;
    try t.expectEqual(.local, saved.explanation.?.publication);
    try t.expectEqualStrings(newer, saved.history[0].commit_id);
    try t.expectEqual(.verified, saved.history[0].explanation.?.publication);
    try t.expectEqual(@as(?u64, 59), saved.history[0].explanation.?.github_review_id);
}

test "publication intent verdict and job update commit together and surviving intents can be reconciled" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), root) catch {};
    var db = try Store.open(a, root);
    defer db.dir.close(io.system());
    const repo = "example/repo";
    const head = io.repeat("a", 40);
    const base = io.repeat("b", 40);
    var jobs = [_]core.Job{.{ .number = 42, .head = head }};
    var entries = [_]core.Entry{.{ .repo = .{ .name = repo, .login = "reviewer" }, .jobs = &jobs }};
    var state: State = .{ .entries = &entries };
    try db.save(&state);

    var candidate: core.Result = .{
        .commit_id = head,
        .event = .APPROVE,
        .body = "",
        .comments = &.{},
        .explanation = .{
            .at = 1,
            .title = "Title at original review",
            .followup_id = "original",
            .base = .{ .oid = base, .ref = "main" },
            .merge_base = base,
            .route = .regular,
            .blockers = &.{},
            .coverage = .{ .complete = true, .snapshot_limited = false, .snapshot_reasons = &.{}, .supplemental_limited = false, .truncated_threads = 0, .omitted_findings = 0, .reviewers = &.{} },
            .synthesis_provider = null,
            .synthesis_summary = null,
            .evidence_requests = &.{},
            .onchain_observations = &.{},
            .publication = .pending,
        },
    };
    candidate.explanation.?.coverage.folds = .{ .declined_overlap = 1 };
    jobs[0].phase = .uncertain;
    jobs[0].event = .APPROVE;
    try db.setPaused(repo, true);
    try t.expectError(error.RepoPaused, db.saveResultAndState(repo, 42, candidate, &state, .{}));
    try t.expectError(error.NoLocalReview, db.readResult(repo, 42));
    try db.setPaused(repo, false);
    state.version = 99;
    try t.expectError(error.UnsupportedStateVersion, db.saveResultAndState(repo, 42, candidate, &state, .{}));
    try t.expectError(error.NoLocalReview, db.readResult(repo, 42));
    const before = try db.load();
    try t.expectEqual(.pending, before.entries[0].jobs[0].phase);

    state.version = 1;
    try db.saveResultAndState(repo, 42, candidate, &state, .{});
    const pending = try db.load();
    try t.expectEqual(.uncertain, pending.entries[0].jobs[0].phase);
    try t.expectEqual(.pending, (try db.loadResult(repo, 42)).?.explanation.?.publication);

    for (2..11) |index| {
        candidate.explanation.?.at = @intCast(index);
        candidate.explanation.?.title = "Updated title";
        candidate.explanation.?.followup_id = try io.fmt(a, "followup-{d}", .{index});
        try db.result(repo, 42, candidate);
    }
    const latest = (try db.loadResult(repo, 42)).?;
    try t.expectEqual(@as(usize, 7), latest.history.len);
    try t.expectEqualStrings("followup-3", latest.history[6].explanation.?.followup_id.?);

    jobs[0].phase = .complete;
    jobs[0].receipt = 123;
    state.version = 99;
    try t.expectError(error.UnsupportedStateVersion, db.confirmResultAndState(repo, 42, head, "original", .APPROVE, 123, &state));
    try t.expectEqual(@as(usize, 0), (try telemetry.readVerdicts(a, db.dir, .{ .since = 0 })).len);
    const still_pending = try db.load();
    try t.expectEqual(.uncertain, still_pending.entries[0].jobs[0].phase);

    state.version = 1;
    try db.confirmResultAndState(repo, 42, head, "original", .APPROVE, 123, &state);
    try db.confirmResultAndState(repo, 42, head, "original", .APPROVE, 124, &state);
    const verified = try db.load();
    try t.expectEqual(.complete, verified.entries[0].jobs[0].phase);
    try t.expectEqual(@as(?u64, 123), verified.entries[0].jobs[0].receipt);
    const verdicts = try telemetry.readVerdicts(a, db.dir, .{ .since = 0 });
    try t.expectEqual(@as(usize, 1), verdicts.len);
    try t.expectEqual(.verified, verdicts[0].publication);
    try t.expectEqualStrings("Title at original review", verdicts[0].title);
    try t.expectEqual(@as(usize, 1), verdicts[0].folds.?.declined_overlap);
    try t.expectEqual(@as(?u64, 123), verdicts[0].github_review_id);
    try t.expectEqual(.posted, verdicts[0].disposition);
}

test "pass leases follow the subprocess clock and recover accepted work on restart" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try io.temp(a);
    defer std.Io.Dir.cwd().deleteTree(io.system(), root) catch {};
    var db = try Store.open(a, root);
    defer db.dir.close(io.system());
    const key: [32]u8 = @splat(72);
    const accepted_key: [32]u8 = @splat(73);
    const first = try db.claimPass(key, 1, 1, 9);
    try t.expectEqual(@as(i64, 10), (try db.claimPass(key, 100, 2, 9)).busy);
    const second = try db.claimPass(key, 110, 10, 90);
    try t.expect(!try db.finishPass(key, first.claimed, "stale body", 110));
    const ready = try db.claimPass(accepted_key, 110, 10, 90);
    try t.expect(try db.finishPass(accepted_key, ready.claimed, "accepted body", 111));
    var reopened = try Store.open(a, root);
    defer reopened.dir.close(io.system());
    try reopened.recoverPasses(112);
    try t.expect(!try reopened.finishPass(key, second.claimed, "orphaned body", 113));
    try t.expect((try reopened.claimPass(key, 113, 13, 7)) == .claimed);
    try t.expectEqualStrings("accepted body", (try reopened.claimPass(accepted_key, 113, 13, 7)).cached);
    try reopened.recoverPasses(112 + pass_ttl);
    try t.expect((try reopened.claimPass(accepted_key, 113 + pass_ttl, 13, 7)) == .claimed);
}
