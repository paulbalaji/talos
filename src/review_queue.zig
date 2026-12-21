//! Heads Talos held for a final human call, and the decisions made on them.
//! The dashboard records decisions. Only the watcher posts an approval.
const std = @import("std");
const build_options = @import("build_options");
const core = @import("core.zig");
const io = @import("io.zig");
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");
const A = io.A;
const HumanDecision = store.HumanDecision;
const Class = HumanDecision.Class;
pub const Blocker = @typeInfo(@FieldType(core.Explanation, "blockers")).pointer.child;
const Note = @typeInfo(@FieldType(core.ReviewRecord, "notes")).pointer.child;
const eqi = std.ascii.eqlIgnoreCase;

pub const build = build_options.revision;
// Decisions older than this no longer affect the queue. A head rarely stays
// open and unchanged for longer.
const decision_window = 30 * std.time.s_per_day;
// An approval request the watcher has not posted by then is refused, so a
// late watcher never posts a stale click.
const request_ttl = 15 * std.time.s_per_min;

pub const Thread = struct {
    id: []const u8,
    disposition: @FieldType(Note, "disposition"),
    // What the last review recorded for the thread.
    note: ?[]const u8,
    path: ?[]const u8 = null,
    line: ?u32 = null,
    // The thread's first comment: Talos's finding when Talos started it.
    finding: ?[]const u8 = null,
    decision: ?HumanDecision.Choice = null,
    // Read live from GitHub by `withDiscussion`. The saved review keeps neither.
    reply: ?[]const u8 = null,
    reply_url: ?[]const u8 = null,
    resolved: bool = false,
    live: bool = false,
};

pub const Gap = struct { engine: core.Engine, complete: bool, blocking: []const []const u8, nonblocking: []const []const u8 };

pub const Item = struct {
    repo: []const u8,
    number: u32,
    title: []const u8,
    head: []const u8,
    author: []const u8,
    draft: bool,
    class: Class,
    at: i64,
    approvals: bool,
    blockers: []const Blocker,
    causes: []const core.InsufficientCause,
    coverage_reasons: []const []const u8,
    gaps: []const Gap,
    material_complete: bool,
    shadow_clean: bool,
    shadow_would_approve: bool,
    nonblocking_unseen: usize,
    coverage_plan: ?core.CoveragePlan,
    evidence_omitted: core.EvidenceOmissions,
    threads: []const Thread,
    // Why the last approval for this head did not post.
    approval_issue: ?[]const u8 = null,
    // Ready for a human call: the shadow gate is clean or no reviewer gap
    // blocks. Defaults keep decisions saved by older builds parseable.
    ready: bool = false,
    blocking_gaps: usize = 0,
};

/// Ready heads first, newest first. Then the rest, fewest blocking gaps first.
fn queueOrder(_: void, left: Item, right: Item) bool {
    if (left.ready != right.ready) return left.ready;
    if (!left.ready and left.blocking_gaps != right.blocking_gaps) return left.blocking_gaps < right.blocking_gaps;
    if (left.at != right.at) return left.at > right.at;
    return switch (std.mem.order(u8, left.repo, right.repo)) {
        .lt => true,
        .gt => false,
        .eq => left.number < right.number,
    };
}

/// Which queue a saved Talos verdict belongs in, if any. Talos must have held
/// locally only on coverage, or only on open threads with or without coverage.
pub fn classify(event: core.Event, detail: core.Explanation) ?Class {
    if (event != .COMMENT or detail.publication != .local) return null;
    var coverage = false;
    var threads = false;
    for (detail.blockers) |blocker| switch (blocker) {
        .limited_coverage => coverage = true,
        .open_findings, .unassessed_threads => threads = true,
        else => return null,
    };
    if (threads) return .threads;
    if (coverage and detail.coverage.omitted_findings == 0) return .coverage;
    return null;
}

/// Talos posts as the repo login, so that account's own PRs never queue.
/// A head stays out until a scan has recorded its author.
fn queueable(entry: core.Entry, pull: core.Seen) bool {
    return !entry.isIgnored(pull.number) and pull.author.len != 0 and !eqi(pull.author, entry.repo.login);
}

fn heldJob(entry: core.Entry, pull: core.Seen) ?core.Job {
    for (entry.jobs) |job| {
        if (job.number != pull.number or !std.mem.eql(u8, job.head, pull.head)) continue;
        if (job.phase != .complete) return null;
        const verdict = job.verdict orelse return null;
        // Skip the saved result read for heads Talos approved or held on findings.
        if (verdict.event != .COMMENT or verdict.publication != .local) return null;
        switch (verdict.disposition) {
            .insufficient_evidence, .no_material_change, .repository_policy => {},
            else => return null,
        }
        return job;
    }
    return null;
}

const Verdict = struct { event: core.Event, detail: core.Explanation };

fn latestVerdict(saved: core.Result, head: []const u8) ?Verdict {
    if (std.mem.eql(u8, saved.commit_id, head)) if (saved.explanation) |detail| {
        if (detail.publication != .preview) return .{ .event = saved.event, .detail = detail };
    };
    for (saved.history) |prior| {
        const detail = prior.explanation orelse continue;
        if (detail.publication == .preview or !std.mem.eql(u8, prior.commit_id, head)) continue;
        return .{ .event = prior.event, .detail = detail };
    }
    return null;
}

/// Called when a held head enters the queue. Empty until a Slack DM is wired in.
pub fn notifySlack(repo: []const u8, number: u32, head: []const u8, class: Class) void {
    _ = .{ repo, number, head, class };
}

/// The queue class of a verdict Talos just saved for `number`, if it queues.
pub fn entering(entry: core.Entry, number: u32, saved: core.Result) ?Class {
    const detail = saved.explanation orelse return null;
    for (entry.seen) |pull| {
        if (pull.number != number or !std.mem.eql(u8, pull.head, saved.commit_id)) continue;
        if (!queueable(entry, pull)) return null;
        return classify(saved.event, detail);
    }
    return null;
}

pub const Recent = struct {
    repo: []const u8,
    pr: u32,
    head: []const u8,
    kind: Class,
    decision: HumanDecision.Choice,
    thread_id: ?[]const u8,
    status: HumanDecision.Status,
    detail: ?[]const u8,
    github_review_id: ?u64,
    at: i64,
};

pub const Snapshot = struct { at: i64, items: []const Item, recent: []const Recent };

pub fn snapshot(a: A, db: store.Store, now: i64) !Snapshot {
    const state = try db.load();
    const paused = try db.pausedRepos();
    const conn = try sqlite.Db.open(a, db.dir);
    defer conn.close();
    const decisions = try db.decisionsFrom(conn, now - decision_window);
    var items: std.ArrayList(Item) = .empty;
    for (state.entries) |entry| {
        const stopped = for (paused) |name| {
            if (eqi(name, entry.repo.name)) break true;
        } else false;
        if (stopped) continue;
        for (entry.seen) |pull| {
            if (try itemFor(a, conn, entry, pull, decisions)) |item| {
                try items.append(a, item);
            }
        }
    }
    std.mem.sort(Item, items.items, {}, queueOrder);
    const shown = @min(decisions.len, 20);
    const recent = try a.alloc(Recent, shown);
    for (recent, 0..) |*row, index| {
        const decision = decisions[decisions.len - 1 - index];
        row.* = .{
            .repo = decision.repo,
            .pr = decision.pr,
            .head = decision.head,
            .kind = decision.kind,
            .decision = decision.decision,
            .thread_id = decision.thread_id,
            .status = decision.status,
            .detail = decision.detail,
            .github_review_id = decision.github_review_id,
            .at = decision.at,
        };
    }
    return .{ .at = now, .items = items.items, .recent = recent };
}

/// The queue item for one open head, or null when that head is not queued.
pub fn find(a: A, db: store.Store, entry: core.Entry, number: u32, head: []const u8, now: i64) !?Item {
    for (entry.seen) |pull| {
        if (pull.number != number or !std.mem.eql(u8, pull.head, head)) continue;
        const conn = try sqlite.Db.open(a, db.dir);
        defer conn.close();
        return itemFor(a, conn, entry, pull, try db.decisionsFrom(conn, now - decision_window));
    }
    return null;
}

fn itemFor(a: A, db: sqlite.Db, entry: core.Entry, pull: core.Seen, decisions: []const HumanDecision) !?Item {
    if (!queueable(entry, pull)) return null;
    const job = heldJob(entry, pull) orelse return null;
    const saved = (try store.readResultRow(db, a, entry.repo.name, pull.number)) orelse return null;
    const verdict = latestVerdict(saved, pull.head) orelse return null;
    const class = classify(verdict.event, verdict.detail) orelse return null;
    var approval_issue: ?[]const u8 = null;
    for (decisions) |decision| {
        if (decision.pr != pull.number or !eqi(decision.repo, entry.repo.name) or !std.mem.eql(u8, decision.head, pull.head)) continue;
        if (decision.thread_id != null) continue;
        if (decision.settles()) return null;
        if (decision.decision == .approve) approval_issue = decision.detail;
    }
    const threads = try openThreads(a, db, entry.repo.name, job, pull, decisions);
    if (class == .threads and threads.len != 0) {
        for (threads) |thread| {
            if (thread.decision == null) break;
        } else return null;
    }
    const detail = verdict.detail;
    const gaps = try a.alloc(Gap, detail.coverage.reviewers.len);
    var blocking_gaps: usize = 0;
    for (gaps, detail.coverage.reviewers) |*gap, reviewer| {
        const blocking = try blockingGaps(a, reviewer.gaps, reviewer.nonblocking_gaps);
        blocking_gaps += blocking.len;
        gap.* = .{ .engine = reviewer.engine, .complete = reviewer.complete, .blocking = blocking, .nonblocking = reviewer.nonblocking_gaps };
    }
    return .{
        .repo = entry.repo.name,
        .number = pull.number,
        .title = if (detail.title.len != 0) detail.title else pull.title,
        .head = pull.head,
        .author = pull.author,
        .draft = pull.is_draft,
        .class = class,
        .at = detail.at,
        .approvals = entry.repo.approvals,
        .blockers = detail.blockers,
        .causes = detail.coverage.insufficient_causes,
        .coverage_reasons = detail.coverage.snapshot_reasons,
        .gaps = gaps,
        .material_complete = detail.coverage.material_complete,
        .shadow_clean = detail.coverage.shadow_clean,
        .shadow_would_approve = detail.coverage.shadow_would_approve,
        .nonblocking_unseen = detail.coverage.nonblocking_unseen,
        .coverage_plan = detail.coverage.coverage_plan,
        .evidence_omitted = detail.coverage.evidence_omitted,
        .threads = threads,
        .approval_issue = approval_issue,
        .ready = detail.coverage.shadow_clean or blocking_gaps == 0,
        .blocking_gaps = blocking_gaps,
    };
}

/// The gaps a reviewer listed that it did not call non-blocking.
pub fn blockingGaps(a: A, gaps: []const []const u8, nonblocking: []const []const u8) ![]const []const u8 {
    var blocking: std.ArrayList([]const u8) = .empty;
    for (gaps) |text| {
        for (nonblocking) |minor| {
            if (std.mem.eql(u8, text, minor)) break;
        } else try blocking.append(a, text);
    }
    return blocking.items;
}

/// Unresolved threads the last review left open or could not agree on.
fn openThreads(a: A, db: sqlite.Db, repo: []const u8, job: core.Job, pull: core.Seen, decisions: []const HumanDecision) ![]const Thread {
    const record = job.last_review orelse return &.{};
    if (!std.mem.eql(u8, record.head, pull.head)) return &.{};
    var threads: std.ArrayList(Thread) = .empty;
    for (record.notes) |note| {
        const id = note.thread orelse continue;
        if (note.disposition != .open and note.disposition != .unverified) continue;
        var thread: Thread = .{ .id = id, .disposition = note.disposition, .note = note.reason };
        for (decisions) |decision| {
            const decided = decision.thread_id orelse continue;
            if (decision.pr != pull.number or !eqi(decision.repo, repo) or !std.mem.eql(u8, decision.head, pull.head) or
                !std.mem.eql(u8, decided, id) or !decision.settles()) continue;
            thread.decision = decision.decision;
        }
        try threads.append(a, thread);
    }
    if (threads.items.len == 0) return &.{};
    for (try store.Store.threadFindings(db, a, repo, pull.number)) |known| {
        for (threads.items) |*thread| {
            if (!std.mem.eql(u8, thread.id, known.thread_id)) continue;
            thread.path = known.path;
            thread.line = known.line;
            thread.finding = known.body[0..@min(known.body.len, 400)];
        }
    }
    return threads.items;
}

/// The item's threads with what GitHub shows now: where each thread sits, its
/// first comment, and the author's latest reply. Only a thread with an author
/// reply has a decline to accept.
pub fn withDiscussion(a: A, item: Item, discussion: core.Discussion) !Item {
    var updated = item;
    const threads = try a.dupe(Thread, item.threads);
    for (threads) |*thread| {
        thread.live = true;
        const current = for (discussion.threads) |candidate| {
            if (std.mem.eql(u8, candidate.id, thread.id)) break candidate;
        } else {
            thread.resolved = true;
            continue;
        };
        thread.resolved = current.isResolved;
        thread.path = thread.path orelse current.path;
        thread.line = thread.line orelse current.line;
        if (thread.finding == null and current.replies.len != 0) {
            const root = current.replies[0].body;
            thread.finding = root[0..@min(root.len, 400)];
        }
        var index = current.replies.len;
        while (index > 1) {
            index -= 1;
            const reply = current.replies[index];
            const user = reply.author orelse continue;
            if (!eqi(user.login, item.author) or std.mem.trim(u8, reply.body, " \t\r\n").len == 0) continue;
            thread.reply = reply.body[0..@min(reply.body.len, 1200)];
            thread.reply_url = reply.url;
            break;
        }
    }
    updated.threads = threads;
    return updated;
}

/// The thread a decision targets, if a person can accept or keep its decline.
pub fn declinedThread(item: Item, id: []const u8) ?Thread {
    for (item.threads) |thread| {
        if (!std.mem.eql(u8, thread.id, id)) continue;
        if (!thread.live or thread.resolved or thread.reply == null or thread.decision != null) return null;
        return thread;
    }
    return null;
}

/// Feed an accepted or kept decline into the assessment the next review folds
/// against. False when the job has no recorded note for the thread.
pub fn assessThread(a: A, entry: *core.Entry, number: u32, head: []const u8, thread_id: []const u8, choice: HumanDecision.Choice) !bool {
    for (entry.jobs) |*job| {
        if (job.number != number or !std.mem.eql(u8, job.head, head)) continue;
        const record = if (job.last_review) |*value| value else return false;
        const notes = try a.dupe(Note, record.notes);
        for (notes) |*note| {
            if (!std.mem.eql(u8, note.thread orelse continue, thread_id)) continue;
            note.assessed = if (choice == .accept_decline) .rebutted else null;
            record.notes = notes;
            return true;
        }
        return false;
    }
    return false;
}

pub const Refusal = error{ PullClosed, HeadChanged, OwnPull, NoChecks, ChecksNotPassing };

/// The live checks an approval needs, at click time and again before posting.
pub fn checkApprovable(pull: core.Pull, head: []const u8, login: []const u8) Refusal!void {
    if (!std.mem.eql(u8, pull.state, "OPEN")) return error.PullClosed;
    if (!std.mem.eql(u8, pull.headRefOid, head)) return error.HeadChanged;
    const author = if (pull.author) |user| user.login else "";
    if (author.len == 0 or eqi(author, login)) return error.OwnPull;
    // Checks can take a moment to register after a push.
    const checks = pull.statusCheckRollup orelse return error.NoChecks;
    if (checks.len == 0) return error.NoChecks;
    if (!core.checksPassed(pull)) return error.ChecksNotPassing;
}

fn refusalText(err: Refusal) []const u8 {
    return switch (err) {
        error.PullClosed => "The PR is closed.",
        error.HeadChanged => "The PR has a new head.",
        error.OwnPull => "Talos cannot approve its own account's PR.",
        error.NoChecks => "No checks reported yet.",
        error.ChecksNotPassing => "Checks have not all passed.",
    };
}

fn marker(a: A, row: HumanDecision) ![]const u8 {
    return io.fmt(a, "{s}v1:{s}:{d}:{s}:{d} -->", .{ core.human_approval_marker, row.repo, row.pr, row.head, row.id });
}

/// The posted review says a person approved after a hold, and names the hold.
pub fn approvalBody(a: A, row: HumanDecision) ![]const u8 {
    const Shown = struct { blockers: []const Blocker = &.{}, causes: []const core.InsufficientCause = &.{} };
    const shown = io.parse(a, Shown, row.shown) catch Shown{};
    var held: std.ArrayList(u8) = .empty;
    for (shown.blockers) |blocker| {
        const reason = switch (blocker) {
            .limited_coverage => "limited review coverage",
            .open_findings => "open review threads",
            .unassessed_threads => "unassessed review threads",
            else => continue,
        };
        if (held.items.len != 0) try held.appendSlice(a, " and ");
        try held.appendSlice(a, reason);
        if (blocker != .limited_coverage or shown.causes.len == 0) continue;
        try held.appendSlice(a, " (");
        for (shown.causes, 0..) |cause, index| {
            if (index != 0) try held.appendSlice(a, ", ");
            for (@tagName(cause)) |byte| try held.append(a, if (byte == '_') ' ' else byte);
        }
        try held.append(a, ')');
    }
    if (held.items.len == 0) try held.appendSlice(a, "evidence it could not confirm");
    return io.fmt(a, "Approved by a person after Talos held this head on {s}. Talos did not approve it.\n\n{s}", .{ held.items, try marker(a, row) });
}

/// Post or confirm one approval. Run by the watcher under its state lock.
/// Returns an error only for transport failures, leaving the row to retry.
pub fn publish(a: A, db: store.Store, client: anytype, entry: core.Entry, paused: bool, row: HumanDecision, now: i64) !void {
    switch (row.status) {
        .pending => return confirm(a, db, client, entry.repo.login, row),
        .requested => {},
        else => return,
    }
    if (try preflight(a, db, client, entry, paused, row, now)) |reason| {
        _ = try db.moveApproval(row.id, .requested, .refused, reason, null);
        return;
    }
    // Persist intent before the network call. A restart can only confirm it.
    if (!try db.moveApproval(row.id, .requested, .pending, null, null)) return;
    const id = try client.post(row.pr, .{ .commit_id = row.head, .event = .APPROVE, .body = try approvalBody(a, row), .comments = &.{} });
    const review = try client.readReview(row.pr, id);
    if (review.id == id and try ownApproval(a, review, entry.repo.login, row)) {
        _ = try db.moveApproval(row.id, .pending, .verified, null, id);
    } else {
        _ = try db.moveApproval(row.id, .pending, .unconfirmed, "GitHub returned a different review.", id);
    }
}

fn ownApproval(a: A, review: core.Prior, login: []const u8, row: HumanDecision) !bool {
    const user = review.user orelse return false;
    return eqi(user.login, login) and review.matchesHead(row.head) and std.mem.eql(u8, review.state, "APPROVED") and
        std.mem.indexOf(u8, review.body orelse "", try marker(a, row)) != null;
}

fn confirm(a: A, db: store.Store, client: anytype, login: []const u8, row: HumanDecision) !void {
    for (try client.reviews(row.pr)) |review| {
        if (!try ownApproval(a, review, login, row)) continue;
        _ = try db.moveApproval(row.id, .pending, .verified, null, review.id);
        return;
    }
    _ = try db.moveApproval(row.id, .pending, .unconfirmed, "Talos could not confirm the approval on GitHub. Approve again to retry.", null);
}

fn preflight(a: A, db: store.Store, client: anytype, entry: core.Entry, paused: bool, row: HumanDecision, now: i64) !?[]const u8 {
    if (now - row.at > request_ttl) return "Expired before Talos could post it.";
    if (paused) return "The repository is paused.";
    if (!entry.repo.approvals) return "Approvals are off for this repository.";
    if (entry.isIgnored(row.pr)) return "Talos is ignoring this PR.";
    if (!eqi(try client.identity(), entry.repo.login)) return "The GitHub account changed.";
    const pull = try client.pull(row.pr);
    checkApprovable(pull, row.head, entry.repo.login) catch |err| return refusalText(err);
    const job = for (entry.jobs) |job| {
        if (job.number == row.pr and std.mem.eql(u8, job.head, row.head)) break job;
    } else return "Talos no longer tracks this head.";
    const saved = job.review_input orelse return "Talos has no record of the discussion it reviewed.";
    if (job.phase != .complete) return "Talos is reviewing this head again.";
    // The approval answers the hold the person saw, not a later verdict.
    const shown = io.parse(a, struct { at: i64 = 0 }, row.shown) catch return "The decision has no saved verdict.";
    const latest = latestVerdict((try db.loadResult(entry.repo.name, row.pr)) orelse return "Talos has no saved verdict for this head.", row.head) orelse
        return "Talos has no saved verdict for this head.";
    if (latest.detail.at != shown.at) return "Talos saved a newer verdict for this head.";
    // Same rule the scan uses to schedule a rereview: a new thread, reply,
    // description edit, or base change voids the hold this approval answers.
    const merge_base = if (std.mem.eql(u8, saved.base.oid, pull.baseRefOid)) saved.merge_base else try client.mergeBase(pull.baseRefOid, pull.headRefOid);
    const current = try core.ReviewInput.init(a, entry.repo, pull, merge_base, try client.discussion(row.pr));
    if (!saved.same(current)) return "The PR discussion or base changed after Talos held.";
    for (try client.reviews(row.pr)) |review| {
        const user = review.user orelse continue;
        if (eqi(user.login, entry.repo.login) and review.matchesHead(row.head) and std.mem.eql(u8, review.state, "APPROVED"))
            return "This head already has an approval from this account.";
    }
    return null;
}

const t = std.testing;
const telemetry = @import("telemetry.zig");
const dashboard_data = @import("dashboard_data.zig");
// A realistic clock, so metrics windows start after the Unix epoch.
const epoch: i64 = 1_765_000_000;
const test_head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const test_base = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const test_repo: core.Repo = .{ .name = "example/repo", .login = "reviewer", .comments = true, .approvals = true };
const passing: @FieldType(core.Pull, "statusCheckRollup") = &.{.{ .name = "build", .status = "COMPLETED", .conclusion = "SUCCESS" }};
const live: core.Pull = .{
    .number = 42,
    .headRefOid = test_head,
    .baseRefOid = test_base,
    .baseRefName = "main",
    .isDraft = false,
    .title = "Retry the cursor",
    .author = .{ .login = "author" },
    .statusCheckRollup = passing,
};

fn heldOn(blockers: []const Blocker) core.Explanation {
    return .{
        .at = epoch + 100,
        .title = "Retry the cursor",
        .followup_id = null,
        .base = .{ .oid = test_base, .ref = "main" },
        .merge_base = test_base,
        .route = .regular,
        .blockers = blockers,
        .coverage = .{
            .complete = false,
            .snapshot_limited = false,
            .snapshot_reasons = &.{},
            .supplemental_limited = false,
            .truncated_threads = 0,
            .omitted_findings = 0,
            .reviewers = &.{.{ .engine = .codex, .complete = false, .gaps = &.{ "Caller not shown.", "Docs not shown." }, .nonblocking_gaps = &.{"Docs not shown."} }},
            .insufficient_causes = &.{.reviewer_incomplete},
        },
        .synthesis_provider = null,
        .synthesis_summary = null,
        .evidence_requests = &.{},
        .onchain_observations = &.{},
        .publication = .local,
        .disposition = .insufficient_evidence,
    };
}

const Fixture = struct {
    a: A,
    root: []const u8,
    db: store.Store,
    state: store.State,

    fn init(a: A, blockers: []const Blocker, author: []const u8) !Fixture {
        const root = try io.temp(a);
        const db = try store.Store.open(a, root);
        const jobs = try a.alloc(core.Job, 1);
        jobs[0] = .{
            .number = 42,
            .head = test_head,
            .phase = .complete,
            .review_input = try core.ReviewInput.init(a, test_repo, live, test_base, .{}),
            .verdict = .{ .head = test_head, .event = .COMMENT, .complete = false, .at = epoch + 100, .publication = .local, .disposition = .insufficient_evidence },
            .last_review = .{ .head = test_head, .base = .{ .oid = test_base, .ref = "main" }, .merge_base = test_base, .notes = &.{
                .{ .thread = "PRRT_open", .disposition = .open, .reason = "This is intended." },
                .{ .thread = "PRRT_resolved", .disposition = .resolved_on_github },
            } },
        };
        const seen = try a.dupe(core.Seen, &.{.{ .number = 42, .head = test_head, .title = "Retry the cursor", .author = author }});
        const entries = try a.dupe(core.Entry, &.{.{ .repo = test_repo, .jobs = jobs, .seen = seen }});
        var fixture: Fixture = .{ .a = a, .root = root, .db = db, .state = .{ .entries = entries } };
        const saved: core.Result = .{ .commit_id = test_head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = heldOn(blockers) };
        try db.saveResultAndState(test_repo.name, 42, saved, &fixture.state, .{});
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.db.dir.close(io.system());
        std.Io.Dir.cwd().deleteTree(io.system(), self.root) catch {};
    }

    fn items(self: *Fixture) ![]const Item {
        return (try snapshot(self.a, self.db, epoch + 200)).items;
    }

    fn decide(self: *Fixture, choice: HumanDecision.Choice, thread: ?[]const u8, status: HumanDecision.Status) !i64 {
        const item = (try find(self.a, self.db, self.state.entries[0], 42, test_head, epoch + 200)).?;
        return self.db.recordDecision(.{
            .repo = test_repo.name,
            .pr = 42,
            .head = test_head,
            .kind = item.class,
            .decision = choice,
            .thread_id = thread,
            .status = status,
            .build = build,
            .shown = try io.json(self.a, item),
            .at = epoch + 200,
        }, null);
    }
};

const Fake = struct {
    a: A,
    target: core.Pull = live,
    discussion_value: core.Discussion = .{},
    existing: []const core.Prior = &.{},
    posted: ?core.Payload = null,
    post_fails: bool = false,
    login: []const u8 = "reviewer",

    pub fn identity(self: *Fake) ![]const u8 {
        return self.login;
    }
    pub fn pull(self: *Fake, _: u32) !core.Pull {
        return self.target;
    }
    pub fn discussion(self: *Fake, _: u32) !core.Discussion {
        return self.discussion_value;
    }
    pub fn mergeBase(_: *Fake, _: []const u8, _: []const u8) ![]const u8 {
        return test_base;
    }
    pub fn reviews(self: *Fake, _: u32) ![]const core.Prior {
        return self.existing;
    }
    pub fn post(self: *Fake, _: u32, payload: core.Payload) !u64 {
        if (self.post_fails) return error.GitHubPostUnconfirmed;
        self.posted = payload;
        return 77;
    }
    pub fn readReview(self: *Fake, _: u32, id: u64) !core.Prior {
        const payload = self.posted.?;
        return .{ .id = id, .commit_id = payload.commit_id, .state = "APPROVED", .user = .{ .login = "reviewer" }, .body = payload.body };
    }
};

test "decision storage round-trips and allows one active call per head or thread" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var fixture = try Fixture.init(arena.allocator(), &.{.limited_coverage}, "author");
    defer fixture.deinit();
    const id = try fixture.decide(.approve, null, .requested);
    const saved = try fixture.db.decisions(0);
    try t.expectEqual(@as(usize, 1), saved.len);
    try t.expectEqual(id, saved[0].id);
    try t.expectEqualStrings("example/repo", saved[0].repo);
    try t.expectEqualStrings(test_head, saved[0].head);
    try t.expectEqual(.coverage, saved[0].kind);
    try t.expectEqual(.approve, saved[0].decision);
    try t.expectEqual(.requested, saved[0].status);
    try t.expectEqualStrings(build, saved[0].build);
    try t.expectEqual(epoch + 200, saved[0].at);
    const shown = try io.parse(fixture.a, Item, saved[0].shown);
    try t.expectEqualStrings("Caller not shown.", shown.gaps[0].blocking[0]);
    try t.expectEqual(@as(usize, 1), (try fixture.db.dueApprovals()).len);

    try t.expectError(error.DecisionRecorded, fixture.db.recordDecision(saved[0], null));
    try t.expect(try fixture.db.moveApproval(id, .requested, .refused, "Checks have not all passed.", null));
    try t.expect(!try fixture.db.moveApproval(id, .requested, .pending, null, null));
    try t.expectEqual(@as(usize, 0), (try fixture.db.dueApprovals()).len);
    // A refused approval leaves the head open for another call.
    _ = try fixture.decide(.hold, null, .recorded);
    const later = try fixture.db.decisions(0);
    try t.expectEqual(.refused, later[0].status);
    try t.expectEqualStrings("Checks have not all passed.", later[0].detail.?);
    try t.expectEqual(.hold, later[1].decision);
}

test "the queue holds coverage-only and thread-only heads from someone else" {
    const Case = struct { blockers: []const Blocker, event: core.Event = .COMMENT, publication: @FieldType(core.Explanation, "publication") = .local, omitted: usize = 0, class: ?Class };
    const cases = [_]Case{
        .{ .blockers = &.{.limited_coverage}, .class = .coverage },
        .{ .blockers = &.{.limited_coverage}, .omitted = 1, .class = null },
        .{ .blockers = &.{ .limited_coverage, .new_findings }, .class = null },
        .{ .blockers = &.{.unassessed_threads}, .class = .threads },
        .{ .blockers = &.{ .limited_coverage, .open_findings }, .class = .threads },
        .{ .blockers = &.{ .open_findings, .new_findings }, .class = null },
        .{ .blockers = &.{.focused_review}, .class = null },
        .{ .blockers = &.{}, .event = .APPROVE, .class = null },
        .{ .blockers = &.{.limited_coverage}, .publication = .pending, .class = null },
        .{ .blockers = &.{.limited_coverage}, .publication = .preview, .class = null },
    };
    for (cases) |case| {
        var detail = heldOn(case.blockers);
        detail.publication = case.publication;
        detail.coverage.omitted_findings = case.omitted;
        try t.expectEqual(case.class, classify(case.event, detail));
    }

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var coverage = try Fixture.init(a, &.{.limited_coverage}, "author");
    defer coverage.deinit();
    const items = try coverage.items();
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqual(.coverage, items[0].class);
    try t.expectEqualStrings("Docs not shown.", items[0].gaps[0].nonblocking[0]);
    try t.expectEqual(@as(usize, 1), items[0].gaps[0].blocking.len);
    try t.expectEqual(@as(usize, 1), items[0].threads.len);
    try t.expectEqual(.coverage, entering(coverage.state.entries[0], 42, .{ .commit_id = test_head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = heldOn(&.{.limited_coverage}) }).?);

    // Own and unscanned authors, ignored PRs, paused repos, rereviews and new heads stay out.
    const entry = &coverage.state.entries[0];
    for ([_][]const u8{ "Reviewer", "" }) |author| {
        entry.seen[0].author = author;
        try t.expect(try find(a, coverage.db, entry.*, 42, entry.seen[0].head, epoch) == null);
        try t.expect(entering(entry.*, 42, .{ .commit_id = test_head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = heldOn(&.{.limited_coverage}) }) == null);
    }
    entry.seen[0].author = "author";
    try entry.setIgnored(a, 42, true);
    try t.expect(try find(a, coverage.db, entry.*, 42, entry.seen[0].head, epoch) == null);
    try entry.setIgnored(a, 42, false);
    entry.jobs[0].phase = .pending;
    try t.expect(try find(a, coverage.db, entry.*, 42, entry.seen[0].head, epoch) == null);
    entry.jobs[0].phase = .complete;
    entry.seen[0].head = test_base;
    try t.expect(try find(a, coverage.db, entry.*, 42, entry.seen[0].head, epoch) == null);
    entry.seen[0].head = test_head;
    try coverage.db.save(&coverage.state);
    try coverage.db.setPaused(test_repo.name, true);
    try t.expectEqual(@as(usize, 0), (try coverage.items()).len);
    try coverage.db.setPaused(test_repo.name, false);

    // A refused approval keeps the head queued with the reason. A hold removes it.
    const refused = try coverage.decide(.approve, null, .requested);
    _ = try coverage.db.moveApproval(refused, .requested, .refused, "The PR has a new head.", null);
    try t.expectEqualStrings("The PR has a new head.", (try coverage.items())[0].approval_issue.?);
    _ = try coverage.decide(.hold, null, .recorded);
    try t.expectEqual(@as(usize, 0), (try coverage.items()).len);

    // A thread hold leaves once every open thread has a decision.
    var threads = try Fixture.init(a, &.{.unassessed_threads}, "author");
    defer threads.deinit();
    const thread_items = try threads.items();
    try t.expectEqual(.threads, thread_items[0].class);
    try t.expectEqualStrings("PRRT_open", thread_items[0].threads[0].id);
    try t.expectEqualStrings("This is intended.", thread_items[0].threads[0].note.?);
    try t.expect(thread_items[0].threads[0].reply == null);
    _ = try threads.decide(.accept_decline, "PRRT_open", .recorded);
    try t.expectEqual(@as(usize, 0), (try threads.items()).len);
}

fn queued(repo: []const u8, number: u32, at: i64, ready: bool, blocking_gaps: usize) Item {
    return .{
        .repo = repo,
        .number = number,
        .title = "",
        .head = test_head,
        .author = "author",
        .draft = false,
        .class = .coverage,
        .at = at,
        .approvals = true,
        .blockers = &.{},
        .causes = &.{},
        .coverage_reasons = &.{},
        .gaps = &.{},
        .material_complete = false,
        .shadow_clean = false,
        .shadow_would_approve = false,
        .nonblocking_unseen = 0,
        .coverage_plan = null,
        .evidence_omitted = .{},
        .threads = &.{},
        .ready = ready,
        .blocking_gaps = blocking_gaps,
    };
}

test "ready heads lead the queue newest first, then the rest by fewest blocking gaps" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a, &.{.limited_coverage}, "author");
    defer fixture.deinit();
    const held = (try fixture.items())[0];
    try t.expect(!held.ready);
    try t.expectEqual(@as(usize, 1), held.blocking_gaps);

    // Only non-blocking gaps, or a clean shadow gate, make a head ready.
    var minor = heldOn(&.{.limited_coverage});
    minor.coverage.reviewers = &.{.{ .engine = .codex, .complete = false, .gaps = &.{"Docs not shown."}, .nonblocking_gaps = &.{"Docs not shown."} }};
    var clean = heldOn(&.{.limited_coverage});
    clean.coverage.shadow_clean = true;
    for ([_]core.Explanation{ minor, clean }, [_]usize{ 0, 1 }) |detail, blocking| {
        try fixture.db.saveResultAndState(test_repo.name, 42, .{ .commit_id = test_head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = detail }, &fixture.state, .{});
        const item = (try fixture.items())[0];
        try t.expect(item.ready);
        try t.expectEqual(blocking, item.blocking_gaps);
    }

    var items = [_]Item{
        queued("example/repo", 1, 10, false, 3),
        queued("example/repo", 2, 30, true, 0),
        queued("example/repo", 3, 20, false, 1),
        queued("example/repo", 4, 40, true, 2),
        queued("example/repo", 5, 50, false, 1),
        queued("example/other", 6, 20, false, 1),
    };
    std.mem.sort(Item, &items, {}, queueOrder);
    var order: [items.len]u32 = undefined;
    for (items, &order) |item, *number| number.* = item.number;
    try t.expectEqualSlices(u32, &.{ 4, 2, 5, 6, 3, 1 }, &order);
}

test "accepting a decline records the assessment the next review folds against" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a, &.{.unassessed_threads}, "author");
    defer fixture.deinit();
    const entry = &fixture.state.entries[0];
    try t.expect(try assessThread(a, entry, 42, test_head, "PRRT_open", .accept_decline));
    try t.expectEqual(.rebutted, entry.jobs[0].last_review.?.notes[0].assessed.?);
    try t.expect(try assessThread(a, entry, 42, test_head, "PRRT_open", .keep_open));
    try t.expect(entry.jobs[0].last_review.?.notes[0].assessed == null);
    try t.expect(!try assessThread(a, entry, 42, test_head, "PRRT_unknown", .accept_decline));
}

test "an approval is refused when the head moved, the PR closed, or checks fail" {
    try checkApprovable(live, test_head, "reviewer");
    var moved = live;
    moved.headRefOid = test_base;
    try t.expectError(error.HeadChanged, checkApprovable(moved, test_head, "reviewer"));
    var closed = live;
    closed.state = "MERGED";
    try t.expectError(error.PullClosed, checkApprovable(closed, test_head, "reviewer"));
    var failing = live;
    failing.statusCheckRollup = &.{.{ .name = "build", .status = "COMPLETED", .conclusion = "FAILURE" }};
    try t.expectError(error.ChecksNotPassing, checkApprovable(failing, test_head, "reviewer"));
    var running = live;
    running.statusCheckRollup = &.{.{ .name = "build", .status = "IN_PROGRESS" }};
    try t.expectError(error.ChecksNotPassing, checkApprovable(running, test_head, "reviewer"));
    var own = live;
    own.author = .{ .login = "Reviewer" };
    try t.expectError(error.OwnPull, checkApprovable(own, test_head, "reviewer"));
    for ([_]@FieldType(core.Pull, "statusCheckRollup"){ null, &.{} }) |none| {
        var unreported = live;
        unreported.statusCheckRollup = none;
        try t.expectError(error.NoChecks, checkApprovable(unreported, test_head, "reviewer"));
    }

    // The watcher repeats the checks and refuses instead of posting.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { target: core.Pull, discussion: core.Discussion = .{}, reason: []const u8 };
    const comment: core.Reply = .{ .author = .{ .login = "author" }, .body = "Pushed a fix for the retry.", .url = "https://github.com/example/repo/pull/42#issuecomment-1" };
    for ([_]Case{
        .{ .target = moved, .reason = "The PR has a new head." },
        .{ .target = closed, .reason = "The PR is closed." },
        .{ .target = failing, .reason = "Checks have not all passed." },
        .{ .target = live, .discussion = .{ .comments = &.{comment} }, .reason = "The PR discussion or base changed after Talos held." },
    }) |case| {
        var fixture = try Fixture.init(a, &.{.limited_coverage}, "author");
        defer fixture.deinit();
        const id = try fixture.decide(.approve, null, .requested);
        var fake: Fake = .{ .a = a, .target = case.target, .discussion_value = case.discussion };
        try publish(a, fixture.db, &fake, fixture.state.entries[0], false, (try fixture.db.dueApprovals())[0], epoch + 210);
        try t.expect(fake.posted == null);
        const row = (try fixture.db.decisions(0))[0];
        try t.expectEqual(id, row.id);
        try t.expectEqual(.refused, row.status);
        try t.expectEqualStrings(case.reason, row.detail.?);
    }
    var stale = try Fixture.init(a, &.{.limited_coverage}, "author");
    defer stale.deinit();
    _ = try stale.decide(.approve, null, .requested);
    var fake: Fake = .{ .a = a };
    try publish(a, stale.db, &fake, stale.state.entries[0], false, (try stale.db.dueApprovals())[0], epoch + 200 + request_ttl + 1);
    try t.expect(fake.posted == null);
    try t.expectEqual(.refused, (try stale.db.decisions(0))[0].status);
}

test "a queue approval posts as a person's approval and never counts as Talos's" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a, &.{.limited_coverage}, "author");
    defer fixture.deinit();
    _ = try fixture.decide(.approve, null, .requested);
    var fake: Fake = .{ .a = a };
    try publish(a, fixture.db, &fake, fixture.state.entries[0], false, (try fixture.db.dueApprovals())[0], epoch + 210);
    const posted = fake.posted.?;
    try t.expectEqual(.APPROVE, posted.event);
    try t.expectEqualStrings(test_head, posted.commit_id);
    try t.expect(std.mem.startsWith(u8, posted.body, "Approved by a person after Talos held this head on limited review coverage (reviewer incomplete). Talos did not approve it."));
    try t.expect(std.mem.indexOf(u8, posted.body, core.human_approval_marker) != null);
    try t.expect(std.mem.indexOf(u8, posted.body, "talos:review:") == null);
    const row = (try fixture.db.decisions(0))[0];
    try t.expectEqual(.verified, row.status);
    try t.expectEqual(@as(?u64, 77), row.github_review_id);

    // Talos's own record still says it held: one local COMMENT verdict, no approval.
    const verdicts = try telemetry.readVerdicts(a, fixture.db.dir, .{ .since = 0, .now = epoch + 300 });
    try t.expectEqual(@as(usize, 1), verdicts.len);
    try t.expectEqual(.COMMENT, verdicts[0].event);
    try t.expectEqual(.local, verdicts[0].publication);
    const job = (try fixture.db.load()).entries[0].jobs[0];
    try t.expect(job.receipt == null);
    try t.expectEqual(.local, job.verdict.?.publication);
    const Metrics = struct { review_count: usize, review_published: usize, human_decisions: struct { approved: usize, held: usize } };
    const metrics = try io.parse(a, Metrics, try dashboard_data.metricsJson(a, fixture.db, 1, 0, epoch + 300));
    try t.expectEqual(@as(usize, 1), metrics.review_count);
    try t.expectEqual(@as(usize, 0), metrics.review_published);
    try t.expectEqual(@as(usize, 1), metrics.human_decisions.approved);
    try t.expectEqual(@as(usize, 0), (try fixture.items()).len);

    // An interrupted post stays pending and is confirmed only by its marker.
    var retry = try Fixture.init(a, &.{.limited_coverage}, "author");
    defer retry.deinit();
    _ = try retry.decide(.approve, null, .requested);
    var flaky: Fake = .{ .a = a, .post_fails = true };
    try t.expectError(error.GitHubPostUnconfirmed, publish(a, retry.db, &flaky, retry.state.entries[0], false, (try retry.db.dueApprovals())[0], epoch + 210));
    const pending = (try retry.db.dueApprovals())[0];
    try t.expectEqual(.pending, pending.status);
    flaky.existing = &.{.{ .id = 91, .commit_id = test_head, .state = "APPROVED", .user = .{ .login = "reviewer" }, .body = try approvalBody(a, pending) }};
    try publish(a, retry.db, &flaky, retry.state.entries[0], false, pending, epoch + 220);
    const confirmed = (try retry.db.decisions(0))[0];
    try t.expectEqual(.verified, confirmed.status);
    try t.expectEqual(@as(?u64, 91), confirmed.github_review_id);
}

test "the watcher refuses approvals the repo, account, job, or a newer verdict no longer allow" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = enum { paused, approvals_off, identity, approved, rereviewing, newer_verdict };
    for (std.meta.tags(Case)) |case| {
        var fixture = try Fixture.init(a, &.{.limited_coverage}, "author");
        defer fixture.deinit();
        _ = try fixture.decide(.approve, null, .requested);
        var entry = fixture.state.entries[0];
        var fake: Fake = .{ .a = a };
        const reason = switch (case) {
            .paused => "The repository is paused.",
            .approvals_off => blk: {
                entry.repo.approvals = false;
                break :blk "Approvals are off for this repository.";
            },
            .identity => blk: {
                fake.login = "someone-else";
                break :blk "The GitHub account changed.";
            },
            .approved => blk: {
                fake.existing = &.{.{ .id = 5, .commit_id = test_head, .state = "APPROVED", .user = .{ .login = "Reviewer" }, .body = null }};
                break :blk "This head already has an approval from this account.";
            },
            .rereviewing => blk: {
                entry.jobs[0].phase = .pending;
                break :blk "Talos is reviewing this head again.";
            },
            .newer_verdict => blk: {
                var later = heldOn(&.{.limited_coverage});
                later.at = epoch + 150;
                try fixture.db.saveResultAndState(test_repo.name, 42, .{ .commit_id = test_head, .event = .COMMENT, .body = "", .comments = &.{}, .explanation = later }, &fixture.state, .{});
                break :blk "Talos saved a newer verdict for this head.";
            },
        };
        try publish(a, fixture.db, &fake, entry, case == .paused, (try fixture.db.dueApprovals())[0], epoch + 210);
        try t.expect(fake.posted == null);
        const row = (try fixture.db.decisions(0))[0];
        try t.expectEqual(.refused, row.status);
        try t.expectEqualStrings(reason, row.detail.?);
    }
}

test "a decline needs an open thread with an author reply, read from GitHub" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a, &.{.unassessed_threads}, "author");
    defer fixture.deinit();
    const item = (try find(a, fixture.db, fixture.state.entries[0], 42, test_head, epoch + 200)).?;
    try t.expect(declinedThread(item, "PRRT_open") == null);
    const root: core.Reply = .{ .author = .{ .login = "reviewer" }, .body = "**P2.** The retry can loop forever.", .url = "https://github.com/example/repo/pull/42#discussion_r1" };
    const decline: core.Reply = .{ .author = .{ .login = "Author" }, .body = "The caller bounds the retry.", .url = "https://github.com/example/repo/pull/42#discussion_r2" };
    const other: core.Reply = .{ .author = .{ .login = "maintainer" }, .body = "Agreed with the bot.", .url = "https://github.com/example/repo/pull/42#discussion_r3" };
    var thread: core.Thread = .{ .id = "PRRT_open", .isResolved = false, .isOutdated = false, .path = "src/watch.rs", .line = 20, .replies = &.{ root, decline, other } };

    const shown = try withDiscussion(a, item, .{ .threads = &.{thread} });
    const open = declinedThread(shown, "PRRT_open").?;
    try t.expectEqualStrings("The caller bounds the retry.", open.reply.?);
    try t.expectEqualStrings(decline.url, open.reply_url.?);
    // No finding row links this thread, so the thread itself supplies the rest.
    try t.expectEqualStrings("src/watch.rs", open.path.?);
    try t.expectEqual(@as(?u32, 20), open.line);
    try t.expectEqualStrings(root.body, open.finding.?);

    thread.replies = &.{ root, other };
    try t.expect(declinedThread(try withDiscussion(a, item, .{ .threads = &.{thread} }), "PRRT_open") == null);
    thread.replies = &.{ root, decline };
    thread.isResolved = true;
    try t.expect(declinedThread(try withDiscussion(a, item, .{ .threads = &.{thread} }), "PRRT_open") == null);
    try t.expect(declinedThread(try withDiscussion(a, item, .{}), "PRRT_open") == null);
}

test "only a trailing queue marker identifies a person's approval" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const row: HumanDecision = .{ .id = 3, .repo = "example/repo", .pr = 42, .head = test_head, .kind = .coverage, .decision = .approve, .status = .pending, .build = build, .shown = "{}", .at = epoch };
    try t.expect(core.humanApproval(try approvalBody(arena.allocator(), row)));
    try t.expect(core.humanApproval(try io.fmt(arena.allocator(), "{s}\n", .{try approvalBody(arena.allocator(), row)})));
    const quoted = "> " ++ core.human_approval_marker ++ "v1:example/repo:42:" ++ test_head ++ ":3 -->\n\nLooks fine.\n\n<!-- talos:review:v1:example/repo:42:" ++ test_head ++ " -->";
    try t.expect(!core.humanApproval(quoted));
    try t.expect(!core.humanApproval(core.human_approval_marker ++ "v1 --> trailing text -->"));
    try t.expect(!core.humanApproval("Approved."));
}
