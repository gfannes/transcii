const std = @import("std");
const Options = @import("Options.zig");
const Range = Options.Range;

pub fn updateTasks(
    a: std.mem.Allocator,
    content: []const u8,
    state: ?[]const u8,
    enable: ?bool,
    line_number: ?usize,
    enable_line: ?usize,
    order: ?Options.Order,
    ranges: []Range,
    helix_ranges: bool,
) !?[]u8 {
    const order_line = if (order) |edit| edit.line else null;
    const use_ranges = ranges.len != 0 and
        ((state != null and line_number == null) or (enable != null and enable_line == null) or
            (order != null and order_line == null));
    if (!use_ranges and line_number == null and enable_line == null and order_line == null) return null;
    if (state == null and order == null and content.len == 0) return null;

    if (use_ranges) {
        const length = if (helix_ranges) try std.unicode.utf8CountCodepoints(content) else content.len;
        for (ranges) |*range| {
            if (order == null and range.start == length and range.start > 0 and range.size == 0)
                range.start -= 1;
            if (range.start > length or (range.start == length and (order == null or range.size != 0)))
                return error.RangeOutsideFile;
        }
        std.mem.sort(Range, ranges, {}, rangeStartsBefore);
    }

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var remaining = ranges;
    var changed = false;
    var start: usize = 0;
    var range_end: usize = 0;
    var selection_end: usize = 0;
    var order_selection_end: usize = 0;
    var number: usize = 1;
    var separator: u8 = '\n';
    var order_group: OrderGroup = .{};

    var final_empty_line = order != null and (content.len == 0 or
        content[content.len - 1] == '\n' or content[content.len - 1] == '\r');
    while (start < content.len or final_empty_line) : (number += 1) {
        if (start == content.len) final_empty_line = false;
        var newline = std.mem.indexOfScalarPos(u8, content, start, separator);
        if (newline == null and separator == '\n') {
            separator = '\r';
            newline = std.mem.indexOfScalarPos(u8, content, start, separator);
        }
        const end = if (newline) |index| index + 1 else content.len;
        var range_selected = false;
        var order_range_selected = false;
        if (use_ranges) {
            const range_start = range_end;
            const order_continues = order_selection_end > range_start;
            if (!order_continues) {
                if (order) |edit| try order_group.finish(a, &output, edit.value);
            }
            order_range_selected = order_continues;
            range_end = if (helix_ranges)
                range_end + try std.unicode.utf8CountCodepoints(content[start..end])
            else
                end;
            while (remaining.len != 0 and (remaining[0].start < range_end or
                (newline == null and remaining[0].start == range_end)))
            {
                const range = remaining[0];
                range_selected = true;
                order_range_selected = true;
                // Sizes select whole overlapping lines for order edits, including byte ranges.
                order_selection_end = @max(order_selection_end, range.start +| range.size);
                if (helix_ranges)
                    selection_end = @max(selection_end, range.start +| range.size);
                remaining = remaining[1..];
            }
            // Carry overlapping Helix selections into later lines.
            range_selected = range_selected or selection_end > range_start;
        }

        const selected_state = if (if (line_number) |target| target == number else range_selected) state else null;
        const selected_enable = if (if (enable_line) |target| target == number else range_selected) enable else null;
        const selected_order = if (if (order_line) |target| target == number else order_range_selected) order else null;
        if (selected_state != null or selected_enable != null or selected_order != null) {
            var body_end = newline orelse end;
            if (separator == '\n' and body_end > start and content[body_end - 1] == '\r') body_end -= 1;
            const line = content[start..body_end];
            const output_start = output.items.len;
            if (selected_state) |value| {
                try appendUpdatedLine(a, &output, line, value);
            } else {
                try output.appendSlice(a, line);
            }
            if (selected_enable) |enabled| {
                const updated_line = output.items[output_start..];
                const body = updated_line[bodyStart(updated_line)..];
                if (annotationLength(body)) |length| {
                    body[0] = if (enabled) '[' else '(';
                    body[length - 1] = if (enabled) ']' else ')';
                }
            }
            if (selected_order) |edit| {
                const minimum = try removeOrders(a, &output, output_start);
                if (order_group.insertion == null) {
                    order_group.insertion = output.items.len;
                    order_group.needs_space = output.items.len > output_start and
                        output.items[output.items.len - 1] != ' ';
                }
                if (minimum) |value| {
                    order_group.minimum = if (order_group.minimum) |previous| @min(previous, value) else value;
                }
                if (edit.line != null) try order_group.finish(a, &output, edit.value);
            }
            changed = changed or !std.mem.eql(u8, line, output.items[output_start..]);
            try output.appendSlice(a, content[body_end..end]);
        } else {
            try output.appendSlice(a, content[start..end]);
        }
        start = end;
    }

    if (order) |edit| try order_group.finish(a, &output, edit.value);
    if (@max(line_number orelse 0, enable_line orelse 0, order_line orelse 0) >= number) return error.LineOutsideFile;
    if (!changed and !(state != null and (line_number != null or use_ranges)) and
        !(order != null and (order_line != null or use_ranges))) return null;
    return try output.toOwnedSlice(a);
}

fn removeOrders(a: std.mem.Allocator, output: *std.ArrayList(u8), line_start: usize) !?i64 {
    var minimum: ?i64 = null;
    var search_start = line_start;
    while (std.mem.indexOfPos(u8, output.items, search_start, "&#")) |marker| {
        const start = marker + 2;
        var end = start;
        if (end < output.items.len and output.items[end] == '-') end += 1;
        const digits_start = end;
        while (end < output.items.len and std.ascii.isDigit(output.items[end])) : (end += 1) {}
        if (end == digits_start) {
            search_start = start;
            continue;
        }
        const current = try std.fmt.parseInt(i64, output.items[start..end], 10);
        minimum = if (minimum) |value| @min(value, current) else current;
        var remove_start = marker;
        if (marker > line_start and output.items[marker - 1] == ' ') {
            remove_start -= 1;
        } else if (end < output.items.len and output.items[end] == ' ') {
            end += 1;
        }
        try output.replaceRange(a, remove_start, end - remove_start, "");
        search_start = remove_start;
    }
    return minimum;
}

const OrderGroup = struct {
    insertion: ?usize = null,
    needs_space: bool = false,
    minimum: ?i64 = null,

    fn finish(self: *OrderGroup, a: std.mem.Allocator, output: *std.ArrayList(u8), value: i64) !void {
        if (self.insertion) |position| {
            if (value != -1) {
                var buffer: [24]u8 = undefined;
                const marker = try std.fmt.bufPrint(&buffer, "{s}&#{d}", .{
                    if (self.needs_space) " " else "", self.minimum orelse value,
                });
                try output.replaceRange(a, position, 0, marker);
            }
        }
        self.* = .{};
    }
};

fn rangeStartsBefore(_: void, lhs: Range, rhs: Range) bool {
    return lhs.start < rhs.start;
}

test "Helix selections update every overlapping line once" {
    const a = std.testing.allocator;
    const content = "é first\r\n- second\r\n# third\r\n- fourth\r\nlast";
    var ranges = [_]Range{
        .{ .start = 12, .size = 1 },
        .{ .start = 2, .size = 26 },
        .{ .start = 38, .size = 0 },
    };
    const updated = (try updateTasks(a, content, "CUSTOM", null, null, null, null, &ranges, true)).?;
    defer a.free(updated);
    try std.testing.expectEqualStrings(
        "CUSTOM é first\r\n- CUSTOM second\r\n# CUSTOM third\r\n- fourth\r\nCUSTOM last",
        updated,
    );
}

test "order edits consolidate entire lines and use absolute defaults" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8, value: i64 = 0 }{
        .{ .input = "task", .expected = "task &#0" },
        .{ .input = "task", .expected = "task &#42", .value = 42 },
        .{ .input = "task &#19", .expected = "task &#19", .value = 42 },
        .{ .input = "&#7 task &#2 middle &#9", .expected = "task middle &#2" },
        .{ .input = "task &#19 &#0", .expected = "task", .value = -1 },
        .{ .input = "task", .expected = "task", .value = -1 },
        .{ .input = "&#2&#3", .expected = "&#2" },
        .{ .input = "task &#-5 &#3", .expected = "task &#-5" },
        .{ .input = "task &# &#- &#x", .expected = "task &# &#- &#x &#0" },
        .{ .input = "task &#9223372036854775807", .expected = "task &#9223372036854775807" },
        .{ .input = "task &#-9223372036854775808", .expected = "task &#-9223372036854775808" },
        .{ .input = "", .expected = "&#0" },
        .{ .input = "task\r\n", .expected = "task &#0\r\n" },
    };
    for (cases) |case| {
        const updated = (try updateTasks(a, case.input, null, null, null, null, .{ .value = case.value, .line = 1 }, &.{}, false)).?;
        defer a.free(updated);
        try std.testing.expectEqualStrings(case.expected, updated);
    }
}

test "order ranges consolidate multiline selections and keep independent selections separate" {
    const a = std.testing.allocator;
    const content = "é first &#9\r\nsecond &#3\r\nthird &#8\r\nfourth &#4\r\nlast &#7";
    const second = std.mem.indexOf(u8, content, "second").?;
    const third = std.mem.indexOf(u8, content, "third").?;
    const last = std.mem.indexOf(u8, content, "last").?;
    for ([_]bool{ false, true }) |helix| {
        var ranges = [_]Range{
            .{ .start = last - @intFromBool(helix), .size = 1 },
            .{ .start = 2, .size = second + 2 - @intFromBool(helix) },
            .{ .start = 3, .size = 1 },
            .{ .start = third - @intFromBool(helix), .size = 1 },
        };
        const updated = (try updateTasks(a, content, null, null, null, null, .{ .value = 0, .line = null }, &ranges, helix)).?;
        defer a.free(updated);
        try std.testing.expectEqualStrings("é first &#3\r\nsecond\r\nthird &#8\r\nfourth &#4\r\nlast &#7", updated);
    }
}

test "order removal covers all selected lines but not a selection's exclusive end" {
    const a = std.testing.allocator;
    const content = "first &#9\nsecond &#3\nlast &#7";
    var ranges = [_]Range{.{ .start = 2, .size = std.mem.indexOf(u8, content, "last").? - 2 }};
    const updated = (try updateTasks(a, content, null, null, null, null, .{ .value = -1, .line = null }, &ranges, true)).?;
    defer a.free(updated);
    try std.testing.expectEqualStrings("first\nsecond\nlast &#7", updated);
}

test "order ranges support EOF and empty lines" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "task", "task\n" }) |content| {
        var ranges = [_]Range{.{ .start = content.len, .size = 0 }};
        const updated = (try updateTasks(a, content, null, null, null, null, .{ .value = 0, .line = null }, &ranges, true)).?;
        defer a.free(updated);
        const expected = if (content.len == 0) "&#0" else if (content[content.len - 1] == '\n') "task\n&#0" else "task &#0";
        try std.testing.expectEqualStrings(expected, updated);
    }
}

const states = [_]struct { name: []const u8, bullet: ?[]const u8 }{
    .{ .name = "TODO", .bullet = "[ ]" },
    .{ .name = "NEXT", .bullet = null },
    .{ .name = "GO", .bullet = "[*]" },
    .{ .name = "WIP", .bullet = "[/]" },
    .{ .name = "DONE", .bullet = "[x]" },
    .{ .name = "QUESTION", .bullet = "[?]" },
    .{ .name = "INFO", .bullet = "[i]" },
    .{ .name = "BLOCKED", .bullet = "[!]" },
    .{ .name = "HANDLED", .bullet = "[>]" },
    .{ .name = "PLANNED", .bullet = "[<]" },
    .{ .name = "ASSIGNED", .bullet = "[@]" },
    .{ .name = "CANCELED", .bullet = "[-]" },
};

fn bodyStart(line: []const u8) usize {
    const heading = std.mem.trimStart(u8, line, "#");
    const item = std.mem.trimStart(u8, line, " \t");
    if (heading.len < line.len and std.mem.startsWith(u8, heading, " ")) return line.len - heading.len + 1;
    if (std.mem.startsWith(u8, item, "- ") or std.mem.startsWith(u8, item, "* ")) return line.len - item.len + 2;
    return 0;
}

fn appendUpdatedLine(a: std.mem.Allocator, output: *std.ArrayList(u8), line: []const u8, state: []const u8) !void {
    const start = bodyStart(line);
    const body = line[start..];
    const is_bullet = start >= 2 and (line[start - 2] == '-' or line[start - 2] == '*');

    try output.appendSlice(a, line[0..start]);
    const rest = stripState(body);
    if (!std.mem.eql(u8, state, "-")) {
        var marker = state;
        if (is_bullet) {
            for (states) |entry| {
                if (std.mem.eql(u8, entry.name, state)) {
                    marker = entry.bullet orelse state;
                    break;
                }
            }
        }
        try output.appendSlice(a, marker);
        if (rest.len != 0 and marker[marker.len - 1] != ' ') try output.append(a, ' ');
    }
    try output.appendSlice(a, rest);
}

fn annotationLength(body: []const u8) ?usize {
    if (body.len < 2) return null;
    const delimiter: u8 = switch (body[0]) {
        '[' => ']',
        '(' => ')',
        else => return null,
    };
    const close: usize = if (body[1] == delimiter) 1 else 2;
    if (close >= body.len or body[close] != delimiter) return null;
    const end = close + 1;
    if (end == body.len or body[end] == ' ') return end;
    return null;
}

fn stripState(body: []const u8) []const u8 {
    if (annotationLength(body)) |end| return body[@min(end + 1, body.len)..];
    for (states) |entry| {
        if (!std.mem.startsWith(u8, body, entry.name)) continue;
        const end = entry.name.len;
        if (end == body.len) return body[end..];
        if (body[end] == ' ') return body[end + 1 ..];
    }
    return body;
}
