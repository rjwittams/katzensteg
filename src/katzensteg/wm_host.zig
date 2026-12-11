const program_status = @import("program_status.zig");
const std = @import("std");
const system_io = @import("platform");
const xev = @import("xev");
const producer_control = @import("wm/producer_control.zig");
const wm_audio = @import("wm/audio.zig");
const Producer = @import("wm/producer.zig").Producer;
const Listener = @import("wm/listener.zig").Listener;
const ClientChannel = @import("wm/client.zig").ClientChannel;
const render_batch_protocol = @import("render_batch_protocol.zig");
const terminal_keys = @import("terminal_keys.zig");
const wm_command_input = @import("wm_command_input.zig");
const command_binding = @import("command_key.zig");
const command_menu = @import("command_menu.zig");
const command_overlay = @import("command_overlay.zig");
const attach_protocol = @import("attach_protocol.zig");
const terminal_batch_applier = @import("terminal_batch_applier.zig");
const blocking_trace = @import("blocking_trace.zig");
const DirectTty = @import("direct_tty.zig").DirectTty;
const Logger = @import("log.zig").Logger;
const config_mod = @import("config.zig");
const upload_path_mod = @import("upload_path.zig");
const cover = @import("wm/cover.zig");
const cleat_enabled = @import("features").cleat;
const session_content = if (cleat_enabled) @import("wm/session.zig") else @import("wm/session_disabled.zig");
const session_cells = @import("wm/session_cells.zig");
const ts_kitty = @import("termscene").kitty;

const wm_peer_line_queue_max_entries: usize = 256;
const wm_lifecycle_tick_ms: u64 = 20;

pub const TerminalSize = producer_control.TerminalSize;

pub const Rect = struct {
    row: i32,
    col: i32,
    rows: i32,
    cols: i32,

    pub fn toPresentationRectCells(self: Rect) render_batch_protocol.PresentationRectCells {
        return .{
            .row = self.row,
            .col = self.col,
            .rows = self.rows,
            .cols = self.cols,
        };
    }
};

pub const EventKind = enum {
    launch_started,
    launch_prompt,
    attach_sent,
    viewport_sent,
    input_sent,
    detach_sent,
    detached_received,
    shutdown_sent,
    process_exited,
    connection_closed,
    parse_error,
    focus_changed,
    audio,
};

pub const ProtocolEvent = struct {
    kind: EventKind,
    detail: []const u8,

    fn deinit(self: ProtocolEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.detail);
    }
};

pub const ProtocolEventLog = struct {
    allocator: std.mem.Allocator,
    events: []ProtocolEvent,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !ProtocolEventLog {
        const events = try allocator.alloc(ProtocolEvent, capacity);
        return .{ .allocator = allocator, .events = events };
    }

    pub fn deinit(self: *ProtocolEventLog) void {
        for (self.events[0..self.count]) |event| event.deinit(self.allocator);
        self.allocator.free(self.events);
        self.* = undefined;
    }

    pub fn record(self: *ProtocolEventLog, kind: EventKind, detail: []const u8) !void {
        if (self.events.len == 0) return;
        if (self.count == self.events.len) {
            self.events[0].deinit(self.allocator);
            std.mem.copyForwards(ProtocolEvent, self.events[0 .. self.events.len - 1], self.events[1..self.events.len]);
            self.count -= 1;
        }
        self.events[self.count] = .{ .kind = kind, .detail = try self.allocator.dupe(u8, detail) };
        self.count += 1;
    }

    pub fn len(self: *const ProtocolEventLog) usize {
        return self.count;
    }

    pub fn at(self: *const ProtocolEventLog, index: usize) ?ProtocolEvent {
        if (index >= self.count) return null;
        return self.events[index];
    }

    pub fn last(self: *const ProtocolEventLog) ?ProtocolEvent {
        if (self.count == 0) return null;
        return self.events[self.count - 1];
    }
};

pub const ProducerSessionState = enum {
    launching,
    running,
    draining,
    exited,
};

pub const WmWindowState = struct {
    window_id: []const u8,
    outer: Rect,
    attached: bool = false,

    pub fn init(window_id: []const u8, outer: Rect) WmWindowState {
        return .{ .window_id = window_id, .outer = outer };
    }

    pub fn markAttached(self: *WmWindowState) void {
        self.attached = true;
    }

    pub fn markDetached(self: *WmWindowState) void {
        self.attached = false;
    }
};

pub const WindowAction = enum {
    move_left,
    move_down,
    move_up,
    move_right,
    resize_narrower,
    resize_shorter,
    resize_taller,
    resize_wider,
};

pub const LayoutAction = enum {
    cascade,
    tile,
};

pub const LaunchPromptAction = union(enum) {
    none,
    changed,
    cancel,
    submit,
};

pub const Cell = struct {
    row: i32,
    col: i32,
};

pub const WmMouseHit = enum {
    desktop,
    content,
    close,
    title,
    resize_right,
    resize_bottom,
    resize_bottom_right,
};

pub const WmMouseDrag = struct {
    hit: WmMouseHit,
    start_cell: Cell,
    start_outer: Rect,

    pub fn start(hit: WmMouseHit, cell: Cell, outer: Rect) WmMouseDrag {
        return .{ .hit = hit, .start_cell = cell, .start_outer = outer };
    }

    pub fn update(self: WmMouseDrag, cell: Cell, terminal: TerminalSize) Rect {
        const drow = cell.row - self.start_cell.row;
        const dcol = cell.col - self.start_cell.col;
        var next = self.start_outer;
        switch (self.hit) {
            .title => {
                next.row += drow;
                next.col += dcol;
            },
            .resize_right => next.cols += dcol,
            .resize_bottom => next.rows += drow,
            .resize_bottom_right => {
                next.rows += drow;
                next.cols += dcol;
            },
            .desktop, .content, .close => {},
        }
        next.rows = @max(min_outer_rows, next.rows);
        next.cols = @max(min_outer_cols, next.cols);
        return clampOuterRect(next, terminal);
    }
};

pub const WmMouseInputState = struct {
    drag: ?WmMouseDrag = null,

    pub fn readMouseInput(self: *WmMouseInputState, bytes: []u8, outer: Rect, content: Rect, terminal: TerminalSize) InputRead {
        const mouse = parseSgrMouseAt(bytes, 0, terminal) orelse return .{ .action = .none };
        const cell = Cell{ .row = mouse.row, .col = mouse.col };
        if (!mouse.pressed) {
            const had_drag = self.drag != null;
            self.drag = null;
            return .{ .action = if (had_drag) .consume else .none };
        }
        if (self.drag) |drag| return .{ .action = .{ .mouse_drag = drag.update(cell, terminal) } };
        if ((mouse.button & (32 | 64 | 3)) != 0) return .{ .action = .none };

        const hit = mouseHitTest(outer, cell);
        switch (hit) {
            .close => return .{ .action = .close_focused },
            .title, .resize_right, .resize_bottom, .resize_bottom_right => {
                self.drag = WmMouseDrag.start(hit, cell, outer);
                return .{ .action = .{ .mouse_drag = outer } };
            },
            .content => {
                if (rectContainsCell(content, cell.row, cell.col)) return .{ .action = .forward, .bytes = bytes[0..mouse.len] };
                return .{ .action = .none };
            },
            .desktop => return .{ .action = .none },
        }
    }
};

pub const ChromeOptions = struct {
    // Desktop covering supplies its colour explicitly; exec keeps the terminal default.
    background: ?cover.Color = null,
    outer: Rect,
    title: []const u8,
    focused: bool = true,
    /// The speaker glyph, shown while the window's producer has audio open.
    audio: ?wm_audio.Glyph = null,
    // When set, chrome writes outside the terminal viewport are clipped so a
    // window dragged off the edge doesn't wrap onto the wrong terminal row.
    terminal: ?TerminalSize = null,
};

pub const StatusBandOptions = struct {
    background: ?cover.Color = null,
    terminal: TerminalSize,
    window: WmWindowState,
    upload_profile: render_batch_protocol.UploadProfile,
    presentation_status: WmPresentationStatus = .{},
    events: *const ProtocolEventLog,
};

pub const WmPresentationStatus = struct {
    input_supported: bool = true,
    seen: bool = false,
    ready_to_show: bool = false,
    source_px: ?render_batch_protocol.SourcePixels = null,
    effective_rect_cells: ?render_batch_protocol.PresentationRectCells = null,
};

const WmChromeSnapshot = struct {
    session_index: usize,
    outer: Rect,
    placeholder: bool = false,
    session_cells: bool = false,
};

const StatusSnapshot = struct { id: u64 = 0, state: ?program_status.State = null };

pub const WmDesktopRedrawState = struct {
    status_records: [default_wm_session_capacity]StatusSnapshot = @splat(.{}),
    cover_policy: cover.Policy = .{},
    menu: command_menu.Snapshot = .{},
    session_error: ?[]const u8 = null,
    /// Only the focused window is audible; Ctrl-] `s` toggles it.
    audio_solo: bool = true,
    previous_chrome: [default_wm_session_capacity]WmChromeSnapshot = undefined,
    previous_count: usize = 0,

    fn capture(self: *WmDesktopRedrawState, sessions: []const WmWindow, z_order: []const usize) void {
        self.previous_count = 0;
        for (z_order) |session_index| {
            if (session_index >= sessions.len) continue;
            const session = &sessions[session_index];
            if (!sessionIsDrawable(session)) continue;
            // Only the default interactive capacity gets previous-chrome cleanup tracking.
            if (self.previous_count >= self.previous_chrome.len) break;
            self.previous_chrome[self.previous_count] = .{ .session_index = session_index, .outer = session.window.outer, .placeholder = session.placeholder_image_id != null, .session_cells = session.content == .session };
            self.previous_count += 1;
        }
    }
};

pub const RunExecOptions = struct {
    title: []const u8,
    terminal: TerminalSize,
    aspect: render_batch_protocol.PresentationAspect = .fit,
    upload: render_batch_protocol.UploadPolicy,
};

const min_outer_rows: i32 = 6;
const min_outer_cols: i32 = 20;
const default_wm_session_capacity: usize = 32;
const max_launch_prompt_len: usize = 96;

const text_box = struct {
    const top_left = "┌";
    const top_right = "┐";
    const bottom_left = "└";
    const bottom_right = "┘";
    const tee_left = "├";
    const tee_right = "┤";
    const tee_down = "┬";
    const tee_up = "┴";
    const horizontal = "─";
    const vertical = "│";
};

pub fn applyWindowAction(window: *WmWindowState, action: WindowAction, terminal: TerminalSize) bool {
    return applyWindowActionWithPresentation(window, action, terminal, .{});
}

pub fn applyWindowActionWithPresentation(window: *WmWindowState, action: WindowAction, terminal: TerminalSize, presentation_status: WmPresentationStatus) bool {
    const previous = window.outer;
    var next = window.outer;
    switch (action) {
        .move_left => next.col -= 1,
        .move_down => next.row += 1,
        .move_up => next.row -= 1,
        .move_right => next.col += 1,
        .resize_narrower => next.cols -= 2,
        .resize_shorter => next.rows -= 1,
        .resize_taller => next.rows += 1,
        .resize_wider => next.cols += 2,
    }
    next.rows = @max(min_outer_rows, next.rows);
    next.cols = @max(min_outer_cols, next.cols);
    next = constrainOuterForPresentation(next, resizeAxisForAction(action), terminal, presentation_status);
    window.outer = clampOuterRect(next, terminal);
    return !std.meta.eql(previous, window.outer);
}

const ResizeAxis = enum {
    none,
    width,
    height,
};

fn resizeAxisForAction(action: WindowAction) ResizeAxis {
    return switch (action) {
        .resize_narrower, .resize_wider => .width,
        .resize_shorter, .resize_taller => .height,
        else => .none,
    };
}

fn resizeAxisForMouseHit(hit: WmMouseHit) ResizeAxis {
    return switch (hit) {
        .resize_right, .resize_bottom_right => .width,
        .resize_bottom => .height,
        else => .none,
    };
}

fn constrainOuterForPresentation(proposed: Rect, axis: ResizeAxis, terminal: TerminalSize, status: WmPresentationStatus) Rect {
    if (axis == .none) return proposed;
    const source = status.source_px orelse return proposed;
    if (source.w <= 0 or source.h <= 0 or terminal.pixel_width <= 0 or terminal.pixel_height <= 0 or terminal.cols <= 0 or terminal.rows <= 0) return proposed;

    var next = proposed;
    const content_cols = @max(1, next.cols - 2);
    const content_rows = @max(1, next.rows - 4);
    switch (axis) {
        .width => next.rows = rowsForContentCols(content_cols, source, terminal) + 4,
        .height => next.cols = colsForContentRows(content_rows, source, terminal) + 2,
        .none => {},
    }
    next.rows = @max(min_outer_rows, next.rows);
    next.cols = @max(min_outer_cols, next.cols);
    return next;
}

fn resolveInitialReadyPresentations(sessions: []WmWindow, terminal: TerminalSize) bool {
    var changed = false;
    for (sessions) |*session| {
        if (session.initial_presentation_resolved or !sessionIsVisible(session)) continue;
        if (!session.presentation_status.ready_to_show) continue;
        const next = initialResolvedOuterForPresentation(terminal, session.presentation_status) orelse {
            session.initial_presentation_resolved = true;
            continue;
        };
        session.initial_presentation_resolved = true;
        if (!std.meta.eql(session.window.outer, next)) {
            session.window.outer = next;
            changed = true;
        }
    }
    return changed;
}

fn initialResolvedOuterForPresentation(terminal: TerminalSize, status: WmPresentationStatus) ?Rect {
    const effective = status.effective_rect_cells orelse return null;
    if (effective.rows <= 0 or effective.cols <= 0) return null;
    return clampOuterRect(.{
        .row = effective.row - 3,
        .col = effective.col - 1,
        .rows = @max(min_outer_rows, effective.rows + 4),
        .cols = @max(min_outer_cols, effective.cols + 2),
    }, terminal);
}

fn rowsForContentCols(content_cols: i32, source: render_batch_protocol.SourcePixels, terminal: TerminalSize) i32 {
    const numerator = @as(i64, content_cols) * terminal.pixel_width * source.h * terminal.rows;
    const denominator = @as(i64, terminal.cols) * terminal.pixel_height * source.w;
    return @intCast(@min(@as(i64, std.math.maxInt(i32)), @max(@as(i64, 1), divRoundI64(numerator, denominator))));
}

fn colsForContentRows(content_rows: i32, source: render_batch_protocol.SourcePixels, terminal: TerminalSize) i32 {
    const numerator = @as(i64, content_rows) * terminal.pixel_height * source.w * terminal.cols;
    const denominator = @as(i64, terminal.rows) * terminal.pixel_width * source.h;
    return @intCast(@min(@as(i64, std.math.maxInt(i32)), @max(@as(i64, 1), divRoundI64(numerator, denominator))));
}

fn divRoundI64(numerator: i64, denominator: i64) i64 {
    if (denominator <= 0) return numerator;
    return @divTrunc(numerator + @divTrunc(denominator, 2), denominator);
}

const launch_request = @import("wm/launch.zig");
pub const SessionLaunchSpec = launch_request.Spec;

pub fn runProfile(io: std.Io, allocator: std.mem.Allocator, profile_name: []const u8) !u8 {
    return runSessionSpecs(io, allocator, &.{.{ .profile_name = profile_name }});
}

pub fn runProfiles(io: std.Io, allocator: std.mem.Allocator, profile_names: []const []const u8) !u8 {
    var specs = try allocator.alloc(SessionLaunchSpec, profile_names.len);
    defer allocator.free(specs);
    for (profile_names, 0..) |profile_name, i| {
        specs[i] = .{ .profile_name = profile_name };
    }
    return runSessionSpecs(io, allocator, specs);
}

pub fn runSessionSpecs(io: std.Io, allocator: std.mem.Allocator, specs: []const SessionLaunchSpec) !u8 {
    const exe = try system_io.fs.selfExePathAlloc(io, allocator);
    defer allocator.free(exe);
    return runSessionSpecsWithProducerExe(io, allocator, exe, specs);
}

pub fn runSessionSpecsWithProducerExe(io: std.Io, allocator: std.mem.Allocator, producer_exe: []const u8, specs: []const SessionLaunchSpec) !u8 {
    return runSessionSpecsWithOptions(io, allocator, producer_exe, specs, .{});
}

pub const runHeadless = @import("wm/headless.zig").run;

pub const PresentationMode = enum { positioned, placeholder };

pub const HostOptions = struct {
    presentation: PresentationMode = .positioned,
    listen_path: ?[]const u8 = null,
};

pub fn runSessionSpecsWithOptions(io: std.Io, allocator: std.mem.Allocator, producer_exe: []const u8, specs: []const SessionLaunchSpec, options: HostOptions) !u8 {
    return runMultiProfile(io, allocator, producer_exe, specs, options);
}

// The tag selects the content lifecycle and painter. Producer readiness state
// stays in the fixed window slot because queued events borrow its field addresses.
const WindowContent = union(enum) { producer, session: *session_content.Content };

const WmWindow = struct {
    content: WindowContent = .producer,
    resize_deferred: bool = false,
    cover_mode: cover.Mode = .split,
    placeholder_image_id: ?u32 = null,
    /// Whether the producer has been told the terminal's kitty keyboard
    /// flags, so its parser reads forwarded reports as real presses.
    keyboard_flags_sent: bool = false,
    /// Whether the producer has been told that forwarded mouse reports are
    /// in pixels.
    mouse_units_sent: bool = false,
    last_placeholder: ?render_batch_protocol.PlaceholderPresentation = null,
    profile_name: []const u8,
    session_id: u64 = 0,
    retired: bool = false,
    window: WmWindowState,
    upload: render_batch_protocol.UploadPolicy,
    presentation_status: WmPresentationStatus = .{},
    initial_presentation_resolved: bool = false,
    input_was_focused: bool = false,
    input_focus_initialized: bool = false,
    // Only launchers started by this host are waited for/reaped.
    producer: Producer = .{},
    stdout_buffer: std.ArrayList(u8) = .empty,
    stdout_ready: bool = false,
    stdout_poll_armed: bool = false,
    stdout_poll_supported: bool = true,
    stdout_poll_completion: xev.Completion = .{},
    wait_state: ChildWaitState = .{},
    state: ProducerSessionState = .launching,
    audio: wm_audio.Window = .{},

    fn focusedContent(self: WmWindow) Rect {
        return contentRectForOuter(self.window.outer);
    }
};

const WmPeerLineQueueEntry = struct {
    session: ?*WmWindow,
    line: []u8,
};

const WmPeerLineQueue = struct {
    allocator: std.mem.Allocator,
    mutex: system_io.Mutex = .{},
    not_full: system_io.Condition = .{},
    entries: std.ArrayList(WmPeerLineQueueEntry) = .empty,
    head: usize = 0,
    max_entries: usize = wm_peer_line_queue_max_entries,
    blocked_enqueue_count: usize = 0,
    closed: bool = false,
    blocking_trace_settings: blocking_trace.Settings = .{},
    blocking_trace_logger: ?*Logger = null,

    fn init(allocator: std.mem.Allocator) WmPeerLineQueue {
        return initWithMaxEntries(allocator, wm_peer_line_queue_max_entries);
    }

    fn initWithMaxEntries(allocator: std.mem.Allocator, max_entries: usize) WmPeerLineQueue {
        std.debug.assert(max_entries > 0);
        return .{ .allocator = allocator, .max_entries = max_entries };
    }

    fn enableBlockingTrace(self: *WmPeerLineQueue, settings: blocking_trace.Settings, logger: *Logger) void {
        self.blocking_trace_settings = settings;
        self.blocking_trace_logger = logger;
    }

    fn hasSession(self: *WmPeerLineQueue, session: *WmWindow) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.entries.items[self.head..]) |entry| if (entry.session == session) return true;
        return false;
    }

    fn close(self: *WmPeerLineQueue) void {
        self.mutex.lock();
        self.closed = true;
        self.not_full.broadcast();
        self.mutex.unlock();
    }

    fn deinit(self: *WmPeerLineQueue) void {
        self.close();
        self.mutex.lock();
        for (self.entries.items[self.head..]) |entry| self.allocator.free(entry.line);
        self.entries.deinit(self.allocator);
        self.mutex.unlock();
        self.not_full.deinit();
        self.mutex.deinit();
        self.* = undefined;
    }

    fn enqueueCopy(self: *WmPeerLineQueue, session: ?*WmWindow, line: []const u8) !void {
        const owned_line = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(owned_line);

        const trace_enabled = self.blocking_trace_settings.enabled;
        const lock_start_ns = if (trace_enabled) system_io.time.nanoTimestamp() else 0;
        self.mutex.lock();
        const lock_duration_ns = if (trace_enabled) blocking_trace.elapsedSince(lock_start_ns) else 0;
        defer self.mutex.unlock();
        self.traceBlocking("wm_peer_queue_lock", lock_duration_ns, line.len, self.entries.items.len - self.head);
        var wait_duration_ns: i128 = 0;
        while (!self.closed and self.entries.items.len - self.head >= self.max_entries) {
            self.blocked_enqueue_count += 1;
            const wait_start_ns = if (trace_enabled) system_io.time.nanoTimestamp() else 0;
            self.not_full.wait(&self.mutex);
            if (trace_enabled) wait_duration_ns += blocking_trace.elapsedSince(wait_start_ns);
            self.blocked_enqueue_count -= 1;
        }
        self.traceBlocking("wm_peer_queue_full_wait", wait_duration_ns, line.len, self.entries.items.len - self.head);
        if (self.closed) return error.QueueClosed;
        try self.entries.append(self.allocator, .{ .session = session, .line = owned_line });
    }

    fn traceBlocking(self: *WmPeerLineQueue, comptime context: []const u8, duration_ns: i128, line_bytes: usize, depth: usize) void {
        const settings = self.blocking_trace_settings;
        if (!blocking_trace.shouldLog(settings.enabled, duration_ns, settings.threshold_ns)) return;
        if (self.blocking_trace_logger) |logger| {
            logger.writeFmtScoped(.info, .wm, "blocking trace context={s} duration_us={d} line_bytes={d} queue_depth={d}", .{
                context,
                blocking_trace.micros(duration_ns),
                line_bytes,
                depth,
            });
        }
    }

    fn take(self: *WmPeerLineQueue, allocator: std.mem.Allocator, max_items: usize) !std.ArrayList(WmPeerLineQueueEntry) {
        var batch = std.ArrayList(WmPeerLineQueueEntry).empty;
        errdefer batch.deinit(allocator);

        self.mutex.lock();
        defer self.mutex.unlock();

        const available = self.entries.items.len - self.head;
        const count = if (max_items == 0) available else @min(max_items, available);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            try batch.append(allocator, self.entries.items[self.head + index]);
        }
        self.head += count;
        if (count > 0) self.not_full.broadcast();
        self.compactRetainedEntries();
        return batch;
    }

    fn compactRetainedEntries(self: *WmPeerLineQueue) void {
        if (self.head == 0) return;
        if (self.head == self.entries.items.len) {
            self.entries.clearRetainingCapacity();
            self.head = 0;
            return;
        }
        if (self.head < 256 or self.head * 2 < self.entries.items.len) return;

        const remaining = self.entries.items[self.head..];
        std.mem.copyForwards(WmPeerLineQueueEntry, self.entries.items[0..remaining.len], remaining);
        self.entries.shrinkRetainingCapacity(remaining.len);
        self.head = 0;
    }
};

const WmEventLoop = struct {
    loop: xev.Loop,
    lifecycle_timer: xev.Timer,
    session_wake: if (cleat_enabled) xev.Async else void,
    session_wake_completion: xev.Completion = .{},
    session_ready: bool = false,
    tty_poll_completion: xev.Completion = .{},
    lifecycle_timer_completion: xev.Completion = .{},
    tty_ready: bool = false,
    tty_poll_armed: bool = false,
    tty_poll_supported: bool = ttyXevPollSupported(),
    lifecycle_ready: bool = false,
    lifecycle_timer_armed: bool = false,

    fn init() !WmEventLoop {
        var loop = try xev.Loop.init(.{});
        errdefer loop.deinit();
        var timer = try xev.Timer.init();
        errdefer timer.deinit();
        return .{ .loop = loop, .lifecycle_timer = timer, .session_wake = if (cleat_enabled) try xev.Async.init() else {} };
    }

    fn deinit(self: *WmEventLoop) void {
        if (cleat_enabled) self.session_wake.deinit();
        self.lifecycle_timer.deinit();
        self.loop.deinit();
    }
};

fn onSessionWake(context: ?*anyopaque) callconv(.c) void {
    const events: *WmEventLoop = @ptrCast(@alignCast(context.?));
    events.session_wake.notify() catch {};
}

fn onSessionReady(context: ?*WmEventLoop, _: *xev.Loop, _: *xev.Completion, result: xev.Async.WaitError!void) xev.CallbackAction {
    result catch return .disarm;
    context.?.session_ready = true;
    return .rearm;
}

fn ttyXevPollSupported() bool {
    // Keep this as a capability hook rather than inlining `true`; the main loop
    // has a lifecycle-tick fallback for platforms where tty readiness polling
    // later proves unreliable.
    return true;
}

fn armWmEventSources(events: *WmEventLoop, tty: *DirectTty, sessions: []WmWindow) void {
    armWmTtyRead(events, tty);
    armWmLifecycleTick(events);
    for (sessions) |*session| armWmSessionStdoutRead(events, session);
}

fn armWmTtyRead(events: *WmEventLoop, tty: *DirectTty) void {
    if (!events.tty_poll_supported) return;
    if (events.tty_ready or events.tty_poll_armed) return;
    const file = xev.File.initFd(tty.file.handle);
    file.poll(&events.loop, &events.tty_poll_completion, .read, WmEventLoop, events, onWmTtyReadable);
    events.tty_poll_armed = true;
}

fn armWmLifecycleTick(events: *WmEventLoop) void {
    if (events.lifecycle_ready or events.lifecycle_timer_armed) return;
    events.lifecycle_timer.run(&events.loop, &events.lifecycle_timer_completion, wm_lifecycle_tick_ms, WmEventLoop, events, onWmLifecycleTick);
    events.lifecycle_timer_armed = true;
}

fn armWmSessionStdoutRead(events: *WmEventLoop, session: *WmWindow) void {
    if (!session.stdout_poll_supported) return;
    if (session.stdout_ready or session.stdout_poll_armed) return;
    const stdout_file = session.producer.channel.presentationFile() orelse return;
    const file = xev.File.initFd(stdout_file.handle);
    file.poll(&events.loop, &session.stdout_poll_completion, .read, WmWindow, session, onWmSessionStdoutReadable);
    session.stdout_poll_armed = true;
}

fn onWmTtyReadable(
    events: ?*WmEventLoop,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const state = events orelse return .disarm;
    _ = result catch {
        state.tty_poll_armed = false;
        state.tty_poll_supported = false;
        return .disarm;
    };
    state.tty_ready = true;
    state.tty_poll_armed = false;
    return .disarm;
}

fn onWmLifecycleTick(
    events: ?*WmEventLoop,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = result catch {};
    const state = events orelse return .disarm;
    state.lifecycle_ready = true;
    state.lifecycle_timer_armed = false;
    return .disarm;
}

fn onWmSessionStdoutReadable(
    session: ?*WmWindow,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const producer = session orelse return .disarm;
    _ = result catch {
        producer.stdout_poll_armed = false;
        producer.stdout_poll_supported = false;
        return .disarm;
    };
    producer.stdout_ready = true;
    producer.stdout_poll_armed = false;
    return .disarm;
}

fn runMultiProfile(io: std.Io, allocator: std.mem.Allocator, producer_exe: []const u8, specs: []const SessionLaunchSpec, options: HostOptions) !u8 {
    // Bind before opening the terminal, so a bad address cannot take it over.
    var listener: ?Listener = if (options.listen_path) |path| try Listener.init(io, allocator, path) else null;
    defer if (listener) |*host| host.deinit();
    const key_env = system_io.process.getEnvVarOwned(allocator, "KATZENSTEG_COMMAND_KEY") catch null;
    defer if (key_env) |value| allocator.free(value);
    const command_key = if (key_env) |value| try command_binding.parse(value) else @as(?u8, ']');
    var command_input = wm_command_input.Model.init(allocator, command_key);
    defer command_input.deinit();
    var last_input_ms: i64 = 0;
    var tty = try DirectTty.init(io);
    defer tty.deinit();
    writeStatusFile(tty.file, .{ .state = .idle, .title = "katzensteg" }) catch {};
    defer writeStatusFile(tty.file, .{ .state = .clear }) catch {};

    var logger = Logger.init(allocator);
    defer logger.deinit();
    var event_log = try ProtocolEventLog.init(allocator, 16);
    defer event_log.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_requested = std.atomic.Value(bool).init(false);
    var peer_queue = WmPeerLineQueue.init(allocator);
    defer peer_queue.deinit();
    const trace_blocking = blocking_trace.settingsFromEnv();
    if (trace_blocking.enabled) {
        logger.writeFmtScoped(.info, .wm, "blocking trace enabled threshold_ms={d}", .{@divTrunc(trace_blocking.threshold_ns, std.time.ns_per_ms)});
        peer_queue.enableBlockingTrace(trace_blocking, &logger);
    }

    var terminal = TerminalSize{
        .rows = tty.rows,
        .cols = tty.cols,
        .pixel_width = tty.pixel_width,
        .pixel_height = tty.pixel_height,
        .pixel_origin = ts_kitty.capabilities.mousePixelOrigin(ts_kitty.capabilities.detectTerminalIdentity()),
    };
    const session_capacity = @max(specs.len, default_wm_session_capacity);
    var sessions = try allocator.alloc(WmWindow, session_capacity);
    defer allocator.free(sessions);
    var z_order = try allocator.alloc(usize, session_capacity);
    defer allocator.free(z_order);
    var wm_events = try WmEventLoop.init();
    defer wm_events.deinit();
    if (cleat_enabled) wm_events.session_wake.wait(&wm_events.loop, &wm_events.session_wake_completion, WmEventLoop, &wm_events, onSessionReady);
    var initialized: usize = 0;
    var next_session_id: u64 = 1;
    var first_exit_code: u8 = 0;
    var provider: OptionalProvider = if (cleat_enabled) null else {};
    defer if (cleat_enabled) {
        if (provider) |value| {
            session_content.setWake(value, null, null);
            value.close();
        }
    };
    defer {
        peer_queue.close();
        for (sessions[0..initialized]) |*session| {
            if (session.content == .session) session.content.session.deinit();
            session.producer.deinit();
            session.stdout_buffer.deinit(allocator);
            deinitUploadPolicy(io, allocator, &session.upload);
            allocator.free(session.profile_name);
        }
    }

    // Capability probes read terminal replies directly. Finish them before
    // enabling input, then reuse the terminal's profile for every producer.
    const output_profile = blk: {
        var probe_upload = try selectUploadPolicy(allocator, tty.terminal());
        defer deinitUploadPolicy(io, allocator, &probe_upload);
        break :blk probe_upload.profile;
    };
    const split_env = system_io.process.getEnvVarOwned(allocator, "KATZENSTEG_WM_SPLIT_IMAGES") catch null;
    defer if (split_env) |value| allocator.free(value);
    // One bounded probe for both defaults: the covering policy needs the
    // background, cleat sessions need both, and the policy reuses the reply.
    const default_colors = cover.queryDefaultColors(tty.terminal(), 250, .{
        .foreground = cleat_enabled,
        .background = cleat_enabled or options.presentation == .positioned,
    });
    const cover_policy = if (options.presentation == .positioned)
        cover.Policy.choose(split_env != null and !std.mem.eql(u8, split_env.?, "0"), default_colors.background)
    else
        cover.Policy{};
    logger.writeFmtScoped(.info, .wm, "desktop cover mode={s}", .{@tagName(cover_policy.mode)});
    const foreground = default_colors.foreground;
    const background = default_colors.background;
    try tty.enableInputCapture();
    var session_error: ?[]u8 = null;
    defer if (session_error) |message| allocator.free(message);
    for (specs) |spec| {
        const i = initialized;
        z_order[i] = i;
        if (spec.kind == .profile) {
            var id: [32]u8 = undefined;
            writeStatusFile(tty.file, .{ .state = .working, .id = try std.fmt.bufPrint(&id, "window-{d}", .{next_session_id}), .title = spec.profile_name }) catch {};
        }
        sessions[i] = launchWindow(allocator, producer_exe, tty.file, terminal, spec, i, options.presentation, cover_policy.mode, output_profile, &event_log, &provider, &wm_events, &session_error, foreground, background) catch |err| {
            var status_id: [32]u8 = undefined;
            if (spec.kind == .profile) writeStatusFile(tty.file, .{ .state = .@"error", .id = try std.fmt.bufPrint(&status_id, "window-{d}", .{next_session_id}), .title = spec.profile_name, .msg = @errorName(err) }) catch {};
            next_session_id += 1;
            try recordLaunchFailure(&event_log, &logger, spec.profile_name, err);
            first_exit_code = 1;
            continue;
        };
        sessions[i].session_id = next_session_id;
        next_session_id += 1;
        initialized += 1;
        try startSessionProcessPolling(&sessions[i]);
    }

    var focused_index: usize = 0;
    var redraw_state = WmDesktopRedrawState{ .cover_policy = cover_policy, .session_error = session_error };
    var writer_state = tty.file.writerStreaming(&.{});
    const writer = &writer_state.interface;
    for (sessions[0..initialized], 0..) |session, index| if (session.content == .session) try deleteSessionGraphics(writer, index);
    try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
    for (sessions[0..initialized]) |*session| {
        try startSessionStdoutPolling(session);
    }
    logger.writeFmtScoped(.info, .wm, "multi-profile launch count={d}", .{initialized});

    var shutdown_sent = false;
    const keep_alive_when_empty = listener != null or specs.len == 0;
    var shutdown_deadline_ms: ?i64 = null;
    var accept_retry_ms: i64 = 0;
    var input_buf: [wm_input_buffer_len]u8 = undefined;
    var mouse_state = WmMouseInputState{};
    var launch_prompt = std.ArrayList(u8).empty;
    defer launch_prompt.deinit(allocator);
    while ((!shutdown_sent and keep_alive_when_empty) or !allSessionsDrained(sessions[0..initialized])) {
        syncInputFocus(sessions[0..initialized], if (command_input.armed or command_input.prompt or !command_input.terminal_focused) null else focused_index);
        syncAudioGains(sessions[0..initialized], focused_index, redraw_state.audio_solo);
        armWmEventSources(&wm_events, &tty, sessions[0..initialized]);
        try wm_events.loop.run(.once);
        for (sessions[0..initialized]) |*session| {
            if (!session.stdout_ready) continue;
            session.stdout_ready = false;
            _ = try drainSessionStdoutChunk(allocator, session, &peer_queue);
            _ = try drainMainLoopPeerLinesWithTrace(allocator, &peer_queue, writer, &tty_lock, &redraw_requested, trace_blocking, &logger);
        }
        if (wm_events.session_ready) {
            wm_events.session_ready = false;
            var changed = false;
            var failed_open: ?[]const u8 = null;
            var chrome_changed = false;
            for (sessions[0..initialized]) |*session| {
                if (session.content != .session or session.retired) continue;
                const was_watching = session.content.session.watching;
                const was_scrolled_back = session.content.session.mirror.scrolled_back;
                changed = try session.content.session.pump() or changed;
                chrome_changed = chrome_changed or was_watching != session.content.session.watching or was_scrolled_back != session.content.session.mirror.scrolled_back;
                switch (sessionOpening(session)) {
                    .pending => {},
                    .opened => {
                        session.state = .running;
                        session.window.markAttached();
                        try event_log.record(.attach_sent, session.profile_name);
                        // Paint new chrome together with the first session content.
                        chrome_changed = true;
                    },
                    .failed => {
                        session.state = .exited;
                        session.content.session.detach();
                        failed_open = session.profile_name;
                        first_exit_code = 1;
                    },
                    .settled => {},
                }
                if (session.content.session.ended()) changed = true;
            }
            const lifecycle = try reconcileExitedSessions(sessions[0..initialized], z_order[0..initialized], &focused_index, &mouse_state, &event_log, &logger);
            if (lifecycle.changed or failed_open != null or chrome_changed) {
                try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                // Focus and viewport events must not overwrite an async refusal.
                if (failed_open) |title| try recordLaunchFailure(&event_log, &logger, title, error.SessionOpenFailed);
                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
            } else if (changed) {
                tty_lock.lock();
                defer tty_lock.unlock();
                for (z_order[0..initialized]) |index| {
                    if (!sessionIsDrawable(&sessions[index]) or sessions[index].content != .session) continue;
                    try paintSessionContent(writer, terminal, sessions[0..initialized], z_order[0..initialized], index, focused_index, &event_log, &redraw_state, false);
                }
            }
        }

        if (wm_events.lifecycle_ready) {
            wm_events.lifecycle_ready = false;
            if (tty.refreshSize()) {
                terminal.rows = tty.rows;
                terminal.cols = tty.cols;
                terminal.pixel_width = tty.pixel_width;
                terminal.pixel_height = tty.pixel_height;
                for (sessions[0..initialized]) |*session| session.window.outer = clampOuterRect(session.window.outer, terminal);
                try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                redraw_requested.store(true, .seq_cst);
            }
            if (cleat_enabled) for (z_order[0..initialized]) |index| {
                if (!sessionIsDrawable(&sessions[index]) or sessions[index].content != .session) continue;
                if (sessions[index].content.session.images.pending) {
                    tty_lock.lock();
                    defer tty_lock.unlock();
                    try paintSessionContent(writer, terminal, sessions[0..initialized], z_order[0..initialized], index, focused_index, &event_log, &redraw_state, false);
                }
            };
            if (!wm_events.tty_poll_supported) wm_events.tty_ready = true;
            for (sessions[0..initialized]) |*session| {
                if (!session.stdout_poll_supported) session.stdout_ready = true;
            }
            if (shutdown_deadline_ms) |deadline| {
                if (system_io.time.milliTimestamp() >= deadline) {
                    for (sessions[0..initialized]) |*session| {
                        if (session.producer.child == null) session.producer.channel.deinit();
                    }
                }
            }
            for (sessions[0..initialized]) |*session| {
                session.producer.channel.flushControl() catch |err| {
                    logger.writeFmtScoped(.warn, .wm, "control flush failed: {s}", .{@errorName(err)});
                };
            }
            _ = try pollSessionChildExits(sessions[0..initialized]);
            if (first_exit_code == 0) for (sessions[0..initialized]) |session| {
                if (session.producer.child != null and session.wait_state.done.load(.seq_cst)) {
                    first_exit_code = childTermExitCode(session.wait_state.term);
                    if (first_exit_code != 0) break;
                }
            };
            const lifecycle = try reconcileExitedSessions(sessions[0..initialized], z_order[0..initialized], &focused_index, &mouse_state, &event_log, &logger);
            if (lifecycle.changed) {
                if (lifecycle.focus_changed or lifecycle.z_order_changed) try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
            }
        }
        // Queued lines hold pointers into the fixed session array. Retire only
        // after EOF, the readiness callback and all queued lines have drained.
        try retireFinishedSessions(io, allocator, sessions[0..initialized], &peer_queue, writer);
        if (!shutdown_sent) if (listener) |*host| {
            const now = system_io.time.milliTimestamp();
            if (now >= accept_retry_ms) host.acceptPending(now) catch |err| {
                logger.writeFmtScoped(.warn, .wm, "listener accept failed; retrying in one second: {s}", .{@errorName(err)});
                accept_retry_ms = now + 1000;
            };
            for (0..16) |_| {
                const registration = (try host.nextRegistration(now)) orelse break;
                defer allocator.free(registration.title);
                var channel = ClientChannel{ .socket = .{ .file = registration.file, .allocator = allocator } };
                var transferred = false;
                defer if (!transferred) channel.deinit();
                const index = availableSessionSlot(sessions[0..initialized], session_capacity) orelse continue;
                // Registration acknowledgement belongs to the listener protocol;
                // subsequent bytes are the existing embedded control protocol.
                const session_id = next_session_id;
                next_session_id += 1;
                channel.writer().print("{{\"type\":\"registered\",\"version\":1,\"session_id\":{d}}}\n", .{session_id}) catch continue;
                var session = attachProducerSession(allocator, tty.file, terminal, registration.title, index, &channel, options.presentation, cover_policy.mode, output_profile, &event_log) catch |err| {
                    var id: [32]u8 = undefined;
                    tty_lock.lock();
                    defer tty_lock.unlock();
                    program_status.write(writer, .{ .state = .@"error", .id = try std.fmt.bufPrint(&id, "window-{d}", .{session_id}), .title = registration.title, .msg = @errorName(err) }) catch {};
                    logger.writeFmtScoped(.warn, .wm, "external attach failed: {s}", .{@errorName(err)});
                    continue;
                };
                session.session_id = session_id;
                installSession(allocator, sessions, &initialized, index, session, z_order);
                transferred = true;
                try startSessionStdoutPolling(&sessions[index]);
                focused_index = index;
                bringWindowToFront(z_order[0..initialized], index);
                mouse_state = .{};
                try event_log.record(.focus_changed, sessions[index].profile_name);
                try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                redraw_requested.store(true, .seq_cst);
            }
        };
        if (redraw_requested.swap(false, .seq_cst)) {
            const initial_ready_changed = blk: {
                tty_lock.lock();
                defer tty_lock.unlock();
                break :blk resolveInitialReadyPresentations(sessions[0..initialized], terminal);
            };
            if (initial_ready_changed or options.presentation == .placeholder) {
                try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
            }
            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
        }
        if (!shutdown_sent) {
            if (wm_events.tty_ready) {
                wm_events.tty_ready = false;
                const n = system_io.posix.read(tty.file.handle, &input_buf) catch 0;
                if (n > 0) {
                    last_input_ms = system_io.time.milliTimestamp();
                    try command_input.feed(input_buf[0..n]);
                }
            }
            while (command_input.next(system_io.time.milliTimestamp() - last_input_ms >= 50)) |event| {
                const input: InputRead = switch (event) {
                    .prompt_key => |key| {
                        const prompt = try applyLaunchPromptKey(key, &launch_prompt, allocator);
                        switch (prompt) {
                            .none => {},
                            .changed => {
                                try recordLaunchPrompt(&event_log, launch_prompt.items);
                                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                            },
                            .cancel => {
                                command_input.finishPrompt();
                                launch_prompt.clearRetainingCapacity();
                                try event_log.record(.launch_prompt, "cancelled");
                                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                            },
                            .submit => {
                                command_input.finishPrompt();
                                if (launch_prompt.items.len == 0) {
                                    try event_log.record(.launch_prompt, "empty");
                                } else if (availableSessionSlot(sessions[0..initialized], session_capacity) == null) {
                                    try event_log.record(.parse_error, "session limit reached");
                                } else launch: {
                                    const new_index = availableSessionSlot(sessions[0..initialized], session_capacity).?;
                                    const spec = launch_request.prompt(launch_prompt.items) catch |err| {
                                        try recordLaunchFailure(&event_log, &logger, launch_prompt.items, err);
                                        break :launch;
                                    };
                                    if (spec.kind == .profile) {
                                        var id: [32]u8 = undefined;
                                        tty_lock.lock();
                                        defer tty_lock.unlock();
                                        program_status.write(writer, .{ .state = .working, .id = try std.fmt.bufPrint(&id, "window-{d}", .{next_session_id}), .title = spec.profile_name }) catch {};
                                    }
                                    var session = launchWindow(allocator, producer_exe, tty.file, terminal, spec, new_index, options.presentation, cover_policy.mode, output_profile, &event_log, &provider, &wm_events, &session_error, foreground, background) catch |err| {
                                        if (spec.kind == .profile) {
                                            var id: [32]u8 = undefined;
                                            tty_lock.lock();
                                            defer tty_lock.unlock();
                                            program_status.write(writer, .{ .state = .@"error", .id = try std.fmt.bufPrint(&id, "window-{d}", .{next_session_id}), .title = spec.profile_name, .msg = @errorName(err) }) catch {};
                                            next_session_id += 1;
                                        }
                                        redraw_state.session_error = session_error;
                                        try recordLaunchFailure(&event_log, &logger, launch_prompt.items, err);
                                        break :launch;
                                    };
                                    redraw_state.session_error = session_error;
                                    session.session_id = next_session_id;
                                    next_session_id += 1;
                                    installSession(allocator, sessions, &initialized, new_index, session, z_order);
                                    try startSessionProcessPolling(&sessions[new_index]);
                                    focused_index = new_index;
                                    bringWindowToFront(z_order[0..initialized], focused_index);
                                    mouse_state = .{};
                                    try startSessionStdoutPolling(&sessions[new_index]);
                                    try event_log.record(.focus_changed, sessions[focused_index].profile_name);
                                    try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                                }
                                launch_prompt.clearRetainingCapacity();
                                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                            },
                        }

                        continue;
                    },
                    .focus => |active| {
                        syncInputFocus(sessions[0..initialized], if (active) focused_index else null);
                        mouse_state = .{};
                        continue;
                    },
                    .command => |action| .{ .action = desktopCommandAction(action) },
                    .forward, .pointer => |bytes| blk: {
                        var window_pointer = false;
                        if (event == .pointer) {
                            const pointer = parseSgrMouseAt(bytes, 0, terminal) orelse break :blk .{ .action = .consume };
                            const menu = command_menu.Snapshot{ .active = command_input.armed, .rows = @intCast(terminal.rows), .cols = @intCast(terminal.cols) };
                            const cell = Cell{ .row = pointer.row, .col = pointer.col };
                            tty_lock.lock();
                            const chrome = if (hitSessionIndex(sessions[0..initialized], z_order[0..initialized], cell)) |index|
                                switch (mouseHitTest(sessions[index].window.outer, cell)) {
                                    .title, .close, .resize_right, .resize_bottom, .resize_bottom_right => true,
                                    .desktop, .content => false,
                                }
                            else
                                false;
                            tty_lock.unlock();
                            switch (command_input.routePointer(pointer.button, pointer.pressed, menu.hit(pointer.col, pointer.row), chrome)) {
                                .consume => break :blk .{ .action = .consume },
                                .window => window_pointer = true,
                                .application => {},
                            }
                        }
                        if (keyboardFlagsReply(bytes)) |flags| tty.keyboard_protocol_flags = flags;
                        if (mouseUnitsReply(bytes)) |units| tty.mouse_units = units;
                        terminal.mouse_units = tty.mouse_units;
                        tty_lock.lock();
                        defer tty_lock.unlock();
                        var routed = readInputForSessionsBytes(bytes, &mouse_state, sessions[0..initialized], z_order[0..initialized], &focused_index, terminal);
                        if (window_pointer and routed.action == .forward) routed.action = .consume;
                        break :blk routed;
                    },
                };

                if (input.focus_changed) {
                    command_input.focusByClick();
                    syncInputFocus(sessions[0..initialized], if (command_input.armed or command_input.prompt or !command_input.terminal_focused) null else focused_index);
                    try event_log.record(.focus_changed, sessions[focused_index].profile_name);
                    try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                    try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                }
                if (initialized > 0 and sessions[focused_index].resize_deferred and mouse_state.drag == null) {
                    sessions[focused_index].resize_deferred = false;
                    try updateSessionGeometry(&sessions[focused_index], terminal);
                }
                switch (input.action) {
                    .none, .consume => {},
                    .start_launch => {
                        launch_prompt.clearRetainingCapacity();
                        try recordLaunchPrompt(&event_log, launch_prompt.items);
                        try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                    },
                    .focus_next => {
                        if (nextVisibleSessionIndex(sessions[0..initialized], focused_index)) |next_index| {
                            focused_index = next_index;
                            bringWindowToFront(z_order[0..initialized], focused_index);
                            mouse_state = .{};
                            try event_log.record(.focus_changed, sessions[focused_index].profile_name);
                            try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                        }
                    },
                    .close_focused => {
                        if (initialized == 0) continue;
                        const focused = &sessions[focused_index];
                        try shutdownSession(focused, &event_log, &logger);
                        if (nextVisibleSessionIndex(sessions[0..initialized], focused_index)) |next_index| {
                            focused_index = next_index;
                            bringWindowToFront(z_order[0..initialized], focused_index);
                            mouse_state = .{};
                            try event_log.record(.focus_changed, sessions[focused_index].profile_name);
                            try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                        }
                        try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                    },
                    .request_control => {
                        if (initialized > 0 and sessions[focused_index].content == .session)
                            sessions[focused_index].content.session.requestControl() catch |err| {
                                logger.writeFmtScoped(.warn, .wm, "session control request failed profile={s}: {s}", .{ sessions[focused_index].profile_name, @errorName(err) });
                            };
                    },
                    .forward => {
                        if (initialized == 0) continue;
                        try forwardInputToSession(&sessions[focused_index], input.bytes, terminal, tty.keyboard_protocol_flags, &event_log, &logger);
                    },
                    .quit => {
                        shutdown_sent = true;
                        shutdown_deadline_ms = system_io.time.milliTimestamp() + 2000;
                        for (sessions[0..initialized]) |*session| try shutdownSession(session, &event_log, &logger);
                        try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                    },
                    .window => |action| {
                        if (initialized == 0) continue;
                        const focused = &sessions[focused_index];
                        const presentation_status = blk: {
                            tty_lock.lock();
                            defer tty_lock.unlock();
                            break :blk focused.presentation_status;
                        };
                        if (applyWindowActionWithPresentation(&focused.window, action, terminal, presentation_status)) {
                            try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                        }
                    },
                    .audio => |command| {
                        if (try applyAudioCommand(sessions[0..initialized], focused_index, &redraw_state, command, &event_log)) {
                            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                        }
                    },
                    .layout => |action| {
                        if (applyLayoutAction(sessions[0..initialized], action, terminal)) {
                            mouse_state = .{};
                            try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                        }
                    },
                    .mouse_drag => |outer| {
                        if (initialized == 0) continue;
                        const focused = &sessions[focused_index];
                        focused.resize_deferred = if (mouse_state.drag) |drag| drag.hit != .title else false;
                        const presentation_status = blk: {
                            tty_lock.lock();
                            defer tty_lock.unlock();
                            break :blk focused.presentation_status;
                        };
                        const next_outer = if (mouse_state.drag) |drag|
                            constrainOuterForPresentation(outer, resizeAxisForMouseHit(drag.hit), terminal, presentation_status)
                        else
                            outer;
                        if (!std.meta.eql(focused.window.outer, next_outer)) {
                            focused.window.outer = clampOuterRect(next_outer, terminal);
                            try sendViewportZOrderForSessions(sessions[0..initialized], z_order[0..initialized], terminal, .fit, &event_log, &logger);
                            try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
                        }
                    },
                }
            }
            const menu = command_menu.Snapshot{ .active = command_input.armed, .hint = command_input.hint, .binding = command_key orelse ']', .cols = @intCast(terminal.cols), .rows = @intCast(terminal.rows), .desktop = true };
            if (!std.meta.eql(menu, redraw_state.menu)) {
                redraw_state.menu = menu;
                try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
            }
        }
    }

    for (sessions[0..initialized]) |*session| {
        closeSessionControl(session);
    }
    for (sessions[0..initialized]) |*session| {
        try waitForSessionChildExit(session);
        const already_recorded_exit = session.state == .exited;
        session.state = .exited;
        _ = try drainSessionStdoutAvailable(allocator, session, &peer_queue);
        if (!already_recorded_exit) try event_log.record(sessionEndEvent(session), session.profile_name);
    }
    peer_queue.close();
    while (try drainQueuedPeerLinesWithTrace(allocator, &peer_queue, writer, &tty_lock, &redraw_requested, 0, trace_blocking, &logger)) {}
    try redrawDesktopManyLocked(&tty_lock, writer, terminal, sessions[0..initialized], z_order[0..initialized], focused_index, &event_log, &redraw_state);
    for (sessions[0..initialized], 0..) |*session, index| {
        if (!session.retired) try deleteSessionGraphics(writer, index);
    }
    if (shutdown_sent) return 0;
    if (first_exit_code != 0) return first_exit_code;
    for (sessions[0..initialized]) |*session| {
        if (session.producer.child == null) continue;
        const code = childTermExitCode(session.wait_state.term);
        if (code != 0) return code;
    }
    return 0;
}

fn allSessionsDrained(sessions: []const WmWindow) bool {
    if (!allSessionsDone(sessions)) return false;
    for (sessions) |session| if (session.producer.channel.presentationFile() != null) return false;
    return true;
}

fn recordLaunchFailure(events: *ProtocolEventLog, logger: *Logger, profile: []const u8, err: anyerror) !void {
    const detail = try std.fmt.allocPrint(events.allocator, "launch failed: {s}: {s}", .{ profile, @errorName(err) });
    defer events.allocator.free(detail);
    logger.writeFmtScoped(.warn, .wm, "{s}", .{detail});
    try events.record(.parse_error, detail);
}

const wm_input_buffer_len = 256;

fn availableSessionSlot(sessions: []const WmWindow, capacity: usize) ?usize {
    for (sessions, 0..) |session, i| if (session.retired) return i;
    return if (sessions.len < capacity) sessions.len else null;
}

fn installSession(allocator: std.mem.Allocator, sessions: []WmWindow, initialized: *usize, index: usize, session: WmWindow, z_order: []usize) void {
    if (index < initialized.*) {
        std.debug.assert(sessions[index].retired);
        if (sessions[index].content == .session) sessions[index].content.session.deinit();
        sessions[index].stdout_buffer.deinit(allocator);
        allocator.free(sessions[index].profile_name);
    } else {
        z_order[index] = index;
        initialized.* += 1;
    }
    sessions[index] = session;
}

fn retireFinishedSessions(io: std.Io, allocator: std.mem.Allocator, sessions: []WmWindow, queue: *WmPeerLineQueue, writer: anytype) !void {
    for (sessions, 0..) |*session, index| {
        if (session.retired or session.state != .exited or session.producer.channel.presentationFile() != null or session.stdout_poll_armed) continue;
        if (queue.hasSession(session)) continue;
        try deleteSessionGraphics(writer, index);
        session.producer.channel.deinit();
        deinitUploadPolicy(io, allocator, &session.upload);
        session.retired = true;
    }
}

fn deleteSessionGraphics(writer: anytype, index: usize) !void {
    const range = (try idRangesForSession(index)).image;
    // Kitty's range deletion removes both placements and image storage.
    // Only this slot's assigned IDs are deleted, after its last batch.
    try writer.print("\x1b_Ga=d,d=R,x={d},y={d},q=2;\x1b\\", .{ range.start, range.end });
}

const OptionalProvider = if (cleat_enabled) ?session_content.Provider else void;

fn launchWindow(allocator: std.mem.Allocator, producer_exe: []const u8, tty_file: system_io.fs.File, terminal: TerminalSize, spec: SessionLaunchSpec, index: usize, presentation: PresentationMode, cover_mode: cover.Mode, output_profile: render_batch_protocol.UploadProfile, events: *ProtocolEventLog, provider: *OptionalProvider, wm_events: *WmEventLoop, session_error: *?[]u8, foreground: ?cover.Color, background: ?cover.Color) !WmWindow {
    if (spec.kind == .profile) return launchProducerSession(allocator, producer_exe, tty_file, terminal, spec, index, presentation, cover_mode, output_profile, events);
    if (!cleat_enabled) return error.SessionWindowsDisabled;
    if (provider.* == null) {
        const binary = system_io.process.getEnvVarOwned(allocator, "KATZENSTEG_CLEAT_BINARY") catch try allocator.dupe(u8, "cleat");
        defer allocator.free(binary);
        const root = system_io.process.getEnvVarOwned(allocator, "CLEAT_RUNTIME_DIR") catch try allocator.dupe(u8, "");
        defer allocator.free(root);
        switch (try session_content.Provider.open(allocator, tty_file.io, binary, root, session_content.pin)) {
            .mismatch => |mismatch| {
                const message = try std.fmt.allocPrint(allocator, "cleat mismatch: library {d}/{d}, installed {d}/{d} (ABI/protocol)", .{ mismatch.expected.abi, mismatch.expected.protocol, mismatch.actual.abi, mismatch.actual.protocol });
                if (session_error.*) |previous| allocator.free(previous);
                session_error.* = message;
                return error.VersionMismatch;
            },
            .provider => |value| provider.* = value,
        }
        session_content.setWake(provider.*.?, onSessionWake, wm_events);
    }
    const outer = cascadedOuterRect(terminal, index);
    const area = contentRectForOuter(outer);
    const cols: u16 = @intCast(@max(1, area.cols));
    const rows: u16 = @intCast(@max(1, area.rows));
    const content = if (spec.kind == .term)
        try session_content.Content.create(allocator, provider.*.?, spec.profile_name, cols, rows, foreground, background)
    else
        try session_content.Content.attach(allocator, provider.*.?, spec.profile_name, cols, rows);
    errdefer content.deinit();
    const title = try allocator.dupe(u8, try content.session.?.id());
    errdefer allocator.free(title);
    var window = WmWindow{ .content = .{ .session = content }, .profile_name = title, .window = WmWindowState.init("main", outer), .upload = .{ .profile = .file_whole }, .state = .launching, .initial_presentation_resolved = true, .presentation_status = .{ .ready_to_show = true }, .cover_mode = cover_mode };
    try updateSessionGeometry(&window, terminal);
    wm_events.session_ready = true;
    if (session_error.*) |previous| allocator.free(previous);
    session_error.* = null;
    return window;
}

fn launchProducerSession(allocator: std.mem.Allocator, producer_exe: []const u8, tty_file: system_io.fs.File, terminal: TerminalSize, spec: SessionLaunchSpec, session_index: usize, presentation: PresentationMode, cover_mode: cover.Mode, output_profile: render_batch_protocol.UploadProfile, events: *ProtocolEventLog) !WmWindow {
    const io = tty_file.io;
    const producer = try Producer.spawn(io, allocator, producer_exe, spec.profile_name, spec.extra_args);
    return finishProducerLaunch(allocator, producer, tty_file, terminal, spec, session_index, presentation, cover_mode, output_profile, events);
}

// Owns the spawned child while initial attach is fallible. Failure closes the
// transport, kills the child and waits for it before returning to the caller.
fn finishProducerLaunch(allocator: std.mem.Allocator, spawned: Producer, tty_file: system_io.fs.File, terminal: TerminalSize, spec: SessionLaunchSpec, session_index: usize, presentation: PresentationMode, cover_mode: cover.Mode, output_profile: render_batch_protocol.UploadProfile, events: *ProtocolEventLog) !WmWindow {
    var producer = spawned;
    errdefer producer.deinit();
    var session = try attachProducerSession(allocator, tty_file, terminal, spec.profile_name, session_index, &producer.channel, presentation, cover_mode, output_profile, events);
    session.producer.child = producer.child;
    return session;
}

// Takes ownership of the channel only on success. Both owned and external
// producers use the same presentation allocation and initial attach.
fn attachProducerSession(allocator: std.mem.Allocator, tty_file: system_io.fs.File, terminal: TerminalSize, title: []const u8, session_index: usize, channel: *ClientChannel, presentation: PresentationMode, cover_mode: cover.Mode, output_profile: render_batch_protocol.UploadProfile, events: *ProtocolEventLog) !WmWindow {
    const io = tty_file.io;
    var upload = try uploadPolicyForSession(allocator, output_profile, session_index);
    errdefer deinitUploadPolicy(io, allocator, &upload);
    const owned_title = try allocator.dupe(u8, title);
    errdefer allocator.free(owned_title);

    var session = WmWindow{
        .cover_mode = cover_mode,
        .profile_name = owned_title,
        .window = WmWindowState.init("main", cascadedOuterRect(terminal, session_index)),
        .upload = upload,
    };
    if (channel.controlFile() == null) return error.ControlChannelClosed;
    const ranges = try idRangesForSession(session_index);
    const session_rect = session.focusedContent().toPresentationRectCells();
    if (presentation == .placeholder) session.placeholder_image_id = ranges.image.start;
    const placeholder = placeholderTarget(&session, terminal);
    session.last_placeholder = placeholder;
    try writeInitialControl(channel.writer(), .{
        .rect_cells = session_rect,
        .placeholder = placeholder,
        .aspect = .fit,
        .z_base = zBaseForSlot(session_index, cover_mode),
        .terminal = terminal,
        .clip_cells = computeClipForRect(session_rect, terminal),
        .image_ids = ranges.image,
        .placement_ids = ranges.placement,
        .upload = session.upload,
    });
    session.window.markAttached();
    session.state = .running;
    try events.record(.attach_sent, owned_title);
    session.producer.channel = channel.*;
    return session;
}

const buildProducerArgv = @import("wm/producer.zig").buildArgv;

fn startSessionStdoutPolling(session: *WmWindow) !void {
    const stdout_file = session.producer.channel.presentationFile() orelse return;
    setNonBlocking(stdout_file.handle);
}

fn drainSessionStdoutAvailable(allocator: std.mem.Allocator, session: *WmWindow, peer_queue: *WmPeerLineQueue) !bool {
    var made_progress = false;
    while (try drainSessionStdoutChunk(allocator, session, peer_queue)) {
        made_progress = true;
    }
    return made_progress;
}

fn drainSessionStdoutChunk(allocator: std.mem.Allocator, session: *WmWindow, peer_queue: *WmPeerLineQueue) !bool {
    return drainSessionStdoutChunkWithLimit(allocator, session, peer_queue, 8192);
}

fn drainSessionStdoutChunkWithLimit(allocator: std.mem.Allocator, session: *WmWindow, peer_queue: *WmPeerLineQueue, max_bytes: usize) !bool {
    const stdout_file = session.producer.channel.presentationFile() orelse return false;

    var buf: [8192]u8 = undefined;
    const limit = @min(max_bytes, buf.len);
    if (limit == 0) return false;
    const n = stdout_file.read(buf[0..limit]) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => {
            session.producer.channel.closePresentation();
            try flushPeerStdoutBuffer(session, peer_queue);
            return false;
        },
    };
    if (n == 0) {
        session.producer.channel.closePresentation();
        try flushPeerStdoutBuffer(session, peer_queue);
        return true;
    }
    try queuePeerStdoutBytes(allocator, session, peer_queue, buf[0..n]);
    return true;
}

fn queuePeerStdoutBytes(allocator: std.mem.Allocator, session: *WmWindow, peer_queue: *WmPeerLineQueue, bytes: []const u8) !void {
    for (bytes) |byte| {
        if (byte == '\n') {
            try peer_queue.enqueueCopy(session, session.stdout_buffer.items);
            session.stdout_buffer.clearRetainingCapacity();
        } else if (byte != '\r') {
            try session.stdout_buffer.append(allocator, byte);
        }
    }
}

fn flushPeerStdoutBuffer(session: *WmWindow, peer_queue: *WmPeerLineQueue) !void {
    if (session.stdout_buffer.items.len == 0) return;
    try peer_queue.enqueueCopy(session, session.stdout_buffer.items);
    session.stdout_buffer.clearRetainingCapacity();
}

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = system_io.posix.fcntl(fd, std.posix.F.GETFL, 0) catch return;
    var typed_flags: std.posix.O = @bitCast(@as(u32, @intCast(flags)));
    typed_flags.NONBLOCK = true;
    _ = system_io.posix.fcntl(fd, std.posix.F.SETFL, @as(u32, @bitCast(typed_flags))) catch {};
}

fn startSessionProcessPolling(session: *WmWindow) !void {
    if (session.producer.child) |*child| try child.waitForSpawn();
}

fn pollSessionChildExits(sessions: []WmWindow) !bool {
    var changed = false;
    for (sessions) |*session| {
        if (try pollSessionChildExit(session)) changed = true;
    }
    return changed;
}

fn pollSessionChildExit(session: *WmWindow) !bool {
    if (session.wait_state.done.load(.seq_cst)) return false;
    const term = (try session.producer.pollExit()) orelse return false;
    markSessionChildExited(session, term);
    return true;
}

fn waitForSessionChildExit(session: *WmWindow) !void {
    const child = if (session.producer.child) |*child| child else return;
    if (session.wait_state.done.load(.seq_cst)) return;
    markSessionChildExited(session, child.wait() catch .{ .Unknown = 0 });
}

fn markSessionChildExited(session: *WmWindow, term: system_io.process.Child.Term) void {
    session.producer.child.?.term = term;
    session.wait_state.term = term;
    // term is safe to read after done is observed true; seq_cst releases the write.
    session.wait_state.done.store(true, .seq_cst);
}

const childTermFromStatus = @import("wm/producer.zig").termFromStatus;

pub fn runExecWithWriter(io: std.Io, allocator: std.mem.Allocator, argv: []const []const u8, writer: anytype, options: RunExecOptions) !u8 {
    if (argv.len == 0) return 64;

    const outer = initialOuterRect(options.terminal);
    try renderChrome(writer, .{
        .outer = outer,
        .title = options.title,
        .focused = true,
        .terminal = windowAreaForTerminal(options.terminal),
    });

    var child = system_io.process.Child.init(io, argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    try child.spawn();

    if (child.stdin) |stdin_file| {
        child.stdin = null;
        const exec_rect = contentRectForOuter(outer).toPresentationRectCells();
        var output_writer = stdin_file.writerStreaming(&.{});
        try writeInitialControl(&output_writer.interface, .{
            .rect_cells = exec_rect,
            .aspect = options.aspect,
            .terminal = options.terminal,
            .clip_cells = computeClipForRect(exec_rect, options.terminal),
            .upload = options.upload,
        });
        stdin_file.close();
    }

    if (child.stdout) |stdout_file| {
        child.stdout = null;
        try applyPeerStdout(allocator, stdout_file, writer);
    }

    return childTermExitCode(try child.wait());
}

fn initialOuterRect(terminal: TerminalSize) Rect {
    return clampOuterRect(.{
        .row = 1,
        .col = 1,
        .rows = @max(min_outer_rows, terminal.rows - 2),
        .cols = @max(min_outer_cols, terminal.cols - 4),
    }, terminal);
}

fn cascadedOuterRect(terminal: TerminalSize, index: usize) Rect {
    const base = initialOuterRect(terminal);
    const offset: i32 = @intCast(@min(index, @as(usize, 16)));
    return clampOuterRect(.{
        .row = base.row + offset,
        .col = base.col + offset * 2,
        .rows = base.rows,
        .cols = base.cols,
    }, terminal);
}

fn hitWindowIndex(windows: []const WmWindowState, z_order: []const usize, cell: Cell) ?usize {
    var index = z_order.len;
    while (index > 0) {
        index -= 1;
        const window_index = z_order[index];
        if (window_index < windows.len and rectContainsCell(windows[window_index].outer, cell.row, cell.col)) return window_index;
    }
    return null;
}

fn hitSessionIndex(sessions: []const WmWindow, z_order: []const usize, cell: Cell) ?usize {
    var index = z_order.len;
    while (index > 0) {
        index -= 1;
        const session_index = z_order[index];
        if (session_index < sessions.len and sessionIsDrawable(&sessions[session_index]) and rectContainsCell(sessions[session_index].window.outer, cell.row, cell.col)) return session_index;
    }
    return null;
}

fn sessionIsVisible(session: *const WmWindow) bool {
    return session.state == .running and !sessionHasEnded(session);
}

fn sessionIsDrawable(session: *const WmWindow) bool {
    return sessionIsVisible(session) and session.presentation_status.ready_to_show;
}

const SessionOpening = enum { pending, opened, failed, settled };

fn sessionOpening(session: *const WmWindow) SessionOpening {
    if (session.content != .session or session.state != .launching) return .settled;
    // A stream or role grant confirms the daemon accepted this attachment. Closed
    // before confirmation is an opening refusal, not an established session exit.
    if (session.content.session.established) return .opened;
    if (session.content.session.ended()) return .failed;
    return .pending;
}

const LifecycleReconcileResult = struct {
    changed: bool = false,
    focus_changed: bool = false,
    z_order_changed: bool = false,
};

fn reconcileExitedSessions(sessions: []WmWindow, z_order: []usize, focused_index: *usize, mouse: *WmMouseInputState, events: *ProtocolEventLog, logger: *Logger) !LifecycleReconcileResult {
    var result = LifecycleReconcileResult{};
    if (sessions.len == 0) return result;
    for (sessions, 0..) |*session, session_index| {
        if (session.state == .exited or !sessionHasEnded(session)) continue;

        session.state = .exited;
        if (session.content == .session) session.content.session.detach();
        closeSessionControl(session);
        result.changed = true;
        if (session.producer.child != null) {
            logger.writeFmtScoped(.info, .wm, "producer exited profile={s} {s}", .{ session.profile_name, childTermSummary(session.wait_state.term) });
        } else {
            logger.writeFmtScoped(.info, .wm, "producer disconnected title={s}", .{session.profile_name});
        }
        try events.record(sessionEndEvent(session), session.profile_name);

        if (session_index == focused_index.*) {
            if (nextVisibleSessionIndex(sessions, focused_index.*)) |next_index| {
                focused_index.* = next_index;
                mouse.* = .{};
                result.focus_changed = true;
                try events.record(.focus_changed, sessions[focused_index.*].profile_name);
                bringWindowToFront(z_order, focused_index.*);
            }
        }
    }

    if (focused_index.* >= sessions.len) {
        focused_index.* = 0;
        result.focus_changed = true;
        result.changed = true;
    }
    if (sessions.len > 0 and !sessionIsVisible(&sessions[focused_index.*])) {
        if (nextVisibleSessionIndex(sessions, focused_index.*)) |next_index| {
            focused_index.* = next_index;
            mouse.* = .{};
            result.focus_changed = true;
            result.changed = true;
            try events.record(.focus_changed, sessions[focused_index.*].profile_name);
            bringWindowToFront(z_order, focused_index.*);
        }
    }

    if (compactVisibleZOrder(sessions, z_order)) {
        result.changed = true;
        result.z_order_changed = true;
    }
    return result;
}

fn nextVisibleSessionIndex(sessions: []const WmWindow, current_index: usize) ?usize {
    if (sessions.len == 0) return null;
    var offset: usize = 1;
    while (offset <= sessions.len) : (offset += 1) {
        const index = (current_index + offset) % sessions.len;
        if (sessionIsVisible(&sessions[index])) return index;
    }
    return null;
}

fn compactVisibleZOrder(sessions: []const WmWindow, z_order: []usize) bool {
    var first_visible: usize = 0;
    while (first_visible < z_order.len and !zOrderEntryActive(sessions, z_order[first_visible])) : (first_visible += 1) {}

    var changed = false;
    var scan = first_visible + 1;
    while (scan < z_order.len) : (scan += 1) {
        if (zOrderEntryActive(sessions, z_order[scan])) continue;
        const value = z_order[scan];
        var shift = scan;
        while (shift > first_visible) : (shift -= 1) z_order[shift] = z_order[shift - 1];
        z_order[first_visible] = value;
        first_visible += 1;
        changed = true;
    }
    return changed;
}

fn zOrderEntryActive(sessions: []const WmWindow, session_index: usize) bool {
    if (session_index >= sessions.len) return false;
    const session = &sessions[session_index];
    // Connecting windows are hidden, but moving them below visible windows
    // would reverse the requested order when their confirmation arrives.
    return session.state == .launching or sessionIsVisible(session);
}

fn bringWindowToFront(z_order: []usize, window_index: usize) void {
    const pos = std.mem.indexOfScalar(usize, z_order, window_index) orelse return;
    var index = pos;
    while (index + 1 < z_order.len) : (index += 1) z_order[index] = z_order[index + 1];
    z_order[z_order.len - 1] = window_index;
}

fn applyLayoutAction(sessions: []WmWindow, action: LayoutAction, terminal: TerminalSize) bool {
    return switch (action) {
        .cascade => applyCascadeLayout(sessions, terminal),
        .tile => applyTileLayout(sessions, terminal),
    };
}

fn applyCascadeLayout(sessions: []WmWindow, terminal: TerminalSize) bool {
    var changed = false;
    var visible_index: usize = 0;
    for (sessions) |*session| {
        if (!sessionIsVisible(session)) continue;
        const next = cascadedOuterRect(terminal, visible_index);
        if (!std.meta.eql(session.window.outer, next)) {
            session.window.outer = next;
            changed = true;
        }
        visible_index += 1;
    }
    return changed;
}

fn applyTileLayout(sessions: []WmWindow, terminal: TerminalSize) bool {
    const visible_count = countVisibleSessions(sessions);
    if (visible_count == 0) return false;

    const columns = ceilSqrt(visible_count);
    const rows = ceilDiv(visible_count, columns);
    const usable_rows: i32 = @max(min_outer_rows, terminal.rows - 1);
    const cell_rows: i32 = @max(min_outer_rows, @divFloor(usable_rows, @as(i32, @intCast(rows))));
    const cell_cols: i32 = @max(min_outer_cols, @divFloor(terminal.cols, @as(i32, @intCast(columns))));

    var changed = false;
    var visible_index: usize = 0;
    for (sessions) |*session| {
        if (!sessionIsVisible(session)) continue;

        const tile_row: i32 = @intCast(visible_index / columns);
        const tile_col: i32 = @intCast(visible_index % columns);
        const row = 1 + tile_row * cell_rows;
        const col = 1 + tile_col * cell_cols;
        const rect_rows = if (@as(usize, @intCast(tile_row + 1)) == rows) usable_rows - tile_row * cell_rows else cell_rows;
        const rect_cols = if (@as(usize, @intCast(tile_col + 1)) == columns) terminal.cols - tile_col * cell_cols else cell_cols;
        const next = clampOuterRect(.{
            .row = row,
            .col = col,
            .rows = @max(min_outer_rows, rect_rows),
            .cols = @max(min_outer_cols, rect_cols),
        }, terminal);
        if (!std.meta.eql(session.window.outer, next)) {
            session.window.outer = next;
            changed = true;
        }
        visible_index += 1;
    }
    return changed;
}

fn countVisibleSessions(sessions: []const WmWindow) usize {
    var count: usize = 0;
    for (sessions) |*session| {
        if (sessionIsVisible(session)) count += 1;
    }
    return count;
}

fn ceilSqrt(value: usize) usize {
    var out: usize = 1;
    while (out * out < value) : (out += 1) {}
    return out;
}

fn ceilDiv(numerator: usize, denominator: usize) usize {
    return (numerator + denominator - 1) / denominator;
}

pub fn renderChrome(writer: anytype, options: ChromeOptions) !void {
    if (options.outer.rows < 3 or options.outer.cols < 4) return;

    try writer.writeAll(if (options.focused) "\x1b[1;36m" else "\x1b[2m");
    defer writer.writeAll("\x1b[0m") catch {};
    if (options.background) |background| try cover.writeBackground(writer, background);

    const horizontal_len: usize = @intCast(@max(0, options.outer.cols - 2));
    var emitter = ChromeEmitter{ .terminal = options.terminal };

    // Top border
    emitter.startRow(options.outer.row, options.outer.col);
    try emitter.cell(writer, text_box.top_left);
    if (horizontal_len > 1) {
        try emitter.cell(writer, text_box.horizontal);
        try emitter.cell(writer, text_box.tee_down);
        try emitter.repeat(writer, text_box.horizontal, horizontal_len - 2);
    } else {
        try emitter.repeat(writer, text_box.horizontal, horizontal_len);
    }
    try emitter.cell(writer, text_box.top_right);

    // Title row: left vertical, ╳, vertical, space, label/title, padding, right vertical.
    // Preserves the existing byte-truncate semantics (each ASCII byte = one cell).
    emitter.startRow(options.outer.row + 1, options.outer.col);
    try emitter.cell(writer, text_box.vertical);
    try emitter.cell(writer, "╳");
    try emitter.cell(writer, text_box.vertical);
    try emitter.cell(writer, " ");
    const label_prefix = if (options.focused) "*katzensteg wm " else " katzensteg wm ";
    const title_space: usize = @intCast(@max(0, options.outer.cols - 2));
    // The speaker glyph takes the last title cell, at `speakerCol`.
    // `title_space >= 6` is the click handler's `outer.cols >= 8`.
    const text_space = if (options.audio != null and title_space >= 6) title_space - 2 else title_space;
    var written: usize = @min(3, title_space);
    written += try emitter.bytes(writer, label_prefix, text_space -| written);
    written += try emitter.bytes(writer, options.title, text_space -| written);
    if (written < text_space) try emitter.repeat(writer, " ", text_space - written);
    if (text_space < title_space) {
        try emitter.cell(writer, " ");
        try emitter.cell(writer, switch (options.audio.?) {
            .normal => "♪",
            .muted => "⊘",
            .soloed_out => "◌",
        });
    }
    try emitter.cell(writer, text_box.vertical);

    // Separator row
    emitter.startRow(options.outer.row + 2, options.outer.col);
    try emitter.cell(writer, text_box.tee_left);
    if (horizontal_len > 1) {
        try emitter.cell(writer, text_box.horizontal);
        try emitter.cell(writer, text_box.tee_up);
        try emitter.repeat(writer, text_box.horizontal, horizontal_len - 2);
    } else {
        try emitter.repeat(writer, text_box.horizontal, horizontal_len);
    }
    try emitter.cell(writer, text_box.tee_right);

    // Side rows: only the two vertical bars.
    var row = options.outer.row + 3;
    while (row < options.outer.row + options.outer.rows - 1) : (row += 1) {
        emitter.startRow(row, options.outer.col);
        try emitter.cell(writer, text_box.vertical);
        emitter.startRow(row, options.outer.col + options.outer.cols - 1);
        try emitter.cell(writer, text_box.vertical);
    }

    // Bottom border
    emitter.startRow(options.outer.row + options.outer.rows - 1, options.outer.col);
    try emitter.cell(writer, text_box.bottom_left);
    try emitter.repeat(writer, text_box.horizontal, horizontal_len);
    try emitter.cell(writer, text_box.bottom_right);

    const content = contentRectForOuter(options.outer);
    // Park the cursor at content's top-left, clamped to a visible terminal
    // cell. Partly-off-screen windows can produce content.row/col <= 0; emitting
    // those literally would write malformed CSI like ESC[-5;0H that some
    // terminals interpret unpredictably.
    if (options.terminal) |term| {
        const safe_row = std.math.clamp(content.row, 1, @max(1, term.rows));
        const safe_col = std.math.clamp(content.col, 1, @max(1, term.cols));
        try moveCursor(writer, safe_row, safe_col);
    } else {
        try moveCursor(writer, @max(1, content.row), @max(1, content.col));
    }
}

fn speakerCol(outer: Rect) i32 {
    return outer.col + outer.cols - 2;
}

const ChromeEmitter = struct {
    terminal: ?TerminalSize,
    row: i32 = 0,
    col: i32 = 0,
    in_run: bool = false,

    fn startRow(self: *ChromeEmitter, row: i32, col: i32) void {
        self.row = row;
        self.col = col;
        self.in_run = false;
    }

    fn cell(self: *ChromeEmitter, writer: anytype, glyph: []const u8) !void {
        const visible = if (self.terminal) |term|
            self.row >= 1 and self.row <= term.rows and self.col >= 1 and self.col <= term.cols
        else
            true;
        if (visible) {
            if (!self.in_run) {
                try moveCursor(writer, self.row, self.col);
                self.in_run = true;
            }
            try writer.writeAll(glyph);
        } else {
            self.in_run = false;
        }
        self.col += 1;
    }

    fn repeat(self: *ChromeEmitter, writer: anytype, glyph: []const u8, count: usize) !void {
        var i: usize = 0;
        while (i < count) : (i += 1) try self.cell(writer, glyph);
    }

    /// Emit up to `max_cells` bytes from `bytes`, treating each byte as one cell.
    /// Matches the existing byte-truncate behaviour the chrome title used.
    /// Callers must ensure input is ASCII; multi-byte UTF-8 would be miscounted
    /// (each byte would advance the column by one, splitting glyphs).
    fn bytes(self: *ChromeEmitter, writer: anytype, source: []const u8, max_cells: usize) !usize {
        const n = @min(source.len, max_cells);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            try self.cell(writer, source[i .. i + 1]);
        }
        return n;
    }
};

pub fn renderStatusBand(writer: anytype, options: StatusBandOptions) !void {
    if (options.terminal.rows < 1 or options.terminal.cols < 1) return;

    try moveCursor(writer, options.terminal.rows, 1);
    try writer.writeAll("\x1b[0m\x1b[2K");
    if (options.background) |background| {
        try writer.writeAll("\x1b[37m");
        try cover.writeBackground(writer, background);
    } else try writer.writeAll("\x1b[7m");

    var remaining: usize = @intCast(options.terminal.cols);
    try writeStatusPart(writer, &remaining, " wm");

    var scratch: [256]u8 = undefined;
    const content = contentRectForOuter(options.window.outer);
    const geometry = try std.fmt.bufPrint(&scratch, " upload={s} outer={d},{d} {d}x{d} content={d},{d} {d}x{d}", .{
        @tagName(options.upload_profile),
        options.window.outer.row,
        options.window.outer.col,
        options.window.outer.cols,
        options.window.outer.rows,
        content.row,
        content.col,
        content.cols,
        content.rows,
    });
    try writeStatusPart(writer, &remaining, geometry);

    if (options.presentation_status.seen) {
        const status = options.presentation_status;
        if (!status.input_supported) try writeStatusPart(writer, &remaining, " observation-only");
        const ready = try std.fmt.bufPrint(&scratch, " ready={}", .{status.ready_to_show});
        try writeStatusPart(writer, &remaining, ready);
        if (status.source_px) |source| {
            const source_text = try std.fmt.bufPrint(&scratch, " src={d}x{d}", .{ source.w, source.h });
            try writeStatusPart(writer, &remaining, source_text);
        }
        if (status.effective_rect_cells) |rect| {
            const effective_text = try std.fmt.bufPrint(&scratch, " eff={d},{d} {d}x{d}", .{ rect.row, rect.col, rect.cols, rect.rows });
            try writeStatusPart(writer, &remaining, effective_text);
        }
    }

    if (options.events.last()) |event| {
        const event_prefix = try std.fmt.bufPrint(&scratch, " last={s} ", .{@tagName(event.kind)});
        try writeStatusPart(writer, &remaining, event_prefix);
        try writeStatusPart(writer, &remaining, event.detail);
    } else {
        try writeStatusPart(writer, &remaining, " last=none");
    }

    if (remaining > 0) try writer.splatByteAll(' ', remaining);
    try writer.writeAll("\x1b[0m");
}

fn writeStatusPart(writer: anytype, remaining: *usize, bytes: []const u8) !void {
    if (remaining.* == 0) return;
    const len = @min(bytes.len, remaining.*);
    try writer.writeAll(bytes[0..len]);
    remaining.* -= len;
}

fn moveCursor(writer: anytype, row: i32, col: i32) !void {
    try writer.print("\x1b[{d};{d}H", .{ row, col });
}

fn writeTruncated(writer: anytype, bytes: []const u8, max_len: usize) !usize {
    const len = @min(bytes.len, max_len);
    if (len > 0) try writer.writeAll(bytes[0..len]);
    return len;
}

fn writeRepeated(writer: anytype, bytes: []const u8, count: usize) !void {
    var index: usize = 0;
    while (index < count) : (index += 1) try writer.writeAll(bytes);
}

fn applyPeerStdout(allocator: std.mem.Allocator, stdout_file: system_io.fs.File, writer: anytype) !void {
    defer stdout_file.close();
    var line = std.ArrayList(u8).empty;
    defer line.deinit(allocator);

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try stdout_file.read(&buf);
        if (n == 0) break;
        for (buf[0..n]) |byte| {
            if (byte == '\n') {
                try applyPeerLine(allocator, writer, line.items);
                line.clearRetainingCapacity();
            } else if (byte != '\r') {
                try line.append(allocator, byte);
            }
        }
    }
    if (line.items.len > 0) try applyPeerLine(allocator, writer, line.items);
}

fn drainQueuedPeerLines(allocator: std.mem.Allocator, peer_queue: *WmPeerLineQueue, writer: anytype, tty_lock: *system_io.Mutex, redraw_requested: ?*std.atomic.Value(bool), max_items: usize) !bool {
    return drainQueuedPeerLinesWithTrace(allocator, peer_queue, writer, tty_lock, redraw_requested, max_items, .{}, null);
}

fn drainQueuedPeerLinesWithTrace(
    allocator: std.mem.Allocator,
    peer_queue: *WmPeerLineQueue,
    writer: anytype,
    tty_lock: *system_io.Mutex,
    redraw_requested: ?*std.atomic.Value(bool),
    max_items: usize,
    trace_settings: blocking_trace.Settings,
    logger: ?*Logger,
) !bool {
    var batch = try peer_queue.take(allocator, max_items);
    defer batch.deinit(allocator);
    defer for (batch.items) |entry| allocator.free(entry.line);

    if (batch.items.len == 0) return false;
    for (batch.items) |entry| {
        const start_ns = blocking_trace.start(trace_settings);
        try applyPeerLineLocked(allocator, writer, tty_lock, entry.session, redraw_requested, entry.line);
        if (blocking_trace.elapsedMaybe(start_ns)) |duration_ns| {
            traceWmBlocking(logger, trace_settings, "apply_peer_line_locked", duration_ns, entry.line.len);
        }
    }
    return true;
}

fn drainMainLoopPeerLinesWithTrace(allocator: std.mem.Allocator, peer_queue: *WmPeerLineQueue, writer: anytype, tty_lock: *system_io.Mutex, redraw_requested: ?*std.atomic.Value(bool), trace_settings: blocking_trace.Settings, logger: *Logger) !bool {
    const start_ns = blocking_trace.start(trace_settings);
    const drained = try drainQueuedPeerLinesWithTrace(allocator, peer_queue, writer, tty_lock, redraw_requested, 0, trace_settings, logger);
    if (blocking_trace.elapsedMaybe(start_ns)) |duration_ns| {
        traceWmBlocking(logger, trace_settings, "drain_peer_lines", duration_ns, 0);
    }
    return drained;
}

fn traceWmBlocking(logger: ?*Logger, settings: blocking_trace.Settings, comptime context: []const u8, duration_ns: i128, bytes: usize) void {
    if (!blocking_trace.shouldLog(settings.enabled, duration_ns, settings.threshold_ns)) return;
    if (logger) |log_file| {
        log_file.writeFmtScoped(.info, .wm, "blocking trace context={s} duration_us={d} bytes={d}", .{
            context,
            blocking_trace.micros(duration_ns),
            bytes,
        });
    }
}

fn applyPeerLine(allocator: std.mem.Allocator, writer: anytype, line: []const u8) !void {
    var message = attach_protocol.parsePeerMessage(allocator, line) catch return;
    defer message.deinit(allocator);
    switch (message) {
        .frame_batch => |batch| try terminal_batch_applier.applyFrameBatchCoalesced(allocator, writer, .{
            .deletes = batch.groups.deletes,
            .uploads = batch.groups.uploads,
            .placements = batch.groups.placements,
            .after = batch.groups.after,
        }),
        .detached, .presentation_status, .observation, .audio => {},
    }
}

fn applyPeerLineLocked(allocator: std.mem.Allocator, writer: anytype, tty_lock: *system_io.Mutex, session: ?*WmWindow, redraw_requested: ?*std.atomic.Value(bool), line: []const u8) !void {
    var message = attach_protocol.parsePeerMessage(allocator, line) catch return;
    defer message.deinit(allocator);
    switch (message) {
        .frame_batch => |batch| {
            tty_lock.lock();
            defer tty_lock.unlock();
            try terminal_batch_applier.applyFrameBatchCoalesced(allocator, writer, .{
                .deletes = batch.groups.deletes,
                .uploads = batch.groups.uploads,
                .placements = batch.groups.placements,
                .after = batch.groups.after,
            });
        },
        .presentation_status => |status| if (session) |producer| {
            tty_lock.lock();
            defer tty_lock.unlock();
            const next_status = presentationStatusFromPeer(status);
            if (!std.meta.eql(producer.presentation_status, next_status)) {
                producer.presentation_status = next_status;
                if (redraw_requested) |flag| flag.store(true, .seq_cst);
            }
        },
        .audio => |report| if (session) |producer| {
            producer.audio.reported(report.open, report.volume, report.muted);
            if (redraw_requested) |flag| flag.store(true, .seq_cst);
        },
        .detached, .observation => {},
    }
}

fn presentationStatusFromPeer(status: attach_protocol.PresentationStatus) WmPresentationStatus {
    return .{
        .seen = true,
        .ready_to_show = status.ready_to_show,
        .input_supported = status.input_supported,
        .source_px = status.source_px,
        .effective_rect_cells = status.effective_rect_cells,
    };
}

fn childTermExitCode(term: system_io.process.Child.Term) u8 {
    return switch (term) {
        .Exited => |code| @intCast(@min(code, 255)),
        .Signal, .Stopped, .Unknown => 1,
    };
}

const AttachOptions = producer_control.AttachOptions;
const ViewportOptions = producer_control.ViewportOptions;
const writeInitialControl = producer_control.writeInitialControl;
const writeViewportControl = producer_control.writeViewportControl;

// Fitting belongs to this host. The producer receives only the resulting grid.
fn placeholderGridRect(session: *const WmWindow, terminal: TerminalSize) Rect {
    const content = session.focusedContent();
    var cols = std.math.clamp(content.cols, 1, 297);
    var rows = std.math.clamp(content.rows, 1, 297);
    if (session.presentation_status.source_px) |source| {
        if (source.w > 0 and source.h > 0) {
            var pixels = terminal;
            if (pixels.pixel_width <= 0 or pixels.pixel_height <= 0) {
                pixels.pixel_width = @max(1, terminal.cols) * 10;
                pixels.pixel_height = @max(1, terminal.rows) * 20;
            }
            pixels.cols = @max(1, pixels.cols);
            pixels.rows = @max(1, pixels.rows);
            const fitted_rows = rowsForContentCols(cols, source, pixels);
            if (fitted_rows <= rows) rows = fitted_rows else cols = @min(cols, colsForContentRows(rows, source, pixels));
        }
    }
    return .{ .row = content.row + @divTrunc(content.rows - rows, 2), .col = content.col + @divTrunc(content.cols - cols, 2), .rows = rows, .cols = cols };
}

fn placeholderTarget(session: *const WmWindow, terminal: TerminalSize) ?render_batch_protocol.PlaceholderPresentation {
    const image_id = session.placeholder_image_id orelse return null;
    const grid = placeholderGridRect(session, terminal);
    return .{ .image_id = image_id, .cols = grid.cols, .rows = grid.rows, .target_px = if (terminal.pixel_width > 0 and terminal.pixel_height > 0 and terminal.cols > 0 and terminal.rows > 0) .{
        .w = @intCast(@max(1, @divTrunc(@as(i64, grid.cols) * terminal.pixel_width, terminal.cols))),
        .h = @intCast(@max(1, @divTrunc(@as(i64, grid.rows) * terminal.pixel_height, terminal.rows))),
    } else null };
}

fn translatePlaceholderInput(writer: anytype, bytes: []const u8, grid: Rect, terminal: TerminalSize) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (parseSgrMouseAt(bytes, i, terminal)) |event| {
            if (rectContainsCell(grid, event.row, event.col)) {
                // Grid-local coordinates in the report's own units.
                const local_x = if (event.units == .pixel) event.x - terminal.columnPixelOffset(grid.col) else event.col - grid.col + 1;
                const local_y = if (event.units == .pixel) event.y - terminal.rowPixelOffset(grid.row) else event.row - grid.row + 1;
                try writer.print("\x1b[<{d};{d};{d}{c}", .{ event.button, local_x, local_y, @as(u8, if (event.pressed) 'M' else 'm') });
            }
            i += event.len;
        } else {
            try writer.writeByte(bytes[i]);
            i += 1;
        }
    }
}

fn renderPlaceholderGrid(writer: anytype, session: *const WmWindow, terminal: TerminalSize) !void {
    const id = session.placeholder_image_id orelse return;
    const grid = placeholderGridRect(session, terminal);
    const area = windowAreaForTerminal(terminal);
    const first_row = @max(1, grid.row);
    const last_row = @min(area.rows, grid.row + grid.rows - 1);
    const first_col = @max(1, grid.col);
    const last_col = @min(area.cols, grid.col + grid.cols - 1);
    if (first_col > last_col or first_row > last_row) return;
    try writer.print("\x1b[0;38;2;{d};{d};{d}m", .{ (id >> 16) & 255, (id >> 8) & 255, id & 255 });
    var row = first_row;
    while (row <= last_row) : (row += 1) {
        try moveCursor(writer, row, first_col);
        var col = first_col;
        while (col <= last_col) : (col += 1) {
            try ts_kitty.placeholders.writeCell(writer, @intCast(row - grid.row), @intCast(col - grid.col));
        }
    }
    try writer.writeAll("\x1b[0m");
}

fn clearWindowArea(writer: anytype, outer: Rect, terminal: TerminalSize) !void {
    try writer.writeAll("\x1b[0m");
    var row = @max(1, outer.row);
    const end = @min(windowAreaForTerminal(terminal).rows, outer.row + outer.rows - 1);
    while (row <= end) : (row += 1) try clearCellSpan(writer, row, outer.col, outer.cols, terminal);
}

/// Compute the clip rect to send to the producer for `rect` given the current
/// terminal viewport. Returns null when `rect` is fully inside the terminal —
/// the producer treats absent clip as "no clipping required". Returns the
/// visible intersection when partial. Returns a zero-sized rect when fully
/// off-screen, which the producer interprets as "emit no placements".
fn computeClipForRect(rect: render_batch_protocol.PresentationRectCells, terminal: TerminalSize) ?render_batch_protocol.PresentationRectCells {
    // Use window-area bounds, not the full terminal: the status band reserves
    // the bottom row, so window placements are clipped above it.
    const max_rows = rowsForWindows(terminal);
    const rect_end_row = rect.row + rect.rows - 1;
    const rect_end_col = rect.col + rect.cols - 1;
    if (rect.row >= 1 and rect.col >= 1 and rect_end_row <= max_rows and rect_end_col <= terminal.cols) {
        return null;
    }
    const top = @max(rect.row, 1);
    const left = @max(rect.col, 1);
    const bottom = @min(rect_end_row, max_rows);
    const right = @min(rect_end_col, terminal.cols);
    if (bottom < top or right < left) {
        // Anchor the zero-sized sentinel at the surface's own origin so it
        // matches the field semantics ("visible portion in terminal cell
        // coords") even when nothing is visible.
        return render_batch_protocol.PresentationRectCells{ .row = rect.row, .col = rect.col, .rows = 0, .cols = 0 };
    }
    return render_batch_protocol.PresentationRectCells{
        .row = top,
        .col = left,
        .rows = bottom - top + 1,
        .cols = right - left + 1,
    };
}

fn tryWriteViewportControl(writer: anytype, options: ViewportOptions) bool {
    writeViewportControl(writer, options) catch return false;
    return true;
}

const writeInputControl = producer_control.writeInputControl;

fn tryWriteInputControl(writer: anytype, bytes: []const u8) bool {
    writeInputControl(writer, bytes) catch return false;
    return true;
}

const writeShutdownControl = producer_control.writeShutdownControl;

fn tryWriteShutdownControl(writer: anytype) bool {
    writeShutdownControl(writer) catch return false;
    return true;
}

const SessionIdRanges = struct {
    image: render_batch_protocol.IdRange,
    placement: render_batch_protocol.IdRange,
};

/// Each session owns 100000 image IDs followed by 100000 placement IDs.
/// Indices whose ranges do not fit in u32 are rejected rather than wrapped.
fn idRangesForSession(index: usize) error{SessionIdRangeOverflow}!SessionIdRanges {
    const slot = std.math.cast(u32, index) orelse return error.SessionIdRangeOverflow;
    const offset = std.math.mul(u32, slot, 200000) catch return error.SessionIdRangeOverflow;
    const base = std.math.add(u32, 100000, offset) catch return error.SessionIdRangeOverflow;
    const last = std.math.add(u32, base, 199999) catch return error.SessionIdRangeOverflow;
    return .{
        .image = .{ .start = base, .end = base + 99999 },
        .placement = .{ .start = base + 100000, .end = last },
    };
}

test "session id ranges are checked at the representable boundary" {
    try std.testing.expectEqual(SessionIdRanges{
        .image = .{ .start = 100000, .end = 199999 },
        .placement = .{ .start = 200000, .end = 299999 },
    }, try idRangesForSession(0));
    try std.testing.expectEqual(SessionIdRanges{
        .image = .{ .start = 300000, .end = 399999 },
        .placement = .{ .start = 400000, .end = 499999 },
    }, try idRangesForSession(1));
    // 100000 + 21473 * 200000 + 199999 = 4294899999, the last range that fits.
    try std.testing.expectEqual(SessionIdRanges{
        .image = .{ .start = 4294700000, .end = 4294799999 },
        .placement = .{ .start = 4294800000, .end = 4294899999 },
    }, try idRangesForSession(21473));
    try std.testing.expectError(error.SessionIdRangeOverflow, idRangesForSession(21474));
    try std.testing.expectError(error.SessionIdRangeOverflow, idRangesForSession(std.math.maxInt(u32)));
    try std.testing.expectError(error.SessionIdRangeOverflow, idRangesForSession(std.math.maxInt(usize)));
}

fn zBaseForSlot(slot: usize, mode: cover.Mode) i32 {
    const max_z_slots: usize = 1000;
    const z_stride_per_slot: i32 = 1000;
    const base = @as(i32, @intCast(@min(slot, max_z_slots))) * z_stride_per_slot;
    return base + @as(i32, if (mode == .band) -1_610_612_736 else 0);
}

fn zBaseForSessionIndex(z_order: []const usize, session_index: usize, mode: cover.Mode) i32 {
    const slot = std.mem.indexOfScalar(usize, z_order, session_index) orelse 0;
    return zBaseForSlot(slot, mode);
}

fn cellPainterRect(rect: Rect) session_cells.Rect {
    return .{ .row = rect.row - 1, .col = rect.col - 1, .rows = @intCast(@max(0, rect.rows)), .cols = @intCast(@max(0, rect.cols)) };
}

fn updateSessionGeometry(window: *WmWindow, terminal: TerminalSize) !void {
    if (window.content != .session or window.resize_deferred) return;
    const content = window.focusedContent();
    try window.content.session.resize(@intCast(@max(1, content.cols)), @intCast(@max(1, content.rows)));
    if (terminal.pixelGridKnown()) try window.content.session.geometry(@as(f32, @floatFromInt(terminal.pixel_width)) / @as(f32, @floatFromInt(terminal.cols)), @as(f32, @floatFromInt(terminal.pixel_height)) / @as(f32, @floatFromInt(terminal.rows)));
}

fn sendViewportZOrderForSessions(sessions: []WmWindow, z_order: []const usize, terminal: TerminalSize, aspect: render_batch_protocol.PresentationAspect, events: *ProtocolEventLog, logger: *Logger) !void {
    for (sessions, 0..) |*session, session_index| {
        if (!sessionIsVisible(session)) continue;
        if (session.content == .session) {
            try updateSessionGeometry(session, terminal);
            continue;
        }
        var occlusion_scratch: [default_wm_session_capacity]render_batch_protocol.PresentationRectCells = undefined;
        const occlusion_rects = if (session.cover_mode == .band) &.{} else occlusionRectsForSession(sessions, z_order, session_index, occlusion_scratch[0..]);
        try sendViewportForSession(session, terminal, aspect, zBaseForSessionIndex(z_order, session_index, session.cover_mode), occlusion_rects, events, logger);
    }
}

fn occlusionRectsForSession(sessions: []const WmWindow, z_order: []const usize, session_index: usize, scratch: []render_batch_protocol.PresentationRectCells) []const render_batch_protocol.PresentationRectCells {
    const slot = std.mem.indexOfScalar(usize, z_order, session_index) orelse return scratch[0..0];
    var count: usize = 0;
    for (z_order[slot + 1 ..]) |higher_index| {
        if (higher_index >= sessions.len) continue;
        const higher = &sessions[higher_index];
        if (!sessionIsDrawable(higher)) continue;
        if (count >= scratch.len) break;
        scratch[count] = higher.window.outer.toPresentationRectCells();
        count += 1;
    }
    return scratch[0..count];
}

fn sendViewportForSession(session: *WmWindow, terminal: TerminalSize, aspect: render_batch_protocol.PresentationAspect, z_base: i32, occlusion_rects: []const render_batch_protocol.PresentationRectCells, events: *ProtocolEventLog, logger: *Logger) !void {
    if (!sessionIsVisible(session) or !session.presentation_status.input_supported) return;
    if (session.producer.channel.controlFile() == null) return;
    const content = session.focusedContent();
    const content_rect = content.toPresentationRectCells();
    const placeholder = placeholderTarget(session, terminal);
    if (placeholder != null and std.meta.eql(placeholder, session.last_placeholder)) return;
    if (tryWriteViewportControl(session.producer.channel.writer(), .{
        .rect_cells = content_rect,
        .placeholder = placeholder,
        .aspect = aspect,
        .z_base = z_base,
        .terminal = terminal,
        .occlusion_rects = occlusion_rects,
        .clip_cells = computeClipForRect(content_rect, terminal),
    })) {
        session.last_placeholder = placeholder;
        try events.record(.viewport_sent, session.profile_name);
        logger.writeFmtScoped(.info, .wm, "viewport sent profile={s} rect=({d},{d} {d}x{d}) z_base={d}", .{ session.profile_name, content.row, content.col, content.cols, content.rows, z_base });
    } else {
        logger.writeFmtScoped(.warn, .wm, "viewport control write failed profile={s}; producer control pipe is closed", .{session.profile_name});
        closeSessionControl(session);
    }
}

fn syncInputFocus(sessions: []WmWindow, focused: ?usize) void {
    for (sessions, 0..) |*session, i| {
        const active = focused != null and focused.? == i;
        if ((!session.input_focus_initialized or session.input_was_focused != active) and session.producer.channel.controlFile() != null) {
            _ = tryWriteInputControl(session.producer.channel.writer(), if (active) "\x1b[I" else "\x1b[O");
        }
        if (session.content == .session and (!session.input_focus_initialized or session.input_was_focused != active)) {
            // Focus notifications are best-effort, matching producer control writes.
            session.content.session.focus(active) catch {};
        }
        session.input_was_focused = active;
        session.input_focus_initialized = true;
    }
}

/// Sends each producer with audio open the gain the WM's policy resolves for it.
fn syncAudioGains(sessions: []WmWindow, focused: usize, solo: bool) void {
    for (sessions, 0..) |*session, i| {
        if (!session.audio.open or session.producer.channel.controlFile() == null) continue;
        const gain = session.audio.gain(i == focused, solo);
        // Exact equality is safe: `sent` only ever holds an earlier `gain()`
        // result, so an unchanged policy reproduces the same bits.
        if (session.audio.sent) |sent| if (sent == gain) continue;
        producer_control.writeAudioControl(session.producer.channel.writer(), gain) catch continue;
        session.audio.sent = gain;
    }
}

/// Applies an audio command: solo for the desktop, the rest to the focused
/// window while it has audio open. Records the status-row detail. It only
/// changes policy state; the next `syncAudioGains` sends the new gain.
fn applyAudioCommand(sessions: []WmWindow, focused: usize, redraw_state: *WmDesktopRedrawState, command: command_binding.Command, events: *ProtocolEventLog) !bool {
    var detail: [32]u8 = undefined;
    if (command == .solo) {
        redraw_state.audio_solo = !redraw_state.audio_solo;
        try events.record(.audio, if (redraw_state.audio_solo) "Solo on" else "Solo off");
        return true;
    }
    if (focused >= sessions.len or !sessions[focused].audio.open) return false;
    const audio = &sessions[focused].audio;
    if (command == .mute) audio.muted = !audio.muted else audio.step(command == .volume_up);
    try events.record(.audio, try std.fmt.bufPrint(&detail, "Vol {d}%{s}", .{ audio.percent(), if (audio.muted) " muted" else "" }));
    return true;
}

fn forwardInputToSession(session: *WmWindow, bytes: []const u8, terminal: TerminalSize, keyboard_flags: u32, events: *ProtocolEventLog, logger: *Logger) !void {
    if (session.content == .session) {
        if (!sessionIsVisible(session)) return;
        const content = session.content.session;
        if (parseSgrMouseAt(bytes, 0, terminal)) |pointer| {
            if (comptime cleat_enabled) {
                const area = contentRectForOuter(session.window.outer);
                const width = if (terminal.pixelGridKnown()) @as(f32, @floatFromInt(terminal.pixel_width)) / @as(f32, @floatFromInt(terminal.cols)) else 0;
                const height = if (terminal.pixelGridKnown()) @as(f32, @floatFromInt(terminal.pixel_height)) / @as(f32, @floatFromInt(terminal.rows)) else 0;
                try content.sendPointer(.{
                    .button = pointer.button,
                    .pressed = pointer.pressed,
                    .col = @intCast(@max(0, pointer.col - area.col)),
                    .row = @intCast(@max(0, pointer.row - area.row)),
                    .x = if (pointer.units == .pixel) @as(f32, @floatFromInt(pointer.x - terminal.pixel_origin)) - @as(f32, @floatFromInt(area.col - 1)) * width else @as(f32, @floatFromInt(pointer.col - area.col)) * width,
                    .y = if (pointer.units == .pixel) @as(f32, @floatFromInt(pointer.y - terminal.pixel_origin)) - @as(f32, @floatFromInt(area.row - 1)) * height else @as(f32, @floatFromInt(pointer.row - area.row)) * height,
                });
            }
        } else try content.sendBytes(bytes, keyboard_flags & 2 != 0);
        try events.record(.input_sent, session.profile_name);
        return;
    }
    if (!sessionIsVisible(session) or !session.presentation_status.input_supported) return;
    if (session.producer.channel.controlFile() == null) return;
    if (keyboard_flags != 0 and !session.keyboard_flags_sent) {
        // The terminal answered the WM's query, not the producer's. Replay
        // the reply once so the producer decodes forwarded key reports with
        // the same event semantics.
        var reply: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&reply, "\x1b[?{d}u", .{keyboard_flags}) catch unreachable;
        if (!tryWriteInputControl(session.producer.channel.writer(), text)) {
            logger.writeFmtScoped(.warn, .wm, "input control write failed profile={s}; producer control pipe is closed", .{session.profile_name});
            closeSessionControl(session);
            return;
        }
        session.keyboard_flags_sent = true;
    }
    if (terminal.mouse_units == .pixel and !session.mouse_units_sent) {
        // Likewise for the DECRQM reply that switched this terminal to
        // pixel mouse reports; the viewport already carries the pixel size.
        if (!tryWriteInputControl(session.producer.channel.writer(), "\x1b[?1016;1$y")) {
            logger.writeFmtScoped(.warn, .wm, "input control write failed profile={s}; producer control pipe is closed", .{session.profile_name});
            closeSessionControl(session);
            return;
        }
        session.mouse_units_sent = true;
    }
    var local_bytes = std.Io.Writer.Allocating.init(events.allocator);
    defer local_bytes.deinit();
    const forwarded = if (session.placeholder_image_id != null) blk: {
        try translatePlaceholderInput(&local_bytes.writer, bytes, placeholderGridRect(session, terminal), terminal);
        break :blk local_bytes.written();
    } else bytes;
    if (forwarded.len == 0) return;
    if (tryWriteInputControl(session.producer.channel.writer(), forwarded)) {
        try events.record(.input_sent, session.profile_name);
    } else {
        logger.writeFmtScoped(.warn, .wm, "input control write failed profile={s}; producer control pipe is closed", .{session.profile_name});
        closeSessionControl(session);
    }
}

fn shutdownSession(session: *WmWindow, events: *ProtocolEventLog, logger: *Logger) !void {
    if (session.state == .draining or session.state == .exited) return;
    if (session.content == .session) {
        session.content.session.detach();
        session.state = .exited;
        session.window.markDetached();
        try events.record(.detach_sent, session.profile_name);
        return;
    }
    session.state = .draining;
    if (session.producer.channel.controlFile() != null) {
        if (tryWriteShutdownControl(session.producer.channel.writer())) {
            logger.writeFmtScoped(.info, .wm, "shutdown sent profile={s}", .{session.profile_name});
        } else {
            logger.writeFmtScoped(.warn, .wm, "shutdown control write failed profile={s}", .{session.profile_name});
        }
    } else {
        logger.writeFmtScoped(.info, .wm, "shutdown skipped profile={s}; producer control channel is closed", .{session.profile_name});
    }
    closeSessionControl(session);
    try events.record(.shutdown_sent, session.profile_name);
}

fn closeSessionControl(session: *WmWindow) void {
    session.producer.channel.closeControl();
}

fn selectUploadPolicy(allocator: std.mem.Allocator, tty: system_io.terminal.Tty) !render_batch_protocol.UploadPolicy {
    const io = tty.output.io;
    const path = try upload_path_mod.makeUploadPath(allocator);
    errdefer allocator.free(path);
    {
        const probe_file = try system_io.fs.createFileAbsolute(io, path, .{ .read = true, .truncate = true });
        defer probe_file.close();
        try probe_file.writeAll(&[_]u8{ 0, 0, 0, 255 });
    }
    const profile = forcedWmOutputProfile(allocator) orelse if (ts_kitty.capabilities.probe(allocator, tty, path)) |caps|
        mapKittyOutputProfile(ts_kitty.profile.choose(caps))
    else |_|
        .file_whole;
    return uploadPolicyForOutputProfile(path, profile);
}

fn forcedWmOutputProfile(allocator: std.mem.Allocator) ?config_mod.OutputProfile {
    const value = system_io.process.getEnvVarOwned(allocator, "KATZENSTEG_OUTPUT_PROFILE") catch return null;
    defer allocator.free(value);
    return config_mod.parseOutputProfile(value);
}

fn mapKittyOutputProfile(profile: ts_kitty.profile.OutputProfile) config_mod.OutputProfile {
    return switch (profile) {
        .direct_apc => .direct_apc,
        .shm => .shm,
        .file_whole => .file_whole,
        .file_offset_ring => .file_offset_ring,
    };
}

fn uploadPolicyForOutputProfile(path: []const u8, profile: config_mod.OutputProfile) render_batch_protocol.UploadPolicy {
    return switch (profile) {
        // The WM multiplexes producer batches through a shared JSONL host.
        // Keep raw APC out of that path even when a probe or override requests it.
        .direct_apc => .{ .profile = .file_whole, .path = path },
        .shm => .{ .profile = .shm, .path = path },
        .file_whole => .{ .profile = .file_whole, .path = path },
        .file_offset_ring => .{ .profile = .file_offset_ring, .path = path },
    };
}

fn deinitUploadPolicy(io: std.Io, allocator: std.mem.Allocator, upload: *render_batch_protocol.UploadPolicy) void {
    if (upload.path) |path| {
        switch (upload.profile) {
            .file_whole => upload_path_mod.deleteRotatingFileWholeArtifacts(io, allocator, path),
            .file_offset_ring, .direct_apc, .shm => upload_path_mod.deleteBasePath(io, path),
        }
        allocator.free(path);
    }
    upload.path = null;
}

fn uploadPolicyForSession(allocator: std.mem.Allocator, profile: render_batch_protocol.UploadProfile, session_index: usize) !render_batch_protocol.UploadPolicy {
    const base_path = try upload_path_mod.makeUploadPath(allocator);
    defer allocator.free(base_path);
    return .{ .profile = profile, .path = try sessionUploadPath(allocator, base_path, session_index) };
}

fn sessionUploadPath(allocator: std.mem.Allocator, base_path: []const u8, session_index: usize) ![]u8 {
    return try std.fmt.allocPrint(allocator, "{s}.session-{d}", .{ base_path, session_index });
}

// Owned launchers retain process-based lifetime; external clients end at
// presentation EOF. Closing control alone starts draining, not retirement.
fn sessionHasEnded(session: *const WmWindow) bool {
    if (session.content == .session) return session.content.session.ended();
    if (session.producer.child != null) return session.wait_state.done.load(.seq_cst);
    return session.producer.channel.presentationFile() == null;
}

fn sessionEndEvent(session: *const WmWindow) EventKind {
    return if (session.producer.child != null) .process_exited else .connection_closed;
}

fn allSessionsDone(sessions: []const WmWindow) bool {
    for (sessions) |*session| {
        if (!sessionHasEnded(session)) return false;
    }
    return true;
}

fn childTermSummary(term: system_io.process.Child.Term) []const u8 {
    return switch (term) {
        .Exited => |code| switch (code) {
            0 => "exited code=0",
            else => "exited nonzero",
        },
        .Signal => "signal",
        .Stopped => "stopped",
        .Unknown => "unknown",
    };
}

const ChildWaitState = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    term: system_io.process.Child.Term = .{ .Unknown = 0 },
};

const InputAction = union(enum) {
    none,
    consume,
    start_launch,
    focus_next,
    close_focused,
    request_control,
    forward,
    quit,
    window: WindowAction,
    layout: LayoutAction,
    mouse_drag: Rect,
    audio: command_binding.Command,
};

const InputRead = struct {
    action: InputAction,
    bytes: []const u8 = "",
    focus_changed: bool = false,
};

fn readInputForSessionsBytes(bytes: []u8, mouse: *WmMouseInputState, sessions: []const WmWindow, z_order: []usize, focused_index: *usize, terminal: TerminalSize) InputRead {
    if (sessions.len == 0) return .{ .action = .none };
    if (focused_index.* >= sessions.len) focused_index.* = 0;
    if (!sessionIsVisible(&sessions[focused_index.*])) {
        focused_index.* = nextVisibleSessionIndex(sessions, focused_index.*) orelse return .{ .action = .none };
    }
    var changed_focus = false;
    if (mouse.drag == null) {
        if (parseSgrMouseAt(bytes, 0, terminal)) |event| {
            if (event.pressed and (event.button & (32 | 64 | 3)) == 0) {
                const cell = Cell{ .row = event.row, .col = event.col };
                if (hitSessionIndex(sessions, z_order, cell)) |hit_index| {
                    if (focused_index.* != hit_index) {
                        focused_index.* = hit_index;
                        bringWindowToFront(z_order, hit_index);
                        mouse.* = .{};
                        changed_focus = true;
                    }
                    const outer = sessions[hit_index].window.outer;
                    if (sessions[hit_index].audio.open and outer.cols >= 8 and cell.row == outer.row + 1 and cell.col == speakerCol(outer)) {
                        return .{ .action = .{ .audio = .mute }, .focus_changed = changed_focus };
                    }
                }
            }
        }
    }
    var input = readInputBytes(bytes, mouse, sessions[focused_index.*].window.outer, terminal);
    input.focus_changed = changed_focus;
    return input;
}

fn readInputBytes(bytes: []u8, mouse: *WmMouseInputState, outer: Rect, terminal: TerminalSize) InputRead {
    const content = contentRectForOuter(outer);
    const mouse_input = mouse.readMouseInput(bytes, outer, content, terminal);
    if (mouse_input.action != .none) return mouse_input;
    // Compacts bytes in place; only the returned retained prefix is forwarded.
    const filtered = filterForwardedInputBytes(bytes, content, terminal);
    if (filtered.len > 0) return .{ .action = .forward, .bytes = filtered };
    return .{ .action = .none };
}

fn desktopCommandAction(action: command_binding.Command) InputAction {
    return switch (action) {
        .quit => .close_focused,
        .quit_host => .quit,
        .launch => .start_launch,
        .focus_next => .focus_next,
        .request_control => .request_control,
        .move_left => .{ .window = .move_left },
        .move_down => .{ .window = .move_down },
        .move_up => .{ .window = .move_up },
        .move_right => .{ .window = .move_right },
        .resize_narrower => .{ .window = .resize_narrower },
        .resize_shorter => .{ .window = .resize_shorter },
        .resize_taller => .{ .window = .resize_taller },
        .resize_wider => .{ .window = .resize_wider },
        .cascade => .{ .layout = .cascade },
        .tile => .{ .layout = .tile },
        .mute, .volume_up, .volume_down, .solo => .{ .audio = action },
        else => .consume,
    };
}

/// The kitty keyboard flags in a `CSI ? flags u` reply, if the chunk holds one.
fn keyboardFlagsReply(bytes: []const u8) ?u32 {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, index, "\x1b[?")) |start| {
        var final = start + 3;
        while (final < bytes.len and (std.ascii.isDigit(bytes[final]) or bytes[final] == ';')) final += 1;
        if (final < bytes.len and bytes[final] == 'u') {
            if (terminal_keys.decodeCsi(bytes[start + 2 .. final], 'u', true)) |report| if (report == .protocol_flags) return report.protocol_flags;
        }
        index = start + 1;
    }
    return null;
}

fn applyLaunchPromptKey(key: @import("native_key.zig").Key, prompt: *std.ArrayList(u8), allocator: std.mem.Allocator) !LaunchPromptAction {
    if (key.action == .up or key.action == .repeat) return .none;
    if (std.mem.eql(u8, key.name.slice(), "Escape")) return .cancel;
    if (std.mem.eql(u8, key.name.slice(), "Enter")) return .submit;
    if (std.mem.eql(u8, key.name.slice(), "Backspace")) {
        if (prompt.items.len == 0) return .none;
        _ = prompt.pop();
        return .changed;
    }
    if (key.modifiers.suppressText()) return .none;
    const cp = key.codepoint() orelse return .none;
    if (cp < 32 or cp > 126 or prompt.items.len >= max_launch_prompt_len) return .none;
    try prompt.append(allocator, @intCast(cp));
    return .changed;
}

fn isProfileNameByte(byte: u8) bool {
    return switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => true,
        else => false,
    };
}

fn recordLaunchPrompt(events: *ProtocolEventLog, prompt: []const u8) !void {
    var scratch: [128]u8 = undefined;
    const detail = if (prompt.len == 0)
        "launch:"
    else
        try std.fmt.bufPrint(&scratch, "launch: {s}", .{prompt});
    try events.record(.launch_prompt, detail);
}

fn filterForwardedInputBytes(bytes: []u8, content: Rect, terminal: TerminalSize) []const u8 {
    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < bytes.len) {
        if (parseSgrMouseAt(bytes, read_index, terminal)) |mouse| {
            if (rectContainsCell(content, mouse.row, mouse.col)) {
                std.mem.copyForwards(u8, bytes[write_index .. write_index + mouse.len], bytes[read_index .. read_index + mouse.len]);
                write_index += mouse.len;
            }
            read_index += mouse.len;
            continue;
        }
        bytes[write_index] = bytes[read_index];
        write_index += 1;
        read_index += 1;
    }
    return bytes[0..write_index];
}

fn rectContainsCell(rect: Rect, row: i32, col: i32) bool {
    if (row < rect.row or col < rect.col) return false;
    if (row >= rect.row + rect.rows or col >= rect.col + rect.cols) return false;
    return true;
}

fn mouseHitTest(outer: Rect, cell: Cell) WmMouseHit {
    if (!rectContainsCell(outer, cell.row, cell.col)) return .desktop;
    if (outer.rows < 3 or outer.cols < 4) return .desktop;
    const right = outer.col + outer.cols - 1;
    const bottom = outer.row + outer.rows - 1;
    if (cell.row == bottom and cell.col == right) return .resize_bottom_right;
    if (cell.row == bottom and cell.col > outer.col and cell.col < right) return .resize_bottom;
    if (cell.col == right and cell.row > outer.row and cell.row < bottom) return .resize_right;
    if (rectContainsCell(contentRectForOuter(outer), cell.row, cell.col)) return .content;
    if (cell.row == outer.row + 1 and cell.col >= outer.col + 1 and cell.col <= outer.col + 2) return .close;
    if (cell.row == outer.row + 1 and cell.col > outer.col and cell.col < right) return .title;
    return .desktop;
}

const ParsedSgrMouse = struct {
    /// Cell position, derived from pixels when the terminal reports those.
    row: i32,
    col: i32,
    /// The report's own coordinates and their units.
    x: i32,
    y: i32,
    units: terminal_keys.MouseUnits,
    len: usize,
    button: i32,
    pressed: bool,
};

fn parseSgrMouseAt(bytes: []const u8, start: usize, terminal: TerminalSize) ?ParsedSgrMouse {
    if (start + 3 > bytes.len) return null;
    if (!std.mem.eql(u8, bytes[start .. start + 3], "\x1b[<")) return null;
    var end: ?usize = null;
    var index: usize = start + 3;
    while (index < bytes.len) : (index += 1) {
        if (bytes[index] == 'M' or bytes[index] == 'm') {
            end = index;
            break;
        }
    }
    const final = end orelse return null;
    var fields = std.mem.splitScalar(u8, bytes[start + 3 .. final], ';');
    const button = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    const col = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    const row = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    var parsed = ParsedSgrMouse{ .row = row, .col = col, .x = col, .y = row, .units = .cell, .len = final - start + 1, .button = button, .pressed = bytes[final] == 'M' };
    if (terminal.mouse_units == .pixel and terminal.pixelGridKnown()) {
        // Scale by the whole grid rather than a truncated cell size, so a
        // pixel width that is not a multiple of the column count cannot
        // drift the far columns.
        parsed.units = .pixel;
        parsed.col = @intCast(@divTrunc(@as(i64, @max(col - terminal.pixel_origin, 0)) * terminal.cols, terminal.pixel_width) + 1);
        parsed.row = @intCast(@divTrunc(@as(i64, @max(row - terminal.pixel_origin, 0)) * terminal.rows, terminal.pixel_height) + 1);
    }
    return parsed;
}

/// The mouse units in a DECRPM reply for mode 1016, if the chunk holds one.
fn mouseUnitsReply(bytes: []const u8) ?terminal_keys.MouseUnits {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, index, "\x1b[?")) |start| {
        var final = start + 3;
        while (final < bytes.len and (std.ascii.isDigit(bytes[final]) or bytes[final] == ';' or bytes[final] == '$')) final += 1;
        if (final < bytes.len and bytes[final] == 'y') {
            if (terminal_keys.decodeCsi(bytes[start + 2 .. final], 'y', true)) |report| if (report == .mouse_units) return report.mouse_units;
        }
        index = start + 1;
    }
    return null;
}

fn redrawDesktopManyLocked(tty_lock: *system_io.Mutex, writer: anytype, terminal: TerminalSize, sessions: []const WmWindow, z_order: []const usize, focused_index: usize, events: *const ProtocolEventLog, redraw_state: *WmDesktopRedrawState) !void {
    tty_lock.lock();
    defer tty_lock.unlock();
    var bytes = std.Io.Writer.Allocating.init(events.allocator);
    defer bytes.deinit();
    try reportProducerStatuses(&bytes.writer, sessions, &redraw_state.status_records);
    try bytes.writer.writeAll("\x1b[?2026h");
    try renderDesktopMany(&bytes.writer, terminal, sessions, z_order, focused_index, events, redraw_state);
    try bytes.writer.writeAll("\x1b[?2026l");
    try writer.writeAll(bytes.written());
    for (sessions) |session| if (session.content == .session) {
        if (cleat_enabled and session.content.session.images.pending) continue;
        session.content.session.mirror.clearDirty();
    };
}

fn paintSessionContent(writer: anytype, terminal: TerminalSize, sessions: []const WmWindow, z_order: []const usize, session_index: usize, focused_index: usize, events: *const ProtocolEventLog, redraw_state: *const WmDesktopRedrawState, full: bool) !void {
    const session = &sessions[session_index];

    var higher: [default_wm_session_capacity]session_cells.Rect = undefined;
    var count: usize = 0;
    const slot = std.mem.indexOfScalar(usize, z_order, session_index).?;
    for (z_order[slot + 1 ..]) |index| {
        if (index >= sessions.len or !sessionIsDrawable(&sessions[index])) continue;
        if (count == higher.len) break;
        higher[count] = cellPainterRect(sessions[index].window.outer);
        count += 1;
    }
    const content = session.content.session;
    var image_areas: std.ArrayList(session_cells.ImageArea) = .empty;
    defer image_areas.deinit(events.allocator);
    var graphics = std.Io.Writer.Allocating.init(events.allocator);
    defer graphics.deinit();
    if (cleat_enabled) {
        const image_module = @import("wm/session_images.zig");
        const geometry = image_module.Geometry{
            .content = cellPainterRect(session.focusedContent()),
            .terminal = .{ .rows = @intCast(@max(0, terminal.rows - 1)), .cols = @intCast(@max(0, terminal.cols)) },
            .cell_width = if (terminal.cols > 0) @intCast(@divTrunc(@max(0, terminal.pixel_width), terminal.cols)) else 0,
            .cell_height = if (terminal.rows > 0) @intCast(@divTrunc(@max(0, terminal.pixel_height), terminal.rows)) else 0,
            .z_base = zBaseForSlot(slot, .band),
            .higher = higher[0..count],
        };
        const ranges = try idRangesForSession(session_index);
        if (!try content.images.paint(&graphics.writer, ranges.image, ranges.placement, geometry)) return;
        for (content.images.placements.items) |placement| {
            if (image_module.plan(placement, geometry)) |planned| try image_areas.append(events.allocator, .{
                .rect = .{ .row = @intCast(planned.row), .col = @intCast(planned.col), .rows = planned.rows, .cols = planned.cols },
                .z = placement.z,
            });
        }
    }
    const painted = try session_cells.paint(events.allocator, &content.mirror, .{
        .images = image_areas.items,
        .content = cellPainterRect(session.focusedContent()),
        .terminal = .{ .rows = @intCast(@max(0, terminal.rows - 1)), .cols = @intCast(@max(0, terminal.cols)) },
        .higher = higher[0..count],
        .focused = session_index == focused_index,
        .default_background = redraw_state.cover_policy.paintedBackground(),
        .full = full,
        .synchronized = false,
    });
    defer events.allocator.free(painted);
    // The desktop owns synchronization across clearing, cells and chrome.
    if (!full) try writer.writeAll("\x1b[?2026h");
    try writer.writeAll(graphics.written());
    try writer.writeAll(painted);
    if (!full) try writer.writeAll("\x1b[?2026l");
    if (!full) content.mirror.clearDirty();
}

fn renderDesktopMany(writer: anytype, terminal: TerminalSize, sessions: []const WmWindow, z_order: []const usize, focused_index: usize, events: *const ProtocolEventLog, redraw_state: *WmDesktopRedrawState) !void {
    for (redraw_state.previous_chrome[0..redraw_state.previous_count]) |previous| {
        if (!chromeSnapshotStillCurrent(previous, sessions)) {
            if (previous.session_cells) {
                const next = if (previous.session_index < sessions.len and sessionIsDrawable(&sessions[previous.session_index])) sessions[previous.session_index].window.outer else null;
                try clearOldSessionArea(writer, previous.outer, next, terminal);
            } else if (previous.placeholder or redraw_state.cover_policy.mode == .band) try clearWindowArea(writer, previous.outer, terminal) else try clearChrome(writer, previous.outer, terminal);
        }
    }
    for (z_order) |session_index| {
        if (session_index >= sessions.len) continue;
        const session = &sessions[session_index];
        if (!sessionIsDrawable(session)) continue;
        if (session.content == .session) try paintSessionContent(writer, terminal, sessions, z_order, session_index, focused_index, events, redraw_state, true);
        if (session.placeholder_image_id != null) {
            try clearWindowArea(writer, session.window.outer, terminal);
            try renderPlaceholderGrid(writer, session, terminal);
        }
        const has_session_cells = for (sessions) |other| {
            if (other.content == .session and sessionIsDrawable(&other)) break true;
        } else false;
        if (session.content == .producer and (redraw_state.cover_policy.mode == .band or has_session_cells) and session.placeholder_image_id == null) {
            try renderContentBackground(writer, session, terminal, redraw_state.cover_policy.paintedBackground());
        }
        var title_buffer: [256]u8 = undefined;
        const title = if (session.content == .session)
            std.fmt.bufPrint(&title_buffer, "{s}{s}{s}", .{
                session.profile_name,
                if (session.content.session.watching) " [watching]" else "",
                if (session.content.session.mirror.scrolled_back) " [scrollback]" else "",
            }) catch session.profile_name
        else
            session.profile_name;
        try renderChrome(writer, .{
            .background = if (session.placeholder_image_id != null) null else redraw_state.cover_policy.paintedBackground() orelse cover.Color{ 0, 0, 0 },
            .outer = session.window.outer,
            .title = title,
            .focused = session_index == focused_index,
            .audio = if (session.audio.open) session.audio.glyph(session_index == focused_index, redraw_state.audio_solo) else null,
            .terminal = windowAreaForTerminal(terminal),
        });
    }
    if (visibleStatusSessionIndex(sessions, focused_index)) |status_index| {
        const focused = sessions[status_index];
        try renderStatusAndReturn(writer, terminal, focused.window, focused.upload.profile, focused.presentation_status, events, redraw_state.cover_policy.paintedBackground());
    } else {
        try renderEmptyStatusAndReturn(writer, terminal, events, redraw_state.cover_policy.paintedBackground());
    }
    if (redraw_state.session_error) |message| {
        try moveCursor(writer, terminal.rows, 1);
        try writer.writeAll("\x1b[0m\x1b[2K\x1b[7m");
        var remaining: usize = @intCast(@max(0, terminal.cols));
        try writeStatusPart(writer, &remaining, message);
        if (remaining > 0) try writer.splatByteAll(' ', remaining);
        try writer.writeAll("\x1b[0m");
    }
    if (redraw_state.session_error == null) if (events.last()) |event| {
        if (event.kind == .launch_prompt and std.mem.startsWith(u8, event.detail, "launch:")) {
            try moveCursor(writer, terminal.rows, 1);
            try writer.writeAll("\x1b[0m\x1b[2K");
            if (redraw_state.cover_policy.paintedBackground()) |color| {
                try writer.writeAll("\x1b[37m");
                try cover.writeBackground(writer, color);
            } else try writer.writeAll("\x1b[7m");
            var remaining: usize = @intCast(@max(0, terminal.cols));
            try writeStatusPart(writer, &remaining, " ");
            try writeStatusPart(writer, &remaining, event.detail);
            try writeStatusPart(writer, &remaining, "  [Enter launch, Esc cancel]");
            if (remaining > 0) try writer.splatByteAll(' ', remaining);
            try writer.writeAll("\x1b[0m");
        }
    };
    if (redraw_state.menu.active) {
        var snapshot = redraw_state.menu;
        snapshot.cols = @intCast(@max(0, terminal.cols));
        snapshot.rows = @intCast(@max(0, terminal.rows));
        const text = try events.allocator.alloc(u8, snapshot.cols);
        defer events.allocator.free(text);
        if (command_overlay.textNode(snapshot, text)) |node| try ts_kitty.Backend.writeText(writer, node);
    }
    redraw_state.capture(sessions, z_order);
}

// Use the producer's cell fit and pixel rounding, including its 10x20
// fallback when the outer terminal does not report physical dimensions.
fn positionedImageRect(session: *const WmWindow, terminal: TerminalSize) Rect {
    const content = session.focusedContent();
    const source = session.presentation_status.source_px orelse return content;
    const cols = std.math.clamp(content.cols, 1, std.math.maxInt(u16));
    const rows = std.math.clamp(content.rows, 1, std.math.maxInt(u16));
    const grid = @import("presentation_fit.zig").Grid{
        .cols = cols,
        .rows = rows,
        .pixel_width = if (terminal.pixelGridKnown())
            @intCast(std.math.clamp(@divTrunc(@as(i64, content.cols) * terminal.pixel_width + @divTrunc(terminal.cols, 2), terminal.cols), 1, std.math.maxInt(u16)))
        else
            std.math.clamp(cols * 10, 1, std.math.maxInt(u16)),
        .pixel_height = if (terminal.pixelGridKnown())
            @intCast(std.math.clamp(@divTrunc(@as(i64, content.rows) * terminal.pixel_height + @divTrunc(terminal.rows, 2), terminal.rows), 1, std.math.maxInt(u16)))
        else
            std.math.clamp(rows * 20, 1, std.math.maxInt(u16)),
    };
    const fit = @import("presentation_fit.zig").containedCellRect(source.w, source.h, grid);
    return .{ .row = content.row + fit.row - 1, .col = content.col + fit.col - 1, .rows = fit.h, .cols = fit.w };
}

fn renderContentBackground(writer: anytype, session: *const WmWindow, terminal: TerminalSize, background: ?cover.Color) !void {
    const content = session.focusedContent();
    const image = positionedImageRect(session, terminal);
    const area = windowAreaForTerminal(terminal);
    const first_col = @max(1, content.col);
    const last_col = @min(area.cols, content.col + content.cols - 1);
    if (first_col > last_col) return;
    var row = @max(1, content.row);
    while (row < @min(area.rows + 1, content.row + content.rows)) : (row += 1) {
        try moveCursor(writer, row, first_col);
        var painted: ?bool = null;
        var col = first_col;
        while (col <= last_col) : (col += 1) {
            const paint = !rectContainsCell(image, row, col);
            if (painted == null or painted.? != paint) {
                try writer.writeAll("\x1b[0m");
                if (paint) if (background) |color| try cover.writeBackground(writer, color);
                painted = paint;
            }
            // Default-background spaces remove lower chrome under this image.
            try writer.writeByte(' ');
        }
    }
    try writer.writeAll("\x1b[0m");
}

fn chromeSnapshotStillCurrent(previous: WmChromeSnapshot, sessions: []const WmWindow) bool {
    if (previous.session_index >= sessions.len) return false;
    const session = &sessions[previous.session_index];
    return sessionIsDrawable(session) and std.meta.eql(session.window.outer, previous.outer);
}

fn clearOldSessionArea(writer: anytype, old: Rect, next: ?Rect, terminal: TerminalSize) !void {
    var row = @max(1, old.row);
    const end_row = @min(terminal.rows, old.row + old.rows);
    while (row < end_row) : (row += 1) {
        if (next) |rect| {
            if (row >= rect.row and row < rect.row + rect.rows) {
                const left_end = @min(old.col + old.cols, rect.col);
                if (left_end > old.col) try clearCellSpan(writer, row, old.col, left_end - old.col, terminal);
                const right_start = @max(old.col, rect.col + rect.cols);
                if (right_start < old.col + old.cols) try clearCellSpan(writer, row, right_start, old.col + old.cols - right_start, terminal);
                continue;
            }
        }
        try clearCellSpan(writer, row, old.col, old.cols, terminal);
    }
}

fn clearChrome(writer: anytype, outer: Rect, terminal: TerminalSize) !void {
    if (outer.rows < 3 or outer.cols < 4) return;
    const bottom = outer.row + outer.rows - 1;
    try clearCellSpan(writer, outer.row, outer.col, outer.cols, terminal);
    try clearCellSpan(writer, outer.row + 1, outer.col, outer.cols, terminal);
    try clearCellSpan(writer, outer.row + 2, outer.col, outer.cols, terminal);
    try clearCellSpan(writer, bottom, outer.col, outer.cols, terminal);

    var row = outer.row + 3;
    while (row < bottom) : (row += 1) {
        try clearCellSpan(writer, row, outer.col, 1, terminal);
        try clearCellSpan(writer, row, outer.col + outer.cols - 1, 1, terminal);
    }
}

fn clearCellSpan(writer: anytype, row: i32, col: i32, cols: i32, terminal: TerminalSize) !void {
    try writer.writeAll("\x1b[0m");
    if (row < 1 or row > terminal.rows or cols <= 0) return;
    const start_col = @max(1, col);
    if (start_col > terminal.cols) return;
    const requested_end = col + cols - 1;
    const end_col = @min(terminal.cols, requested_end);
    if (end_col < start_col) return;
    try moveCursor(writer, row, start_col);
    try writer.splatByteAll(' ', @intCast(end_col - start_col + 1));
}

fn visibleStatusSessionIndex(sessions: []const WmWindow, focused_index: usize) ?usize {
    if (sessions.len == 0) return null;
    const clamped = @min(focused_index, sessions.len - 1);
    if (sessionIsDrawable(&sessions[clamped])) return clamped;
    for (sessions, 0..) |*session, index| {
        if (sessionIsDrawable(session)) return index;
    }
    return null;
}

fn renderStatusAndReturn(writer: anytype, terminal: TerminalSize, window: WmWindowState, upload_profile: render_batch_protocol.UploadProfile, presentation_status: WmPresentationStatus, events: *const ProtocolEventLog, background: ?cover.Color) !void {
    try renderStatusBand(writer, .{
        .background = background,
        .terminal = terminal,
        .window = window,
        .upload_profile = upload_profile,
        .presentation_status = presentation_status,
        .events = events,
    });
    const content = contentRectForOuter(window.outer);
    // Clamp to a visible cell: partly-off-screen windows can yield content.row/col
    // <= 0, which would emit malformed cursor-position CSI.
    const safe_row = std.math.clamp(content.row, 1, @max(1, terminal.rows));
    const safe_col = std.math.clamp(content.col, 1, @max(1, terminal.cols));
    try moveCursor(writer, safe_row, safe_col);
}

fn renderEmptyStatusAndReturn(writer: anytype, terminal: TerminalSize, events: *const ProtocolEventLog, background: ?cover.Color) !void {
    if (terminal.rows < 1 or terminal.cols < 1) return;
    try moveCursor(writer, terminal.rows, 1);
    try writer.writeAll("\x1b[0m\x1b[2K");
    if (background) |color| {
        try writer.writeAll("\x1b[37m");
        try cover.writeBackground(writer, color);
    } else try writer.writeAll("\x1b[7m");

    var remaining: usize = @intCast(terminal.cols);
    try writeStatusPart(writer, &remaining, " wm windows=0");
    if (events.last()) |event| {
        var scratch: [256]u8 = undefined;
        const event_prefix = try std.fmt.bufPrint(&scratch, " last={s} ", .{@tagName(event.kind)});
        try writeStatusPart(writer, &remaining, event_prefix);
        try writeStatusPart(writer, &remaining, event.detail);
    } else {
        try writeStatusPart(writer, &remaining, " last=none");
    }

    if (remaining > 0) try writer.splatByteAll(' ', remaining);
    try writer.writeAll("\x1b[0m");
    try moveCursor(writer, @max(1, terminal.rows - 1), 1);
}

pub fn contentRectForOuter(outer: Rect) Rect {
    return .{
        .row = outer.row + 3,
        .col = outer.col + 1,
        .rows = @max(0, outer.rows - 4),
        .cols = @max(0, outer.cols - 2),
    };
}

/// Effective rows available for window placement: the bottom terminal row is
/// reserved for the status band, so windows are bounded to rows 1..term.rows-1.
pub fn rowsForWindows(term: TerminalSize) i32 {
    return @max(1, term.rows - 1);
}

/// Same as the input terminal but with `rows` reduced to the window area.
/// Use this when handing a "terminal" bound to anything that should respect
/// the status band reservation (chrome clipping, etc.).
pub fn windowAreaForTerminal(term: TerminalSize) TerminalSize {
    var result = term;
    result.rows = rowsForWindows(term);
    return result;
}

pub fn clampOuterRect(rect: Rect, terminal: TerminalSize) Rect {
    var out = rect;
    const max_rows = rowsForWindows(terminal);
    out.rows = std.math.clamp(out.rows, 1, max_rows);
    out.cols = std.math.clamp(out.cols, 1, @max(1, terminal.cols));

    // Allow the window to extend past terminal edges, but keep at least one
    // visible row and one visible col so the user can still grab it.
    // Top-left must be ≤ window-area.{rows,cols}; bottom-right (row+rows-1,
    // col+cols-1) must be ≥ 1. The col bound is `terminal.cols` (not
    // `terminal.cols - 1`) because the status band only reserves the bottom
    // row — columns are not asymmetric.
    const min_row = 2 - out.rows;
    const min_col = 2 - out.cols;
    out.row = std.math.clamp(out.row, min_row, max_rows);
    out.col = std.math.clamp(out.col, min_col, terminal.cols);
    return out;
}

test "wm window derives content rect inside text chrome" {
    const outer = Rect{ .row = 1, .col = 1, .rows = 20, .cols = 80 };
    const content = contentRectForOuter(outer);
    try std.testing.expectEqual(Rect{ .row = 4, .col = 2, .rows = 16, .cols = 78 }, content);
}

test "wm clampOuterRect allows partly-off-screen windows" {
    // Window dragged with its top-left above/left of the terminal viewport
    // should keep its negative row/col rather than getting snapped back inside.
    const partial = clampOuterRect(
        .{ .row = -3, .col = -2, .rows = 10, .cols = 20 },
        .{ .rows = 24, .cols = 80 },
    );
    try std.testing.expectEqual(@as(i32, -3), partial.row);
    try std.testing.expectEqual(@as(i32, -2), partial.col);
    try std.testing.expectEqual(@as(i32, 10), partial.rows);
    try std.testing.expectEqual(@as(i32, 20), partial.cols);

    // At least 1 row + 1 col must remain visible — pushing further off should
    // be clamped so the bottom-right edge stays at terminal row/col >= 1.
    const too_far = clampOuterRect(
        .{ .row = -9, .col = -19, .rows = 10, .cols = 20 },
        .{ .rows = 24, .cols = 80 },
    );
    try std.testing.expect(too_far.row + too_far.rows - 1 >= 1);
    try std.testing.expect(too_far.col + too_far.cols - 1 >= 1);

    // Symmetrically on the bottom-right: pushing the window past the bottom-right
    // edge should stop with at least 1 row + 1 col visible.
    const past_bottom = clampOuterRect(
        .{ .row = 100, .col = 100, .rows = 10, .cols = 20 },
        .{ .rows = 24, .cols = 80 },
    );
    try std.testing.expect(past_bottom.row <= 24);
    try std.testing.expect(past_bottom.col <= 80);
}

test "wm renderChrome clips writes to terminal bounds when window extends past edge" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    // Window with right edge past terminal cols=20. Without clipping, the top
    // border would have repeated horizontal chars beyond col 20 and the
    // terminal would wrap to the next row.
    try renderChrome(&out.writer, .{
        .outer = .{ .row = 1, .col = 1, .rows = 6, .cols = 40 },
        .title = "probe",
        .focused = true,
        .terminal = .{ .rows = 24, .cols = 20 },
    });

    // No moveCursor sequence with a column outside [1, 20] should appear.
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, out.written(), idx, "\x1b[")) |start| {
        // Match \e[<row>;<col>H
        const remainder = out.written()[start + 2 ..];
        const h_pos = std.mem.indexOfScalar(u8, remainder, 'H') orelse break;
        const semi_pos = std.mem.indexOfScalar(u8, remainder[0..h_pos], ';') orelse {
            idx = start + 2 + h_pos + 1;
            continue;
        };
        const col_str = remainder[semi_pos + 1 .. h_pos];
        const col = std.fmt.parseInt(i32, col_str, 10) catch {
            idx = start + 2 + h_pos + 1;
            continue;
        };
        try std.testing.expect(col >= 1 and col <= 20);
        idx = start + 2 + h_pos + 1;
    }
}

test "wm writeViewportControl emits clip_cells when rect partly off-screen" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    const rect = render_batch_protocol.PresentationRectCells{ .row = -1, .col = 2, .rows = 10, .cols = 30 };
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };
    try writeViewportControl(&out.writer, .{
        .rect_cells = rect,
        .aspect = .fit,
        .terminal = terminal,
        .clip_cells = computeClipForRect(rect, terminal),
    });

    // row=-1 with 10 rows in a 24-row terminal → visible rows are 1..8 (8 rows).
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"clip_cells\":{\"row\":1,\"col\":2,\"rows\":8,\"cols\":30}") != null);
}

test "wm reserves the status band row for windows" {
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };
    // The window-area excludes the status band row.
    try std.testing.expectEqual(@as(i32, 23), rowsForWindows(terminal));
    // A window whose top is pushed below the window area gets clamped at the
    // last window-area row (its bottom extends off-screen, where clip_cells
    // and chrome clipping take over).
    const clamped = clampOuterRect(.{ .row = 100, .col = 1, .rows = 5, .cols = 20 }, terminal);
    try std.testing.expect(clamped.row <= 23);
    // clip_cells stops at the window area (max row 23), not at terminal.rows (24).
    const clip = computeClipForRect(.{ .row = 23, .col = 1, .rows = 5, .cols = 20 }, terminal).?;
    try std.testing.expect(clip.row + clip.rows - 1 <= 23);
}

test "wm computes clip_cells for partly-off-screen rect" {
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };

    // Fully on-screen → no clip needed.
    try std.testing.expectEqual(
        @as(?render_batch_protocol.PresentationRectCells, null),
        computeClipForRect(.{ .row = 2, .col = 2, .rows = 10, .cols = 30 }, terminal),
    );

    // Top partly off-screen (row = -1, height = 10 → visible rows = top.row=1, rows=8).
    try std.testing.expectEqual(
        @as(?render_batch_protocol.PresentationRectCells, .{ .row = 1, .col = 2, .rows = 8, .cols = 30 }),
        computeClipForRect(.{ .row = -1, .col = 2, .rows = 10, .cols = 30 }, terminal),
    );

    // Bottom partly off-screen — bottom row of terminal is reserved for status
    // band, so the visible bottom is row 23 (terminal.rows - 1).
    try std.testing.expectEqual(
        @as(?render_batch_protocol.PresentationRectCells, .{ .row = 20, .col = 2, .rows = 4, .cols = 30 }),
        computeClipForRect(.{ .row = 20, .col = 2, .rows = 10, .cols = 30 }, terminal),
    );

    // Fully off-screen → zero-sized clip (signal: nothing visible).
    const clip = computeClipForRect(.{ .row = -100, .col = 2, .rows = 5, .cols = 30 }, terminal).?;
    try std.testing.expect(clip.rows == 0 or clip.cols == 0);
}

test "wm content rect converts to presentation cells" {
    const content = Rect{ .row = 3, .col = 2, .rows = 16, .cols = 78 };
    const cells = content.toPresentationRectCells();
    try std.testing.expectEqual(@as(i32, 3), cells.row);
    try std.testing.expectEqual(@as(i32, 2), cells.col);
    try std.testing.expectEqual(@as(i32, 16), cells.rows);
    try std.testing.expectEqual(@as(i32, 78), cells.cols);
}

test "wm producer records bounded protocol events" {
    var log = try ProtocolEventLog.init(std.testing.allocator, 3);
    defer log.deinit();

    try log.record(.launch_started, "probe");
    try log.record(.attach_sent, "main");
    try log.record(.viewport_sent, "main");
    try log.record(.shutdown_sent, "session");

    try std.testing.expectEqual(@as(usize, 3), log.len());
    try std.testing.expectEqual(EventKind.attach_sent, log.at(0).?.kind);
    try std.testing.expectEqual(EventKind.shutdown_sent, log.last().?.kind);
}

test "wm window attachment state tracks detach and reattach" {
    var window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 });
    try std.testing.expect(!window.attached);

    window.markAttached();
    try std.testing.expect(window.attached);

    window.markDetached();
    try std.testing.expect(!window.attached);
}

test "wm chrome renders title and reserves content rect" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    try renderChrome(&out.writer, .{
        .outer = .{ .row = 1, .col = 1, .rows = 6, .cols = 32 },
        .title = "probe",
        .focused = true,
    });

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "probe") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "katzensteg wm") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "┌─┬") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "│╳│") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "├─┴") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "┌") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "─") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "│") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "├") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "┤") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "┘") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[4;2H") != null);
}

test "wm status band renders host geometry and last event outside content" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    var log = try ProtocolEventLog.init(std.testing.allocator, 2);
    defer log.deinit();
    try log.record(.attach_sent, "main");

    const window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 });
    try renderStatusBand(&out.writer, .{
        .terminal = .{ .rows = 24, .cols = 100 },
        .window = window,
        .upload_profile = .file_whole,
        .events = &log,
    });

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[24;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2K") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "upload=file_whole") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "outer=1,1 80x20") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "content=4,2 78x16") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "last=attach_sent main") != null);
}

test "wm producer argv includes profile arguments" {
    const argv = try buildProducerArgv(std.testing.allocator, "katzensteg", "retroarch", &.{ "rom.sfc", "--fullscreen" });
    defer std.testing.allocator.free(argv);

    try std.testing.expectEqual(@as(usize, 5), argv.len);
    try std.testing.expectEqualStrings("katzensteg", argv[0]);
    try std.testing.expectEqualStrings("--embed-jsonl", argv[1]);
    try std.testing.expectEqualStrings("retroarch", argv[2]);
    try std.testing.expectEqualStrings("rom.sfc", argv[3]);
    try std.testing.expectEqualStrings("--fullscreen", argv[4]);
}

test "wm status band renders producer presentation status" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();

    const window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 });
    try renderStatusBand(&out.writer, .{
        .terminal = .{ .rows = 24, .cols = 140 },
        .window = window,
        .upload_profile = .file_whole,
        .presentation_status = .{
            .seen = true,
            .ready_to_show = true,
            .source_px = .{ .w = 640, .h = 480 },
            .effective_rect_cells = .{ .row = 7, .col = 11, .rows = 15, .cols = 40 },
        },
        .events = &log,
    });

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ready=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "src=640x480") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "eff=7,11 40x15") != null);
}

test "wm peer presentation status updates session cache" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();

    try applyPeerLineLocked(
        std.testing.allocator,
        &out.writer,
        &tty_lock,
        &session,
        null,
        "{\"type\":\"presentation_status\",\"window_id\":\"main\",\"ready_to_show\":true,\"source_px\":{\"w\":640,\"h\":480},\"effective_rect_cells\":{\"row\":7,\"col\":11,\"rows\":15,\"cols\":40}}",
    );

    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expect(session.presentation_status.seen);
    try std.testing.expect(session.presentation_status.ready_to_show);
    try std.testing.expectEqual(render_batch_protocol.SourcePixels{ .w = 640, .h = 480 }, session.presentation_status.source_px.?);
    try std.testing.expectEqual(render_batch_protocol.PresentationRectCells{ .row = 7, .col = 11, .rows = 15, .cols = 40 }, session.presentation_status.effective_rect_cells.?);
}

test "wm peer presentation status only requests redraw on visible state changes" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_requested = std.atomic.Value(bool).init(false);
    const line = "{\"type\":\"presentation_status\",\"window_id\":\"main\",\"ready_to_show\":true,\"source_px\":{\"w\":640,\"h\":480},\"effective_rect_cells\":{\"row\":7,\"col\":11,\"rows\":15,\"cols\":40}}";

    try applyPeerLineLocked(std.testing.allocator, &out.writer, &tty_lock, &session, &redraw_requested, line);
    try std.testing.expect(redraw_requested.swap(false, .seq_cst));

    try applyPeerLineLocked(std.testing.allocator, &out.writer, &tty_lock, &session, &redraw_requested, line);
    try std.testing.expect(!redraw_requested.load(.seq_cst));
}

test "wm peer stdout queue defers terminal writes until main loop drain" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };

    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();

    const line = "{\"type\":\"frame_batch\",\"window_id\":\"main\",\"seq\":1,\"groups\":{\"deletes\":[\"D\"],\"uploads\":[\"U\"],\"placements\":[\"P\"],\"after\":[\"A\"]}}";
    try queue.enqueueCopy(&session, line);

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqualStrings("", out.written());

    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_requested = std.atomic.Value(bool).init(false);
    try std.testing.expect(try drainQueuedPeerLines(std.testing.allocator, &queue, &out.writer, &tty_lock, &redraw_requested, 8));

    try std.testing.expectEqualStrings("DUPA", out.written());
    try std.testing.expect(!redraw_requested.load(.seq_cst));
}

test "wm main loop peer drain does not leave older queued frames behind input" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };

    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();

    var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer expected.deinit();
    var index: usize = 0;
    while (index < 65) : (index += 1) {
        var line = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer line.deinit();
        try line.writer.print(
            "{{\"type\":\"frame_batch\",\"window_id\":\"main\",\"seq\":{d},\"groups\":{{\"deletes\":[\"D{d}\"],\"uploads\":[],\"placements\":[],\"after\":[]}}}}",
            .{ index + 1, index },
        );
        try queue.enqueueCopy(&session, line.written());
        try expected.writer.print("D{d}", .{index});
    }

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_requested = std.atomic.Value(bool).init(false);

    var logger = Logger.init(std.testing.allocator);
    defer logger.deinit();

    try std.testing.expect(try drainMainLoopPeerLinesWithTrace(std.testing.allocator, &queue, &out.writer, &tty_lock, &redraw_requested, .{}, &logger));
    try std.testing.expectEqualStrings(expected.written(), out.written());
    try std.testing.expect(!try drainMainLoopPeerLinesWithTrace(std.testing.allocator, &queue, &out.writer, &tty_lock, &redraw_requested, .{}, &logger));
}

test "wm peer stdout polling queues complete lines and retains partial lines" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };
    defer session.stdout_buffer.deinit(std.testing.allocator);

    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();

    try queuePeerStdoutBytes(std.testing.allocator, &session, &queue, "one\ntwo");

    var batch = try queue.take(std.testing.allocator, 0);
    defer batch.deinit(std.testing.allocator);
    defer for (batch.items) |entry| std.testing.allocator.free(entry.line);
    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    try std.testing.expectEqualStrings("one", batch.items[0].line);
    try std.testing.expectEqualStrings("two", session.stdout_buffer.items);
}

test "wm peer stdout chunk drain reads a bounded amount" {
    const io = std.testing.io;
    const pipe = try system_io.posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer system_io.posix.close(pipe[1]);

    const writer = system_io.fs.File{ .io = io, .handle = pipe[1] };
    try writer.writeAll("one\ntwo\nthree\n");

    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator), .channel = .{ .stdio = .{ .presentation = .{ .io = io, .handle = pipe[0] } } } },
    };
    defer session.producer.channel.deinit();
    defer session.stdout_buffer.deinit(std.testing.allocator);

    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();

    try std.testing.expect(try drainSessionStdoutChunkWithLimit(std.testing.allocator, &session, &queue, 4));

    var batch = try queue.take(std.testing.allocator, 0);
    defer batch.deinit(std.testing.allocator);
    defer for (batch.items) |entry| std.testing.allocator.free(entry.line);

    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    try std.testing.expectEqualStrings("one", batch.items[0].line);

    try std.testing.expect(try drainSessionStdoutChunkWithLimit(std.testing.allocator, &session, &queue, 4));
    var next_batch = try queue.take(std.testing.allocator, 0);
    defer next_batch.deinit(std.testing.allocator);
    defer for (next_batch.items) |entry| std.testing.allocator.free(entry.line);

    try std.testing.expectEqual(@as(usize, 1), next_batch.items.len);
    try std.testing.expectEqualStrings("two", next_batch.items[0].line);
}

test "wm tty poll error does not mark tty ready" {
    var events = try WmEventLoop.init();
    defer events.deinit();
    events.tty_poll_armed = true;

    const action = onWmTtyReadable(&events, undefined, undefined, undefined, error.Unexpected);

    try std.testing.expectEqual(xev.CallbackAction.disarm, action);
    try std.testing.expect(!events.tty_ready);
    try std.testing.expect(!events.tty_poll_armed);
    try std.testing.expect(!events.tty_poll_supported);
}

test "wm producer stdout poll error does not mark stdout ready" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
        .stdout_poll_armed = true,
    };

    const action = onWmSessionStdoutReadable(&session, undefined, undefined, undefined, error.Unexpected);

    try std.testing.expectEqual(xev.CallbackAction.disarm, action);
    try std.testing.expect(!session.stdout_ready);
    try std.testing.expect(!session.stdout_poll_armed);
    try std.testing.expect(!session.stdout_poll_supported);
}

test "wm reconcile empty session list is stable" {
    var focused_index: usize = 0;
    var mouse = WmMouseInputState{};
    var log = try ProtocolEventLog.init(std.testing.allocator, 8);
    defer log.deinit();
    var logger = Logger.init(std.testing.allocator);
    defer logger.deinit();

    const result = try reconcileExitedSessions(&.{}, &.{}, &focused_index, &mouse, &log, &logger);

    try std.testing.expect(!result.changed);
    try std.testing.expect(!result.focus_changed);
    try std.testing.expect(!result.z_order_changed);
    try std.testing.expectEqual(@as(usize, 0), focused_index);
}

fn enqueuePeerLineForQueueBoundTest(queue: *WmPeerLineQueue, done: *std.atomic.Value(bool)) void {
    queue.enqueueCopy(null, "two") catch {
        done.store(true, .seq_cst);
        return;
    };
    done.store(true, .seq_cst);
}

fn waitForBlockedQueueProducer(queue: *WmPeerLineQueue) !void {
    var timer = try system_io.time.Timer.start();
    while (timer.read() < 5 * std.time.ns_per_s) {
        queue.mutex.lock();
        const blocked = queue.blocked_enqueue_count > 0;
        queue.mutex.unlock();
        if (blocked) return;
        system_io.time.sleep(1 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

test "wm peer stdout queue wakes blocked producers when drained" {
    var queue = WmPeerLineQueue.initWithMaxEntries(std.testing.allocator, 1);
    defer queue.deinit();

    try queue.enqueueCopy(null, "one");

    var done = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, enqueuePeerLineForQueueBoundTest, .{ &queue, &done });
    var thread_joined = false;
    defer if (!thread_joined) {
        queue.close();
        thread.join();
    };

    try waitForBlockedQueueProducer(&queue);
    try std.testing.expect(!done.load(.seq_cst));

    var batch = try queue.take(std.testing.allocator, 1);
    defer batch.deinit(std.testing.allocator);
    defer for (batch.items) |entry| std.testing.allocator.free(entry.line);
    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    try std.testing.expectEqualStrings("one", batch.items[0].line);

    thread.join();
    thread_joined = true;
    try std.testing.expect(done.load(.seq_cst));

    var remaining = try queue.take(std.testing.allocator, 0);
    defer remaining.deinit(std.testing.allocator);
    defer for (remaining.items) |entry| std.testing.allocator.free(entry.line);
    try std.testing.expectEqual(@as(usize, 1), remaining.items.len);
    try std.testing.expectEqualStrings("two", remaining.items[0].line);
}

test "wm queued presentation status still updates during drain" {
    const io = std.testing.io;
    var session = WmWindow{
        .profile_name = "test",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 20, .cols = 80 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
    };

    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();

    const line = "{\"type\":\"presentation_status\",\"window_id\":\"main\",\"ready_to_show\":true,\"source_px\":{\"w\":640,\"h\":480},\"effective_rect_cells\":{\"row\":7,\"col\":11,\"rows\":15,\"cols\":40}}";
    try queue.enqueueCopy(&session, line);

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_requested = std.atomic.Value(bool).init(false);
    try std.testing.expect(try drainQueuedPeerLines(std.testing.allocator, &queue, &out.writer, &tty_lock, &redraw_requested, 8));

    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expect(session.presentation_status.ready_to_show);
    try std.testing.expect(redraw_requested.load(.seq_cst));
}

test "wm resolves initial ready presentation to effective content rect" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "ready",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 22, .cols = 78 }),
            .upload = .{ .profile = .direct_apc },
            .presentation_status = .{
                .seen = true,
                .ready_to_show = true,
                .source_px = .{ .w = 640, .h = 480 },
                .effective_rect_cells = .{ .row = 6, .col = 10, .rows = 12, .cols = 40 },
            },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };

    try std.testing.expect(resolveInitialReadyPresentations(sessions[0..], .{ .rows = 24, .cols = 80, .pixel_width = 640, .pixel_height = 480 }));
    try std.testing.expect(sessions[0].initial_presentation_resolved);
    try std.testing.expectEqual(Rect{ .row = 3, .col = 9, .rows = 16, .cols = 42 }, sessions[0].window.outer);
    try std.testing.expect(!resolveInitialReadyPresentations(sessions[0..], .{ .rows = 24, .cols = 80, .pixel_width = 640, .pixel_height = 480 }));
}

test "wm desktop waits for presentation ready before drawing producer chrome" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "not-ready",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };
    const z_order = [_]usize{0};

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_state = WmDesktopRedrawState{};
    try redrawDesktopManyLocked(&tty_lock, &out.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "not-ready") == null);

    sessions[0].presentation_status = .{ .seen = true, .ready_to_show = true, .source_px = .{ .w = 640, .h = 480 } };
    out.clearRetainingCapacity();
    try redrawDesktopManyLocked(&tty_lock, &out.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "not-ready") != null);
}

test "wm desktop can render with no producer sessions" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();
    try log.record(.launch_prompt, "launch:");
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    const sessions = [_]WmWindow{};
    const z_order = [_]usize{};
    var redraw_state = WmDesktopRedrawState{};
    try redrawDesktopManyLocked(&tty_lock, &out.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "windows=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "last=launch_prompt launch:") != null);
}

test "wm desktop redraw avoids full screen clear" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();
    try log.record(.attach_sent, "main");
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    const sessions = [_]WmWindow{};
    const z_order = [_]usize{};
    var redraw_state = WmDesktopRedrawState{};
    try redrawDesktopManyLocked(&tty_lock, &out.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2K") != null);
}

test "wm desktop redraw does not clear unchanged window chrome" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "moved",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 8, .cols = 24 }),
            .upload = .{ .profile = .direct_apc },
            .presentation_status = .{ .seen = true, .ready_to_show = true },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "unchanged",
            .window = WmWindowState.init("main", .{ .row = 12, .col = 30, .rows = 8, .cols = 24 }),
            .upload = .{ .profile = .direct_apc },
            .presentation_status = .{ .seen = true, .ready_to_show = true },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };
    const z_order = [_]usize{ 0, 1 };
    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_state = WmDesktopRedrawState{};

    var initial = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer initial.deinit();
    try redrawDesktopManyLocked(&tty_lock, &initial.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);

    sessions[0].window.outer.row += 1;
    var moved = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer moved.deinit();
    try redrawDesktopManyLocked(&tty_lock, &moved.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);

    try std.testing.expect(std.mem.indexOf(u8, moved.written(), "\x1b[12;30H                        ") == null);
}

test "wm initial control advertises file upload policy" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    try writeInitialControl(&out.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 16, .cols = 78 },
        .upload = .{ .profile = .file_whole, .path = "/tmp/katzensteg-wm-upload", .high_water = 4096 },
    });

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"profile\":\"file_whole\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"path\":\"/tmp/katzensteg-wm-upload\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"profile\":\"direct_apc\"") == null);
}

test "wm attach and viewport controls advertise terminal geometry" {
    const terminal = TerminalSize{ .rows = 40, .cols = 160, .pixel_width = 1280, .pixel_height = 800 };

    var attach = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer attach.deinit();
    try writeInitialControl(&attach.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 20, .cols = 40 },
        .terminal = terminal,
        .upload = .{ .profile = .direct_apc },
    });
    try std.testing.expect(std.mem.indexOf(u8, attach.written(), "\"terminal_cells\":{\"rows\":40,\"cols\":160}") != null);
    try std.testing.expect(std.mem.indexOf(u8, attach.written(), "\"terminal_px\":{\"w\":1280,\"h\":800}") != null);

    var viewport = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer viewport.deinit();
    try writeViewportControl(&viewport.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 20, .cols = 40 },
        .terminal = terminal,
    });
    try std.testing.expect(std.mem.indexOf(u8, viewport.written(), "\"terminal_cells\":{\"rows\":40,\"cols\":160}") != null);
    try std.testing.expect(std.mem.indexOf(u8, viewport.written(), "\"terminal_px\":{\"w\":1280,\"h\":800}") != null);
}

test "wm attach and viewport controls advertise occlusion rectangles" {
    const occlusions = [_]render_batch_protocol.PresentationRectCells{
        .{ .row = 1, .col = 1, .rows = 3, .cols = 20 },
        .{ .row = 8, .col = 30, .rows = 5, .cols = 12 },
    };

    var attach = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer attach.deinit();
    try writeInitialControl(&attach.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 20, .cols = 40 },
        .occlusion_rects = &occlusions,
        .upload = .{ .profile = .direct_apc },
    });
    try std.testing.expect(std.mem.indexOf(u8, attach.written(), "\"occlusion_rects\":[{\"row\":1,\"col\":1,\"rows\":3,\"cols\":20},{\"row\":8,\"col\":30,\"rows\":5,\"cols\":12}]") != null);

    var viewport = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer viewport.deinit();
    try writeViewportControl(&viewport.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 20, .cols = 40 },
        .occlusion_rects = occlusions[0..1],
    });
    try std.testing.expect(std.mem.indexOf(u8, viewport.written(), "\"occlusion_rects\":[{\"row\":1,\"col\":1,\"rows\":3,\"cols\":20}]") != null);
}

test "wm occlusion policy uses outer rects of higher running windows" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{ .profile_name = "bottom", .window = WmWindowState.init("main", .{ .row = 4, .col = 4, .rows = 10, .cols = 30 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) }, .presentation_status = .{ .seen = true, .ready_to_show = true } },
        .{ .profile_name = "top", .window = WmWindowState.init("main", .{ .row = 2, .col = 6, .rows = 5, .cols = 12 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) }, .presentation_status = .{ .seen = true, .ready_to_show = true } },
    };
    sessions[0].state = .running;
    sessions[1].state = .running;
    var z_order = [_]usize{ 0, 1 };
    var scratch: [default_wm_session_capacity]render_batch_protocol.PresentationRectCells = undefined;

    const bottom_occlusions = occlusionRectsForSession(sessions[0..], z_order[0..], 0, scratch[0..]);
    try std.testing.expectEqual(@as(usize, 1), bottom_occlusions.len);
    try std.testing.expectEqual(render_batch_protocol.PresentationRectCells{ .row = 2, .col = 6, .rows = 5, .cols = 12 }, bottom_occlusions[0]);

    const top_occlusions = occlusionRectsForSession(sessions[0..], z_order[0..], 1, scratch[0..]);
    try std.testing.expectEqual(@as(usize, 0), top_occlusions.len);
}

test "wm occlusion policy ignores higher producers that are not drawable yet" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{ .profile_name = "bottom", .window = WmWindowState.init("main", .{ .row = 4, .col = 4, .rows = 10, .cols = 30 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) }, .presentation_status = .{ .seen = true, .ready_to_show = true } },
        .{ .profile_name = "launching-top", .window = WmWindowState.init("main", .{ .row = 2, .col = 6, .rows = 5, .cols = 12 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) } },
    };
    sessions[0].state = .running;
    sessions[1].state = .running;
    var z_order = [_]usize{ 0, 1 };
    var scratch: [default_wm_session_capacity]render_batch_protocol.PresentationRectCells = undefined;

    const bottom_occlusions = occlusionRectsForSession(sessions[0..], z_order[0..], 0, scratch[0..]);
    try std.testing.expectEqual(@as(usize, 0), bottom_occlusions.len);
}

test "wm upload policy honors file profile choices without direct apc" {
    try std.testing.expectEqual(render_batch_protocol.UploadProfile.file_whole, uploadPolicyForOutputProfile("/tmp/wm-upload", .file_whole).profile);
    try std.testing.expectEqual(render_batch_protocol.UploadProfile.file_offset_ring, uploadPolicyForOutputProfile("/tmp/wm-upload", .file_offset_ring).profile);
    try std.testing.expectEqual(render_batch_protocol.UploadProfile.file_whole, uploadPolicyForOutputProfile("/tmp/wm-upload", .direct_apc).profile);
}

test "wm upload policy cleanup removes rotated file whole artifacts" {
    const io = std.testing.io;
    var tmp = system_io.fs.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir_path, "upload.session-2" });
    const base_path_for_check = try std.testing.allocator.dupe(u8, path);
    defer std.testing.allocator.free(base_path_for_check);

    const first_rotated = try std.fmt.allocPrint(std.testing.allocator, "{s}.0", .{path});
    defer std.testing.allocator.free(first_rotated);
    const last_rotated = try std.fmt.allocPrint(std.testing.allocator, "{s}.255", .{path});
    defer std.testing.allocator.free(last_rotated);

    {
        const file = try system_io.fs.createFileAbsolute(io, path, .{});
        file.close();
    }
    {
        const file = try system_io.fs.createFileAbsolute(io, first_rotated, .{});
        file.close();
    }
    {
        const file = try system_io.fs.createFileAbsolute(io, last_rotated, .{});
        file.close();
    }

    var upload = render_batch_protocol.UploadPolicy{ .profile = .file_whole, .path = path };
    deinitUploadPolicy(io, std.testing.allocator, &upload);

    try std.testing.expectError(error.FileNotFound, system_io.fs.openFileAbsolute(io, base_path_for_check, .{}));
    try std.testing.expectError(error.FileNotFound, system_io.fs.openFileAbsolute(io, first_rotated, .{}));
    try std.testing.expectError(error.FileNotFound, system_io.fs.openFileAbsolute(io, last_rotated, .{}));
    try std.testing.expect(upload.path == null);
}

test "wm exec path renders chrome and applies fake peer frame batch" {
    const io = std.testing.io;
    const script_path = "/tmp/katzensteg-wm-fake-peer.sh";
    {
        const file = try system_io.fs.createFileAbsolute(io, script_path, .{ .truncate = true });
        defer file.close();
        try file.writeAll(
            "read _\n" ++
                "read _\n" ++
                "printf '%s\\n' '{\"type\":\"frame_batch\",\"window_id\":\"main\",\"seq\":1,\"groups\":{\"deletes\":[\"D\"],\"uploads\":[\"U\"],\"placements\":[\"P\"],\"after\":[\"A\"]}}'\n",
        );
    }
    defer system_io.fs.deleteFileAbsolute(io, script_path) catch {};

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    const code = try runExecWithWriter(io, std.testing.allocator, &.{ "sh", script_path }, &out.writer, .{
        .title = "fake",
        .terminal = .{ .rows = 24, .cols = 80 },
        .upload = .{ .profile = .file_whole, .path = "/tmp/katzensteg-wm-test-upload" },
    });

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "katzensteg wm") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fake") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "DUPA") != null);
}

test "wm window actions move and resize within terminal bounds" {
    var window = WmWindowState.init("main", .{ .row = 2, .col = 2, .rows = 10, .cols = 30 });
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };

    try std.testing.expect(applyWindowAction(&window, .move_right, terminal));
    try std.testing.expectEqual(Rect{ .row = 2, .col = 3, .rows = 10, .cols = 30 }, window.outer);

    try std.testing.expect(applyWindowAction(&window, .resize_wider, terminal));
    try std.testing.expectEqual(Rect{ .row = 2, .col = 3, .rows = 10, .cols = 32 }, window.outer);

    window.outer = .{ .row = 1, .col = 1, .rows = 6, .cols = 20 };
    try std.testing.expect(!applyWindowAction(&window, .resize_narrower, terminal));
    try std.testing.expect(!applyWindowAction(&window, .resize_shorter, terminal));
    try std.testing.expectEqual(Rect{ .row = 1, .col = 1, .rows = 6, .cols = 20 }, window.outer);
}

test "wm resize preserves producer aspect using terminal cell pixels" {
    var window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 14, .cols = 42 });
    const terminal = TerminalSize{ .rows = 40, .cols = 160, .pixel_width = 1280, .pixel_height = 800 };
    const status = WmPresentationStatus{
        .seen = true,
        .ready_to_show = true,
        .source_px = .{ .w = 640, .h = 480 },
    };

    try std.testing.expect(applyWindowActionWithPresentation(&window, .resize_wider, terminal, status));
    try std.testing.expectEqual(Rect{ .row = 1, .col = 1, .rows = 17, .cols = 44 }, window.outer);

    try std.testing.expect(applyWindowActionWithPresentation(&window, .resize_taller, terminal, status));
    try std.testing.expectEqual(Rect{ .row = 1, .col = 1, .rows = 18, .cols = 49 }, window.outer);
}

test "wm viewport control writes content rect" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    try writeViewportControl(&out.writer, .{
        .window_id = "main",
        .rect_cells = .{ .row = 4, .col = 2, .rows = 18, .cols = 78 },
        .aspect = .fit,
    });

    try std.testing.expectEqualStrings(
        "{\"type\":\"viewport\",\"window_id\":\"main\",\"rect_cells\":{\"row\":4,\"col\":2,\"rows\":18,\"cols\":78},\"aspect\":\"fit\"}\n",
        out.written(),
    );
}

test "wm attach and viewport controls can carry z base" {
    var attach = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer attach.deinit();
    try writeInitialControl(&attach.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 18, .cols = 78 },
        .z_base = 2000,
        .upload = .{ .profile = .direct_apc },
    });
    try std.testing.expect(std.mem.indexOf(u8, attach.written(), "\"z_base\":2000") != null);

    var viewport = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer viewport.deinit();
    try writeViewportControl(&viewport.writer, .{
        .rect_cells = .{ .row = 4, .col = 2, .rows = 18, .cols = 78 },
        .z_base = 3000,
    });
    try std.testing.expect(std.mem.indexOf(u8, viewport.written(), "\"z_base\":3000") != null);
}

test "wm input control writes terminal bytes" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    try writeInputControl(&out.writer, "\x1b[<35;11;6M");

    try std.testing.expectEqualStrings(
        "{\"type\":\"input\",\"window_id\":\"main\",\"event\":\"terminal_bytes\",\"bytes\":\"\\u001b[<35;11;6M\"}\n",
        out.written(),
    );
}

test "wm forwards mouse input only inside content rect" {
    const content = Rect{ .row = 4, .col = 2, .rows = 16, .cols = 78 };
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };

    var inside = [_]u8{ 0x1b, '[', '<', '3', '5', ';', '2', ';', '4', 'M' };
    try std.testing.expectEqualStrings("\x1b[<35;2;4M", filterForwardedInputBytes(&inside, content, terminal));

    var outside_col = [_]u8{ 0x1b, '[', '<', '3', '5', ';', '1', ';', '4', 'M' };
    try std.testing.expectEqualStrings("", filterForwardedInputBytes(&outside_col, content, terminal));

    var outside_row = [_]u8{ 0x1b, '[', '<', '3', '5', ';', '2', ';', '3', 'M' };
    try std.testing.expectEqualStrings("", filterForwardedInputBytes(&outside_row, content, terminal));

    var key = [_]u8{'a'};
    try std.testing.expectEqualStrings("a", filterForwardedInputBytes(&key, content, terminal));
}

test "wm mouse filter preserves non-mouse bytes in coalesced terminal reads" {
    const content = Rect{ .row = 4, .col = 2, .rows = 16, .cols = 78 };
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };

    var mixed = [_]u8{ 0x1b, '[', '<', '3', '5', ';', '1', ';', '4', 'M', 'a', 0x1b, '[', '<', '3', '5', ';', '2', ';', '4', 'M' };
    try std.testing.expectEqualStrings("a\x1b[<35;2;4M", filterForwardedInputBytes(&mixed, content, terminal));
}

const BrokenControlWriter = struct {
    pub fn writeAll(_: *BrokenControlWriter, _: []const u8) error{BrokenPipe}!void {
        return error.BrokenPipe;
    }

    pub fn writeByte(_: *BrokenControlWriter, _: u8) error{BrokenPipe}!void {
        return error.BrokenPipe;
    }

    pub fn print(_: *BrokenControlWriter, comptime _: []const u8, _: anytype) error{BrokenPipe}!void {
        return error.BrokenPipe;
    }
};

test "wm viewport control can be sent best-effort after producer exit" {
    var writer = BrokenControlWriter{};
    try std.testing.expect(!tryWriteViewportControl(&writer, .{
        .window_id = "main",
        .rect_cells = .{ .row = 4, .col = 2, .rows = 18, .cols = 78 },
        .aspect = .fit,
    }));
}

test "wm mouse hit test separates title border and content" {
    const outer = Rect{ .row = 2, .col = 3, .rows = 12, .cols = 40 };

    try std.testing.expectEqual(WmMouseHit.close, mouseHitTest(outer, .{ .row = 3, .col = 4 }));
    try std.testing.expectEqual(WmMouseHit.close, mouseHitTest(outer, .{ .row = 3, .col = 5 }));
    try std.testing.expectEqual(WmMouseHit.title, mouseHitTest(outer, .{ .row = 3, .col = 6 }));
    try std.testing.expectEqual(WmMouseHit.title, mouseHitTest(outer, .{ .row = 3, .col = 10 }));
    try std.testing.expectEqual(WmMouseHit.resize_right, mouseHitTest(outer, .{ .row = 6, .col = 42 }));
    try std.testing.expectEqual(WmMouseHit.resize_bottom_right, mouseHitTest(outer, .{ .row = 13, .col = 42 }));
    try std.testing.expectEqual(WmMouseHit.content, mouseHitTest(outer, .{ .row = 5, .col = 10 }));
    try std.testing.expectEqual(WmMouseHit.desktop, mouseHitTest(outer, .{ .row = 20, .col = 10 }));
    try std.testing.expectEqual(WmMouseHit.desktop, mouseHitTest(.{ .row = 1, .col = 1, .rows = 3, .cols = 3 }, .{ .row = 2, .col = 2 }));
}

test "wm close hit consumes mouse and requests close" {
    var state = WmMouseInputState{};
    var close_down = [_]u8{ 0x1b, '[', '<', '0', ';', '5', ';', '3', 'M' };
    const outer = Rect{ .row = 2, .col = 3, .rows = 12, .cols = 40 };
    const content = contentRectForOuter(outer);

    try std.testing.expectEqual(InputAction.close_focused, state.readMouseInput(&close_down, outer, content, .{ .rows = 24, .cols = 80 }).action);
}

test "wm mouse drag moves from title bar cell delta" {
    var drag = WmMouseDrag.start(.title, .{ .row = 3, .col = 10 }, .{ .row = 2, .col = 3, .rows = 12, .cols = 40 });

    const next = drag.update(.{ .row = 5, .col = 14 }, .{ .rows = 24, .cols = 80 });

    try std.testing.expectEqual(Rect{ .row = 4, .col = 7, .rows = 12, .cols = 40 }, next);
}

test "wm mouse drag resizes from right and bottom borders" {
    var right = WmMouseDrag.start(.resize_right, .{ .row = 6, .col = 42 }, .{ .row = 2, .col = 3, .rows = 12, .cols = 40 });
    try std.testing.expectEqual(Rect{ .row = 2, .col = 3, .rows = 12, .cols = 45 }, right.update(.{ .row = 6, .col = 47 }, .{ .rows = 24, .cols = 80 }));

    var corner = WmMouseDrag.start(.resize_bottom_right, .{ .row = 13, .col = 42 }, .{ .row = 2, .col = 3, .rows = 12, .cols = 40 });
    try std.testing.expectEqual(Rect{ .row = 2, .col = 3, .rows = 15, .cols = 44 }, corner.update(.{ .row = 16, .col = 46 }, .{ .rows = 24, .cols = 80 }));
}

test "wm chrome drag consumes mouse packets until release" {
    var state = WmMouseInputState{};
    var title_down = [_]u8{ 0x1b, '[', '<', '0', ';', '1', '0', ';', '3', 'M' };
    const outer = Rect{ .row = 2, .col = 3, .rows = 12, .cols = 40 };
    const content = contentRectForOuter(outer);

    try std.testing.expectEqual(InputAction{ .mouse_drag = Rect{ .row = 2, .col = 3, .rows = 12, .cols = 40 } }, state.readMouseInput(&title_down, outer, content, .{ .rows = 24, .cols = 80 }).action);

    var motion = [_]u8{ 0x1b, '[', '<', '3', '5', ';', '1', '2', ';', '5', 'M' };
    try std.testing.expectEqual(InputAction{ .mouse_drag = Rect{ .row = 4, .col = 5, .rows = 12, .cols = 40 } }, state.readMouseInput(&motion, outer, content, .{ .rows = 24, .cols = 80 }).action);

    var release = [_]u8{ 0x1b, '[', '<', '0', ';', '1', '2', ';', '5', 'm' };
    try std.testing.expectEqual(InputAction.consume, state.readMouseInput(&release, outer, content, .{ .rows = 24, .cols = 80 }).action);

    var content_click = [_]u8{ 0x1b, '[', '<', '0', ';', '1', '0', ';', '5', 'M' };
    try std.testing.expectEqual(InputAction.forward, state.readMouseInput(&content_click, outer, content, .{ .rows = 24, .cols = 80 }).action);
}

test "wm cascade offsets new windows inside terminal bounds" {
    const terminal = TerminalSize{ .rows = 24, .cols = 80 };
    const first = initialOuterRect(terminal);
    const third = cascadedOuterRect(terminal, 2);

    try std.testing.expectEqual(first.row + 2, third.row);
    try std.testing.expectEqual(first.col + 4, third.col);
    try std.testing.expect(third.row + third.rows - 1 <= terminal.rows);
    try std.testing.expect(third.col + third.cols - 1 <= terminal.cols);
}

test "wm upload paths are distinct per producer session" {
    const first = try sessionUploadPath(std.testing.allocator, "/tmp/katzensteg-upload.rgba", 0);
    defer std.testing.allocator.free(first);
    const second = try sessionUploadPath(std.testing.allocator, "/tmp/katzensteg-upload.rgba", 1);
    defer std.testing.allocator.free(second);

    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.endsWith(u8, first, ".session-0"));
    try std.testing.expect(std.mem.endsWith(u8, second, ".session-1"));
}

test "wm z order hit test chooses frontmost window under mouse" {
    const windows = [_]WmWindowState{
        WmWindowState.init("back", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
        WmWindowState.init("front", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
    };
    var z_order = [_]usize{ 0, 1 };

    try std.testing.expectEqual(@as(?usize, 1), hitWindowIndex(windows[0..], z_order[0..], .{ .row = 5, .col = 10 }));
    try std.testing.expectEqual(@as(?usize, 0), hitWindowIndex(windows[0..], z_order[0..], .{ .row = 2, .col = 2 }));
}

test "wm mouse drag keeps original focused window when crossing another window" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "back",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
            .presentation_status = .{ .seen = true, .ready_to_show = true, .source_px = .{ .w = 640, .h = 480 } },
        },
        .{
            .profile_name = "front",
            .window = WmWindowState.init("main", .{ .row = 4, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
            .presentation_status = .{ .seen = true, .ready_to_show = true, .source_px = .{ .w = 640, .h = 480 } },
        },
    };
    var z_order = [_]usize{ 0, 1 };
    var focused_index: usize = 0;
    var mouse = WmMouseInputState{};
    var down = [_]u8{ 0x1b, '[', '<', '0', ';', '1', '0', ';', '2', 'M' };

    const start = readInputForSessionsBytes(down[0..], &mouse, sessions[0..], z_order[0..], &focused_index, .{ .rows = 24, .cols = 80 });
    try std.testing.expectEqual(@as(usize, 0), focused_index);
    try std.testing.expectEqual(InputAction{ .mouse_drag = sessions[0].window.outer }, start.action);

    var motion = [_]u8{ 0x1b, '[', '<', '3', '2', ';', '1', '0', ';', '5', 'M' };
    const moved = readInputForSessionsBytes(motion[0..], &mouse, sessions[0..], z_order[0..], &focused_index, .{ .rows = 24, .cols = 80 });
    try std.testing.expectEqual(@as(usize, 0), focused_index);
    try std.testing.expectEqual(InputAction{ .mouse_drag = Rect{ .row = 4, .col = 1, .rows = 12, .cols = 40 } }, moved.action);
}

test "wm closed producer sessions stop drawing and hit testing immediately" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "active",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
            .presentation_status = .{ .seen = true, .ready_to_show = true, .source_px = .{ .w = 640, .h = 480 } },
        },
        .{
            .profile_name = "closed",
            .window = WmWindowState.init("main", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .draining,
        },
    };
    const z_order = [_]usize{ 0, 1 };

    try std.testing.expectEqual(@as(?usize, 0), hitSessionIndex(sessions[0..], z_order[0..], .{ .row = 5, .col = 10 }));

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var log = try ProtocolEventLog.init(std.testing.allocator, 1);
    defer log.deinit();
    var tty_lock = system_io.Mutex{};
    defer tty_lock.deinit();
    var redraw_state = WmDesktopRedrawState{};
    try redrawDesktopManyLocked(&tty_lock, &out.writer, .{ .rows = 24, .cols = 80 }, sessions[0..], z_order[0..], 0, &log, &redraw_state);

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "active") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "closed") == null);
}

test "wm reconciles externally exited producer sessions" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "dead",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "alive",
            .window = WmWindowState.init("main", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };
    sessions[0].wait_state.done.store(true, .seq_cst);
    var z_order = [_]usize{ 0, 1 };
    var focused_index: usize = 0;
    var mouse = WmMouseInputState{ .drag = WmMouseDrag.start(.title, .{ .row = 2, .col = 2 }, sessions[0].window.outer) };
    var log = try ProtocolEventLog.init(std.testing.allocator, 4);
    defer log.deinit();
    var logger = Logger.init(std.testing.allocator);
    defer logger.deinit();

    const result = try reconcileExitedSessions(sessions[0..], z_order[0..], &focused_index, &mouse, &log, &logger);

    try std.testing.expect(result.changed);
    try std.testing.expect(result.focus_changed);
    try std.testing.expectEqual(ProducerSessionState.exited, sessions[0].state);
    try std.testing.expectEqual(@as(usize, 1), focused_index);
    try std.testing.expectEqual(@as(?WmMouseDrag, null), mouse.drag);
    try std.testing.expectEqual(EventKind.process_exited, log.at(0).?.kind);
    try std.testing.expectEqual(EventKind.focus_changed, log.at(1).?.kind);
}

test "wm child exit polling marks finished child without wait thread" {
    const io = std.testing.io;
    var child = system_io.process.Child.init(io, &.{"/usr/bin/true"}, std.testing.allocator);
    try child.spawn();

    var session = WmWindow{
        .profile_name = "done",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .child = child },
        .state = .running,
    };

    var timer = try system_io.time.Timer.start();
    while (timer.read() < 5 * std.time.ns_per_s and !session.wait_state.done.load(.seq_cst)) {
        _ = try pollSessionChildExit(&session);
        system_io.time.sleep(1 * std.time.ns_per_ms);
    }

    try std.testing.expect(session.wait_state.done.load(.seq_cst));
    try std.testing.expectEqual(system_io.process.Child.Term{ .Exited = 0 }, session.wait_state.term);
}

test "wm z order compacts exited sessions behind visible sessions" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "visible-a",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "exited",
            .window = WmWindowState.init("main", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .exited,
        },
        .{
            .profile_name = "visible-b",
            .window = WmWindowState.init("main", .{ .row = 5, .col = 9, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };
    var z_order = [_]usize{ 0, 1, 2 };

    try std.testing.expect(compactVisibleZOrder(sessions[0..], z_order[0..]));

    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, z_order[0..]);
}

test "wm tile layout arranges visible producers without overlap" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "one",
            .window = WmWindowState.init("main", .{ .row = 5, .col = 5, .rows = 8, .cols = 30 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "two",
            .window = WmWindowState.init("main", .{ .row = 7, .col = 9, .rows = 8, .cols = 30 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };

    try std.testing.expect(applyLayoutAction(sessions[0..], .tile, .{ .rows = 24, .cols = 80 }));

    try std.testing.expectEqual(Rect{ .row = 1, .col = 1, .rows = 23, .cols = 40 }, sessions[0].window.outer);
    try std.testing.expectEqual(Rect{ .row = 1, .col = 41, .rows = 23, .cols = 40 }, sessions[1].window.outer);
}

test "wm cascade layout skips non-visible producers" {
    const io = std.testing.io;
    var sessions = [_]WmWindow{
        .{
            .profile_name = "visible-a",
            .window = WmWindowState.init("main", .{ .row = 9, .col = 9, .rows = 8, .cols = 30 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "closed",
            .window = WmWindowState.init("main", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .exited,
        },
        .{
            .profile_name = "visible-b",
            .window = WmWindowState.init("main", .{ .row = 11, .col = 13, .rows = 8, .cols = 30 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"true"}, std.testing.allocator) },
            .state = .running,
        },
    };

    try std.testing.expect(applyLayoutAction(sessions[0..], .cascade, .{ .rows = 24, .cols = 80 }));

    try std.testing.expectEqual(Rect{ .row = 1, .col = 1, .rows = 22, .cols = 76 }, sessions[0].window.outer);
    try std.testing.expectEqual(Rect{ .row = 3, .col = 5, .rows = 12, .cols = 40 }, sessions[1].window.outer);
    try std.testing.expectEqual(Rect{ .row = 2, .col = 3, .rows = 22, .cols = 76 }, sessions[2].window.outer);
}

test "wm focus bring to front mutates z order without moving sessions" {
    var z_order = [_]usize{ 0, 1, 2 };

    bringWindowToFront(z_order[0..], 0);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, z_order[0..]);

    bringWindowToFront(z_order[0..], 2);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, z_order[0..]);
}

test "wm chrome marks focused window with terminal styling" {
    var active = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer active.deinit();
    try renderChrome(&active.writer, .{
        .outer = .{ .row = 1, .col = 1, .rows = 8, .cols = 30 },
        .title = "active",
        .focused = true,
    });

    var inactive = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer inactive.deinit();
    try renderChrome(&inactive.writer, .{
        .outer = .{ .row = 1, .col = 1, .rows = 8, .cols = 30 },
        .title = "inactive",
        .focused = false,
    });

    try std.testing.expect(std.mem.indexOf(u8, active.written(), "\x1b[1;36m") != null);
    try std.testing.expect(std.mem.indexOf(u8, inactive.written(), "\x1b[2m") != null);
}

test "wm mixed ownership retires child exit and external EOF independently" {
    const io = std.testing.io;
    const pipe = try system_io.posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    var peer: ?system_io.fs.File = .{ .io = io, .handle = pipe[1] };
    defer if (peer) |file| file.close();
    var sessions = [_]WmWindow{
        .{
            .profile_name = "owned",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .child = system_io.process.Child.init(io, &.{"/usr/bin/true"}, std.testing.allocator) },
            .state = .running,
        },
        .{
            .profile_name = "external",
            .window = WmWindowState.init("main", .{ .row = 3, .col = 5, .rows = 12, .cols = 40 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .channel = .{ .stdio = .{ .presentation = .{ .io = io, .handle = pipe[0] } } } },
            .state = .running,
        },
    };
    defer for (&sessions) |*session| {
        session.producer.channel.deinit();
        session.stdout_buffer.deinit(std.testing.allocator);
    };
    try sessions[0].producer.child.?.spawn();
    defer waitForSessionChildExit(&sessions[0]) catch {};
    try startSessionProcessPolling(&sessions[1]);
    try std.testing.expect(!try pollSessionChildExit(&sessions[1]));
    try waitForSessionChildExit(&sessions[1]);
    try std.testing.expect(!sessionHasEnded(&sessions[1]));

    try waitForSessionChildExit(&sessions[0]);
    try std.testing.expect(!allSessionsDone(&sessions));
    try std.testing.expect(sessionIsVisible(&sessions[1]));
    var z_order = [_]usize{ 0, 1 };
    var focused_index: usize = 0;
    var mouse = WmMouseInputState{};
    var log = try ProtocolEventLog.init(std.testing.allocator, 8);
    defer log.deinit();
    var logger = Logger.init(std.testing.allocator);
    defer logger.deinit();
    const first = try reconcileExitedSessions(&sessions, &z_order, &focused_index, &mouse, &log, &logger);
    try std.testing.expect(first.focus_changed);
    try std.testing.expectEqual(@as(usize, 1), focused_index);
    try std.testing.expectEqual(EventKind.process_exited, log.at(0).?.kind);

    try peer.?.writeAll("final batch\n");
    peer.?.close();
    peer = null;
    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();
    try std.testing.expect(try drainSessionStdoutAvailable(std.testing.allocator, &sessions[1], &queue));
    var batch = try queue.take(std.testing.allocator, 0);
    defer batch.deinit(std.testing.allocator);
    defer for (batch.items) |entry| std.testing.allocator.free(entry.line);
    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    try std.testing.expectEqualStrings("final batch", batch.items[0].line);
    try std.testing.expectEqual(&sessions[1], batch.items[0].session.?);
    const second = try reconcileExitedSessions(&sessions, &z_order, &focused_index, &mouse, &log, &logger);
    try std.testing.expect(second.changed);
    try std.testing.expectEqual(EventKind.connection_closed, log.last().?.kind);
    try std.testing.expectEqual(ProducerSessionState.exited, sessions[1].state);
    try std.testing.expect(allSessionsDone(&sessions));
    try std.testing.expect(!try pollSessionChildExits(&sessions));
}

test "wm external shutdown drains presentation after control half close" {
    const io = std.testing.io;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    defer system_io.posix.close(fds[1]);
    var session = WmWindow{
        .profile_name = "external",
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
        .upload = .{ .profile = .direct_apc },
        .producer = .{ .channel = .{ .socket = .{ .file = .{ .io = io, .handle = fds[0] } } } },
        .state = .running,
    };
    defer session.producer.channel.deinit();
    defer session.stdout_buffer.deinit(std.testing.allocator);
    try startSessionStdoutPolling(&session);
    var log = try ProtocolEventLog.init(std.testing.allocator, 4);
    defer log.deinit();
    var logger = Logger.init(std.testing.allocator);
    defer logger.deinit();
    try shutdownSession(&session, &log, &logger);
    try shutdownSession(&session, &log, &logger);
    try std.testing.expectEqual(@as(usize, 1), log.len());
    try std.testing.expect(!sessionIsVisible(&session));
    try std.testing.expect(!sessionHasEnded(&session));
    var buf: [128]u8 = undefined;
    const n = try system_io.posix.read(fds[1], &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "shutdown") != null);
    try std.testing.expectEqual(@as(usize, 0), try system_io.posix.read(fds[1], &buf));

    _ = try system_io.posix.write(fds[1], "cleanup\n");
    try system_io.posix.shutdown(fds[1], .send);
    var queue = WmPeerLineQueue.init(std.testing.allocator);
    defer queue.deinit();
    try std.testing.expect(try drainSessionStdoutAvailable(std.testing.allocator, &session, &queue));
    var batch = try queue.take(std.testing.allocator, 0);
    defer batch.deinit(std.testing.allocator);
    defer for (batch.items) |entry| std.testing.allocator.free(entry.line);
    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    try std.testing.expectEqualStrings("cleanup", batch.items[0].line);
    try std.testing.expect(sessionHasEnded(&session));
    try std.testing.expect(session.producer.channel.socket.file == null);
}

test "wm slots wait for EOF callbacks and queued output before reuse" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var sessions = [_]WmWindow{.{
        .profile_name = try allocator.dupe(u8, "old"),
        .session_id = 7,
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
        .upload = .{ .profile = .direct_apc },
        .state = .exited,
        .stdout_poll_armed = true,
    }};
    defer allocator.free(sessions[0].profile_name);
    defer sessions[0].stdout_buffer.deinit(allocator);
    var queue = WmPeerLineQueue.init(allocator);
    defer queue.deinit();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try queue.enqueueCopy(&sessions[0], "last");
    try retireFinishedSessions(io, allocator, &sessions, &queue, &out.writer);
    try std.testing.expect(availableSessionSlot(&sessions, 1) == null);
    sessions[0].stdout_poll_armed = false;
    try retireFinishedSessions(io, allocator, &sessions, &queue, &out.writer);
    try std.testing.expect(availableSessionSlot(&sessions, 1) == null);
    var batch = try queue.take(allocator, 0);
    defer batch.deinit(allocator);
    for (batch.items) |entry| allocator.free(entry.line);
    batch.clearRetainingCapacity();
    try retireFinishedSessions(io, allocator, &sessions, &queue, &out.writer);
    try std.testing.expectEqual(@as(?usize, 0), availableSessionSlot(&sessions, 1));
    try std.testing.expectEqualStrings("\x1b_Ga=d,d=R,x=100000,y=199999,q=2;\x1b\\", out.written());
    var initialized: usize = 1;
    var z_order = [_]usize{0};
    installSession(allocator, &sessions, &initialized, 0, .{
        .profile_name = try allocator.dupe(u8, "new"),
        .session_id = 8,
        .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 40 }),
        .upload = .{ .profile = .direct_apc },
    }, &z_order);
    try std.testing.expectEqual(@as(usize, 1), initialized);
    try std.testing.expectEqual(@as(u64, 8), sessions[0].session_id);
    try std.testing.expect(!sessions[0].retired);
}

test "WM selects placeholder presentation without sending window geometry" {
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try writeInitialControl(&bytes.writer, .{
        .placeholder = .{ .image_id = 100000, .cols = 40, .rows = 12 },
        .rect_cells = .{ .row = 6, .col = 10, .rows = 12, .cols = 40 },
        .terminal = .{ .rows = 40, .cols = 120 },
        .z_base = 1000,
        .upload = .{ .profile = .file_whole, .path = "/tmp/wm-placeholder-test" },
    });
    const first_line = std.mem.indexOfScalar(u8, bytes.written(), '\n').?;
    var attach = try render_batch_protocol.parseAttachMessage(std.testing.allocator, bytes.written()[first_line + 1 ..]);
    defer render_batch_protocol.deinitAttachMessage(std.testing.allocator, &attach);
    try std.testing.expectEqual(@as(u32, 100000), attach.placeholder.?.image_id);
    for ([_][]const u8{ "rect_cells", "terminal_cells", "z_base", "id_ranges", "occlusion_rects" }) |key| try std.testing.expect(std.mem.indexOf(u8, bytes.written(), key) == null);
}

test "WM fits a placeholder grid and keeps image identity when moving" {
    const terminal = TerminalSize{ .rows = 40, .cols = 100, .pixel_width = 1000, .pixel_height = 800 };
    var session = WmWindow{
        .profile_name = "test",
        .placeholder_image_id = 100000,
        .window = WmWindowState.init("main", .{ .row = 2, .col = 3, .rows = 24, .cols = 42 }),
        .upload = .{ .profile = .direct_apc },
        .presentation_status = .{ .ready_to_show = true, .source_px = .{ .w = 800, .h = 400 } },
    };
    const grid = placeholderGridRect(&session, terminal);
    try std.testing.expectEqual(Rect{ .row = 10, .col = 4, .cols = 40, .rows = 10 }, grid);
    const target = placeholderTarget(&session, terminal);
    session.window.outer.row += 4;
    session.window.outer.col += 5;
    try std.testing.expectEqualDeep(target, placeholderTarget(&session, terminal));
    const moved = placeholderGridRect(&session, terminal);
    try std.testing.expectEqual(grid.row + 4, moved.row);
    try std.testing.expectEqual(grid.col + 5, moved.col);
    session.window.outer.cols += 10;
    try std.testing.expect(!std.meta.eql(target, placeholderTarget(&session, terminal)));
    try std.testing.expectEqual(@as(u32, 100000), placeholderTarget(&session, terminal).?.image_id);
}

test "WM translates placeholder mouse coordinates and excludes letterboxing" {
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try translatePlaceholderInput(&bytes.writer, "a\x1b[<0;11;8M\x1b[<0;11;8m\x1b[<35;9;8M", .{ .row = 8, .col = 11, .rows = 10, .cols = 20 }, .{ .rows = 24, .cols = 80 });
    try std.testing.expectEqualStrings("a\x1b[<0;1;1M\x1b[<0;1;1m", bytes.written());
}

test "WM converts pixel mouse reports to cells for itself and forwards grid-local pixels" {
    const terminal = TerminalSize{ .rows = 40, .cols = 100, .pixel_width = 1000, .pixel_height = 800, .mouse_units = .pixel };
    // Pixel 105,150 lies in cell 11,8 (10x20 pixel cells).
    const parsed = parseSgrMouseAt("\x1b[<0;105;150M", 0, terminal).?;
    try std.testing.expectEqual(@as(i32, 11), parsed.col);
    try std.testing.expectEqual(@as(i32, 8), parsed.row);
    try std.testing.expectEqual(@as(i32, 105), parsed.x);
    try std.testing.expectEqual(terminal_keys.MouseUnits.pixel, parsed.units);
    const cells = parseSgrMouseAt("\x1b[<0;105;150M", 0, .{ .rows = 40, .cols = 100 }).?;
    try std.testing.expectEqual(@as(i32, 105), cells.col);
    try std.testing.expectEqual(terminal_keys.MouseUnits.cell, cells.units);
    // kitty and Ghostty count pixels from 0: pixel 100,140 is the first of cell 11,8.
    var zero_based = terminal;
    zero_based.pixel_origin = 0;
    const zero = parseSgrMouseAt("\x1b[<0;100;140M", 0, zero_based).?;
    try std.testing.expectEqual(@as(i32, 11), zero.col);
    try std.testing.expectEqual(@as(i32, 8), zero.row);
    try std.testing.expectEqual(@as(i32, 10), parseSgrMouseAt("\x1b[<0;100;140M", 0, terminal).?.col);
    // A pixel width that is not a multiple of the columns still maps the last
    // pixel to the last column, and placeholder offsets scale exactly.
    const uneven = TerminalSize{ .rows = 40, .cols = 100, .pixel_width = 1005, .pixel_height = 815, .mouse_units = .pixel, .pixel_origin = 0 };
    try std.testing.expectEqual(@as(i32, 100), parseSgrMouseAt("\x1b[<0;1004;814M", 0, uneven).?.col);
    try std.testing.expectEqual(@as(i32, 40), parseSgrMouseAt("\x1b[<0;1004;814M", 0, uneven).?.row);
    try std.testing.expectEqual(@as(i32, 1005), uneven.columnPixelOffset(101));
    try std.testing.expectEqual(@as(i32, 502), uneven.columnPixelOffset(51));
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try translatePlaceholderInput(&bytes.writer, "\x1b[<0;105;150M\x1b[<35;95;150M", .{ .row = 8, .col = 11, .rows = 10, .cols = 20 }, terminal);
    try std.testing.expectEqualStrings("\x1b[<0;5;10M", bytes.written());
    var forwarded = "\x1b[<0;105;150M\x1b[<0;5;150M".*;
    try std.testing.expectEqualStrings("\x1b[<0;105;150M", filterForwardedInputBytes(&forwarded, .{ .row = 4, .col = 2, .rows = 16, .cols = 78 }, terminal));
    try std.testing.expectEqual(@as(?terminal_keys.MouseUnits, .pixel), mouseUnitsReply("\x1b[?31u\x1b[?1016;1$y"));
    try std.testing.expectEqual(@as(?terminal_keys.MouseUnits, .cell), mouseUnitsReply("\x1b[?1016;2$y"));
    try std.testing.expectEqual(@as(?terminal_keys.MouseUnits, null), mouseUnitsReply("\x1b[?1006;1$y"));
}

test "WM clipped placeholder text retains its source row and column indices" {
    var session = WmWindow{
        .profile_name = "test",
        .placeholder_image_id = 0x123456,
        .window = WmWindowState.init("main", .{ .row = -3, .col = -2, .rows = 8, .cols = 8 }),
        .upload = .{ .profile = .direct_apc },
    };
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try renderPlaceholderGrid(&bytes.writer, &session, .{ .rows = 20, .cols = 40 });
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), "38;2;18;52;86m") != null);
    // Grid origin is row 0, col -1. First visible cell is source row 1, col 2.
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), "\x1b[1;1H\u{10eeee}\u{30d}\u{30e}") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), "\x1b_G") == null);
}

test {
    _ = @import("wm/headless.zig");
}

// In-memory terminal boundary: interprets the CSI cursor/SGR/erase subset the
// desktop writes so tests assert final cells, including overwrites and cleanup.
const CoverTestScreen = struct {
    const PaintedCell = struct { glyph: u8 = ' ', background: ?cover.Color = null };
    cells: [40][100]PaintedCell = @splat(@splat(.{})),
    row: usize = 0,
    col: usize = 0,
    background: ?cover.Color = null,

    fn apply(self: *CoverTestScreen, bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] == '\x1b' and i + 1 < bytes.len and bytes[i + 1] == '[') {
                var end = i + 2;
                while (end < bytes.len and !(bytes[end] >= 0x40 and bytes[end] <= 0x7e)) : (end += 1) {}
                if (end == bytes.len) return error.PartialCsi;
                var fields = std.mem.splitScalar(u8, bytes[i + 2 .. end], ';');
                switch (bytes[end]) {
                    'H' => {
                        self.row = (try std.fmt.parseInt(usize, fields.next().?, 10)) - 1;
                        self.col = (try std.fmt.parseInt(usize, fields.next().?, 10)) - 1;
                    },
                    'm' => while (fields.next()) |field| {
                        const value = try std.fmt.parseInt(u16, field, 10);
                        if (value == 0 or value == 49) self.background = null;
                        if (value == 48) {
                            if (!std.mem.eql(u8, fields.next().?, "2")) return error.UnexpectedColor;
                            var color: cover.Color = undefined;
                            for (&color) |*channel| channel.* = try std.fmt.parseInt(u8, fields.next().?, 10);
                            self.background = color;
                        }
                    },
                    'K' => {
                        for (&self.cells[self.row]) |*cell| cell.* = .{ .background = self.background };
                    },
                    'h', 'l' => {},
                    else => return error.UnexpectedCsi,
                }
                i = end + 1;
            } else {
                if (self.row >= self.cells.len or self.col >= self.cells[0].len) return error.OutOfBounds;
                self.cells[self.row][self.col] = .{ .glyph = bytes[i], .background = self.background };
                self.col += 1;
                i += try std.unicode.utf8ByteSequenceLength(bytes[i]);
            }
        }
    }

    fn at(self: *const CoverTestScreen, row: i32, col: i32) PaintedCell {
        return self.cells[@intCast(row - 1)][@intCast(col - 1)];
    }
};

test "WM z bases retain window and producer layer order in both cover modes" {
    // #113: the WM adds the band offset, preserving slot stride and producer layers.
    // Generator spans every supported slot and layer boundaries of each slot.
    for ([_]cover.Mode{ .split, .band }) |mode| {
        for (0..1001) |slot| {
            const base = zBaseForSlot(slot, mode);
            try std.testing.expectEqual(@as(i32, @intCast(slot * 1000)) + @as(i32, if (mode == .band) -1_610_612_736 else 0), base);
            for ([_]i32{ 0, 1, 998, 999 }) |layer| {
                if (mode == .band) try std.testing.expect(base + layer < @divTrunc(std.math.minInt(i32), 2));
                if (slot < 1000) try std.testing.expect(base + layer < zBaseForSlot(slot + 1, mode));
            }
        }
        const order = [_]usize{ 2, 0, 1 };
        try std.testing.expectEqual(zBaseForSlot(1, mode), zBaseForSessionIndex(&order, 0, mode));
        try std.testing.expectEqual(zBaseForSlot(1000, mode), zBaseForSlot(1001, mode));
    }
}

test "WM positioned cell fitting agrees with producer placement across geometry boundaries" {
    // #113: bars must occupy only cells outside the producer's aspect fit.
    // Differential generator covers missing pixels, non-divisible pixel extents,
    // square/wide/tall source aspect ratios, tiny grids and off-screen origins.
    const fit = @import("presentation_fit.zig");
    const Sink = @import("render_batch_sink.zig").RenderBatchSink;
    var sink = Sink.init(std.testing.io, std.testing.allocator, "main");
    defer sink.deinit();
    for ([_]TerminalSize{ .{ .rows = 40, .cols = 100 }, .{ .rows = 40, .cols = 100, .pixel_width = 1003, .pixel_height = 797 } }) |terminal| {
        for ([_]i32{ 1, 2, 17, 38 }) |cols| {
            for ([_]i32{ 1, 2, 13, 25 }) |rows| {
                for ([_]render_batch_protocol.SourcePixels{ .{ .w = 1, .h = 1 }, .{ .w = 640, .h = 480 }, .{ .w = 1000, .h = 17 }, .{ .w = 17, .h = 1000 } }) |source| {
                    const session = WmWindow{
                        .profile_name = "fit",
                        .window = WmWindowState.init("main", .{ .row = -2, .col = -3, .rows = rows + 4, .cols = cols + 2 }),
                        .upload = .{ .profile = .direct_apc },
                        .presentation_status = .{ .source_px = source },
                    };
                    const content = session.focusedContent();
                    sink.rect_cells = content.toPresentationRectCells();
                    sink.terminal = .{ .cells = .{ .rows = terminal.rows, .cols = terminal.cols }, .pixels = if (terminal.pixelGridKnown()) .{ .w = terminal.pixel_width, .h = terminal.pixel_height } else null };
                    const tty = sink.presentationTty();
                    const relative = fit.containedCellRect(source.w, source.h, .{ .cols = tty.cols, .rows = tty.rows, .pixel_width = tty.pixel_width, .pixel_height = tty.pixel_height });
                    try std.testing.expectEqual(Rect{ .row = content.row + relative.row - 1, .col = content.col + relative.col - 1, .rows = relative.h, .cols = relative.w }, positionedImageRect(&session, terminal));
                }
            }
        }
    }
}

test "WM desktop paints chrome and bars while higher image cells erase covered text" {
    // #113: chrome and bars cover images, while text under a higher image is
    // blank at the default background. Exercise redraw/focus/move/resize/close
    // transitions in both modes and check final terminal cells after each step.
    const terminal = TerminalSize{ .rows = 30, .cols = 80, .pixel_width = 800, .pixel_height = 600 };
    for ([_]cover.Mode{ .split, .band }) |mode| {
        const policy = cover.Policy{ .mode = mode, .background = .{ 18, 52, 254 } };
        const painted = policy.paintedBackground().?;
        var sessions = [_]WmWindow{
            .{ .profile_name = "lower", .window = WmWindowState.init("main", .{ .row = 6, .col = 4, .rows = 10, .cols = 26 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator) }, .state = .running, .presentation_status = .{ .ready_to_show = true, .source_px = .{ .w = 240, .h = 120 } } },
            .{ .profile_name = "upper", .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 10, .cols = 20 }), .upload = .{ .profile = .direct_apc }, .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator) }, .state = .running, .presentation_status = .{ .ready_to_show = true, .source_px = .{ .w = 180, .h = 40 } } },
        };
        var order = [_]usize{ 0, 1 };
        var log = try ProtocolEventLog.init(std.testing.allocator, 1);
        defer log.deinit();
        var state = WmDesktopRedrawState{ .cover_policy = policy };
        var screen = CoverTestScreen{};
        for (0..6) |step| {
            switch (step) {
                0 => {},
                1 => sessions[1].window.outer.col += 30,
                2 => sessions[1].window.outer.col -= 30,
                3 => bringWindowToFront(&order, 0),
                4 => {
                    bringWindowToFront(&order, 1);
                    sessions[1].presentation_status.source_px = .{ .w = 180, .h = 120 };
                },
                5 => sessions[1].state = .exited,
                else => unreachable,
            }
            var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer bytes.deinit();
            try renderDesktopMany(&bytes.writer, terminal, &sessions, &order, 0, &log, &state);
            try screen.apply(bytes.written());
            try std.testing.expectEqual(@as(?cover.Color, painted), screen.at(30, 80).background);
            if (step == 0 or step == 2) {
                try std.testing.expectEqual(@as(?cover.Color, painted), screen.at(1, 1).background);
                if (mode == .band) {
                    try std.testing.expectEqual(@as(u8, ' '), screen.at(7, 5).glyph);
                    try std.testing.expectEqual(@as(?cover.Color, null), screen.at(7, 5).background);
                    try std.testing.expectEqual(@as(?cover.Color, painted), screen.at(4, 5).background);
                    try std.testing.expectEqual(@as(?cover.Color, painted), screen.at(8, 5).background);
                }
            } else if (step == 1 or step == 3 or step == 5) {
                try std.testing.expectEqual(@as(?cover.Color, painted), screen.at(7, 5).background);
                try std.testing.expect(screen.at(7, 5).glyph != ' ');
                if (mode == .band and (step == 1 or step == 5)) try std.testing.expectEqual(@as(?cover.Color, null), screen.at(4, 5).background);
            } else if (step == 4 and mode == .band) {
                try std.testing.expectEqual(@as(?cover.Color, null), screen.at(4, 5).background);
                try std.testing.expectEqual(@as(u8, ' '), screen.at(7, 5).glyph);
            }
        }
    }
}

test "WM chrome backgrounds cover every emitted cell" {
    // #113: foreground/focus style may not leave any chrome cell with default background.
    // Generator covers both focus styles, all blue boundaries and edge clipping.
    for ([_]bool{ false, true }) |focused| {
        for ([_]u8{ 0, 254, 255 }) |blue| {
            const background = cover.nudge(.{ 17, 91, blue });
            var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer bytes.deinit();
            try renderChrome(&bytes.writer, .{ .outer = .{ .row = -1, .col = -2, .rows = 10, .cols = 20 }, .title = "test", .focused = focused, .background = background, .terminal = .{ .rows = 30, .cols = 80 } });
            var screen = CoverTestScreen{};
            try screen.apply(bytes.written());
            for (screen.cells) |row| for (row) |cell| {
                if (cell.glyph != ' ') try std.testing.expectEqual(@as(?cover.Color, background), cell.background);
            };
            try std.testing.expectEqual(@as(?cover.Color, background), screen.at(1, 1).background);
        }
    }
}

test "WM band attach and viewport omit occlusions and fallback keeps splitting" {
    // #113: actual producer control messages carry the mode's z base; band
    // viewports omit occlusion rectangles even when another window overlaps.
    for ([_]cover.Mode{ .split, .band }) |mode| {
        const pipe = try system_io.posix.pipe();
        var input = system_io.fs.File{ .io = std.testing.io, .handle = pipe[0] };
        defer input.close();
        var channel = ClientChannel{ .stdio = .{ .control = .{ .io = std.testing.io, .handle = pipe[1] }, .allocator = std.testing.allocator } };
        var log = try ProtocolEventLog.init(std.testing.allocator, 4);
        defer log.deinit();
        var logger = Logger.init(std.testing.allocator);
        defer logger.deinit();
        var bottom = try attachProducerSession(std.testing.allocator, input, .{ .rows = 30, .cols = 80 }, "bottom", 0, &channel, .positioned, mode, .direct_apc, &log);
        defer bottom.producer.channel.deinit();
        defer std.testing.allocator.free(bottom.profile_name);
        defer deinitUploadPolicy(std.testing.io, std.testing.allocator, &bottom.upload);
        try bottom.producer.channel.flushControl();
        var buf: [4096]u8 = undefined;
        const attached = buf[0..try input.read(&buf)];
        const first_line = std.mem.indexOfScalar(u8, attached, '\n').?;
        var attach = try render_batch_protocol.parseAttachMessage(std.testing.allocator, attached[first_line + 1 ..]);
        defer render_batch_protocol.deinitAttachMessage(std.testing.allocator, &attach);
        try std.testing.expectEqual(zBaseForSlot(0, mode), attach.z_base);
        bottom.producer.child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator);
        bottom.presentation_status = .{ .ready_to_show = true };
        var sessions = [_]WmWindow{ bottom, .{
            .profile_name = "top",
            .window = WmWindowState.init("main", .{ .row = 4, .col = 5, .rows = 10, .cols = 20 }),
            .upload = .{ .profile = .direct_apc },
            .state = .running,
            .presentation_status = .{ .ready_to_show = true },
            .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator) },
        } };
        // The live channel stays in this array until its buffered writes finish.
        bottom.producer.channel = .{ .stdio = .{} };
        defer sessions[0].producer.channel.deinit();
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
            try sendViewportZOrderForSessions(&sessions, &order, .{ .rows = 30, .cols = 80 }, .fit, &log, &logger);
            try sessions[0].producer.channel.flushControl();
            const bytes = buf[0..try input.read(&buf)];
            var control = try render_batch_protocol.parseControlMessage(std.testing.allocator, bytes);
            defer render_batch_protocol.deinitControlMessage(std.testing.allocator, &control);
            const viewport = control.viewport;
            try std.testing.expectEqual(zBaseForSessionIndex(&order, 0, mode), viewport.z_base);
            const expected_count: usize = if (mode == .split and order[0] == 0) 1 else 0;
            try std.testing.expectEqual(expected_count, viewport.occlusion_rects.len);
            if (mode == .band) try std.testing.expect(std.mem.indexOf(u8, bytes, "occlusion_rects") == null);
        }
    }
}

// #117: both content kinds share covering, focus and order. Generate both
// cover policies, then check overlap, dirty updates, raising, movement and
// closing after each operation against the terminal byte interpreter.
test "session cells share desktop order and repaint after covering changes" {
    if (!cleat_enabled) return error.SkipZigTest;
    const model = @import("wm/session_mirror.zig");
    const a = std.testing.allocator;
    for ([_]cover.Mode{ .split, .band }) |mode| {
        var content = session_content.Content{ .allocator = a, .session = null, .mirror = model.Mirror.init(a), .requested = .{ .rows = 8, .cols = 18 }, .images = @import("wm/session_images.zig").State.init(a) };
        defer content.mirror.deinit();
        try content.mirror.apply(.{ .size = content.requested });
        const cells: [18]model.Cell = @splat(.{ .text = "s" });
        for (0..8) |row| try content.mirror.apply(.{ .row_replace = .{ .row = row, .cells = &cells } });
        var windows = [_]WmWindow{
            .{ .profile_name = "session", .content = .{ .session = &content }, .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 12, .cols = 20 }), .upload = .{ .profile = .file_whole }, .state = .running, .presentation_status = .{ .ready_to_show = true } },
            .{ .profile_name = "producer", .window = WmWindowState.init("main", .{ .row = 2, .col = 3, .rows = 9, .cols = 15 }), .upload = .{ .profile = .file_whole }, .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, a) }, .state = .running, .presentation_status = .{ .ready_to_show = true } },
        };
        var order = [_]usize{ 0, 1 };
        var log = try ProtocolEventLog.init(a, 1);
        defer log.deinit();
        var state = WmDesktopRedrawState{ .cover_policy = .{ .mode = mode, .background = .{ 18, 52, 86 } } };
        var screen = CoverTestScreen{};
        for (0..8) |step| {
            var bytes = std.Io.Writer.Allocating.init(a);
            defer bytes.deinit();
            switch (step) {
                0 => {},
                1 => bringWindowToFront(&order, 0),
                2 => {
                    const changed: [18]model.Cell = @splat(.{ .text = "t" });
                    content.mirror.clearDirty();
                    try content.mirror.apply(.{ .row_replace = .{ .row = 1, .cells = &changed } });
                    try paintSessionContent(&bytes.writer, .{ .rows = 30, .cols = 80 }, &windows, &order, 0, 0, &log, &state, false);
                },
                3 => bringWindowToFront(&order, 1),
                4 => {
                    const changed: [18]model.Cell = @splat(.{ .text = "u" });
                    content.mirror.clearDirty();
                    try content.mirror.apply(.{ .row_replace = .{ .row = 1, .cells = &changed } });
                    try paintSessionContent(&bytes.writer, .{ .rows = 30, .cols = 80 }, &windows, &order, 0, 0, &log, &state, false);
                },
                5 => windows[1].window.outer.col += 24,
                6 => windows[0].window.outer.col += 10,
                7 => windows[0].state = .exited,
                else => unreachable,
            }
            if (step != 2 and step != 4) try renderDesktopMany(&bytes.writer, .{ .rows = 30, .cols = 80 }, &windows, &order, 0, &log, &state);
            try screen.apply(bytes.written());
            switch (step) {
                0, 3, 4 => try std.testing.expectEqual(@as(u8, ' '), screen.at(5, 4).glyph),
                1 => try std.testing.expectEqual(@as(u8, 's'), screen.at(5, 4).glyph),
                2 => try std.testing.expectEqual(@as(u8, 't'), screen.at(5, 4).glyph),
                5 => try std.testing.expectEqual(@as(u8, 'u'), screen.at(5, 4).glyph),
                6 => {
                    try std.testing.expectEqual(@as(u8, ' '), screen.at(4, 2).glyph);
                    try std.testing.expectEqual(@as(u8, 's'), screen.at(4, 12).glyph);
                },
                7 => try std.testing.expectEqual(@as(u8, ' '), screen.at(4, 12).glyph),
                else => unreachable,
            }
        }
    }
}

// #117: version refusal remains visible even when the producer launch prompt
// becomes the latest event. Generate absent/present errors over the same prompt.
test "session version refusal takes precedence over launch prompt" {
    const a = std.testing.allocator;
    var log = try ProtocolEventLog.init(a, 1);
    defer log.deinit();
    try log.record(.launch_prompt, "launch: producer");
    for ([_]?[]const u8{ null, "cleat mismatch: library 10/11, installed 10/999" }) |message| {
        var state = WmDesktopRedrawState{ .session_error = message };
        var bytes = std.Io.Writer.Allocating.init(a);
        defer bytes.deinit();
        try renderDesktopMany(&bytes.writer, .{ .rows = 30, .cols = 80 }, &.{}, &.{}, 0, &log, &state);
        var screen = CoverTestScreen{};
        try screen.apply(bytes.written());
        try std.testing.expectEqual(@as(u8, if (message != null) 'c' else ' '), screen.at(30, 1).glyph);
    }
}

// #119: prompt editing accepts spaces, both sigils, and command punctuation.
// Exhaustively generate printable ASCII and check the capacity boundary; key
// releases and shortcut modifiers must not append text.
test "launch prompt accepts printable command bytes up to capacity" {
    const Key = @import("native_key.zig").Key;
    var prompt = std.ArrayList(u8).empty;
    defer prompt.deinit(std.testing.allocator);
    for (32..127) |cp| {
        try std.testing.expectEqual(LaunchPromptAction.changed, try applyLaunchPromptKey(Key.character(@intCast(cp)), &prompt, std.testing.allocator));
        try std.testing.expectEqual(@as(u8, @intCast(cp)), prompt.items[prompt.items.len - 1]);
    }
    try std.testing.expectEqual(LaunchPromptAction.changed, try applyLaunchPromptKey(Key.character('!'), &prompt, std.testing.allocator));
    try std.testing.expectEqual(max_launch_prompt_len, prompt.items.len);
    try std.testing.expectEqual(LaunchPromptAction.none, try applyLaunchPromptKey(Key.character('@'), &prompt, std.testing.allocator));
    try std.testing.expectEqual(LaunchPromptAction.changed, try applyLaunchPromptKey(try Key.logical("Backspace"), &prompt, std.testing.allocator));
    var key = Key.character('@');
    key.action = .up;
    try std.testing.expectEqual(LaunchPromptAction.none, try applyLaunchPromptKey(key, &prompt, std.testing.allocator));
    key.action = .tap;
    key.modifiers.control = true;
    try std.testing.expectEqual(LaunchPromptAction.none, try applyLaunchPromptKey(key, &prompt, std.testing.allocator));
    try std.testing.expectEqual(LaunchPromptAction.none, try applyLaunchPromptKey(Key.character(31), &prompt, std.testing.allocator));
    try std.testing.expectEqual(LaunchPromptAction.none, try applyLaunchPromptKey(Key.character(127), &prompt, std.testing.allocator));
    try std.testing.expectEqual(LaunchPromptAction.submit, try applyLaunchPromptKey(try Key.logical("Enter"), &prompt, std.testing.allocator));
    try std.testing.expectEqual(LaunchPromptAction.cancel, try applyLaunchPromptKey(try Key.logical("Escape"), &prompt, std.testing.allocator));
}

// #119: an asynchronous opening stays hidden until daemon confirmation. A close
// before that confirmation is a launch failure; later closes are lifecycle
// events. Generate all confirmation/closed combinations and settled states.
test "session opening distinguishes async refusal from established exit" {
    if (!cleat_enabled) return error.SkipZigTest;
    if (cleat_enabled) {
        for ([_]bool{ false, true }) |established| {
            for ([_]bool{ false, true }) |closed| {
                var content = session_content.Content{ .allocator = std.testing.allocator, .session = null, .mirror = @import("wm/session_mirror.zig").Mirror.init(std.testing.allocator), .requested = .{ .cols = 80, .rows = 24 }, .established = established, .closed = closed, .images = @import("wm/session_images.zig").State.init(std.testing.allocator) };
                defer content.mirror.deinit();
                var window = WmWindow{ .content = .{ .session = &content }, .profile_name = "id", .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 24, .cols = 80 }), .upload = .{ .profile = .file_whole }, .state = .launching };
                try std.testing.expect(!sessionIsVisible(&window));
                const expected: SessionOpening = if (established) .opened else if (closed) .failed else .pending;
                try std.testing.expectEqual(expected, sessionOpening(&window));
                for ([_]ProducerSessionState{ .running, .draining, .exited }) |state| {
                    window.state = state;
                    try std.testing.expectEqual(SessionOpening.settled, sessionOpening(&window));
                }
            }
        }
    }
}

// A connecting window stays hidden but retains its requested place in the
// shared order. Generate every order of a running, connecting and exited slot;
// confirming the connection must not change their relative order.
test "z order retains connecting slots until confirmation" {
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (orders) |order| {
        var windows: [3]WmWindow = undefined;
        for (&windows, [_]ProducerSessionState{ .running, .launching, .exited }) |*window, state| {
            window.* = .{ .profile_name = "window", .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 24, .cols = 80 }), .upload = .{ .profile = .file_whole }, .state = state, .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator) } };
        }
        var z_order = order;
        _ = compactVisibleZOrder(&windows, &z_order);
        var expected: [3]usize = undefined;
        expected[0] = 2;
        var next: usize = 1;
        for (order) |index| if (index != 2) {
            expected[next] = index;
            next += 1;
        };
        try std.testing.expectEqualDeep(expected, z_order);
        try std.testing.expect(!sessionIsVisible(&windows[1]));
        windows[1].state = .running;
        try std.testing.expect(!compactVisibleZOrder(&windows, &z_order));
        try std.testing.expectEqualDeep(expected, z_order);
    }
}

test {
    _ = @import("wm/session_images.zig");
}

// #15: an initial-control write failure after spawn must kill AND reap the
// owned child. A read-only descriptor injects failure at the transport boundary.
test "wm initial control failure kills and reaps spawned producer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = system_io.fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "producer", .data = "#!/bin/sh\nexec sleep 30\n" });
    const executable = try tmp.dir.realpathAlloc(allocator, "producer");
    defer allocator.free(executable);
    const executable_z = try allocator.dupeZ(u8, executable);
    defer allocator.free(executable_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(executable_z, 0o700));
    var events = try ProtocolEventLog.init(allocator, 4);
    defer events.deinit();
    const tty_stub = try system_io.fs.cwd(io).openFile("/dev/null", .{});
    defer tty_stub.close();
    var producer = try Producer.spawn(io, allocator, executable, "failure", &.{});
    const pid = producer.child.?.id;
    var cleanup_verified = false;
    // Emergency cleanup only if a mutant leaves this child alive or a zombie.
    defer if (!cleanup_verified) {
        std.posix.kill(pid, .KILL) catch {};
        _ = system_io.posix.waitpid(pid, 0) catch {};
    };
    producer.channel.closeControl();
    producer.channel.stdio.control = try system_io.fs.cwd(io).openFile("/dev/null", .{});
    producer.channel.stdio.control_open = true;
    try std.testing.expectError(error.WriteFailed, finishProducerLaunch(allocator, producer, tty_stub, .{ .rows = 24, .cols = 80 }, .{ .profile_name = "failure" }, 0, .positioned, .split, .direct_apc, &events));
    // A live child returns pid=0; a zombie returns its pid. Only ECHILD proves
    // the failed launch has already waited for and removed its child.
    try std.testing.expectError(error.NoChild, system_io.posix.waitpid(pid, std.posix.W.NOHANG));
    cleanup_verified = true;
}

fn writeStatusFile(file: system_io.fs.File, report: program_status.Report) !void {
    var writer = file.writerStreaming(&.{});
    try program_status.write(&writer.interface, report);
    try writer.interface.flush();
}

fn reportProducerStatuses(writer: *std.Io.Writer, sessions: []const WmWindow, cache: *[default_wm_session_capacity]StatusSnapshot) !void {
    for (sessions, 0..) |*session, index| {
        if (session.content != .producer) continue;
        var id: [32]u8 = undefined;
        const ended = sessionHasEnded(session);
        const failed = ended and session.producer.child != null and childTermExitCode(session.wait_state.term) != 0;
        const state: program_status.State = if (failed) .@"error" else if (ended) .clear else if (sessionIsDrawable(session)) .idle else .working;
        const previous = &cache[index % cache.len];
        if (previous.id == session.session_id and previous.state == state) continue;
        program_status.write(writer, .{
            .id = try std.fmt.bufPrint(&id, "window-{d}", .{session.session_id}),
            .title = session.profile_name,
            .state = state,
            .msg = if (failed) childTermSummary(session.wait_state.term) else null,
        }) catch continue;
        previous.* = .{ .id = session.session_id, .state = state };
    }
}

// Producer status follows readiness and exit; a clean externally hosted close clears its child.
// Session windows are excluded because their host owns program status.
test "WM producer status bytes follow window lifecycle" {
    var session = WmWindow{
        .profile_name = "probe",
        .session_id = 42,
        .window = WmWindowState.init("main", .{ .row = 2, .col = 2, .rows = 10, .cols = 30 }),
        .upload = .{ .profile = .file_whole },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // Generate readiness and termination transitions using a borrowed terminal descriptor.
    for ([_]program_status.State{ .working, .idle, .clear, .@"error" }) |expected| {
        out.clearRetainingCapacity();
        session.producer.channel.stdio.presentation = system_io.fs.File.stdout(std.testing.io);
        session.state = .running;
        session.presentation_status.ready_to_show = expected == .idle;
        session.producer.child = null;
        if (expected == .clear) session.producer.channel.stdio.presentation = null;
        if (expected == .@"error") {
            session.producer.child = system_io.process.Child.init(std.testing.io, &.{"unused"}, std.testing.allocator);
            session.wait_state.term = .{ .Exited = 7 };
            session.wait_state.done.store(true, .seq_cst);
        }
        var cache: [default_wm_session_capacity]StatusSnapshot = @splat(.{});
        try reportProducerStatuses(&out.writer, &.{session}, &cache);
        const first_len = out.written().len;
        try reportProducerStatuses(&out.writer, &.{session}, &cache);
        try std.testing.expectEqual(first_len, out.written().len);
        var prefix: [128]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, out.written(), try std.fmt.bufPrint(&prefix, "\x1b]7501;state={s}:app=katzensteg:id=window-42:title=cHJvYmU=", .{@tagName(expected)})));
        if (expected == .@"error") try std.testing.expect(std.mem.indexOf(u8, out.written(), ":msg=") != null);
    }
}

// The outer WM record is idle while running and root clear removes the complete tree on quit.
test "WM root status bytes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try program_status.write(&out.writer, .{ .state = .idle, .title = "katzensteg" });
    try program_status.write(&out.writer, .{ .state = .clear });
    try std.testing.expectEqualStrings("\x1b]7501;state=idle:app=katzensteg:title=a2F0emVuc3RlZw==\x1b\\" ++
        "\x1b]7501;state=clear:app=katzensteg\x1b\\", out.written());
}

fn expectAudioSent(session: *WmWindow, read_end: system_io.fs.File, expected: []const u8) !void {
    try session.producer.channel.flushControl();
    var buf: [256]u8 = undefined;
    const n = read_end.read(&buf) catch |err| switch (err) {
        error.WouldBlock => 0,
        else => return err,
    };
    try std.testing.expectEqualStrings(expected, buf[0..n]);
}

test "WM audio policy sends each producer its effective gain" {
    const io = std.testing.io;
    var sessions: [2]WmWindow = undefined;
    var reads: [2]system_io.fs.File = undefined;
    for (&sessions, &reads, [_][]const u8{ "{\"type\":\"audio\",\"open\":true,\"volume\":0.5,\"muted\":false}", "{\"type\":\"audio\",\"open\":true,\"volume\":1}" }) |*session, *read_end, report| {
        const pipe = try system_io.posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        read_end.* = .{ .io = io, .handle = pipe[0] };
        session.* = .{
            .profile_name = "game",
            .window = WmWindowState.init("main", .{ .row = 1, .col = 1, .rows = 10, .cols = 30 }),
            .upload = .{ .profile = .direct_apc },
            .producer = .{ .channel = .{ .stdio = .{ .control = .{ .io = io, .handle = pipe[1] }, .allocator = std.testing.allocator } } },
        };
        var discard = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer discard.deinit();
        var tty_lock = system_io.Mutex{};
        try applyPeerLineLocked(std.testing.allocator, &discard.writer, &tty_lock, session, null, report);
    }
    defer for (&sessions, &reads) |*session, read_end| {
        session.producer.channel.deinit();
        read_end.close();
    };
    var log = try ProtocolEventLog.init(std.testing.allocator, 4);
    defer log.deinit();
    var state = WmDesktopRedrawState{};

    // Solo by default: only the focused window is audible.
    syncAudioGains(&sessions, 0, state.audio_solo);
    try expectAudioSent(&sessions[0], reads[0], "{\"type\":\"audio\",\"gain\":0.5}\n");
    try expectAudioSent(&sessions[1], reads[1], "{\"type\":\"audio\",\"gain\":0}\n");
    // Focus moves the solo.
    syncAudioGains(&sessions, 1, state.audio_solo);
    try expectAudioSent(&sessions[0], reads[0], "{\"type\":\"audio\",\"gain\":0}\n");
    try expectAudioSent(&sessions[1], reads[1], "{\"type\":\"audio\",\"gain\":1}\n");
    // Solo off: every window plays at its own volume; unchanged gains are not resent.
    try std.testing.expect(try applyAudioCommand(&sessions, 1, &state, .solo, &log));
    syncAudioGains(&sessions, 1, state.audio_solo);
    try expectAudioSent(&sessions[0], reads[0], "{\"type\":\"audio\",\"gain\":0.5}\n");
    try expectAudioSent(&sessions[1], reads[1], "");
    // Mute and volume act on the focused window only.
    try std.testing.expect(try applyAudioCommand(&sessions, 1, &state, .mute, &log));
    try std.testing.expectEqualStrings("Vol 100% muted", log.last().?.detail);
    syncAudioGains(&sessions, 1, state.audio_solo);
    try expectAudioSent(&sessions[1], reads[1], "{\"type\":\"audio\",\"gain\":0}\n");
    try std.testing.expect(try applyAudioCommand(&sessions, 1, &state, .mute, &log));
    try std.testing.expect(try applyAudioCommand(&sessions, 1, &state, .volume_down, &log));
    try std.testing.expectEqualStrings("Vol 90%", log.last().?.detail);
    syncAudioGains(&sessions, 1, state.audio_solo);
    try expectAudioSent(&sessions[0], reads[0], "");
    try expectAudioSent(&sessions[1], reads[1], "{\"type\":\"audio\",\"gain\":0.9}\n");
    // A window without audio open ignores the keys and gets no gain.
    sessions[1].audio.open = false;
    try std.testing.expect(!try applyAudioCommand(&sessions, 1, &state, .volume_up, &log));
}

test "WM chrome shows the speaker glyph only for windows with audio open" {
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    const outer = Rect{ .row = 1, .col = 1, .rows = 8, .cols = 30 };
    try renderChrome(&bytes.writer, .{ .outer = outer, .title = "game", .audio = .soloed_out });
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), "◌│") != null);
    bytes.clearRetainingCapacity();
    try renderChrome(&bytes.writer, .{ .outer = outer, .title = "game" });
    try std.testing.expect(std.mem.indexOf(u8, bytes.written(), "◌") == null);

    var sessions = [_]WmWindow{.{ .profile_name = "game", .window = WmWindowState.init("main", outer), .upload = .{ .profile = .direct_apc }, .state = .running, .presentation_status = .{ .ready_to_show = true }, .audio = .{ .open = true }, .producer = .{ .child = system_io.process.Child.init(std.testing.io, &.{"true"}, std.testing.allocator) } }};
    var z_order = [_]usize{0};
    var focused: usize = 0;
    var mouse = WmMouseInputState{};
    var click = "\x1b[<0;29;2M".*;
    const read = readInputForSessionsBytes(&click, &mouse, &sessions, &z_order, &focused, .{ .rows = 24, .cols = 80 });
    try std.testing.expectEqual(InputAction{ .audio = .mute }, read.action);
}
