const std = @import("std");
const core = @import("../core.zig");
const evidence = @import("../evidence_mcp.zig");
const io = @import("../io.zig");
const shared = @import("shared.zig");
const telemetry = @import("../telemetry.zig");

pub const auth_env = [_][]const u8{ "CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN" };
pub const failure = error.ClaudeFailed;
pub const speed_policy = .fast_disabled;
pub const default_model = "claude-opus-5-6";
pub const tool_env = [_][2][]const u8{};
const allowed_tools = names: {
    var list: []const u8 = "";
    for (evidence.tool_names, 0..) |name, index| list = list ++ (if (index == 0) "" else ",") ++ "mcp__" ++ evidence.server_name ++ "__" ++ name;
    break :names list;
};

pub fn configureEnv(env: *std.process.Environ.Map, profile: shared.Profile) !void {
    try env.put("CLAUDE_CODE_DISABLE_FAST_MODE", "1");
    if (profile.advisor == null) try env.put("CLAUDE_CODE_DISABLE_ADVISOR_TOOL", "1");
}

pub fn prepare(cmd: io.Command, bin: []const u8, profile: shared.Profile, prompt: []const u8, schema: []const u8) !shared.Invocation {
    return prepareWith(cmd, bin, profile, prompt, schema, null);
}

/// Full review passes can add the Talos source tools. Built-in tools stay off.
pub fn prepareWith(cmd: io.Command, bin: []const u8, profile: shared.Profile, prompt: []const u8, schema: []const u8, tools: ?*const evidence.Session) !shared.Invocation {
    const session = evidence.active(tools, schema);
    const review_schema = if (session != null) try evidence.toolSchema(cmd.a, schema) else schema;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(cmd.a, &.{
        bin,                                "-p",                                                            "--restricted",             "--tools",                  "",
        "--setting-sources",                "",                                                              "--strict-mcp-config",      "--disable-slash-commands", "--no-chrome",
        "--settings",                       "{\"disableAllHooks\":true,\"disableClaudeAiConnectors\":true}", "--no-session-persistence", "--permission-mode",        "dontAsk",
        "--output-format",                  "json",                                                          "--json-schema",            review_schema,              "--model",
        profile.model orelse default_model,
    });
    if (profile.effort != .default) try args.appendSlice(cmd.a, &.{ "--effort", @tagName(profile.effort) });
    if (profile.advisor) |advisor| try args.appendSlice(cmd.a, &.{ "--advisor", advisor });
    const active = session orelse return .{ .args = args.items, .stdin = prompt };
    const config = try io.json(cmd.a, .{ .mcpServers = .{ .talos = .{ .type = "stdio", .command = evidence.server_command, .args = try active.serverArgs(cmd.a) } } });
    try args.appendSlice(cmd.a, &.{ "--mcp-config", config, "--allowedTools", allowed_tools });
    return .{ .args = args.items, .stdin = try evidence.toolPrompt(cmd.a, prompt, active) };
}

/// Claude's built-in tools stay off, so its structured output is the whole result.
pub fn toolResult(cmd: io.Command, output: []const u8) ![]const u8 {
    return result(cmd, output);
}

pub fn endedNormally(a: io.A, output: []const u8) bool {
    const terminal = io.parse(a, struct { subtype: ?[]const u8 = null }, output) catch return false;
    return io.eq(u8, terminal.subtype orelse return false, "success");
}

pub fn result(cmd: io.Command, output: []const u8) ![]const u8 {
    const decoded = try io.parse(cmd.a, struct {
        is_error: bool,
        structured_output: ?std.json.Value = null,
    }, output);
    if (decoded.is_error) return if (io.claudeRateLimit(cmd.a, output)) error.ClaudeRateLimited else failure;
    return io.json(cmd.a, decoded.structured_output orelse return error.InvalidReview);
}

fn totalInput(uncached: ?u64, cached: ?u64, written: ?u64) ?u64 {
    const input = uncached orelse return null;
    const before_write = std.math.add(u64, input, cached orelse return null) catch return null;
    return std.math.add(u64, before_write, written orelse return null) catch null;
}

fn counter(map: std.json.ObjectMap, name: []const u8) ?u64 {
    const value = map.get(name) orelse return null;
    return switch (value) {
        .integer => |number| std.math.cast(u64, number),
        else => null,
    };
}

// Only retain recognized terminal metadata, never arbitrary provider text.
fn label(value: std.json.Value, allowed: []const []const u8) ?[]const u8 {
    if (value != .string) return null;
    for (allowed) |name| if (io.eq(u8, value.string, name)) return name;
    return null;
}

fn reportedCost(value: std.json.Value) ?f64 {
    const cost: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return null,
    };
    return if (std.math.isFinite(cost) and cost >= 0) cost else null;
}

pub fn report(a: io.A, output: []const u8) shared.Report {
    const Terminal = struct {
        type: []const u8,
        is_error: bool,
        total_cost_usd: std.json.Value = .null,
        usage: ?struct {
            speed: std.json.Value = .null,
            service_tier: std.json.Value = .null,
            input_tokens: ?u64 = null,
            output_tokens: ?u64 = null,
            cache_read_input_tokens: ?u64 = null,
            cache_creation_input_tokens: ?u64 = null,
        } = null,
        modelUsage: ?std.json.Value = null,
    };
    const parsed = std.json.parseFromSlice(Terminal, a, output, .{ .ignore_unknown_fields = true }) catch return .{};
    defer parsed.deinit();
    if (!io.eq(u8, parsed.value.type, "result")) return .{};

    var captured: shared.Report = .{ .total_cost_usd = reportedCost(parsed.value.total_cost_usd) };
    if (parsed.value.usage) |usage| {
        captured.speed = label(usage.speed, &.{ "standard", "fast" });
        captured.service_tier = label(usage.service_tier, &.{ "standard", "priority", "batch" });
        const tokens: telemetry.Tokens = .{
            .input = totalInput(usage.input_tokens, usage.cache_read_input_tokens, usage.cache_creation_input_tokens),
            .output = usage.output_tokens,
            .cached_input = usage.cache_read_input_tokens,
            .cache_write_input = usage.cache_creation_input_tokens,
        };
        if (tokens.known()) captured.tokens = tokens;
    }
    if (parsed.value.modelUsage) |models| {
        if (models == .object and models.object.count() <= 16) {
            var per_model: std.ArrayList(telemetry.ModelUsage) = .empty;
            for (models.object.keys(), models.object.values()) |key, value| {
                const model = shared.modelLabel(key);
                if (io.eq(u8, model, "unknown") or value != .object) continue;
                const map = value.object;
                const cached = counter(map, "cacheReadInputTokens");
                const written = counter(map, "cacheCreationInputTokens");
                const tokens: telemetry.Tokens = .{
                    .input = totalInput(counter(map, "inputTokens"), cached, written),
                    .output = counter(map, "outputTokens"),
                    .cached_input = cached,
                    .cache_write_input = written,
                };
                if (!tokens.known()) continue;
                per_model.append(a, .{ .model = a.dupe(u8, model) catch return captured, .tokens = tokens }) catch return captured;
            }
            captured.model_usage = per_model.items;
        }
    }
    return captured;
}
