//! Desktop covering policy and the startup OSC 10/11 default-colour query. No process-global state.
const std = @import("std");
const platform = @import("platform");

pub const Color = [3]u8;
pub const Mode = enum { split, band };
/// Band mode requires a known terminal background. Construct runtime policies
/// with choose(); direct construction must preserve that invariant.
pub const Policy = struct {
    mode: Mode = .split,
    background: ?Color = null,

    pub fn choose(force_split: bool, background: ?Color) Policy {
        return .{ .mode = if (!force_split and background != null) .band else .split, .background = background };
    }

    pub fn paintedBackground(self: Policy) ?Color {
        return if (self.background) |color| nudge(color) else null;
    }
};

pub fn nudge(color: Color) Color {
    var result = color;
    result[2] = if (color[2] == 255) color[2] - 1 else color[2] + 1;
    return result;
}

pub fn writeBackground(writer: anytype, color: Color) !void {
    try writer.print("\x1b[48;2;{d};{d};{d}m", .{ color[0], color[1], color[2] });
}

/// Accept X11 rgb replies (one to four hex digits/channel) with BEL or ST.
/// Partial and malformed replies cannot enable band mode.
pub fn parseBackground(bytes: []const u8) ?Color {
    return parseColor(bytes, background_marker);
}

pub fn parseColor(bytes: []const u8, marker: []const u8) ?Color {
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, offset, marker)) |start| {
        offset = start + marker.len;
        const rest = bytes[offset..];
        const end = std.mem.indexOfAny(u8, rest, "\x07\x1b") orelse return null;
        if (rest[end] == '\x1b' and (end + 1 >= rest.len or rest[end + 1] != '\\')) continue;
        var fields = std.mem.splitScalar(u8, rest[0..end], '/');
        var color: Color = undefined;
        var valid = true;
        for (&color) |*channel| {
            const field = fields.next() orelse {
                valid = false;
                break;
            };
            if (field.len == 0 or field.len > 4) {
                valid = false;
                break;
            }
            for (field) |ch| if (!std.ascii.isHex(ch)) {
                valid = false;
                break;
            };
            if (!valid) break;
            const value = std.fmt.parseInt(u32, field, 16) catch {
                valid = false;
                break;
            };
            const max: u32 = (@as(u32, 1) << @as(u5, @intCast(field.len * 4))) - 1;
            channel.* = @intCast((value * 255 + max / 2) / max);
        }
        if (valid and fields.next() == null) return color;
    }
    return null;
}

pub const DefaultColors = struct {
    foreground: ?Color = null,
    background: ?Color = null,
};

pub const DefaultColorQuery = struct {
    foreground: bool = false,
    background: bool = false,
};

const foreground_query = "\x1b]10;?\x1b\\";
const background_query = "\x1b]11;?\x1b\\";
const foreground_marker = "\x1b]10;rgb:";
const background_marker = "\x1b]11;rgb:";

/// Before input capture, like the graphics probes: unrelated input is discarded.
/// Requested OSC 10/11 queries are written together and both replies share one
/// bounded deadline. Replies are matched by OSC number in either order; a
/// colour the terminal does not answer stays null. A bounded read handles
/// replies split across terminal reads.
pub fn queryDefaultColors(tty: platform.terminal.Tty, timeout_ms: i64, want: DefaultColorQuery) DefaultColors {
    var result: DefaultColors = .{};
    if (!want.foreground and !want.background) return result;
    var output = tty.output.writerStreaming(&.{});
    if (want.foreground) output.interface.writeAll(foreground_query) catch return result;
    if (want.background) output.interface.writeAll(background_query) catch return result;
    output.interface.flush() catch return result;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    const deadline = platform.time.milliTimestamp() + timeout_ms;
    while (platform.time.milliTimestamp() < deadline and len < replies.len) {
        const n = tty.input.read(replies[len..]) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return result,
        };
        len += n;
        if (want.foreground and result.foreground == null) result.foreground = parseColor(replies[0..len], foreground_marker);
        if (want.background and result.background == null) result.background = parseColor(replies[0..len], background_marker);
        if ((!want.foreground or result.foreground != null) and (!want.background or result.background != null)) return result;
        if (n == 0) platform.time.sleep(10 * std.time.ns_per_ms);
    }
    return result;
}

test "default background nudge changes only blue by one across all 8-bit values" {
    // #113: a covering default-colour cell must differ by one blue step.
    // Exhaustive generator covers blue 0, 254, 255 and every interior value.
    for (0..256) |blue| {
        const color: Color = .{ 17, 91, @intCast(blue) };
        const painted = nudge(color);
        try std.testing.expectEqual(color[0], painted[0]);
        try std.testing.expectEqual(color[1], painted[1]);
        try std.testing.expectEqual(@as(u8, @intCast(if (blue == 255) 254 else blue + 1)), painted[2]);
    }
}

test "unanswered colour query and forced fallback select splitting" {
    // #113: no reply must select splitting; an explicit fallback wins over a reply.
    for ([_]bool{ false, true }) |force| {
        try std.testing.expectEqual(Mode.split, Policy.choose(force, null).mode);
        try std.testing.expectEqual(if (force) Mode.split else Mode.band, Policy.choose(force, .{ 0, 0, 0 }).mode);
    }
}

test "OSC 11 parsing accepts complete replies and rejects partial or invalid colours" {
    // Protocol examples cover BEL, ST, hex widths, fragmented input and malformed replies.
    const reply = "noise\x1b]11;rgb:1212/3434/fefe\x1b\\";
    for (0..reply.len) |len| try std.testing.expectEqual(@as(?Color, null), parseBackground(reply[0..len]));
    try std.testing.expectEqual(@as(?Color, .{ 18, 52, 254 }), parseBackground(reply));
    try std.testing.expectEqual(@as(?Color, .{ 255, 0, 136 }), parseBackground("\x1b]11;rgb:f/0/8\x07"));
    try std.testing.expectEqual(@as(?Color, .{ 18, 52, 255 }), parseBackground("\x1b]11;rgb:12/34/ff\x07"));
    for ([_][]const u8{ "", "\x1b]10;rgb:00/00/00\x07", "\x1b]11;rgb:00/gg/00\x07", "\x1b]11;rgb:/00/00\x07", "\x1b]11;rgb:00000/00/00\x07", "\x1b]11;rgb:00/00/00/00\x07", "\x1b]11;rgb:00/00/00\x1bx" }) |bad| {
        try std.testing.expectEqual(@as(?Color, null), parseBackground(bad));
    }
}

/// Real nonblocking pipes stand in for the terminal's input/output boundary.
const PipeTerminal = struct {
    input: platform.fs.File,
    response: platform.fs.File,
    output: platform.fs.File,
    request: platform.fs.File,

    fn open() !PipeTerminal {
        const input_pipe = try platform.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        const output_pipe = try platform.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        return .{
            .input = .{ .io = std.testing.io, .handle = input_pipe[0] },
            .response = .{ .io = std.testing.io, .handle = input_pipe[1] },
            .output = .{ .io = std.testing.io, .handle = output_pipe[1] },
            .request = .{ .io = std.testing.io, .handle = output_pipe[0] },
        };
    }

    fn close(self: PipeTerminal) void {
        self.input.close();
        self.response.close();
        self.output.close();
        self.request.close();
    }

    fn reply(self: PipeTerminal, bytes: []const u8) !void {
        var writer = self.response.writerStreaming(&.{});
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    fn tty(self: PipeTerminal) platform.terminal.Tty {
        return .{ .input = self.input, .output = self.output };
    }

    /// The queries must be written exactly once, together, before any read.
    fn expectRequest(self: PipeTerminal, expected: []const u8) !void {
        var bytes: [64]u8 = undefined;
        try std.testing.expectEqualStrings(expected, bytes[0..try self.request.read(&bytes)]);
        try std.testing.expectError(error.WouldBlock, self.request.read(&bytes));
    }
};

test "startup query writes OSC 11 once and unanswered or malformed replies fall back" {
    // #113: query the terminal once; only a valid response enables band mode.
    for ([_][]const u8{ "", "\x1b]11;rgb:bad\x07", "\x1b]11;rgb:12/34/ff\x07" }) |reply| {
        const terminal = try PipeTerminal.open();
        defer terminal.close();
        try terminal.reply(reply);
        const colors = queryDefaultColors(terminal.tty(), 20, .{ .background = true });
        try std.testing.expectEqual(@as(?Color, null), colors.foreground);
        try std.testing.expectEqual(if (std.mem.eql(u8, reply, "\x1b]11;rgb:12/34/ff\x07")) Mode.band else Mode.split, Policy.choose(false, colors.background).mode);
        try terminal.expectRequest(background_query);
    }
}

// #133: OSC 10 and OSC 11 go out together and share one deadline. Replies are
// matched by OSC number in either order, and each colour may be absent
// independently of the other.
test "default colour query issues OSC 10 and 11 together and matches replies in either order" {
    const fg = "\x1b]10;rgb:0101/0202/0303\x1b\\";
    const bg = "\x1b]11;rgb:fe/fd/fc\x07";
    const fg_color: ?Color = .{ 1, 2, 3 };
    const bg_color: ?Color = .{ 254, 253, 252 };
    const Case = struct { reply: []const u8, foreground: ?Color, background: ?Color };
    for ([_]Case{
        .{ .reply = fg ++ bg, .foreground = fg_color, .background = bg_color },
        .{ .reply = bg ++ fg, .foreground = fg_color, .background = bg_color },
        .{ .reply = "noise" ++ bg ++ "noise" ++ fg, .foreground = fg_color, .background = bg_color },
        .{ .reply = fg, .foreground = fg_color, .background = null },
        .{ .reply = bg, .foreground = null, .background = bg_color },
        .{ .reply = "", .foreground = null, .background = null },
        .{ .reply = "\x1b]10;rgb:bad\x07" ++ bg, .foreground = null, .background = bg_color },
    }) |case| {
        const terminal = try PipeTerminal.open();
        defer terminal.close();
        try terminal.reply(case.reply);
        const colors = queryDefaultColors(terminal.tty(), 20, .{ .foreground = true, .background = true });
        try std.testing.expectEqualDeep(case.foreground, colors.foreground);
        try std.testing.expectEqualDeep(case.background, colors.background);
        try terminal.expectRequest(foreground_query ++ background_query);
    }
}

test "default colour query ignores colours it did not ask for and writes nothing when nothing is wanted" {
    const both = "\x1b]10;rgb:01/02/03\x07\x1b]11;rgb:04/05/06\x07";
    {
        const terminal = try PipeTerminal.open();
        defer terminal.close();
        try terminal.reply(both);
        const colors = queryDefaultColors(terminal.tty(), 20, .{ .foreground = true });
        try std.testing.expectEqualDeep(@as(?Color, .{ 1, 2, 3 }), colors.foreground);
        try std.testing.expectEqual(@as(?Color, null), colors.background);
        try terminal.expectRequest(foreground_query);
    }
    {
        const terminal = try PipeTerminal.open();
        defer terminal.close();
        const colors = queryDefaultColors(terminal.tty(), 20, .{});
        try std.testing.expectEqual(@as(?Color, null), colors.foreground);
        try std.testing.expectEqual(@as(?Color, null), colors.background);
        var bytes: [8]u8 = undefined;
        try std.testing.expectError(error.WouldBlock, terminal.request.read(&bytes));
    }
}

test "default colour query reassembles replies fragmented across reads" {
    // Split inside the OSC 11 reply, after OSC 10 has completed, so the
    // first read yields one colour and the second read completes the other.
    const reply = "\x1b]10;rgb:10/20/30\x1b\\\x1b]11;rgb:40/";
    const rest = "50/60\x1b\\";
    const terminal = try PipeTerminal.open();
    defer terminal.close();
    try terminal.reply(reply);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(t: PipeTerminal) void {
            platform.time.sleep(30 * std.time.ns_per_ms);
            t.reply(rest) catch {};
        }
    }.run, .{terminal});
    const colors = queryDefaultColors(terminal.tty(), 2000, .{ .foreground = true, .background = true });
    thread.join();
    try std.testing.expectEqualDeep(@as(?Color, .{ 0x10, 0x20, 0x30 }), colors.foreground);
    try std.testing.expectEqualDeep(@as(?Color, .{ 0x40, 0x50, 0x60 }), colors.background);
}

// Session creation queries both outer defaults; each reply must be associated
// with its OSC number. Generate channel boundaries and interior values.
test "foreground and background replies retain their OSC identity" {
    for ([_]u8{ 0, 1, 127, 254, 255 }) |value| {
        for ([_][]const u8{ "10", "11" }) |number| {
            var bytes: [100]u8 = undefined;
            const reply = try std.fmt.bufPrint(&bytes, "\x1b]{s};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ number, value, value, value });
            const marker = if (std.mem.eql(u8, number, "10")) "\x1b]10;rgb:" else "\x1b]11;rgb:";
            const other = if (std.mem.eql(u8, number, "10")) "\x1b]11;rgb:" else "\x1b]10;rgb:";
            try std.testing.expectEqualDeep(@as(?Color, .{ value, value, value }), parseColor(reply, marker));
            try std.testing.expectEqual(@as(?Color, null), parseColor(reply, other));
        }
    }
}
