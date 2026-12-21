const std = @import("std");
const evidence = @import("../evidence_mcp.zig");
const io = @import("../io.zig");
const shared = @import("shared.zig");
const telemetry = @import("../telemetry.zig");

pub const auth_env = [_][]const u8{ "CODEX_HOME", "OPENAI_API_KEY" };
pub const failure = error.CodexFailed;
pub const speed_policy = .fast_disabled_default_tier;
pub const default_model = "gpt-6.3-astra";
pub const tool_env = [_][2][]const u8{};
const server = "mcp_servers." ++ evidence.server_name ++ ".";

pub fn configureEnv(_: *std.process.Environ.Map, _: shared.Profile) !void {}

pub fn prepare(cmd: io.Command, bin: []const u8, profile: shared.Profile, prompt: []const u8, schema: []const u8) !shared.Invocation {
    return prepareWith(cmd, bin, profile, prompt, schema, null);
}

/// Full review passes can add the Talos source tools. The shell stays disabled.
pub fn prepareWith(cmd: io.Command, bin: []const u8, profile: shared.Profile, prompt: []const u8, schema: []const u8, tools: ?*const evidence.Session) !shared.Invocation {
    const model = profile.model orelse default_model;
    const session = evidence.active(tools, schema);
    cmd.dir.deleteFile(io.system(), "result.json") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try io.write(cmd.dir, "schema.json", if (session != null) try evidence.toolSchema(cmd.a, schema) else schema);
    var args: std.ArrayList([]const u8) = .empty;
    // Keep native collaboration and local tools disabled on every pass.
    try args.appendSlice(cmd.a, &.{
        bin,                                                 "exec",                  "--ignore-user-config",      "--ignore-rules",
        "--ephemeral",                                       "--skip-git-repo-check", "--sandbox",                 "read-only",
        "--json",                                            "--color",               "never",                     "--disable",
        "shell_tool",                                        "--disable",             "apps",                      "--disable",
        "plugins",                                           "--disable",             "hooks",                     "--disable",
        "computer_use",                                      "--disable",             "browser_use",               "--disable",
        "multi_agent_v2",                                    "--disable",             "multi_agent",               "-c",
        "features.multi_agent_v2.disable_native_tools=true", "--disable",             "view_image",                "--disable",
        "code_mode",                                         "-c",                    "approval_policy=\"never\"", "-c",
        "web_search=\"disabled\"",                           "-c",                    "project_doc_max_bytes=0",   "--disable",
        "fast_mode",                                         "--disable",             "ultrafast_mode",            "-c",
        "service_tier=\"default\"",                          "--output-schema",       "schema.json",               "--output-last-message",
        "result.json",                                       "-m",                    model,
    });
    if (profile.effort != .default) {
        const setting = try io.fmt(cmd.a, "model_reasoning_effort=\"{s}\"", .{@tagName(profile.effort)});
        try args.appendSlice(cmd.a, &.{ "-c", setting });
    }
    if (session) |active| {
        if (io.eq(u8, model, default_model) or io.eq(u8, model, "gpt-6.2-sol")) {
            try directTools(cmd, bin, model);
            const path = try std.fs.path.join(cmd.a, &.{ cmd.cwd, "models.json" });
            try args.appendSlice(cmd.a, &.{ "-c", try io.fmt(cmd.a, "model_catalog_json={s}", .{try io.json(cmd.a, path)}) });
        }
        var enabled: std.ArrayList([]const u8) = .empty;
        try enabled.appendSlice(cmd.a, &evidence.tool_names);
        try args.appendSlice(cmd.a, &.{
            "-c", try io.fmt(cmd.a, server ++ "command={s}", .{try io.json(cmd.a, evidence.server_command)}),
            "-c", try io.fmt(cmd.a, server ++ "args={s}", .{try io.json(cmd.a, try active.serverArgs(cmd.a))}),
            "-c", try io.fmt(cmd.a, server ++ "enabled_tools={s}", .{try io.json(cmd.a, enabled.items)}),
            "-c", server ++ "default_tools_approval_mode=\"approve\"",
        });
    }
    try args.append(cmd.a, "-");
    if (session == null) return .{ .args = args.items, .stdin = prompt };
    return .{ .args = args.items, .stdin = try evidence.toolPrompt(cmd.a, prompt, session.?) };
}

// The model catalog overrides --disable code_mode. Codex 0.178 reports
// exec wrappers even for reads from Talos. Expose the three tools directly
// so the event check can continue rejecting exec and tool_search.
fn directTools(cmd: io.Command, bin: []const u8, selected: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var local = cmd;
    local.a = a;
    const raw = try local.run(&.{ bin, "debug", "models", "--bundled" }, "", 10);
    const catalog = try io.parse(a, struct { models: []std.json.Value }, raw);
    for (catalog.models) |*model| {
        if (model.* != .object) return error.InvalidCodexCatalog;
        const slug = model.object.get("slug") orelse continue;
        if (slug != .string or !io.eq(u8, slug.string, selected)) continue;
        try model.object.put(a, "tool_mode", .{ .string = "direct" });
        try model.object.put(a, "supports_search_tool", .{ .bool = false });
        return io.writeJson(cmd.dir, "models.json", .{ .models = &.{model.*} });
    }
    return error.MissingCodexModel;
}

const Event = struct {
    type: []const u8,
    item: ?struct { type: []const u8, server: ?[]const u8 = null, tool: ?[]const u8 = null } = null,
};

/// With tools on, every event must be a message, reasoning, or a call to a Talos tool.
/// This checks reported events after the run. The sandbox and CLI flags
/// enforce the runtime restrictions.
pub fn toolResult(cmd: io.Command, output: []const u8) ![]const u8 {
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const event = io.parse(cmd.a, Event, line) catch return error.UnexpectedReviewerEvent;
        if (event.item) |item| {
            if (io.eq(u8, item.type, "agent_message") or io.eq(u8, item.type, "reasoning") or
                io.eq(u8, item.type, "todo_list") or io.eq(u8, item.type, "error")) continue;
            if (io.eq(u8, item.type, "mcp_tool_call") and io.eq(u8, item.server orelse "", evidence.server_name) and
                talosTool(item.tool orelse "")) continue;
            // Codex 0.178 reports exec separately from the MCP calls it wraps.
            // Distinguish it in attempt telemetry without logging the payload.
            if (io.eq(u8, item.type, "tool_call") and io.eq(u8, item.tool orelse "", "exec"))
                return error.UnexpectedReviewerExec;
            return error.UnexpectedReviewerTool;
        }
        for ([_][]const u8{ "thread.started", "turn.started", "turn.completed", "turn.failed", "error" }) |known| {
            if (io.eq(u8, event.type, known)) break;
        } else return error.UnexpectedReviewerEvent;
    }
    return result(cmd, output);
}

fn talosTool(name: []const u8) bool {
    for (evidence.tool_names) |tool| if (io.eq(u8, name, tool)) return true;
    return false;
}

pub fn endedNormally(a: io.A, output: []const u8) bool {
    var completed = false;
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const event = io.parse(a, Event, line) catch return false;
        if (io.eq(u8, event.type, "turn.failed")) return false;
        if (io.eq(u8, event.type, "turn.completed")) completed = true;
    }
    return completed;
}

pub fn result(cmd: io.Command, _: []const u8) ![]const u8 {
    return io.readFile(cmd.dir, cmd.a, "result.json", 128 * 1024);
}

pub fn report(a: io.A, output: []const u8) shared.Report {
    const Terminal = struct {
        type: []const u8,
        usage: struct {
            input_tokens: ?u64 = null,
            output_tokens: ?u64 = null,
            cached_input_tokens: ?u64 = null,
            cache_write_input_tokens: ?u64 = null,
            reasoning_output_tokens: ?u64 = null,
        },
    };
    var lines = std.mem.splitBackwardsScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"turn.completed\"") == null) continue;
        const parsed = std.json.parseFromSlice(Terminal, a, line, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (!io.eq(u8, parsed.value.type, "turn.completed")) continue;
        const usage = parsed.value.usage;
        const tokens: telemetry.Tokens = .{
            .input = usage.input_tokens,
            .output = usage.output_tokens,
            .cached_input = usage.cached_input_tokens,
            .cache_write_input = usage.cache_write_input_tokens,
            .reasoning_output = usage.reasoning_output_tokens,
        };
        return .{ .tokens = if (tokens.known()) tokens else null };
    }
    return .{};
}
