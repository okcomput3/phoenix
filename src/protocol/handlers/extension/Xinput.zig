//! Experimental XInput (XI2) implementation for Phoenix.
//!
//! Protocol layout references:
//! X.Org xorgproto project:
//! - include/X11/extensions/XI2proto.h
//! - include/X11/extensions/XIproto.h
//!
//! https://gitlab.freedesktop.org/xorg/proto/xorgproto
//!
//! Opt-in XI2 virtual master pointer/keyboard. No raw hardware input,
//! hierarchy changes, grabs, or touch are advertised as implemented.
const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const Ctx = phx.RequestContext;
const opcode: u8 = @backingInt(phx.opcode.Major.xinput);
const pointer: u16 = 2;
const keyboard: u16 = 3;
const none: x11.ResourceId = @fromBackingInt(0);
// DeviceChanged/HierarchyChanged can be selected but the virtual hierarchy is static.
const supported_mask: u32 = 0x1fe | (1 << 11);

const Header = phx.request.RequestHeader;
const VersionRequest = struct { header: Header, major: u16, minor: u16 };
const DeviceRequest = struct { header: Header, device_id: u16, pad: u16 };
const WindowRequest = struct { header: Header, window: u32 };
const PointerRequest = struct { header: Header, window: u32, device_id: u16, pad: u16 };
const ExtensionVersionRequest = struct {
    header: Header,
    name_length: u16,
    pad: u16,
    name: x11.ListOf(u8, .{ .length_field = "name_length" }),
    padding: x11.AlignmentPadding,
};
const SelectRequest = extern struct { header: Header, window: u32, num_masks: u16, pad: u16 };
const MaskHeader = extern struct { device_id: u16, words: u16 };
const EventMask = struct { header: MaskHeader, mask: u32 };

fn send_reply(ctx: *Ctx, fields: anytype) !void {
    var response = (struct {
        type: phx.reply.ReplyType = .reply,
        minor_opcode: u8,
        sequence_number: u16,
        length: u32 = 0,
        body: @TypeOf(fields),
    }){ .minor_opcode = ctx.header.minor_opcode, .sequence_number = ctx.sequence_number, .body = fields };
    try ctx.client.write_reply(&response);
}

const VersionReply = struct { major: u16 = 2, minor: u16 = 0, present: u8 = 0, pad: [19]u8 = @splat(0) };
const ClientPointerReply = struct { set: u8 = 1, pad: u8 = 0, device_id: u16 = pointer, padding: [20]u8 = @splat(0) };
const Modifiers = extern struct { base: u32, latched: u32 = 0, locked: u32, effective: u32 };
const Position = extern struct { x: i32, y: i32 };
const PointerReply = struct {
    root: u32,
    child: u32,
    root_pos: Position,
    window_pos: Position,
    same_screen: u8 = 1,
    pad: u8 = 0,
    buttons_len: u16 = 1,
    modifiers: Modifiers,
    group: u32 = 0,
    button_mask: u32,
};
const SelectedEventsReply = struct {
    count: u16,
    pad: [22]u8 = @splat(0),
    masks: x11.ListOf(EventMask, .{ .length_field = "count" }),
};
fn valid_device(d: u16) bool {
    return d <= keyboard;
}
fn window(ctx: *Ctx, id: u32) ?*phx.Window {
    return ctx.server.get_window(@fromBackingInt(id));
}
fn fp(v: i32) i32 {
    return @as(i32, @intCast(@min(@max(v, -32768), 32767))) * 65536;
}
fn state_bits(state: phx.event.KeyButMask) u16 {
    return @bitCast(state);
}
fn buttons(state: u16) u32 {
    return (@as(u32, state) >> 7) & 0x3e;
}
fn mods(state: u16) Modifiers {
    const effective: u32 = state & 0xff;
    return .{ .base = effective & ~@as(u32, 0x12), .locked = effective & 0x12, .effective = effective };
}
fn position(x: i32, y: i32) Position {
    return .{ .x = fp(x), .y = fp(y) };
}

pub fn handle_request(ctx: *Ctx) !void {
    switch (ctx.header.minor_opcode) {
        1 => {
            var req = try ctx.client.read_request(ExtensionVersionRequest, ctx.allocator);
            defer req.deinit();
            try send_reply(ctx, VersionReply{ .present = 1 });
        },
        47 => {
            var req = try ctx.client.read_request(VersionRequest, ctx.allocator);
            defer req.deinit();
            if (req.request.major < 2) return ctx.client.write_error(ctx, .value, req.request.major);
            try send_reply(ctx, VersionReply{});
        },
        48 => {
            var req = try ctx.client.read_request(DeviceRequest, ctx.allocator);
            defer req.deinit();
            const d = req.request.device_id;
            if (!valid_device(d)) return ctx.client.write_error(ctx, .xinput_device, d);
            try query_device(ctx, d);
        },
        46 => try select_events(ctx),
        60 => {
            var req = try ctx.client.read_request(WindowRequest, ctx.allocator);
            defer req.deinit();
            const id = req.request.window;
            const w = window(ctx, id) orelse return ctx.client.write_error(ctx, .window, id);
            var masks: [4]EventMask = undefined;
            var count: usize = 0;
            if (w.get_extension_event_listener_index(ctx.client, none, .xinput)) |i| {
                for (w.extension_event_listeners.items[i].xi_masks, 0..) |mask, dev| {
                    if (mask == 0) continue;
                    masks[count] = .{ .header = .{ .device_id = @intCast(dev), .words = 1 }, .mask = mask };
                    count += 1;
                }
            }
            try send_reply(ctx, SelectedEventsReply{ .count = @intCast(count), .masks = .{ .items = masks[0..count] } });
        },
        45 => {
            var req = try ctx.client.read_request(WindowRequest, ctx.allocator);
            defer req.deinit();
            const id = req.request.window;
            if (id != 0 and window(ctx, id) == null) return ctx.client.write_error(ctx, .window, id);
            try send_reply(ctx, ClientPointerReply{});
        },
        40 => {
            var req = try ctx.client.read_request(PointerRequest, ctx.allocator);
            defer req.deinit();
            const id = req.request.window;
            const dev = req.request.device_id;
            const w = window(ctx, id) orelse return ctx.client.write_error(ctx, .window, id);
            if (dev != pointer) return ctx.client.write_error(ctx, .xinput_device, dev);
            const pos = @Vector(2, i32){ ctx.server.cursor_x, ctx.server.cursor_y };
            const abs = w.get_absolute_position();
            var rel: @Vector(2, i32) = @splat(0);
            var hit = phx.Window.get_window_at_position(ctx.server.root_window, pos, &rel);
            var child: x11.WindowId = .none;
            while (hit != w) {
                const parent = hit.parent orelse break;
                if (parent == w) {
                    child = hit.id;
                    break;
                }
                hit = parent;
            }
            const state = state_bits(ctx.server.current_key_but_mask);
            try send_reply(ctx, PointerReply{ .root = @backingInt(ctx.server.root_window.id), .child = @backingInt(child), .root_pos = position(pos[0], pos[1]), .window_pos = position(pos[0] - abs[0], pos[1] - abs[1]), .modifiers = mods(state), .button_mask = buttons(state) });
        },
        else => try ctx.client.write_error(ctx, .implementation, 0),
    }
}

const DeviceInfo = struct { device_id: u16, use: u16, attachment: u16, num_classes: u16, name_len: u16, enabled: u8 = 1, pad: u8 = 0 };
const ClassHeader = struct { class_type: u16, words: u16, source: u16 };
const ButtonClass = struct {
    header: ClassHeader = .{ .class_type = 1, .words = 12, .source = pointer },
    num_buttons: u16 = 9,
    state: u32,
    labels: [9]u32 = @splat(0),
};
const Fixed3232 = extern struct { integral: i32 = 0, fraction: u32 = 0 };
const ValuatorClass = struct {
    header: ClassHeader = .{ .class_type = 2, .words = 11, .source = pointer },
    number: u16,
    label: u32 = 0,
    minimum: Fixed3232 = .{},
    maximum: Fixed3232,
    value: Fixed3232,
    resolution: u32 = 0,
    mode: u8 = 1,
    pad: [3]u8 = @splat(0),
};
const KeyClass = struct {
    header: ClassHeader = .{ .class_type = 0, .words = 250, .source = keyboard },
    num_keys: u16 = 248,
    keys: [248]u32 = keys: {
        var values: [248]u32 = undefined;
        for (&values, 8..) |*v, k| v.* = @intCast(k);
        break :keys values;
    },
};
const pointer_name = "Phoenix virtual pointer";
const keyboard_name = "Phoenix virtual keyboard";
const PointerDevice = struct {
    info: DeviceInfo = .{ .device_id = pointer, .use = 1, .attachment = keyboard, .num_classes = 3, .name_len = pointer_name.len },
    name: [pointer_name.len]u8 = pointer_name.*,
    pad: x11.AlignmentPadding = .{},
    button_class: ButtonClass,
    x_axis: ValuatorClass,
    y_axis: ValuatorClass,
};
const KeyboardDevice = struct {
    info: DeviceInfo = .{ .device_id = keyboard, .use = 2, .attachment = pointer, .num_classes = 1, .name_len = keyboard_name.len },
    name: [keyboard_name.len]u8 = keyboard_name.*,
    pad: x11.AlignmentPadding = .{},
    key_class: KeyClass = .{},
};
const DeviceReply = struct { count: u16 = 0, pad: [22]u8 = @splat(0), pointer_info: ?PointerDevice = null, keyboard_info: ?KeyboardDevice = null };
fn query_device(ctx: *Ctx, dev: u16) !void {
    var body: DeviceReply = .{};
    if (dev <= 1 or dev == pointer) {
        const g = ctx.server.root_window.attributes.geometry;
        body.pointer_info = .{ .button_class = .{ .state = buttons(state_bits(ctx.server.current_key_but_mask)) }, .x_axis = .{ .number = 0, .maximum = .{ .integral = @max(0, @as(i32, @intCast(g.width)) - 1) }, .value = .{ .integral = ctx.server.cursor_x } }, .y_axis = .{ .number = 1, .maximum = .{ .integral = @max(0, @as(i32, @intCast(g.height)) - 1) }, .value = .{ .integral = ctx.server.cursor_y } } };
        body.count += 1;
    }
    if (dev <= 1 or dev == keyboard) {
        body.keyboard_info = .{};
        body.count += 1;
    }
    try send_reply(ctx, body);
}

fn select_events(ctx: *Ctx) !void {
    // Each device mask has its own word count. Bound reads to this request.
    const data = try ctx.client.read_raw_request(ctx.allocator, ctx.header.get_length_in_bytes());
    defer ctx.allocator.free(data);
    var reader = std.Io.Reader.fixed(data);
    const req = (try reader.takeStructPointer(SelectRequest)).*;
    const id = req.window;
    const w = window(ctx, id) orelse return ctx.client.write_error(ctx, .window, id);
    var masks: [4]u32 = @splat(0);
    const index = w.get_extension_event_listener_index(ctx.client, none, .xinput);
    if (index) |i| masks = w.extension_event_listeners.items[i].xi_masks;
    for (0..req.num_masks) |_| {
        const entry = (try reader.takeStructPointer(MaskHeader)).*;
        const payload = try reader.take(@as(usize, entry.words) * 4);
        const dev = entry.device_id;
        if (!valid_device(dev)) return ctx.client.write_error(ctx, .xinput_device, dev);
        var words = std.Io.Reader.fixed(payload);
        const mask = if (entry.words == 0) 0 else try words.takeInt(u32, x11.native_endian);
        if (mask & ~supported_mask != 0) return ctx.client.write_error(ctx, .value, mask);
        for (words.buffered()) |v| if (v != 0) return ctx.client.write_error(ctx, .value, v);
        masks[dev] = mask;
    }
    if (reader.bufferedLen() != 0) return ctx.client.write_error(ctx, .length, 0);
    if ((masks[0] | masks[1] | masks[2] | masks[3]) == 0) {
        w.remove_extension_event_listener(ctx.client, none, .xinput);
        return;
    }
    if (index == null) try w.add_extension_event_listener(ctx.client, none, .xinput, 1);
    w.extension_event_listeners.items[w.get_extension_event_listener_index(ctx.client, none, .xinput).?].xi_masks = masks;
}
fn device(code: phx.event.EventCode) u16 {
    return if (code == .key_press or code == .key_release) keyboard else pointer;
}
fn mask_matches(masks: [4]u32, code: phx.event.EventCode) bool {
    const c = @backingInt(code);
    if (c < 2 or c > 8) return false;
    return ((masks[0] | masks[1] | masks[device(code)]) & (@as(u32, 1) << @as(u5, @intCast(c)))) != 0;
}
pub fn selected(w: *phx.Window, client: *phx.Client, code: phx.event.EventCode) bool {
    const i = w.get_extension_event_listener_index(client, none, .xinput) orelse return false;
    return mask_matches(w.extension_event_listeners.items[i].xi_masks, code);
}

const EventHeader = extern struct {
    code: u8 = 35,
    extension: u8 = opcode,
    sequence: u16 = 0,
    length: u32,
    event_type: u16,
    device_id: u16,
    time: u32,
};
const EventPosition = extern struct {
    root: u32,
    event: u32 = 0,
    child: u32 = 0,
    root_pos: Position,
    event_pos: Position = .{ .x = 0, .y = 0 },
};
const DeviceEvent = extern struct {
    header: EventHeader,
    detail: u32,
    coordinates: EventPosition,
    buttons_len: u16 = 1,
    valuators_len: u16 = 0,
    source: u16,
    pad: u16 = 0,
    flags: u32 = 0,
    modifiers: Modifiers,
    group: u32 = 0,
    button_mask: u32,
};
const MotionEvent = extern struct {
    event: DeviceEvent,
    valuator_mask: u32 = 3,
    x_value: Fixed3232,
    y_value: Fixed3232,
};
const CrossingEvent = extern struct {
    header: EventHeader,
    source: u16 = pointer,
    mode: u8,
    detail: u8,
    coordinates: EventPosition,
    same_screen: u8 = 1,
    focus: u8,
    buttons_len: u16 = 1,
    modifiers: Modifiers,
    group: u32 = 0,
    button_mask: u32,
};
comptime {
    std.debug.assert(@sizeOf(DeviceEvent) == 84);
    std.debug.assert(@sizeOf(MotionEvent) == 104);
    std.debug.assert(@sizeOf(CrossingEvent) == 76);
}
fn event_header(comptime T: type, code: phx.event.EventCode, dev: u16, time: u32) EventHeader {
    return .{ .length = (@sizeOf(T) - 32) / 4, .event_type = @backingInt(code), .device_id = dev, .time = time };
}
pub fn dispatch(source: *phx.Window, ev: *phx.event.Event, root_pos: @Vector(2, i32)) void {
    const code = ev.any.code;
    const dev = device(code);
    const motion = code == .motion_notify;
    var data: MotionEvent = switch (code) {
        inline .key_press, .key_release, .button_press, .button_release, .motion_notify => |tag| blk: {
            const e = @field(ev, @tagName(tag));
            const detail: u32 = switch (tag) {
                .key_press, .key_release => @backingInt(e.keycode),
                .button_press, .button_release => @backingInt(e.button),
                else => 0,
            };
            const state = state_bits(e.state);
            break :blk .{ .event = .{
                .header = event_header(if (tag == .motion_notify) MotionEvent else DeviceEvent, tag, dev, @backingInt(e.time)),
                .detail = detail,
                .coordinates = .{ .root = @backingInt(e.root_window), .root_pos = position(root_pos[0], root_pos[1]) },
                .valuators_len = @intFromBool(motion),
                .source = dev,
                .modifiers = mods(state),
                .button_mask = buttons(state),
            }, .x_value = .{ .integral = root_pos[0] }, .y_value = .{ .integral = root_pos[1] } };
        },
        else => return,
    };
    const bytes: []u8 = if (motion) std.mem.asBytes(&data) else std.mem.asBytes(&data.event);
    var cur: ?*phx.Window = source;
    var child: x11.WindowId = .none;
    while (cur) |w| {
        const abs = w.get_absolute_position();
        data.event.coordinates.event = @backingInt(w.id);
        data.event.coordinates.child = @backingInt(child);
        data.event.coordinates.event_pos = position(root_pos[0] - abs[0], root_pos[1] - abs[1]);
        var delivered = false;
        for (w.extension_event_listeners.items) |l| {
            if (l.extension_major_opcode != .xinput or !mask_matches(l.xi_masks, code)) continue;
            l.client.write_raw_generic_event(bytes) catch continue;
            delivered = true;
        }
        if (delivered) return;
        child = w.id;
        cur = w.parent;
    }
}
pub fn crossing(w: *phx.Window, ev: *phx.event.Event) void {
    var data: CrossingEvent = switch (ev.any.code) {
        inline .enter_notify, .leave_notify => |tag| blk: {
            const e = @field(ev, @tagName(tag));
            const state = state_bits(e.state);
            break :blk .{ .header = event_header(CrossingEvent, tag, pointer, @backingInt(e.time)), .mode = @backingInt(e.mode), .detail = @backingInt(e.detail), .coordinates = .{ .root = @backingInt(e.root_window), .event = @backingInt(e.event), .child = @backingInt(e.child_window), .root_pos = position(e.root_x, e.root_y), .event_pos = position(e.event_x, e.event_y) }, .focus = @intFromBool(e.same_screen_focus.focus), .modifiers = mods(state), .button_mask = buttons(state) };
        },
        else => return,
    };
    for (w.extension_event_listeners.items) |l| {
        if (l.extension_major_opcode != .xinput or !mask_matches(l.xi_masks, ev.any.code)) continue;
        l.client.write_raw_generic_event(std.mem.asBytes(&data)) catch continue;
    }
}
