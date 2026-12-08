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

// Reports whether a head-side line falls in a hunk, counting context lines.
// Null means a header could not be read, so the line is not proven unchanged.
pub fn touchesHeadLine(patch: []const u8, path: []const u8, line: u32) ?bool {
    var offset: usize = 0;
    var seen_file = false;
    var target = false;
    while (nextBlock(patch, &offset)) |block| {
        const text = patch[block.start..block.end];
        if (block.file) {
            seen_file = true;
            target = false;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |header| {
                if (!std.mem.startsWith(u8, header, "+++ ") or std.mem.eql(u8, header, "+++ /dev/null")) continue;
                if (!std.mem.startsWith(u8, header, "+++ b/")) return null;
                target = std.mem.eql(u8, std.mem.trimEnd(u8, header["+++ b/".len..], "\t\r"), path);
            }
            continue;
        }
        if (!seen_file) return null;
        if (!target) continue;
        const header = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        const plus = std.mem.indexOf(u8, header, " +") orelse return null;
        const right = header[plus + 2 ..];
        var bounds = std.mem.splitScalar(u8, right[0 .. std.mem.indexOf(u8, right, " @@") orelse return null], ',');
        const start = std.fmt.parseUnsigned(u32, bounds.first(), 10) catch return null;
        const count = if (bounds.next()) |value| std.fmt.parseUnsigned(u32, value, 10) catch return null else 1;
        if (bounds.next() != null) return null;
        if (line >= start and line - start < count) return true;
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

test "head line lookup counts hunk context and rejects unreadable headers" {
    const t = std.testing;
    const renamed = "diff --git a/old.ts b/new.ts\nsimilarity index 90%\nrename from old.ts\nrename to new.ts\n--- a/old.ts\n+++ b/new.ts\n";
    const patch = "diff --git a/x b/x\nold mode 100644\nnew mode 100755\n" ++ renamed ++
        "@@ -10,3 +12,4 @@ fn caller\n ctx\n-old\n+new\n+++ added\n ctx\n" ++
        "diff --git a/gone b/gone\ndeleted file mode 100644\n--- a/gone\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n";
    try t.expectEqual(@as(?bool, true), touchesHeadLine(patch, "new.ts", 12));
    try t.expectEqual(@as(?bool, true), touchesHeadLine(patch, "new.ts", 15));
    try t.expectEqual(@as(?bool, false), touchesHeadLine(patch, "new.ts", 16));
    try t.expectEqual(@as(?bool, false), touchesHeadLine(patch, "new.ts", 11));
    try t.expectEqual(@as(?bool, false), touchesHeadLine(patch, "added", 1));
    try t.expectEqual(@as(?bool, false), touchesHeadLine(patch, "x", 1));
    try t.expectEqual(@as(?bool, false), touchesHeadLine("", "x", 1));
    try t.expectEqual(@as(?bool, null), touchesHeadLine("diff --git \"a/\\t\" \"b/\\t\"\n--- \"a/\\t\"\n+++ \"b/\\t\"\n@@ -1 +1 @@\n-a\n+b\n", "x", 1));
    try t.expectEqual(@as(?bool, null), touchesHeadLine(renamed ++ "@@ -1 +bad @@\n+a\n", "new.ts", 1));
    try t.expectEqual(@as(?bool, null), touchesHeadLine("New changeset entry.", "x", 1));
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
