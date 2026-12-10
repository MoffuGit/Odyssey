// The immediate-mode GUI implementation is based on concepts
// from Digital Grove (https://www.dgtlgrove.com/).

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const clamp = std.math.clamp;
const heap = std.heap;
const mem = std.mem;
const meta = std.meta;
const testing = std.testing;
const Wyhash = std.hash.Wyhash;
const math = std.math;

const ChunkAllocator = @import("chunk_allocator.zig");
const datastruct = @import("datastruct.zig");
const HashTable = datastruct.HashTable;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const TaggedLinkedList = datastruct.TaggedLinkedList;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const font = @import("font.zig");
const global = @import("global.zig");
const rng2 = @import("math.zig").rng2;
const win = @import("window.zig");
const Window = win.Window;

const log = std.log.scoped(.view);

const root_label: []const u8 = "__root";

threadlocal var local: *View = undefined;

pub const View = struct {
    frame: u64,
    frame_arenas: [2]heap.ArenaAllocator,
    chunks: ChunkAllocator,
    arena: heap.ArenaAllocator,

    events: DoublyLinkedList(EventNode),

    dt: f32,
    mouse: [2]f32,
    drag: [2]f32,

    box_count: u64,
    root: ?*Box,

    stacks: Stacks,
    pop_flags: u64,

    theme: *Theme,

    hot: ?u64,
    active: ?u64,

    box_cache: HashTable(u64, Cached, Box.Context),
    animations: DoublyLinkedList(Animation),
    animation_cache: HashTable(u64, Cached, Animation.Context),

    patterns: DoublyLinkedList(Pattern),
    pattern_cache: HashTable(u64, Cached, Pattern.Context),
    labels_cache: HashTable(u64, Labels, Labels.Context),

    pub fn init(self: *View) !void {
        self.* = .{
            .drag = @splat(0.0),
            .arena = .init(global.gpa),
            .frame = 0,
            .frame_arenas = .{ .init(global.gpa), .init(global.gpa) },
            .chunks = .init(global.gpa),
            .dt = 0,
            .active = null,
            .hot = null,
            .root = null,
            .stacks = .empty,
            .pop_flags = 0,
            .mouse = @splat(0.0),
            .box_count = 0,
            .box_cache = undefined,
            .labels_cache = undefined,
            .patterns = .empty,
            .pattern_cache = undefined,
            .animations = .empty,
            .animation_cache = undefined,
            .theme = undefined,
            .events = .empty,
        };

        const arena = self.arena.allocator();
        errdefer self.arena.deinit();

        errdefer self.chunks.deinit();

        try self.box_cache.init(2048, .{}, arena);
        try self.animation_cache.init(2048, .{}, arena);
        try self.labels_cache.init(1024, .{}, arena);
        try self.pattern_cache.init(1024, .{}, arena);
    }

    pub fn deinit(self: *View) void {
        for (self.frame_arenas) |arena| arena.deinit();
        self.arena.deinit();
        self.chunks.deinit();
    }
};

pub fn select(view: *View) void {
    local = view;
}

pub fn pushEvt(evt: Event) !void {
    const node = try farena().create(EventNode);

    node.* = .{ .event = evt };

    local.events.append(node);
}

fn farena() Allocator {
    return local.frame_arenas[local.frame % local.frame_arenas.len].allocator();
}

pub fn begin(window: Window, theme: *Theme, resize: bool, fnt: u64) void {
    const chunks = local.chunks.allocator();
    const monitor = window.monitor();
    const window_size = window.size() catch .{ 0.0, 0.0 };

    local.dt = 1.0 / monitor.refreshRate();
    local.root = null;
    local.theme = theme;
    local.stacks = .empty;
    local.pop_flags = 0;
    local.box_count = 0;

    if (local.active == null) local.hot = null;

    if (resize) {
        local.mouse = .{ -1.0, -1.0 };
    } else {
        local.mouse = window.mouse() catch .{ -1.0, -1.0 };
    }

    attr(.width, .{ .fixed = window_size[0] });
    attr(.height, .{ .fixed = window_size[1] });

    local.root = box(.{});

    pushAttr(.parent, local.root orelse unreachable);
    pushAttr(.size, .fit);
    pushAttr(.font_family, fnt);
    pushAttr(.font_size, 32.0);
    pushAttr(.label, root_label);

    var iter = local.animations.iterator();
    while (iter.next()) |animation| {
        if (animation.last_frame + 2 >= local.frame) break;

        _ = local.animation_cache.remove(animation.key);
        local.animations.remove(animation);
        chunks.destroy(animation);
    }
}

pub fn end() void {
    const chunks = local.chunks.allocator();
    const root = local.root orelse unreachable;

    inline for (0..2) |axis| {
        var bx: ?*Box = root;

        while (bx) |current| : (bx = current.nextPre()) {
            switch (current.sizing[axis]) {
                .fixed => |fixed| current.size[axis] = fixed,
                .text => |base| {
                    current.size[axis] = base + current.text_dim.size[axis] + current.text_padding * 2;
                },
                else => {},
            }
        }

        bx = root;

        while (bx) |current| : (bx = current.nextPre()) {
            switch (current.sizing[axis]) {
                .percent => |percent| {
                    current.size[axis] = size: {
                        var node = current.parent;

                        while (node) |curr| : (node = curr.parent) {
                            switch (curr.sizing[axis]) {
                                .fixed, .percent => break :size curr.size[axis],
                                else => {},
                            }
                        }

                        break :size 0.0;
                    } * percent;
                },
                else => {},
            }
        }

        bx = root.firstPost();

        while (bx) |current| : (bx = current.nextPost()) {
            switch (current.sizing[axis]) {
                .fit => {
                    var total: f32 = 0.0;
                    var children = current.childrens.first;
                    while (children) |child| : (children = child.next) {
                        if (@backingInt(current.axis) == axis) {
                            total += child.size[axis];
                        } else {
                            total = @max(total, child.size[axis]);
                        }
                    }

                    current.size[axis] = total;
                },
                else => {},
            }
        }

        bx = root;

        while (bx) |current| : (bx = current.nextPre()) {
            const allowed = current.size[axis];
            const overflow_mask = @as(u2, 1) << axis;

            if (@backingInt(current.axis) != axis and
                current.flags.overflow & overflow_mask == 0)
            {
                var children = current.childrens.first;
                while (children) |child| : (children = child.next) {
                    const child_size = child.size[axis];

                    const overflow = child_size - allowed;
                    const fix = clamp(overflow, 0, child_size);
                    if (fix > 0) child.size[axis] -= fix;
                }
            }

            if (@backingInt(current.axis) == axis and
                current.flags.overflow & overflow_mask == 0)
            {
                var used: f32 = 0.0;
                var available: f32 = 0.0;

                var children = current.childrens.first;
                while (children) |child| : (children = child.next) {
                    used += child.size[axis];
                    available += child.size[axis] * child.shrink[axis];
                }

                const overflow = used - allowed;

                if (overflow > 0 and available > 0) {
                    children = current.childrens.first;

                    while (children) |child| : (children = child.next) {
                        child.size[axis] -= child.size[axis] *
                            child.shrink[axis] *
                            clamp(overflow / available, 0, 1);
                    }
                }
            }

            if (current.flags.overflow & overflow_mask != 0) {
                var children = current.childrens.first;
                while (children) |child| : (children = child.next) {
                    switch (child.sizing[axis]) {
                        .percent => |percent| {
                            child.size[axis] = current.size[axis] * percent;
                        },
                        else => {},
                    }
                }
            }
        }

        bx = root;

        while (bx) |current| : (bx = current.nextPre()) {
            var position: f32 = 0.0;
            var bounds: f32 = 0.0;

            var children = current.childrens.first;
            while (children) |child| : (children = child.next) {
                child.position[axis] = position;

                if (@backingInt(current.axis) == axis) {
                    position += child.size[axis];
                    bounds += child.size[axis];
                } else {
                    bounds = @max(bounds, child.size[axis]);
                }

                const offset = @intFromBool(!child.flags.ignore_offset) * @floor(current.offset[axis]);

                child.rect[0][axis] = current.rect[0][axis] + child.position[axis] + offset;
                child.rect[1][axis] = child.rect[0][axis] + child.size[axis];

                inline for (0..2) |p| {
                    child.rect[p][axis] = @floor(child.rect[p][axis]);
                }
            }

            current.bounds[axis] = bounds;

            const shift = current.shift[axis];
            const center = (current.rect[0][axis] + current.rect[1][axis]) * 0.5;
            const half_size = (current.rect[1][axis] - current.rect[0][axis]) * 0.5 * current.scale;

            current.rect[0][axis] = @floor(center - half_size + shift);
            current.rect[1][axis] = @floor(center + half_size + shift);
        }
    }

    var iter_box = local.box_cache.iterator();

    while (iter_box.next()) |cached| {
        const bx: *Box = @fieldParentPtr("cached", cached);

        if (bx.last_frame != local.frame) {
            iter_box.remove();
            chunks.destroy(bx);
        }
    }

    var iter_anim = local.animation_cache.iterator();
    while (iter_anim.next()) |cached| {
        const animation: *Animation = @fieldParentPtr("cached", cached);

        switch (animation.motion) {
            .spring => |*spring| {
                if (spring.velocity == 0.0 and animation.current == animation.target) continue;

                var dt = local.dt;
                const steps = @ceil(local.dt / spring.critical);
                assert(steps <= 3);
                dt /= steps;

                for (0..@intFromFloat(steps)) |_| {
                    const distance = animation.current - animation.target;

                    const acceleration =
                        (-spring.stiffness * distance - spring.damping * spring.velocity) / spring.mass;

                    spring.velocity += acceleration * dt;
                    animation.current += spring.velocity * dt;
                }
            },
        }
    }

    local.frame += 1;
    local.events = .empty;
    local.labels_cache.reset();

    const frame_index = local.frame % local.frame_arenas.len;

    _ = local.frame_arenas[frame_index].reset(.retain_capacity);
}

pub fn is_hot(bx: *Box) bool {
    return if (bx.key) |key| key == local.hot else false;
}

pub fn activeSeed() u64 {
    var seed: u64 = 0;
    var iter = local.stacks.get(.parent).iterator();
    while (iter.next()) |node| {
        if (node.value.key) |key| {
            seed = key;
            break;
        }
    }

    return seed;
}

pub fn keyFromString(seed: u64, str: []const u8) ?u64 {
    var key: ?u64 = null;
    const chunk = if (mem.find(u8, str, "@@@")) |index|
        str[index + "@@@".len ..]
    else
        str;

    if (chunk.len != 0) {
        key = Wyhash.hash(seed, chunk);
    }

    return key;
}

pub fn textPosition(bx: *Box) struct { f32, f32 } {
    var position: [2]f32 = @splat(0.0);
    position[1] = @floor((bx.rect[0][1] + bx.rect[1][1]) / 2.0 + (bx.text_dim.ascent / 2.0 + bx.text_dim.descent / 2.0));

    switch (bx.text_align) {
        .left => position[0] = bx.rect[0][0] + bx.text_padding,
        .center => {
            position[0] = @trunc((bx.rect[0][0] + bx.rect[1][0]) / 2.0 - bx.text_dim.size[0] / 2.0);
        },
        .right => {
            position[0] = @trunc(bx.rect[1][0] - bx.text_dim.size[0] - bx.text_padding);
            position[0] = std.math.clamp(position[0], bx.rect[0][0], bx.rect[1][0]);
        },
    }
    return .{ position[0], position[1] };
}

pub fn displayString(str: []const u8) []const u8 {
    const idx = std.mem.find(u8, str, "@@@") orelse str.len;

    return str[0..idx];
}

pub fn setDisplayString(bx: *Box, str: []const u8) void {
    const f_arena = farena();

    const dupe = f_arena.dupe(u8, str) catch return;
    const display = displayString(str);

    bx.string = dupe;
    if (display.len == 0) return;

    const run = font.run(bx.font_family, display) catch |err| {
        log.err("Run err={}", .{err});
        return;
    };

    bx.run = run;
    bx.text_dim = font.dimension(run.pieces, bx.font_size);
}

pub fn dragDelta() [2]f32 {
    return .{ local.mouse[0] - local.drag[0], local.mouse[1] - local.drag[1] };
}

pub fn signal(bx: *Box) Signal {
    const flags = bx.flags;
    const key = bx.key orelse unreachable;

    var sign: Signal = .none;

    const mouse = local.mouse;
    const rect = bx.rect;

    const in_bounds = rng2.contains(rect, mouse);

    var iter = local.events.iterator();
    while (iter.next()) |node| {
        var consumed = false;
        var scrolled = false;

        switch (node.event) {
            .mouse_button => |data| {
                if (flags.mouse and
                    data.type == .mouse_button_pressed and
                    in_bounds)
                {
                    consumed = true;
                    local.hot = bx.key;
                    local.active = bx.key;
                    local.drag = mouse;
                    sign.mouse_pressed = true;
                }

                if (flags.mouse and
                    data.type == .mouse_button_released and
                    local.active == bx.key)
                {
                    consumed = true;
                    local.active = null;
                    sign.mouse_released = true;
                    if (in_bounds) sign.clicked = true else local.hot = null;
                }
            },
            .mouse_scroll => |data| {
                if (in_bounds) {
                    inline for (0..2) |axis| {
                        if (flags.scroll & 1 << axis != 0) {
                            bx.offset[axis] += data[axis];

                            consumed = true;
                            scrolled = true;
                        }
                    }
                }
            },
            else => unreachable,
        }

        if (scrolled) {
            inline for (0..2) |axis| {
                if (flags.clamp & 1 << axis != 0) {
                    const max = @max(0, bx.bounds[axis] - bx.size[axis]);
                    bx.offset[axis] = clamp(bx.offset[axis], 0, max);
                }
            }
        }

        if (consumed) local.events.remove(node);
    }

    if (flags.mouse and in_bounds and
        (local.hot == null or local.hot == bx.key) and
        (local.active == null or local.active == bx.key))
    {
        sign.hovered = true;
        local.hot = bx.key;
    }

    if (in_bounds) {
        sign.mouse_over = true;
    }

    sign.hot = key == local.hot;
    sign.active = key == local.active;

    if (flags.mouse and sign.active) {
        sign.dragging = true;
    }

    return sign;
}

fn fmt(comptime format: []const u8, args: anytype) []u8 {
    const required = std.fmt.count(format, args);
    const buffer = farena().alloc(u8, required) catch @panic("OOM");

    return mem.print(buffer, format, args) catch unreachable;
}

pub fn boxf(comptime format: []const u8, args: anytype, flags: Flags) *Box {
    const required = std.fmt.count(format, args);
    const buffer = farena().alloc(u8, required) catch @panic("OOM");
    const str = mem.print(buffer, format, args) catch unreachable;

    return box(.{ .str = str, .flags = flags });
}

pub fn box(opts: Box.Options) *Box {
    const f_arena = farena();
    const chunks = local.chunks.allocator();

    const cached = bkl: {
        const str = opts.str orelse break :bkl null;
        const key = keyFromString(activeSeed(), str) orelse break :bkl null;

        if (local.box_cache.get(key)) |c| {
            const bx: *Box = @fieldParentPtr("cached", c);

            if (bx.last_frame == local.frame) {
                log.warn("Repeated box key", .{});
                break :bkl null;
            }

            bx.reset();
            break :bkl bx;
        } else {
            const bx = chunks.create(Box) catch @panic("OOM");
            bx.* = .none;
            bx.key = key;

            local.box_cache.insert(key, &bx.cached);
            break :bkl bx;
        }
    };

    const bx = if (cached) |c| c else bkl: {
        const bx = f_arena.create(Box) catch @panic("OOM");
        bx.* = .none;

        break :bkl bx;
    };

    bx.build(opts.flags);

    inline for (@typeInfo(Stacks.Field).@"enum".field_values) |value| {
        const field: Stacks.Field = @fromBackingInt(value);
        const flag = @as(u64, 1) << value;
        if (local.pop_flags & flag != 0) {
            local.pop_flags &= ~flag;
            _ = local.stacks.pop(field) orelse unreachable;
        }
    }

    local.box_count += 1;

    if (bx.flags.text) {
        if (opts.str) |str| setDisplayString(bx, str);
    }

    if (bx.flags.animate) assert(bx.key != null);

    return bx;
}

pub fn pushAttrNode(
    comptime field: StackField,
    value: @FieldType(Attributes, @tagName(field)),
    comptime once: bool,
) void {
    assert(local.pop_flags & stackFlag(field) == 0);
    assert(field != .shrink);
    assert(field != .size);
    assert(field != .border);
    assert(field != .rounded);
    assert(field != .shift);

    const node = farena().create(Node(field)) catch @panic("OOM");
    node.* = .{ .value = value };
    local.stacks.prepend(field, node);

    if (once) local.pop_flags |= stackFlag(field);
}

pub fn resolveAttrNode(
    comptime field: StackField,
    value: @FieldType(Attributes, @tagName(field)),
    comptime once: bool,
) void {
    const f_arena = farena();

    switch (field) {
        .rounded => pushAttrNode(.radius, @splat(value), once),
        .label => {
            const dupe = f_arena.dupe(u8, value) catch @panic("OOM");

            pushAttrNode(field, dupe, once);
            pushAttrNode(.labels, cacheLabels(dupe), once);
        },
        .size => {
            pushAttrNode(.width, value, once);
            pushAttrNode(.height, value, once);
        },
        .shrink => {
            const axis: Axis = if (local.stacks.get(.parent).head) |p| p.value.axis else .x;

            switch (axis) {
                .x => pushAttrNode(.width_shrink, value, once),
                .y => pushAttrNode(.height_shrink, value, once),
            }
        },
        .border => {
            pushAttrNode(.thickness, value[0], once);
            pushAttrNode(.border_color, value[1], once);
        },
        .shift => {
            pushAttrNode(.shift_x, value, once);
            pushAttrNode(.shift_y, value, once);
        },
        else => pushAttrNode(field, value, once),
    }
}

pub fn pushAttr(comptime field: StackField, value: @FieldType(Attributes, @tagName(field))) void {
    resolveAttrNode(field, value, false);
}

pub fn popAttr(comptime field: StackField) void {
    assert(local.pop_flags & stackFlag(field) == 0);

    _ = local.stacks.pop(field) orelse unreachable;
}

pub fn attr(comptime field: StackField, value: @FieldType(Attributes, @tagName(field))) void {
    resolveAttrNode(field, value, true);
}

fn stackFlag(field: StackField) u64 {
    return @as(u64, 1) << @backingInt(field);
}

pub fn cacheLabels(lb: []const u8) u64 {
    const f_arena = farena();
    const t_arena = global.tarena();
    defer global.treset();

    const is_root = mem.eql(u8, lb, root_label);

    var seed: u64 = 0;

    if (!is_root) {
        if (local.stacks.get(.labels).head) |node| seed = node.value;
    }

    var key: u64 = 0;

    if (!is_root and lb.len > 0) key = keyFromString(seed, lb) orelse unreachable;

    if (!is_root) {
        var len: u64 = 0;
        var label_list: SinglyLinkedList(Node(.label)) = .empty;

        if (local.labels_cache.get(key) == null) {
            var iter = local.stacks.get(.label).iterator();

            while (iter.next()) |node| {
                if (mem.eql(u8, node.value, root_label)) break;

                const label_node = t_arena.create(Node(.label)) catch @panic("OOM");
                label_node.* = .{ .value = node.value };
                label_list.append(label_node);
                len += 1;
            }
        }

        var labels = f_arena.alloc([]const u8, len) catch @panic("OOM");
        var iter = label_list.iterator();

        var idx: usize = 0;
        while (iter.next()) |node| : (idx += 1) {
            labels[idx] = f_arena.dupe(u8, node.value) catch @panic("OOM");
        }

        const cache = f_arena.create(Labels) catch @panic("OOM");
        cache.* = .{
            .key = key,
            .labels = labels,
        };

        local.labels_cache.insert(key, cache);
    }

    return key;
}

pub fn color(lb: []const u8) [4]f32 {
    const node = local.stacks.get(.labels).head orelse unreachable;
    return colorFromKey(node.value, &.{lb});
}

pub fn colorFromKey(labels_key: u64, extra_labels: []const []const u8) [4]f32 {
    var key = labels_key;

    for (extra_labels) |lb| {
        key = keyFromString(key, lb) orelse unreachable;
    }

    var pattern: ?*Pattern = if (local.pattern_cache.get(key)) |c| @fieldParentPtr("cached", c) else null;

    if (pattern == null or pattern.?.last_frame < local.frame) {
        const labels = if (local.labels_cache.get(labels_key)) |c| c.labels else &.{root_label};

        const theme = local.theme;

        var res: [4]f32 = @splat(0.0);
        var best: u64 = 0;

        var iter = theme.colors.iterator();
        while (iter.next()) |c| {
            var seen: u64 = 0;
            for (c.labels) |c_label| {
                for (labels) |label| {
                    if (mem.eql(u8, label, c_label)) {
                        seen += 1;
                    }
                }
                for (extra_labels) |label| {
                    if (mem.eql(u8, label, c_label)) {
                        seen += 1;
                    }
                }
            }

            if (seen > best) {
                best = seen;
                res = c.value;
            }
        }

        if (pattern) |p| {
            p.last_frame = local.frame;
            p.value = res;
        } else {
            const new = local.arena.allocator().create(Pattern) catch @panic("OOM");
            new.* = .{
                .value = res,
                .key = key,
                .last_frame = local.frame,
            };
            local.pattern_cache.insert(key, &new.cached);

            pattern = new;
        }
    }

    return pattern.?.value;
}

pub fn spacer(sizing: Sizing, factor: f32) void {
    const axis: Axis = if (local.stacks.get(.parent).head) |p| p.value.axis else .x;

    switch (axis) {
        .x => attr(.width, sizing),
        .y => attr(.height, sizing),
    }

    attr(.shrink, factor);

    _ = box(.{});
}

pub fn button(str: []const u8) Signal {
    attr(.label, "button");

    const bx = box(.{
        .str = str,
        .flags = .{
            .mouse = true,
            .text = true,
            .animate = true,
            .background = true,
            .border = true,
            .effects = .{
                .hot = true,
            },
        },
    });

    return signal(bx);
}

pub fn buttonf(comptime format: []const u8, args: anytype) Signal {
    attr(.label, "button");

    const bx = box(.{
        .str = fmt(format, args),
        .flags = .{
            .mouse = true,
            .text = true,
            .animate = true,
            .background = true,
            .border = true,
            .effects = .{
                .hot = true,
            },
        },
    });

    return signal(bx);
}

pub fn animate(key: u64, comptime tag: meta.Tag(Motion), opts: Animation.Options(tag)) f32 {
    const chunks = local.chunks.allocator();
    const motion = @unionInit(Motion, @tagName(tag), .init(opts.motion));

    var animation: *Animation = undefined;

    if (local.animation_cache.get(key)) |cached| {
        animation = @fieldParentPtr("cached", cached);
        local.animations.remove(animation);
    } else {
        animation = chunks.create(Animation) catch @panic("OOM");

        animation.* = .{
            .last_frame = local.frame,
            .current = opts.initial,
            .initial = opts.initial,
            .target = opts.target,
            .epsilon = opts.epsilon,
            .motion = motion,
            .key = key,
        };

        local.animation_cache.insert(key, &animation.cached);
    }

    animation.last_frame = local.frame;
    animation.initial = opts.initial;
    animation.target = opts.target;

    local.animations.append(animation);

    if (opts.reset) {
        animation.current = opts.initial;
        animation.motion = motion;
    }

    assert(meta.activeTag(animation.motion) == tag);

    switch (tag) {
        .spring => {
            const velocity = animation.motion.spring.velocity;

            var spring = motion.spring;
            spring.velocity = velocity;

            animation.motion = .{ .spring = spring };

            if (@abs(animation.current - animation.target) <= @abs(animation.epsilon) and
                @abs(spring.velocity) <= @abs(spring.epsilon))
            {
                animation.current = animation.target;
                spring.velocity = 0;
            }
        },
    }

    return animation.current;
}

const Cached = struct {
    next: ?*Cached = null,
    prev: ?*Cached = null,
};

const Labels = struct {
    next: ?*Labels = null,
    prev: ?*Labels = null,

    labels: [][]const u8,
    key: u64,

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, labels: *Labels) bool {
            return labels.key == k;
        }
    };
};

const Pattern = struct {
    next: ?*Pattern = null,
    prev: ?*Pattern = null,

    cached: Cached = .{},
    last_frame: u64,
    value: [4]f32,
    key: u64,

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, cached: *Cached) bool {
            const pattern: *Pattern = @fieldParentPtr("cached", cached);
            return k == pattern.key;
        }
    };
};

pub const TextAlign = enum { left, center, right };

pub const Axis = enum(u1) { x = 0, y = 1 };

pub const Sizing = union(enum) {
    pub const none: Sizing = .{ .fixed = 0 };
    pub const grow: Sizing = .{ .percent = 1 };

    fit,
    text: f32,
    fixed: f32,
    percent: f32,
};

pub const Color = struct {
    next: ?*Color = null,

    labels: [][]const u8,
    value: [4]f32,
};

pub const Theme = struct {
    pub const empty: Theme = .{
        .colors = .empty,
    };

    colors: SinglyLinkedList(Color),
};

const EventNode = struct {
    next: ?*EventNode = null,
    prev: ?*EventNode = null,
    event: Event,
};

const Event = union(enum) {
    none,
    key: win.Key,
    mouse_motion: win.MouseMotion,
    mouse_button: win.MouseButton,
    mouse_scroll: [2]f32,
};

pub const Attributes = union(enum) {
    parent: *Box,
    axis: Axis,
    border: struct { f32, [4]f32 },
    background: [4]f32,
    shrink: f32,
    size: Sizing,
    width: Sizing,
    width_shrink: f32,
    height: Sizing,
    height_shrink: f32,
    flags: Flags,
    rounded: f32,
    radius: [4]f32,
    border_color: [4]f32,
    thickness: f32,
    font_size: f32,
    font_family: u64,
    text_color: [4]f32,
    text_align: TextAlign,
    text_padding: f32,
    scale: f32,
    shift_x: f32,
    shift_y: f32,
    shift: f32,
    context: u64,
    labels: u64,
    label: []const u8,
};

const Stacks = TaggedLinkedList(Attributes);
const StackField = Stacks.Field;
const Node = Stacks.Node;

const Animation = struct {
    next: ?*Animation = null,
    prev: ?*Animation = null,
    cached: Cached = .{},

    initial: f32,
    target: f32,
    current: f32,

    epsilon: f32,

    motion: Motion,

    last_frame: u64,
    key: u64,

    pub fn Options(comptime tag: meta.Tag(Motion)) type {
        return struct {
            initial: f32,
            target: f32,
            epsilon: f32 = 0.005,
            reset: bool = false,
            motion: @FieldType(Motion, @tagName(tag)).Options,
        };
    }

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, cached: *Cached) bool {
            const animation: *Animation = @fieldParentPtr("cached", cached);
            return k == animation.key;
        }
    };
};

const Motion = union(enum) {
    spring: Spring,
};

const Spring = struct {
    damping: f32,
    stiffness: f32,
    mass: f32,
    velocity: f32,
    epsilon: f32,
    critical: f32,

    pub const Options = struct {
        duration: f32,
        bounce: f32 = 0.0,
        mass: f32 = 1.0,
        epsilon: f32 = 0.01,
    };

    pub fn init(opts: Options) Spring {
        const bounce = std.math.clamp(opts.bounce, -1.0, 1.0);
        const duration = @max(opts.duration, 0.001);

        const stiffness = opts.mass * math.pow(f32, 2.0 * math.pi / duration, 2.0);

        const damping = 4.0 * math.pi * opts.mass * (1.0 - bounce) / duration;
        const omega = @sqrt(stiffness / opts.mass);
        const zeta = damping / (2.0 * @sqrt(stiffness * opts.mass));

        const critical = 2.0 / (omega * (@sqrt(1.0 + math.pow(f32, zeta, 2)) + zeta));

        return .{
            .damping = damping,
            .stiffness = stiffness,
            .mass = opts.mass,
            .velocity = 0.0,
            .epsilon = opts.epsilon,
            .critical = critical,
        };
    }
};

pub const Signal = packed struct {
    const none: @This() = .{
        .hot = false,
        .hovered = false,
        .mouse_over = false,
        .mouse_pressed = false,
        .mouse_released = false,
        .clicked = false,
        .active = false,
        .dragging = false,
    };

    hot: bool,
    active: bool,
    hovered: bool,
    mouse_over: bool,
    mouse_pressed: bool,
    mouse_released: bool,
    clicked: bool,
    dragging: bool,
};

pub const Flags = packed struct {
    overflow: u2 = 0,
    scroll: u2 = 0,
    clamp: u2 = 0,
    mouse: bool = false,
    background: bool = false,
    border: bool = false,
    text: bool = false,
    animate: bool = false,
    ignore_offset: bool = false,
    effects: Effects = .{},
};

const Effects = packed struct {
    hot: bool = false,
};

pub const Box = struct {
    childrens: DoublyLinkedList(Box),
    child_count: u8,

    next: ?*Box,
    prev: ?*Box,
    parent: ?*Box,

    key: ?u64,
    cached: Cached,
    last_frame: u64,

    axis: Axis,
    scale: f32,
    sizing: [2]Sizing,
    shrink: [2]f32,
    color: [4]f32,
    border: [4]f32,
    thickness: f32,
    flags: Flags,
    radius: [4]f32,
    font_size: f32,
    font_family: u64,
    text_color: [4]f32,
    text_align: TextAlign,
    text_padding: f32,
    label_key: u64,
    string: ?[]const u8,
    run: ?font.Run,
    text_dim: font.Dimension,
    shift: [2]f32,

    size: [2]f32,
    position: [2]f32,
    rect: [2][2]f32,
    bounds: [2]f32,
    offset: [2]f32,

    pub const Options = struct {
        flags: Flags = .{},
        str: ?[]const u8 = null,
    };

    const FlagBits = @typeInfo(Flags).@"struct".backing_integer.?;

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, cached: *Cached) bool {
            const bx: *Box = @fieldParentPtr("cached", cached);
            return k == bx.key;
        }
    };

    pub const none: Box = .{
        .offset = @splat(0.0),
        .label_key = 0,
        .shift = @splat(0.0),
        .text_dim = .{},
        .scale = 1.0,
        .text_padding = 0.0,
        .text_align = .left,
        .run = null,
        .string = null,
        .font_family = 0,
        .font_size = 0.0,
        .rect = @splat(@splat(0.0)),
        .cached = .{},
        .childrens = .empty,
        .child_count = 0,
        .next = null,
        .prev = null,
        .parent = null,
        .axis = .x,
        .last_frame = 0,
        .sizing = @splat(.none),
        .shrink = @splat(0.0),
        .color = @splat(0.0),
        .text_color = @splat(0.0),
        .flags = .{},
        .size = @splat(0.0),
        .position = @splat(0.0),
        .bounds = @splat(0.0),
        .key = null,
        .radius = @splat(0.0),
        .border = @splat(0.0),
        .thickness = 0.0,
    };

    fn build(self: *Box, flags: Flags) void {
        if (local.stacks.get(.parent).head) |p| {
            p.value.child_count += 1;
            p.value.childrens.append(self);
            self.parent = p.value;
        }

        if (local.stacks.get(.axis).head) |node| self.axis = node.value;
        if (local.stacks.get(.width).head) |node| self.sizing[0] = node.value;
        if (local.stacks.get(.height).head) |node| self.sizing[1] = node.value;
        if (local.stacks.get(.radius).head) |node| self.radius = node.value;
        if (local.stacks.get(.scale).head) |node| self.scale = node.value;
        if (local.stacks.get(.width_shrink).head) |node| self.shrink[0] = clamp(node.value, 0.0, 1.0);
        if (local.stacks.get(.height_shrink).head) |node| self.shrink[1] = clamp(node.value, 0.0, 1.0);
        if (local.stacks.get(.shift_x).head) |node| self.shift[0] = node.value;
        if (local.stacks.get(.shift_y).head) |node| self.shift[1] = node.value;
        if (local.stacks.get(.labels).head) |node| self.label_key = node.value;

        const stack_flags: FlagBits = if (local.stacks.get(.flags).head) |node| @bitCast(node.value) else 0;
        self.flags = @bitCast(@as(FlagBits, @bitCast(flags)) | stack_flags);

        if (self.flags.background) {
            self.color = if (local.stacks.get(.background).head) |node| node.value else color("background");
        }

        if (self.flags.text) {
            self.text_color = if (local.stacks.get(.text_color).head) |node| node.value else color("text");

            if (local.stacks.get(.font_size).head) |node| self.font_size = node.value;
            if (local.stacks.get(.font_family).head) |node| self.font_family = node.value;
            if (local.stacks.get(.text_align).head) |node| self.text_align = node.value;
            if (local.stacks.get(.text_padding).head) |node| self.text_padding = node.value;
        }

        if (self.flags.border) {
            self.border = if (local.stacks.get(.border_color).head) |node| node.value else color("border");
            self.thickness = local.stacks.get(.thickness).head.?.value;
        }

        self.last_frame = local.frame;
    }

    pub fn reset(self: *Box) void {
        self.childrens = .empty;
        self.child_count = 0;
        self.next = null;
        self.prev = null;
        self.parent = null;

        self.text_dim = .{};
        self.text_padding = 0.0;
        self.text_align = .left;
        self.text_color = @splat(0.0);
        self.thickness = 0.0;
        self.axis = .x;
        self.sizing = @splat(.none);
        self.shrink = @splat(0.0);
        self.color = @splat(0.0);
        self.border = @splat(0.0);
        self.radius = @splat(0.0);
        self.scale = 1.0;
        self.flags = .{};
        self.string = null;
        self.run = null;
    }

    pub fn nextPre(self: *Box) ?*Box {
        if (self.childrens.first) |child| return child;

        var ancestor = self;
        while (true) {
            if (ancestor.next) |sibling| return sibling;
            ancestor = ancestor.parent orelse return null;
        }
    }

    pub fn firstPost(self: *Box) *Box {
        var bx = self;
        while (bx.childrens.first) |child| bx = child;
        return bx;
    }

    pub fn nextPost(self: *Box) ?*Box {
        return if (self.next) |sibling| sibling.firstPost() else self.parent orelse return null;
    }
};
