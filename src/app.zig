const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const assert = std.debug.assert;
const testing = std.testing;

const cfg = @import("config.zig");
const constants = @import("constants.zig");
const core = @import("core.zig");
const datastruct = @import("datastruct.zig");
const SinglyLinkedList = datastruct.SinglyLinkedList;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const slotmap = datastruct.slotmap;
const SlotMap = slotmap.SlotMap;
const Key = slotmap.Key;
const Display = @import("display.zig");
const embedded = @import("embedded.zig");
const font = @import("font.zig");
const global = @import("global.zig");
const io = @import("io.zig");
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const renderer = @import("renderer.zig");
const view = @import("view.zig");
const win = @import("window.zig");

const prof = global.profiler.scoped(.app);
const log = std.log.scoped(.app);

var app: *App = undefined;

const App = struct {
    arena: ArenaAllocator,
    pool: PoolAllocator(&.{WindowState}),
    display: Display,
    window_states: DoublyLinkedList(WindowState),
    collection: u64,
    frame: u64,
    frame_arena: ArenaAllocator,
    cmds: SinglyLinkedList(CommandNode),
    quit: bool,
};

pub fn init() !void {
    {
        var arena: ArenaAllocator = .init(global.gpa);
        errdefer arena.deinit();

        app = try arena.allocator().create(App);
        app.* = .{
            .quit = false,
            .frame_arena = .init(global.gpa),
            .collection = 0,
            .frame = 0,
            .arena = arena,
            .pool = undefined,
            .window_states = .empty,
            .display = undefined,
            .cmds = .empty,
        };
    }
    errdefer app.arena.deinit();
    errdefer app.frame_arena.deinit();

    app.pool = .init(app.arena.allocator());

    const inter = try font.fromBytes(embedded.geist_mono, 0);
    app.collection = try font.addCollection(&.{inter});

    try app.display.init(__display);
    errdefer app.display.deinit();

    win.setEventCallback(.window_resized, __windowResize);
}

pub fn deinit() void {
    app.frame_arena.deinit();
    app.display.deinit();
    app.arena.deinit();
    app = undefined;
}

pub fn run() !void {
    _ = try cfg.insert(cfg.root(), "workspace");

    try core.pushCmd(.{ .start_profiler = constants.profiler_addr });

    try io.run(.until_done);
}

pub fn __display() void {
    prof.markFrame();

    display() catch |err| log.err("frame err={}", .{err});

    prof.tick();
}

pub fn display() !void {
    if (app.quit) io.stop();

    {
        prof.enter(@src(), "Poll windows events", .{});
        defer prof.leave();

        win.poll();

        while (win.popEvent()) |evt| {
            const window_state: *WindowState = @ptrCast(@alignCast(evt.win.userdata()));
            view.select(&window_state.view);

            switch (evt.data) {
                .window_update => |update| {
                    if (update.type == .window_close) {
                        try pushCmd(.{ .close_window = window_state.cfg_id });
                    }
                },
                .mouse_button => |data| {
                    try view.pushEvt(.{ .mouse_button = data });
                },
                .mouse_scroll => |data| {
                    try view.pushEvt(.{ .mouse_scroll = .{ data.x, data.y } });
                },
                else => {},
            }
        }
    }

    {
        prof.enter(@src(), "Process commands", .{});
        defer prof.leave();

        var iter = app.cmds.iterator();
        while (iter.next()) |node| {
            const cmd = node.command;

            switch (cmd) {
                .open_window => {
                    const cfg_workspace = cfg.find("workspace") orelse unreachable;

                    _ = try cfg.insert(cfg_workspace, "window");
                },
                .close_window => |cfg_id| {
                    var win_iter = app.window_states.iterator();

                    while (win_iter.next()) |window_state| {
                        if (window_state.cfg_id == cfg_id) {
                            const cfg_window = cfg.get(cfg_id) orelse unreachable;
                            cfg.remove(cfg_window);
                            break;
                        }
                    }
                },
            }
        }
    }

    try render();
}

fn __windowResize(event: win.Event) void {
    const window = event.win;
    const state: *WindowState = @ptrCast(@alignCast(window.userdata()));

    state.resize = true;
    defer state.resize = false;

    render() catch |err| {
        log.err("Frame render err={}", .{err});
    };
}

pub fn windowStateFromCfg(cfg_id: u64) !*WindowState {
    var iter = app.window_states.iterator();

    while (iter.next()) |state| {
        if (state.cfg_id == cfg_id) return state;
    }

    const pool = app.pool.allocator();

    const state = try pool.create(WindowState);
    try state.init(.{
        .name = "Odyssey",
        .x = 0,
        .y = 0,
        .width = 800,
        .height = 600,
        .flags = win.WindowCenter | win.WindowFocus,
    }, cfg_id);

    app.window_states.append(state);

    return state;
}

pub fn render() !void {
    const pool = app.pool.allocator();
    const arena = app.frame_arena.allocator();

    try core.processEvents();

    const cfg_workspace = cfg.find("workspace") orelse unreachable;
    const cfg_windows = try cfg.list(cfg_workspace, "window", arena);

    var cfg_iter = cfg_windows.iterator();

    while (cfg_iter.next()) |property_node| {
        const cfg_window = property_node.property;
        const window_state = windowStateFromCfg(cfg_window.id) catch continue;

        try renderWindow(window_state);

        window_state.last_frame = app.frame;
    }

    var win_iter = app.window_states.iterator();

    while (win_iter.next()) |window_state| {
        if (window_state.last_frame != app.frame) {
            app.window_states.remove(window_state);
            window_state.deinit();
            pool.destroy(window_state);
        }
    }

    if (app.window_states.is_empty()) app.quit = true;

    _ = app.frame_arena.reset(.retain_capacity);
    app.cmds = .empty;
    app.frame += 1;
}

pub fn farena() Allocator {
    return app.frame_arena.allocator();
}

const margin = 12.0;

pub fn renderWindow(window_state: *WindowState) !void {
    view.select(&window_state.view);

    const colors: []const struct { []const []const u8, [4]f32 } = &.{
        .{ &.{"background"}, .{ 0.0118, 0.00784, 0.00784, 1.0 } },
        .{ &.{ "button", "background" }, .{ 1.0, 0.647, 0.0, 1.0 } },
        .{ &.{ "button", "border" }, .{ 1.0, 0.0, 0.0, 1.0 } },
        .{ &.{ "button", "text" }, .{ 1.0, 0.0, 0.0, 1.0 } },
        .{ &.{ "button", "hover" }, .{ 0.0, 0.0, 1.0, 1.0 } },
    };

    var theme: view.Theme = .empty;

    for (colors) |color| {
        const f_arena = farena();

        const node = try f_arena.create(view.Color);

        const dupe = try f_arena.dupe([]const u8, color.@"0");

        for (0..color.@"0".len) |idx| {
            dupe[idx] = try f_arena.dupe(u8, color.@"0"[idx]);
        }

        node.* = .{
            .labels = dupe,
            .value = color.@"1",
        };

        theme.colors.append(node);
    }

    {
        view.begin(window_state.win, &theme, window_state.resize, app.collection);
        defer view.end();

        view.attr(.size, .grow);
        view.attr(.axis, .y);
        view.attr(.background, view.color("background"));
        view.attr(.text_color, .{ 1.0, 1.0, 1.0, 1.0 });

        view.pushAttr(.parent, view.box(.{ .background = true }));
        defer view.popAttr(.parent);

        {
            view.attr(.width, .grow);

            view.pushAttr(.parent, view.box(.{}));
            defer view.popAttr(.parent);

            view.spacer(.{ .fixed = margin }, 0.0);

            view.attr(.axis, .y);

            view.pushAttr(.parent, view.box(.{}));
            defer view.popAttr(.parent);

            view.spacer(.{ .fixed = margin }, 0.0);

            view.attr(.width, .{ .text = 24.0 });
            view.attr(.height, .{ .fixed = 32.0 });
            view.attr(.font_size, 16.0);
            view.attr(.rounded, 8.0);
            view.attr(.thickness, 2.0);
            view.attr(.text_align, .center);

            const label = if (global.profiler.recording()) "Stop profiling" else "Start profiling";
            if (view.buttonf("{s}@@@profiler", .{label}).clicked) {
                if (global.profiler.recording()) {
                    global.profiler.endSession();
                } else {
                    global.profiler.startSession("Odyssey", constants.profiler_addr);
                }
            }

            view.spacer(.{ .fixed = margin }, 0.0);
        }

        {
            view.attr(.size, .grow);
            view.attr(.shrink, 1.0);

            view.pushAttr(.parent, view.box(.{}));
            defer view.popAttr(.parent);

            view.spacer(.{ .fixed = margin }, 0.0);

            view.attr(.axis, .y);

            view.pushAttr(.parent, view.box(.{}));
            defer view.popAttr(.parent);

            view.pushAttr(.font_size, 16.0);
            defer view.popAttr(.font_size);

            view.pushAttr(.text_color, .{ 1.0, 1.0, 1.0, 1.0 });
            defer view.popAttr(.text_color);

            view.attr(.width, .{ .text = 0.0 });
            view.attr(.height, .{ .fixed = 24.0 });
            _ = view.boxf("Sessions@@@sessions", .{}, .{ .text = true });

            var count: usize = 0;

            const profiler = core.root().childFromKind(.profiler) orelse unreachable;
            var iter = profiler.childrens.iterator();
            while (iter.next()) |entity| {
                const session = core.session(entity.id.?) orelse continue;

                view.attr(.width, .{ .text = 0.0 });
                view.attr(.height, .{ .fixed = 24.0 });
                _ = view.boxf("{s} ({s})@@@session{x}", .{
                    session.name(),
                    @tagName(session.status),
                    session.id,
                }, .{ .text = true });

                count += 1;
            }

            if (count == 0) {
                view.attr(.width, .{ .text = 0.0 });
                view.attr(.height, .{ .fixed = 24.0 });
                _ = view.boxf("No sessions@@@no_sessions", .{}, .{ .text = true });
            }
        }
    }

    {
        const frame = window_state.handle.nextFrame();
        errdefer window_state.handle.releaseFrame();

        frame.uniforms = .{
            .viewport_size = try window_state.win.size(),
        };

        var node = window_state.view.root;
        while (node) |box| : (node = box.nextPre()) {
            const rect = box.rect[0] ++ box.rect[1];
            const flags = box.flags;
            const effects = flags.effects;
            const is_hot = view.is_hot(box);

            if (flags.background) {
                var color: [4]f32 = @splat(0.0);
                if (effects.hot and is_hot) {
                    color = view.colorFromKey(box.label_key, &.{"hover"});
                } else {
                    color = box.color;
                }
                try frame.rect(.{
                    .position = rect,
                    .src_position = undefined,
                    .color_0 = color,
                    .color_1 = color,
                    .color_2 = color,
                    .color_3 = color,
                    .corner_rads = box.radius,
                });
            }

            if (flags.border) {
                try frame.rect(.{
                    .position = rect,
                    .src_position = undefined,
                    .color_0 = box.border,
                    .color_1 = box.border,
                    .color_2 = box.border,
                    .color_3 = box.border,
                    .corner_rads = box.radius,
                    .style = .{
                        .border_thickness = box.thickness,
                    },
                });
            }

            if (box.run) |r| {
                const pieces = r.pieces;
                const font_size = box.font_size * box.scale;
                var cursor_x, var cursor_y = view.textPosition(box);

                for (pieces) |piece| {
                    const glyph = font.getGlyph(piece.tag, piece.index, font_size) catch continue;

                    const x: f32 = cursor_x + (piece.offset_x * glyph.scale) + glyph.off_x;
                    const y: f32 = cursor_y + (piece.offset_y * glyph.scale) + glyph.off_y;

                    const width: f32 = @floatFromInt(glyph.width);
                    const height: f32 = @floatFromInt(glyph.height);

                    var position: [4]f32 = .{
                        @floatFromInt(glyph.x),
                        @floatFromInt(glyph.y),
                        @floatFromInt(glyph.x),
                        @floatFromInt(glyph.y),
                    };

                    if (glyph.rotate) {
                        position[2] += @floatFromInt(glyph.height);
                        position[3] += @floatFromInt(glyph.width);
                    } else {
                        position[2] += @floatFromInt(glyph.width);
                        position[3] += @floatFromInt(glyph.height);
                    }

                    try frame.rect(.{
                        .position = .{ x, y, x + width, y + height },
                        .color_0 = box.text_color,
                        .color_1 = box.text_color,
                        .color_2 = box.text_color,
                        .color_3 = box.text_color,
                        .src_position = position,
                        .style = .{
                            .omit_src = 0.0,
                            .rotate_src = if (glyph.rotate) 1.0 else 0.0,
                        },
                    });

                    cursor_x += piece.advance_x * glyph.scale;
                    cursor_y += piece.advance_y * glyph.scale;
                }
            }
        }

        if (frame.atlas_generation != font.cache.atlas_gen) {
            try frame.syncAtlas(&font.cache.atlas);
        }

        renderer.render(&window_state.handle, frame, window_state.resize);
    }
}

pub fn pushCmd(cmd: Command) !void {
    const arena = app.frame_arena.allocator();
    const node = try arena.create(CommandNode);
    node.* = .{
        .command = cmd,
    };

    app.cmds.append(node);
}

pub const WindowState = struct {
    next: ?*WindowState = null,
    prev: ?*WindowState = null,

    win: win.Window,
    handle: renderer.Handle,
    view: view.View,
    resize: bool,
    last_frame: u64,
    cfg_id: u64,

    pub fn init(self: *WindowState, opts: win.Options, cfg_id: u64) !void {
        self.* = .{
            .cfg_id = cfg_id,
            .last_frame = 0,
            .view = undefined,
            .win = undefined,
            .resize = false,
            .handle = undefined,
        };

        try self.view.init();
        errdefer self.view.deinit();

        try self.win.init(opts);
        errdefer self.win.deinit();

        self.win.setUserdata(self);

        try self.handle.init(&self.win);
    }

    pub fn deinit(self: *WindowState) void {
        self.handle.deinit();
        self.win.deinit();
        self.view.deinit();
    }
};

const CommandNode = struct {
    next: ?*CommandNode = null,
    command: Command,
};

const Command = union(enum) {
    open_window,
    close_window: u64,
};
