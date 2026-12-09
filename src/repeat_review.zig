const std = @import("std");

const separators = " \t\r\n.,:;!?()[]<>~*_`\\\"/&+=";
const max_words = 80;

fn words(body: []const u8, buffer: *[max_words][]const u8) ?[]const []const u8 {
    var tokens = std.mem.tokenizeAny(u8, body, separators);
    var count: usize = 0;
    while (tokens.next()) |word| {
        if (word.len < 4) continue;
        if (count == buffer.len) return null;
        buffer[count] = word;
        count += 1;
    }
    return buffer[0..count];
}

fn trigger(body: []const u8) ?[]const u8 {
    const start: usize = if (std.ascii.startsWithIgnoreCase(body, "if ")) 3 else if (std.ascii.startsWithIgnoreCase(body, "when ")) 5 else return null;
    const end = std.mem.indexOfScalar(u8, body, ',') orelse return null;
    if (end < start) return null;
    const clause = body[start..end];
    return if (std.ascii.startsWithIgnoreCase(clause, "either ")) clause["either ".len..] else clause;
}

fn sameTrigger(left: []const u8, right: []const u8) bool {
    var left_buffer: [max_words][]const u8 = undefined;
    var right_buffer: [max_words][]const u8 = undefined;
    const first = words(trigger(left) orelse return false, &left_buffer) orelse return false;
    const second = words(trigger(right) orelse return false, &right_buffer) orelse return false;
    const short, const long = if (first.len <= second.len) .{ first, second } else .{ second, first };
    if (short.len < 4 or !std.ascii.eqlIgnoreCase(short[0], long[0]) or
        !std.ascii.eqlIgnoreCase(short[short.len - 1], long[long.len - 1])) return false;
    var next: usize = 0;
    for (long) |word| {
        if (!std.ascii.eqlIgnoreCase(word, short[next])) continue;
        next += 1;
        if (next == short.len) return true;
    }
    return false;
}

fn nextEvidenceWord(tokens: *std.mem.TokenIterator(u8, .any)) ?[]const u8 {
    while (tokens.next()) |word| {
        if (std.ascii.isDigit(word[0]) or std.ascii.endsWithIgnoreCase(word, "n't") or std.ascii.eqlIgnoreCase(word, "no") or
            std.ascii.eqlIgnoreCase(word, "not") or std.ascii.eqlIgnoreCase(word, "never") or
            std.ascii.eqlIgnoreCase(word, "without") or std.ascii.eqlIgnoreCase(word, "cannot") or
            std.ascii.eqlIgnoreCase(word, "unless") or std.ascii.eqlIgnoreCase(word, "only") or
            std.ascii.eqlIgnoreCase(word, "before") or std.ascii.eqlIgnoreCase(word, "after")) return word;
    }
    return null;
}

fn sameEvidence(left: []const u8, right: []const u8) bool {
    var first_tokens = std.mem.tokenizeAny(u8, left, separators);
    var second_tokens = std.mem.tokenizeAny(u8, right, separators);
    while (nextEvidenceWord(&first_tokens)) |word| {
        if (!std.ascii.eqlIgnoreCase(word, nextEvidenceWord(&second_tokens) orelse return false)) return false;
    }
    if (nextEvidenceWord(&second_tokens) != null) return false;

    // A new code identifier or quoted expression may distinguish a separate issue.
    var first_spans = std.mem.splitScalar(u8, left, '`');
    var second_spans = std.mem.splitScalar(u8, right, '`');
    while (true) {
        _ = first_spans.next();
        _ = second_spans.next();
        const span = first_spans.next() orelse return second_spans.next() == null;
        if (!std.mem.eql(u8, span, second_spans.next() orelse return false)) return false;
    }
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |word| if (std.ascii.eqlIgnoreCase(word, needle)) return true;
    return false;
}

// Free-form prose alone cannot prove equivalence. Only match when the trigger,
// remedy, and wording all agree and neither statement adds a new evidence token.
pub fn paraphrase(left: []const u8, right: []const u8) bool {
    if (!sameTrigger(left, right) or !sameEvidence(left, right)) return false;
    var left_buffer: [max_words][]const u8 = undefined;
    var right_buffer: [max_words][]const u8 = undefined;
    const left_fix = (std.mem.lastIndexOf(u8, left, ". ") orelse return false) + 2;
    const right_fix = (std.mem.lastIndexOf(u8, right, ". ") orelse return false) + 2;
    const first_remedy = words(left[left_fix..], &left_buffer) orelse return false;
    const second_remedy = words(right[right_fix..], &right_buffer) orelse return false;
    if (first_remedy.len < 3 or second_remedy.len < 3) return false;
    for (first_remedy[0..3], second_remedy[0..3]) |first, second| {
        if (!std.ascii.eqlIgnoreCase(first, second)) return false;
    }

    const first = words(left, &left_buffer) orelse return false;
    const second = words(right, &right_buffer) orelse return false;
    var shared: usize = 0;
    var first_unique: usize = 0;
    var second_unique: usize = 0;
    for (first, 0..) |word, index| {
        if (contains(first[0..index], word)) continue;
        first_unique += 1;
        shared += @intFromBool(contains(second, word));
    }
    for (second, 0..) |word, index| second_unique += @intFromBool(!contains(second[0..index], word));
    return shared >= 12 and shared * 3 >= first_unique + second_unique;
}

const max_content_words = 256;
const filler = [_][]const u8{
    "about", "after", "also",  "because", "been", "before", "could", "does",  "each",   "even",
    "from",  "have",  "into",  "more",    "only", "other",  "over",  "same",  "should", "still",
    "than",  "that",  "their", "them",    "then", "there",  "these", "they",  "this",   "those",
    "under", "until", "were",  "what",    "when", "where",  "which", "while", "with",   "without",
    "would",
};

fn contentWords(body: []const u8, buffer: *[max_content_words][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var start: ?usize = null;
    for (0..body.len + 1) |index| {
        const byte: u8 = if (index < body.len) body[index] else ' ';
        if (std.ascii.isAlphanumeric(byte) or byte == '_') {
            if (start == null) start = index;
            continue;
        }
        const from = start orelse continue;
        start = null;
        const word = body[from..index];
        if (word.len < 4 or std.ascii.isDigit(word[0]) or contains(buffer[0..count], word)) continue;
        for (filler) |common| {
            if (std.ascii.eqlIgnoreCase(word, common)) break;
        } else {
            if (count == buffer.len) return null;
            buffer[count] = word;
            count += 1;
        }
    }
    return buffer[0..count];
}

// Same-anchor overlap with a finding the author already answered. Rewordings of
// a declined point keep many of its content words. A different trigger at the
// same line shares fewer. Callers fold only into a declined thread, and let a
// citation of it override this, since a reviewer reporting a new trigger is
// told to cite it.
pub fn overlaps(earlier: []const u8, later: []const u8) bool {
    var earlier_buffer: [max_content_words][]const u8 = undefined;
    var later_buffer: [max_content_words][]const u8 = undefined;
    const first = contentWords(earlier, &earlier_buffer) orelse return false;
    const second = contentWords(later, &later_buffer) orelse return false;
    var shared: usize = 0;
    for (first) |word| shared += @intFromBool(contains(second, word));
    // At least 6 shared words, and 30% of the shorter finding's words.
    return shared >= 6 and shared * 10 >= @min(first.len, second.len) * 3;
}

test "overlap separates a reworded answered finding from another trigger at the line" {
    const earlier = "If a fetch completes after its timeout and its continuation runs before the delayed timer callback, the transport returns the response even after the attempt limit or request deadline has elapsed. Check the monotonic clock before returning a successful response and route expired attempts through the existing timeout handling.";
    const reworded = "If event-loop work delays the response continuation past the 60s deadline and it runs before the timeout callback, this branch returns success. Check `deps.now()` before returning a result so an expired request surfaces a timeout.";
    const different = "If a restricted timelock rejects the planned sender, execution stops before any inner call, but the checklist tells the operator to identify an inner call failure.";
    try std.testing.expect(overlaps(earlier, reworded));
    try std.testing.expect(!overlaps(earlier, different));
    try std.testing.expect(!overlaps("Retry the fetch.", "Retry the fetch."));
}
