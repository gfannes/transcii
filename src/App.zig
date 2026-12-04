const std = @import("std");
const rubr = @import("rubr.zig");
const Options = @import("Options.zig");
const markdown = @import("markdown.zig");

const Self = @This();

a: std.mem.Allocator,
io: std.Io,

options: Options = undefined,

stdout_buf: [1024]u8 = undefined,
stdout_file_writer: std.Io.File.Writer = undefined,
stdout_writer: *std.Io.Writer = undefined,

pub fn init(self: *Self, pinit: std.process.Init) !void {
    self.options = .{ .a = self.a };
    try self.options.init(pinit);

    self.stdout_file_writer = .init(.stdout(), self.io, &self.stdout_buf);
    self.stdout_writer = &self.stdout_file_writer.interface;
}

pub fn deinit(self: *Self) void {
    self.options.deinit();
    self.stdout_writer.flush() catch {};
}

pub fn run(self: *Self) !void {
    try self.options.parse();

    if (self.options.print_help) {
        try self.options.printHelp(self.stdout_writer);
        return;
    }

    const input_fp = self.options.input_fp orelse return error.ExpectedInputFilename;
    const file_content = try std.Io.Dir.cwd().readFileAlloc(self.io, input_fp, self.a, .unlimited);
    defer self.a.free(file_content);

    var content = file_content;
    const updated = if (self.options.state != null or self.options.enable != null or self.options.order != null)
        try markdown.updateTasks(
            self.a,
            content,
            self.options.state,
            self.options.enable,
            self.options.line_number,
            self.options.enable_line,
            self.options.order,
            self.options.ranges.items,
            self.options.helix_ranges,
        )
    else
        null;
    defer if (updated) |buffer| self.a.free(buffer);
    if (updated) |buffer| content = buffer;

    var did_something = updated != null;
    if (self.options.junk) {
        var junk: Junk = .{ .inoutput = content };
        try junk.call();
        content = junk.inoutput;
        did_something = true;
    }
    if (self.options.ansi) {
        var ansi: Ansi = .{ .inoutput = content };
        try ansi.call();
        content = ansi.inoutput;
        did_something = true;
    }
    if (self.options.utf8) {
        var utf8: Utf8 = .{ .inoutput = content };
        try utf8.call();
        content = utf8.inoutput;
        did_something = true;
    }
    if (self.options.replace) |ab| {
        var replace: Replace = .{ .a = ab[0], .b = ab[1], .inoutput = content };
        replace.call();
        content = replace.inoutput;
        did_something = true;
    }
    if (self.options.newline) {
        var newline: Newline = .{ .inoutput = content };
        newline.call();
        content = newline.inoutput;
        did_something = true;
    }

    if (self.options.clean) {
        var clean: Clean = .{ .inoutput = content };
        clean.call();
        content = clean.inoutput;
        did_something = true;
    }

    if (!did_something) {
        if (self.options.enable == null) std.log.err("Did not do anything", .{});
    } else if (self.options.output_fp orelse (if (updated != null) input_fp else null)) |output| {
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = output, .data = content });
    }
}

const Utf8 = struct {
    inoutput: []u8,
    write_ix: usize = undefined,

    fn call(self: *@This()) !void {
        self.write_ix = 0;
        defer self.inoutput.len = self.write_ix;

        var strange: rubr.strng.Strange = .init(self.inoutput);

        while (strange.popOne()) |b0| {
            if (b0 <= 0x7f) {
                self.process_1(b0);
            } else if (b0 < 0xc2) {
                return error.IllegalUtf8;
            } else {
                const b1 = strange.popOne() orelse return error.ExpectedData;
                if (b0 <= 0xdf) {
                    try self.process_2(b0, b1);
                } else {
                    const b2 = strange.popOne() orelse return error.ExpectedData;
                    if (b0 <= 0xef) {
                        try self.process_3(b0, b1, b2);
                    } else {
                        if (b0 <= 0xef) {
                            const b3 = strange.popOne() orelse return error.ExpectedData;
                            try self.process_4(b0, b1, b2, b3);
                        } else {
                            return error.IllegalUtf8;
                        }
                    }
                }
            }
        }
    }

    fn process_1(self: *@This(), b0: u8) void {
        const ascii = b0;
        self.inoutput[self.write_ix] = ascii;
        self.write_ix += 1;
    }
    fn process_2(self: *@This(), b0: u8, b1: u8) !void {
        const codepoint: u16 = (@as(u16, b0) << 8) | b1;
        const ascii: u8 = switch (codepoint) {
            else => {
                std.log.err("Unsupported 2-byte codepoint 0x{x}", .{codepoint});
                return error.UnknownCodePoint;
            },
        };

        self.inoutput[self.write_ix] = ascii;
        self.write_ix += 1;
    }
    fn process_3(self: *@This(), b0: u8, b1: u8, b2: u8) !void {
        const codepoint: u24 = (@as(u24, b0) << 16) | (@as(u24, b1) << 8) | b2;
        const ascii: u8 = switch (codepoint) {
            0xe280a2 => '-',
            0xe28099 => '\'',
            0xe28093 => '-',
            0xe38081 => ',',
            else => {
                std.log.err("Unsupported 3-byte codepoint 0x{x}", .{codepoint});
                return error.UnknownCodePoint;
            },
        };

        self.inoutput[self.write_ix] = ascii;
        self.write_ix += 1;
    }
    fn process_4(self: *@This(), b0: u8, b1: u8, b2: u8, b3: u8) !void {
        const codepoint: u32 = (@as(u32, b0) << 24) | (@as(u32, b1) << 16) | (@as(u32, b2) << 8) | b3;
        const ascii: u8 = switch (codepoint) {
            else => {
                std.log.err("Unsupported 4-byte codepoint 0x{x}", .{codepoint});
                return error.UnknownCodePoint;
            },
        };

        self.inoutput[self.write_ix] = ascii;
        self.write_ix += 1;
    }
};

const Ansi = struct {
    inoutput: []u8,
    fn call(self: *@This()) !void {
        var write_ix: usize = 0;
        defer self.inoutput.len = write_ix;

        var strange: rubr.strng.Strange = .init(self.inoutput);
        while (strange.popTo('\x1b')) |str| {
            for (str, 0..) |ch, ix|
                self.inoutput[write_ix + ix] = ch;
            write_ix += str.len;

            // Drop the ANSI code
            _ = strange.popTo('m');
        }

        if (strange.popAll()) |str| {
            for (str, 0..) |ch, ix|
                self.inoutput[write_ix + ix] = ch;
            write_ix += str.len;
        }
    }
};

const Junk = struct {
    inoutput: []u8,
    fn call(self: *@This()) !void {
        var write_ix: usize = 0;
        defer self.inoutput.len = write_ix;

        var strange: rubr.strng.Strange = .init(self.inoutput);
        while (strange.popOne()) |b| {
            switch (b) {
                '\x00', '\xfe' => {},
                else => {
                    self.inoutput[write_ix] = b;
                    write_ix += 1;
                },
            }
        }
    }
};

const Clean = struct {
    inoutput: []u8,

    fn call(self: *@This()) void {
        var read_ix: usize = 0;
        var write_ix: usize = 0;
        var line_start = true;
        while (read_ix < self.inoutput.len) {
            if (line_start) {
                if (prefixLength(self.inoutput[read_ix..])) |len| {
                    read_ix += len;
                    if (read_ix < self.inoutput.len and self.inoutput[read_ix] == ' ') read_ix += 1;
                }
            }
            // Only match once at the original start of each line.
            line_start = false;
            if (read_ix == self.inoutput.len) break;
            const ch = self.inoutput[read_ix];
            self.inoutput[write_ix] = ch;
            write_ix += 1;
            read_ix += 1;
            line_start = ch == '\n' or ch == '\r';
        }
        self.inoutput.len = write_ix;
    }

    fn prefixLength(input: []const u8) ?usize {
        if (input.len == 0) return null;
        const bracketed = input[0] == '[';
        if (bracketed) {
            var end: usize = 1;
            while (end < input.len and std.ascii.isDigit(input[end])) : (end += 1) {}
            if (end > 1 and end < input.len and input[end] == ']') return end + 1;
        }

        const timestamp_format: []const u8 = if (bracketed) "[00:00:00.000]" else "00:00:00.000";
        if (input.len < timestamp_format.len) return null;
        for (timestamp_format, 0..) |ch, ix| {
            if (ch == '0') {
                if (!std.ascii.isDigit(input[ix])) return null;
            } else if (input[ix] != ch) {
                return null;
            }
        }
        // Do not partially strip a timestamp with extra fractional digits.
        if (!bracketed and input.len > timestamp_format.len and std.ascii.isDigit(input[timestamp_format.len])) return null;
        return timestamp_format.len;
    }
};

test "clean removes only bracketed numbers and timestamps at line starts" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "" },
        .{ .input = "[123]hello\n[0] world\n[42]", .expected = "hello\nworld\n" },
        .{ .input = "[1]  indented\n[2]\ttab\n[3] \r\n[4] ", .expected = " indented\n\ttab\n\r\n" },
        .{ .input = "\n[1]\n\n[22]last", .expected = "\n\n\nlast" },
        .{ .input = "[1]a\r\n[2]b\r[3]c", .expected = "a\r\nb\rc" },
        .{ .input = " [1]indented\ntext [2]\n\t[3]tab", .expected = " [1]indented\ntext [2]\n\t[3]tab" },
        .{ .input = "[]\n[+]\n[1+]\n[abc]\n[12x]\n[123\n[", .expected = "[]\n[+]\n[1+]\n[abc]\n[12x]\n[123\n[" },
        .{ .input = "[1][2]text", .expected = "[2]text" },
        .{ .input = "[123456789012345678901234567890]text", .expected = "text" },
        .{ .input = "[00:00:06.010] text\n[12:34:56.789]next\r\n[00:00:00.000]", .expected = "text\nnext\r\n" },
        .{ .input = "[00:00:06.010]  indent\n[00:00:06.010]\ttab\r[01:02:03.004] ", .expected = " indent\n\ttab\r" },
        .{ .input = "text [00:00:06.010]\n [00:00:06.010]", .expected = "text [00:00:06.010]\n [00:00:06.010]" },
        .{ .input = "[0:00:06.010]\n[00:00:06.01]\n[00:00:06.0100]\n[00:00:06,010]\n[00:00:0x.010]\n[00:00:06.010", .expected = "[0:00:06.010]\n[00:00:06.01]\n[00:00:06.0100]\n[00:00:06,010]\n[00:00:0x.010]\n[00:00:06.010" },
        .{ .input = "[00:00:06.010][1]text", .expected = "[1]text" },
        .{ .input = "00:00:06.010 text\n12:34:56.789next\r\n00:00:00.000", .expected = "text\nnext\r\n" },
        .{ .input = "00:00:06.010  indent\n00:00:06.010\ttab\r01:02:03.004 ", .expected = " indent\n\ttab\r" },
        .{ .input = "text 00:00:06.010\n 00:00:06.010\n123 text", .expected = "text 00:00:06.010\n 00:00:06.010\n123 text" },
        .{ .input = "0:00:06.010\n00:00:06.01\n00:00:06.0100\n00:00:06,010\n00:00:0x.010\n00:00:", .expected = "0:00:06.010\n00:00:06.01\n00:00:06.0100\n00:00:06,010\n00:00:0x.010\n00:00:" },
    };
    for (cases) |case| {
        const buffer = try std.testing.allocator.dupe(u8, case.input);
        defer std.testing.allocator.free(buffer);
        var clean: Clean = .{ .inoutput = buffer };
        clean.call();
        try std.testing.expectEqualStrings(case.expected, clean.inoutput);
    }
}

const Replace = struct {
    a: u8,
    b: u8,
    inoutput: []u8,
    fn call(self: *@This()) void {
        for (self.inoutput) |*ch| {
            if (ch.* == self.a)
                ch.* = self.b;
        }
    }
};

const Newline = struct {
    inoutput: []u8,
    fn call(self: *@This()) void {
        var write_ix: usize = 0;
        defer self.inoutput.len = write_ix;

        var strange: rubr.strng.Strange = .init(self.inoutput);
        while (strange.popTo('\n')) |str| {
            const len = if (str.len > 0 and str[str.len - 1] == '\r') str.len - 1 else str.len;

            for (str, 0..len) |ch, ix|
                self.inoutput[write_ix + ix] = ch;
            write_ix += str.len;

            self.inoutput[write_ix] = '\n';
            write_ix += 1;
        }

        if (strange.popAll()) |str| {
            for (str, 0..) |ch, ix|
                self.inoutput[write_ix + ix] = ch;
            write_ix += str.len;
        }
    }
};
