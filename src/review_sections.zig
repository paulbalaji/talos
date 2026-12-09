const std = @import("std");
const io = @import("io.zig");

pub const bytes_per_section = 36 * 1024;
pub const max_sections = 10;

pub const Part = struct { patch: []const u8, units: usize };

const Block = struct { start: usize, end: usize, file: bool, header_only: bool };

fn nextBlock(patch: []const u8, offset: *usize) ?Block {
    const start = offset.*;
    if (start == patch.len) return null;
    const file = std.mem.startsWith(u8, patch[start..], "diff --git ");
    offset.* = lineEnd(patch, start);
    while (offset.* < patch.len and
        !std.mem.startsWith(u8, patch[offset.*..], "diff --git ") and
        !std.mem.startsWith(u8, patch[offset.*..], "@@ "))
    {
        offset.* = lineEnd(patch, offset.*);
    }
    return .{ .start = start, .end = offset.*, .file = file, .header_only = file and std.mem.startsWith(u8, patch[offset.*..], "@@ ") };
}

pub const Counts = struct { total_units: usize, included_units: usize };

pub fn includesHeadPath(patch: []const u8, path: []const u8) bool {
    var offset: usize = 0;
    while (nextBlock(patch, &offset)) |block| {
        if (!block.file) continue;
        var lines = std.mem.splitScalar(u8, patch[block.start..block.end], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "+++ b/")) continue;
            const name = std.mem.trimEnd(u8, line["+++ b/".len..], "\t\r");
            if (std.mem.eql(u8, name, path)) return true;
        }
    }
    return false;
}

pub const FileDiff = struct { path: []const u8, end: usize };

/// The head path of each file diff in `patch` and the offset where it ends.
/// Git prefixes every content line, so only its own file headers start a line
/// with "diff --git ", and the path comes from that header block. Deletions
/// and names Git quoted are left out.
pub fn fileDiffs(a: std.mem.Allocator, patch: []const u8) ![]const FileDiff {
    var files: std.ArrayList(FileDiff) = .empty;
    var current: ?[]const u8 = null;
    var end: usize = 0;
    var offset: usize = 0;
    while (true) {
        const next = nextBlock(patch, &offset);
        if (next == null or next.?.file) {
            if (current) |path| try files.append(a, .{ .path = path, .end = end });
        }
        const block = next orelse break;
        if (block.file) current = headSide(patch[block.start..block.end]);
        end = block.end;
    }
    return files.items;
}

fn headSide(header: []const u8) ?[]const u8 {
    var renamed: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "deleted file mode ")) return null;
        if (std.mem.startsWith(u8, line, "+++ ")) {
            if (!std.mem.startsWith(u8, line, "+++ b/")) return null;
            return std.mem.trimEnd(u8, line["+++ b/".len..], "\t\r");
        }
        if (std.mem.startsWith(u8, line, "rename to ")) renamed = line["rename to ".len..];
    }
    if (renamed) |name| return if (std.mem.startsWith(u8, name, "\"")) null else name;
    return headerPath(header);
}

// Head-side lines a hunk changed. A deletion keeps the two lines around it.
pub const ChangedSpan = struct { path: []const u8, first: u32, last: u32 };

// Reads only file and hunk headers, so a --unified=0 diff is enough. A file
// change without hunks, such as a binary or mode change, counts as changed
// throughout. Null means a header could not be read and no line is proven
// unchanged.
pub fn changedSpans(a: std.mem.Allocator, patch: []const u8) !?[]const ChangedSpan {
    var spans: std.ArrayList(ChangedSpan) = .empty;
    var offset: usize = 0;
    var file: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var hunks = false;
    while (true) {
        const next = nextBlock(patch, &offset);
        if (next == null or next.?.file) {
            if (file) |header| if (!hunks) {
                const path = target orelse headerPath(header) orelse return null;
                try spans.append(a, .{ .path = path, .first = 0, .last = std.math.maxInt(u32) });
            };
        }
        const block = next orelse break;
        const text = patch[block.start..block.end];
        if (block.file) {
            file = text;
            target = null;
            hunks = false;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |header| {
                if (std.mem.startsWith(u8, header, "rename to ")) {
                    target = header["rename to ".len..];
                    if (std.mem.startsWith(u8, target.?, "\"")) return null;
                }
                if (!std.mem.startsWith(u8, header, "+++ ") or std.mem.eql(u8, header, "+++ /dev/null")) continue;
                if (!std.mem.startsWith(u8, header, "+++ b/")) return null;
                target = std.mem.trimEnd(u8, header["+++ b/".len..], "\t\r");
            }
            continue;
        }
        if (file == null) return null;
        hunks = true;
        const path = target orelse continue;
        const header = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        const plus = std.mem.indexOf(u8, header, " +") orelse return null;
        const right = header[plus + 2 ..];
        var bounds = std.mem.splitScalar(u8, right[0 .. std.mem.indexOf(u8, right, " @@") orelse return null], ',');
        const start = std.fmt.parseUnsigned(u32, bounds.first(), 10) catch return null;
        const count = if (bounds.next()) |value| std.fmt.parseUnsigned(u32, value, 10) catch return null else 1;
        if (bounds.next() != null) return null;
        try spans.append(a, .{ .path = path, .first = start, .last = if (count == 0) start +| 1 else start +| (count - 1) });
    }
    return spans.items;
}

// "diff --git a/<path> b/<path>" names one path only when both sides match.
fn headerPath(block: []const u8) ?[]const u8 {
    const line = block[0 .. std.mem.indexOfScalar(u8, block, '\n') orelse block.len];
    const names = line["diff --git ".len..];
    if (names.len < 5 or names.len % 2 == 0) return null;
    const half = names.len / 2;
    const left = names[0..half];
    const right = names[half + 1 ..];
    if (names[half] != ' ' or !std.mem.startsWith(u8, left, "a/") or !std.mem.startsWith(u8, right, "b/") or
        !std.mem.eql(u8, left[2..], right[2..])) return null;
    return right[2..];
}

// Count the four context lines a reviewer sees around each change as changed.
pub fn nearChange(spans: []const ChangedSpan, path: []const u8, line: u32) bool {
    for (spans) |span| {
        if (std.mem.eql(u8, span.path, path) and line +| 4 >= span.first and line <= span.last +| 4) return true;
    }
    return false;
}

// A unit is one hunk or a file change with metadata and no hunks.
pub fn countUnits(patch: []const u8, end: usize) Counts {
    var counts: Counts = .{ .total_units = 0, .included_units = 0 };
    var offset: usize = 0;
    while (nextBlock(patch, &offset)) |block| {
        if (block.header_only) continue;
        counts.total_units += 1;
        counts.included_units += @intFromBool(block.end <= end);
    }
    return counts;
}

// Preserve whole Git hunks and repeat the file header when they span sections.
// Sections keep Git's priority order and never depend on another section for
// the file name or line numbers.
pub const Splitter = struct {
    patch: []const u8,
    standalone_limit: usize,
    target_bytes: usize = bytes_per_section,
    offset: usize = 0,
    file_header: []const u8 = "",
    omitted: bool = false,

    pub fn next(self: *Splitter, a: std.mem.Allocator) !?Part {
        var section: std.ArrayList(u8) = .empty;
        var units: usize = 0;
        var included_header = false;
        while (nextBlock(self.patch, &self.offset)) |item| {
            const block = self.patch[item.start..item.end];
            if (item.file) {
                self.file_header = block;
                included_header = false;
                if (item.header_only) continue;
            }
            const standalone_header = if (item.file) "" else self.file_header;
            const header = if (included_header) "" else standalone_header;
            if (standalone_header.len + block.len > self.standalone_limit or !std.unicode.utf8ValidateSlice(block) or !std.unicode.utf8ValidateSlice(standalone_header)) {
                self.omitted = true;
                continue;
            }
            if (section.items.len != 0 and section.items.len + header.len + block.len > self.target_bytes) {
                self.offset = item.start;
                break;
            }
            try section.appendSlice(a, header);
            try section.appendSlice(a, block);
            units += 1;
            included_header = true;
        }
        return if (units == 0) null else .{ .patch = section.items, .units = units };
    }
};

fn lineEnd(patch: []const u8, offset: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, patch, offset, '\n')) |end| end + 1 else patch.len;
}

test "sections preserve late hunks and repeat their file headers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const header = "diff --git a/file b/file\n--- a/file\n+++ b/file\n";
    const first = "@@ -100,1 +100,1 @@\n+first" ++ io.repeat("x", 20000) ++ "\n";
    const last = "@@ -300,1 +300,1 @@\n+last" ++ io.repeat("y", 20000) ++ "\n";
    var splitter: Splitter = .{ .patch = header ++ first ++ last, .standalone_limit = 60 * 1024 };
    const a = arena.allocator();
    try t.expectEqualStrings(header ++ first, (try splitter.next(a)).?.patch);
    try t.expectEqualStrings(header ++ last, (try splitter.next(a)).?.patch);
    try t.expectEqual(null, try splitter.next(a));
    try t.expect(!splitter.omitted);
}

test "a hunk above the cap is reported without hiding later files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const last = "diff --git a/last b/last\n@@ -1 +1 @@\n-last\n+first\n";
    const limit = 60 * 1024;
    var splitter: Splitter = .{ .patch = "diff --git a/big b/big\n@@ -1 +1 @@\n+" ++ io.repeat("x", limit) ++ "\n" ++ last, .standalone_limit = limit };
    const a = arena.allocator();
    const section = (try splitter.next(a)).?;
    try t.expectEqualStrings(last, section.patch);
    try t.expectEqual(@as(usize, 1), section.units);
    try t.expectEqual(null, try splitter.next(a));
    try t.expect(splitter.omitted);
}

test "a large hunk gets its own section with intact line coordinates" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const header = "diff --git a/file b/file\n--- a/file\n+++ b/file\n";
    const first = "@@ -10 +10 @@\n+first\n";
    const middle = "@@ -70 +70 @@\n+" ++ io.repeat("x", (47 * 1024)) ++ "\n";
    const last = "@@ -300 +300 @@\n+last\n";
    var splitter: Splitter = .{ .patch = header ++ first ++ middle ++ last, .standalone_limit = 60 * 1024 };
    const a = arena.allocator();
    try t.expectEqualStrings(header ++ first, (try splitter.next(a)).?.patch);
    try t.expectEqualStrings(header ++ middle, (try splitter.next(a)).?.patch);
    try t.expectEqualStrings(header ++ last, (try splitter.next(a)).?.patch);
    try t.expectEqual(null, try splitter.next(a));
    try t.expect(!splitter.omitted);
}

test "changed spans widen hunks by four lines and reject unreadable headers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const renamed = "diff --git a/old.ts b/new.ts\nsimilarity index 90%\nrename from old.ts\nrename to new.ts\n--- a/old.ts\n+++ b/new.ts\n";
    const patch = "diff --git a/x b/x\nold mode 100644\nnew mode 100755\n" ++ renamed ++
        "@@ -10 +20 @@ fn caller\n-old\n+new\n@@ -40,2 +50,0 @@\n-a\n-b\n" ++
        "diff --git a/gone b/gone\ndeleted file mode 100644\n--- a/gone\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n" ++
        "diff --git a/img.png b/img.png\nindex 1..2 100644\nBinary files a/img.png and b/img.png differ\n" ++
        "diff --git a/a.ts b/moved.ts\nsimilarity index 100%\nrename from a.ts\nrename to moved.ts\n";
    const spans = (try changedSpans(a, patch)).?;
    try t.expectEqual(@as(usize, 5), spans.len);
    for ([_]u32{ 16, 20, 24, 46, 50, 51, 55 }) |line| try t.expect(nearChange(spans, "new.ts", line));
    for ([_]u32{ 15, 25, 45, 56 }) |line| try t.expect(!nearChange(spans, "new.ts", line));
    for ([_][]const u8{ "x", "img.png", "moved.ts" }) |path| try t.expect(nearChange(spans, path, 900));
    try t.expect(!nearChange(spans, "other", 1));
    try t.expectEqual(@as(usize, 0), (try changedSpans(a, "")).?.len);
    try t.expectEqual(null, try changedSpans(a, "diff --git \"a/\\t\" \"b/\\t\"\n--- \"a/\\t\"\n+++ \"b/\\t\"\n@@ -1 +1 @@\n-a\n+b\n"));
    try t.expectEqual(null, try changedSpans(a, "diff --git \"a/\\t\" \"b/\\t\"\nBinary files differ\n"));
    try t.expectEqual(null, try changedSpans(a, renamed ++ "@@ -1 +bad @@\n+a\n"));
    try t.expectEqual(null, try changedSpans(a, "not a diff"));
}

test "file diffs take head paths from Git's file headers only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A changed path containing " b/" names itself, not the path after it,
    // and an added line that reads like a header names nothing.
    const spaced = "diff --git a/x b/src/core.zig b/x b/src/core.zig\nindex 1..2 100644\n--- a/x b/src/core.zig\t\n+++ b/x b/src/core.zig\t\n@@ -1 +1 @@\n-a\n+++ b/src/store.zig\n";
    const renamed = "diff --git a/old.ts b/new.ts\nsimilarity index 90%\nrename from old.ts\nrename to new.ts\n--- a/old.ts\n+++ b/new.ts\n@@ -1 +1 @@\n-a\n+b\n";
    const patch = spaced ++ renamed ++
        "diff --git a/gone b/gone\ndeleted file mode 100644\n--- a/gone\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n" ++
        "diff --git a/img.png b/img.png\nindex 1..2 100644\nBinary files a/img.png and b/img.png differ\n" ++
        "diff --git \"a/\\t\" \"b/\\t\"\n--- \"a/\\t\"\n+++ \"b/\\t\"\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/a.ts b/moved.ts\nsimilarity index 100%\nrename from a.ts\nrename to moved.ts\n";
    const files = try fileDiffs(a, patch);
    const want = [_]FileDiff{
        .{ .path = "x b/src/core.zig", .end = spaced.len },
        .{ .path = "new.ts", .end = spaced.len + renamed.len },
        .{ .path = "img.png", .end = std.mem.indexOf(u8, patch, "diff --git \"a/").? },
        .{ .path = "moved.ts", .end = patch.len },
    };
    try t.expectEqual(want.len, files.len);
    for (want, files) |expected, file| {
        try t.expectEqualStrings(expected.path, file.path);
        try t.expectEqual(expected.end, file.end);
    }
    try t.expectEqual(@as(usize, 0), (try fileDiffs(a, "+++ b/src/core.zig\n")).len);
}

test "source plan counts clipped hunks and metadata separately" {
    const t = std.testing;
    const metadata = "diff --git a/x b/x\nold mode 100644\nnew mode 100755\n";
    const file = "diff --git a/y b/y\n--- a/y\n+++ b/y\n";
    const hunk = "@@ -1 +1 @@\n-old\n+new\n";
    const patch = metadata ++ file ++ hunk;
    try t.expectEqual(Counts{ .total_units = 2, .included_units = 1 }, countUnits(patch, patch.len - 2));
    try t.expectEqual(Counts{ .total_units = 2, .included_units = 2 }, countUnits(patch, patch.len));
}
