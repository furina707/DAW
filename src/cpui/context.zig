//! Core context for `cpui`: pure CPU rendering, Flex layout, full input routing.
//!
//! Frame timing (classic immediate-mode, reliable and deterministic):
//!   1. `beginFrame(w, h)` — dispatches queued input events against the layout
//!      computed on the previous frame, updating hover / active / focus state
//!      and executing widget mutations (toggle bool, change slider value,
//!      insert/delete/paste text in TextBuffer).
//!   2. Build phase — caller invokes widgets. Widgets read up-to-date `State`
//!      for this frame and emit draw commands into the node tree, bind values.
//!   3. `endFrame(canvas)` — runs Flex layout and rasterizes the tree. Each
//!      widget's new rect is written to persistent state for next frame's input.
const std = @import("std");
const text_mod = @import("text.zig");
const render = @import("render.zig");

pub const Rect = render.Rect;
pub const Color = render.Color;
pub const Canvas = render.Canvas;
pub const Id = u64;
pub const Theme = @import("theme.zig").Theme;
pub const EventKind = enum { mouse_move, mouse_down, mouse_up, wheel, hwheel, key_down, key_up, char, right_down, right_up, middle_down, middle_up };

pub const Key = enum(u16) {
    backspace = 8,
    tab = 9,
    enter = 13,
    escape = 27,
    space = 32,
    left = 37,
    up = 38,
    right = 39,
    down = 40,
    home = 36,
    end = 35,
    delete = 46,
    a = 'A', b = 'B', c = 'C', d = 'D', e = 'E', f = 'F', g = 'G', h = 'H', i = 'I',
    j = 'J', k = 'K', l = 'L', m = 'M', n = 'N', o = 'O', p = 'P', q = 'Q', r = 'R',
    s = 'S', t = 'T', u = 'U', v = 'V', w = 'W', x = 'X', y = 'Y', z = 'Z',
    n0 = '0', n1 = '1', n2 = '2', n3 = '3', n4 = '4',
    n5 = '5', n6 = '6', n7 = '7', n8 = '8', n9 = '9',
    other = 255,
};

pub const Event = struct {
    kind: EventKind,
    x: f32 = 0,
    y: f32 = 0,
    wheel: f32 = 0,
    key: Key = .other,
    char: u21 = 0,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    /// Set by an app handler during buildUi so other panels ignore this key event.
    consumed: bool = false,
};

/// Custom canvas drawing callback executed during endFrame inside the node's clip rect.
pub const CustomDrawFn = *const fn (cnv: *Canvas, ctx: *Context, rect: Rect, user: ?*anyopaque) void;

pub fn hashId(seed: Id, key: []const u8) Id {
    var h: u64 = seed ^ 0x9e3779b97f4a7c15;
    for (key) |b| {
        h ^= @as(u64, b) * 0x9e3779b1;
        h = std.math.rotl(u64, h, 11) +% 0x517cc1b727220a95;
    }
    return h;
}

pub const Direction = enum { row, column };
pub const SizeKind = enum { fixed, fit, grow };

pub const Dim = struct {
    kind: SizeKind = .fit,
    value: f32 = 0,
    min: f32 = 0,
    max: f32 = 1e9,

    pub fn px(v: f32) Dim {
        return .{ .kind = .fixed, .value = v, .min = v, .max = v };
    }
    pub fn fit() Dim {
        return .{};
    }
    pub fn grow() Dim {
        return .{ .kind = .grow };
    }
};

pub const Padding = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn all(v: f32) Padding {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }
    pub fn xy(x: f32, y: f32) Padding {
        return .{ .left = x, .right = x, .top = y, .bottom = y };
    }
};

pub const Align = enum { start, center, end, stretch };

pub const BoxStyle = struct {
    dir: Direction = .column,
    w: Dim = .fit(),
    h: Dim = .fit(),
    pad: Padding = .{},
    gap: f32 = 0,
    align_items: Align = .start,
    bg: ?Color = null,
    border: ?Color = null,
    border_width: f32 = 1,
    radius: f32 = 0,
    clip: bool = false,
    shadow: bool = false,
};

pub const PaintCmd = union(enum) {
    rect: struct { r: Rect, radius: f32, col: Color },
    border: struct { r: Rect, radius: f32, width: f32, col: Color },
    gradient: struct { r: Rect, radius: f32, top: Color, bottom: Color },
    shadow: struct { r: Rect, radius: f32, blur: f32, oy: f32, col: render.Rgba },
    circle: struct { cx: f32, cy: f32, r: f32, col: render.Rgba },
    line: struct { x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: render.Rgba },
    text: struct { x: f32, y: f32, s: []const u8, size: f32, col: Color, bold: bool },
    widget_bg: struct { node_rect_relative: bool = true, kind: WidgetVisual },
    custom_draw: struct { draw: CustomDrawFn, user: ?*anyopaque = null },
};

/// Widgets store a deferred visual spec that is painted after layout using the
/// widget's computed rect. This lets widget functions be one-liners that don't
/// care about exact coordinates.
pub const WidgetVisual = union(enum) {
    button: struct { label: []const u8, kind: ButtonStyleKind, enabled: bool, wd: State },
    icon_button: struct { icon: IconKind, kind: ButtonStyleKind, enabled: bool, wd: State },
    toggle: struct { label: []const u8, value: bool, wd: State },
    checkbox: struct { label: []const u8, value: bool, wd: State },
    slider: struct { label: []const u8, value: f32, min: f32, max: f32, step: f32, show_value: bool, wd: State },
    text_field: struct { placeholder: []const u8, buffer: *const TextBuffer, cursor: usize, anchor: usize, wd: State },
    progress: struct { value: f32, max: f32 },
    separator: struct { vertical: bool },
    label: struct { text: []const u8, size: f32, col: ?Color, bold: bool },
    mono_label: struct { text: []const u8, size: f32, col: Color },
    panel: struct { title: []const u8, wd_unused: bool = false },
};

pub const ButtonStyleKind = enum { normal, accent, danger, ghost };
pub const IconKind = enum { play, pause, stop, rewind, loop };

pub const State = struct {
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,
    clicked: bool = false,
    changed: bool = false,
    cursor: usize = 0,
    anchor: usize = 0,
    rect: Rect = .init(0, 0, 0, 0), // last laid-out rect (screen coords)
    clip: Rect = .init(0, 0, 1e6, 1e6),
    just_pressed: bool = false,
    just_released: bool = false,
    right_clicked: bool = false,
    middle_clicked: bool = false,
    press_x: f32 = 0,
    press_y: f32 = 0,
    local_x: f32 = 0,
    local_y: f32 = 0,
};

pub const Node = struct {
    style: BoxStyle = .{},
    rect: Rect = .init(0, 0, 0, 0),
    clip_rect: Rect = .init(0, 0, 0, 0),
    measured_w: f32 = 0,
    measured_h: f32 = 0,
    parent: ?usize = null,
    first_child: ?usize = null,
    last_child: ?usize = null,
    next_sibling: ?usize = null,
    cmds: std.ArrayListUnmanaged(PaintCmd) = .empty,
    widget_id: ?Id = null,
    visual: ?WidgetVisual = null,
    is_overlay: bool = false,
};

pub const TextFilter = fn (u21) bool;

pub const TextBuffer = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    filter: ?*const TextFilter = null,
    max_len: usize = 512,

    pub fn init(alloc: std.mem.Allocator, initial: []const u8) TextBuffer {
        var t = TextBuffer{ .alloc = alloc };
        t.setText(initial);
        return t;
    }

    pub fn deinit(self: *TextBuffer) void {
        self.buf.deinit(self.alloc);
    }

    pub fn text(self: *const TextBuffer) []const u8 {
        return self.buf.items;
    }

    pub fn setText(self: *TextBuffer, s: []const u8) void {
        self.buf.clearRetainingCapacity();
        for (s) |ch| {
            if (ch >= 0x20 and ch != 0x7f) self.buf.append(self.alloc, ch) catch {};
        }
    }
};

const Meta = struct {
    rect: Rect = .init(0, 0, 0, 0),
    clip: Rect = .init(0, 0, 1e6, 1e6),
    kind: WidgetKind,
    enabled: bool,
    focusable: bool,
    binding: Binding,
};

pub const WidgetKind = enum { button, text_field, slider, toggle, checkbox, none, custom };

pub const Binding = union(enum) {
    none,
    toggle: *bool,
    slider: struct { value: *f32, min: f32, max: f32, step: f32 },
    text: *TextBuffer,
};

pub const Context = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    theme: Theme,
    scale: f32 = 1.0,
    fonts: text_mod.Text,

    nodes: std.ArrayListUnmanaged(Node) = .empty,
    parent_stack: std.ArrayListUnmanaged(usize) = .empty,
    root_idx: usize = 0,
    overlay_idx: ?usize = null,

    states: std.AutoHashMapUnmanaged(Id, State) = .empty,
    metas: std.AutoHashMapUnmanaged(Id, Meta) = .empty,
    meta_order: std.ArrayListUnmanaged(Id) = .empty,
    key_hook: ?*const fn (*Context, Event) bool = null,
    focus_order: std.ArrayListUnmanaged(Id) = .empty,

    events: std.ArrayListUnmanaged(Event) = .empty,
    /// True while a non-text-field numeric/custom input owns keyboard focus (e.g. BPM card).
    text_input_active: bool = false,
    /// Detected monitor refresh rate in Hz (drives vsync frame pacing).
    refresh_hz: f32 = 60,
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    mouse_down: bool = false,
    mouse_shift: bool = false,
    middle_down: bool = false,
    right_down: bool = false,
    active_id: Id = 0,
    focus_id: Id = 0,
    next_auto_id: Id = 1,
    time_ms: u64 = 0,

    // clipboard callbacks (default: internal memory clipboard)
    clipboard_get: ?*const fn (*Context) ?[]const u8 = null,
    clipboard_set: ?*const fn (*Context, []const u8) void = null,
    internal_clip: std.ArrayListUnmanaged(u8) = .empty,
    changed_ids: std.ArrayListUnmanaged(Id) = .empty,
    key_events: std.ArrayListUnmanaged(Event) = .empty,
    dispatching_id: Id = 0,

    pub fn init(alloc: std.mem.Allocator) Context {
        return .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .theme = Theme.dark(),
            .fonts = text_mod.Text.init(alloc),
        };
    }

    pub fn deinit(self: *Context) void {
        for (self.nodes.items) |*n| n.cmds.deinit(self.alloc);
        self.nodes.deinit(self.alloc);
        self.parent_stack.deinit(self.alloc);
        self.states.deinit(self.alloc);
        self.metas.deinit(self.alloc);
        self.meta_order.deinit(self.alloc);
        self.focus_order.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.internal_clip.deinit(self.alloc);
        self.changed_ids.deinit(self.alloc);
        self.key_events.deinit(self.alloc);
        self.arena.deinit();
        self.fonts.deinit();
    }

    pub fn setTheme(self: *Context, t: Theme) void {
        self.theme = t;
    }

    pub fn s(self: *Context, v: f32) f32 {
        return v * self.scale;
    }

    pub fn fa(self: *Context) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn pushEvent(self: *Context, ev: Event) void {
        self.events.append(self.alloc, ev) catch {};
    }

    pub fn setClipboardText(self: *Context, txt: []const u8) void {
        self.internal_clip.clearRetainingCapacity();
        self.internal_clip.appendSlice(self.alloc, txt) catch {};
    }

    fn getClipboard(self: *Context) []const u8 {
        if (self.clipboard_get) |cb| {
            if (cb(self)) |t| return t;
        }
        return self.internal_clip.items;
    }

    fn setClipboard(self: *Context, txt: []const u8) void {
        if (self.clipboard_set) |cb| {
            cb(self, txt);
            return;
        }
        self.setClipboardText(txt);
    }

    fn clearFlags(self: *Context) void {
        var it = self.states.valueIterator();
        while (it.next()) |d| {
            d.clicked = false;
            d.changed = false;
            d.just_pressed = false;
            d.just_released = false;
            d.right_clicked = false;
            d.middle_clicked = false;
        }
    }

    pub fn beginFrame(self: *Context, width: f32, height: f32) void {
        // clear flags produced by the previous frame's dispatch BEFORE new input
        self.clearFlags();
        // 1. dispatch input against last frame's layout
        // NOTE: keep key_events until endFrame so App.buildUi can handle global shortcuts!
        self.dispatchEvents();
        self.events.clearRetainingCapacity();
        self.metas.clearRetainingCapacity();
        self.meta_order.clearRetainingCapacity();

        // 2. reset per-frame scene storage
        for (self.nodes.items) |*n| n.cmds.deinit(self.alloc);
        self.nodes.clearRetainingCapacity();
        self.parent_stack.clearRetainingCapacity();
        self.focus_order.clearRetainingCapacity();
        self.overlay_idx = null;
        self.next_auto_id = 1;
        _ = self.arena.reset(.retain_capacity);

        self.root_idx = self.addNode(.{
            .dir = .column,
            .w = .{ .kind = .fixed, .value = width / self.scale },
            .h = .{ .kind = .fixed, .value = height / self.scale },
            .pad = .{},
            .gap = 10,
            .bg = self.theme.bg,
        });
        self.current_parent_reset(self.root_idx);
    }

    fn current_parent_reset(self: *Context, idx: usize) void {
        self.parent_stack.clearRetainingCapacity();
        self.parent_stack.append(self.alloc, idx) catch {};
    }

    fn addNode(self: *Context, style: BoxStyle) usize {
        const idx = self.nodes.items.len;
        self.nodes.append(self.alloc, .{ .style = style }) catch @panic("OOM");
        if (self.parent_stack.items.len > 0) {
            const p = self.parent_stack.items[self.parent_stack.items.len - 1];
            self.nodes.items[idx].parent = p;
            if (self.nodes.items[p].last_child) |lc| {
                self.nodes.items[lc].next_sibling = idx;
            } else {
                self.nodes.items[p].first_child = idx;
            }
            self.nodes.items[p].last_child = idx;
        }
        return idx;
    }

    pub fn beginBox(self: *Context, style: BoxStyle) usize {
        const idx = self.addNode(style);
        self.parent_stack.append(self.alloc, idx) catch {};
        return idx;
    }

    pub fn closeBox(self: *Context) void {
        if (self.parent_stack.items.len > 1) _ = self.parent_stack.pop();
    }

    pub fn currentNode(self: *Context) usize {
        return self.parent_stack.items[self.parent_stack.items.len - 1];
    }

    pub fn beginOverlay(self: *Context) void {
        self.parent_stack.clearRetainingCapacity();
        const idx = self.addNode(.{
            .dir = .column,
            .w = .px(self.nodes.items[self.root_idx].style.w.value),
            .h = .px(self.nodes.items[self.root_idx].style.h.value),
        });
        self.nodes.items[idx].is_overlay = true;
        self.overlay_idx = idx;
        self.parent_stack.append(self.alloc, idx) catch {};
    }

    pub fn endOverlay(self: *Context) void {
        self.current_parent_reset(self.root_idx);
    }

    pub fn nodeRect(self: *Context, idx: usize) Rect {
        return self.nodes.items[idx].rect;
    }

    pub fn stateOf(self: *Context, id: Id) State {
        return self.states.get(id) orelse .{};
    }

    pub fn setFocus(self: *Context, id: Id) void {
        self.focus_id = id;
    }

    pub fn autoId(self: *Context) Id {
        self.next_auto_id +%= 1;
        return self.next_auto_id *% 0x9e3779b97f4a7c15;
    }

    /// Register an interactive widget for state tracking & input next frame.
    pub fn registerWidget(self: *Context, id: Id, kind: WidgetKind, enabled: bool, focusable: bool, binding: Binding, initial_cursor: usize) void {
        const gop = self.states.getOrPut(self.alloc, id) catch @panic("OOM");
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .cursor = initial_cursor, .anchor = initial_cursor };
        }
        if (kind == .text_field) {
            // clamp cursor/anchor into valid utf8 boundaries
            const blen = binding.text.buf.items.len;
            if (gop.value_ptr.cursor > blen) gop.value_ptr.cursor = blen;
            if (gop.value_ptr.anchor > blen) gop.value_ptr.anchor = blen;
        } else if (kind == .slider and self.focus_id == id) {
            self.focus_id = 0;
        }
        if (!self.metas.contains(id)) self.meta_order.append(self.alloc, id) catch {};
        self.metas.put(self.alloc, id, .{
            .rect = gop.value_ptr.rect,
            .clip = gop.value_ptr.clip,
            .kind = kind,
            .enabled = enabled,
            .focusable = focusable,
            .binding = binding,
        }) catch {};
        gop.value_ptr.focused = (self.focus_id == id and enabled and kind != .slider);
        if (focusable and enabled and kind != .slider) {
            self.focus_order.append(self.alloc, id) catch {};
        }
    }

    pub fn attachVisual(self: *Context, node_idx: usize, id: ?Id, v: WidgetVisual) void {
        self.nodes.items[node_idx].visual = v;
        self.nodes.items[node_idx].widget_id = id;
    }

    /// Attach a custom drawing callback to a node; runs inside clip rect at endFrame.
    pub fn attachCustomDraw(self: *Context, node_idx: usize, draw: CustomDrawFn, user: ?*anyopaque) void {
        self.nodes.items[node_idx].cmds.append(self.alloc, .{ .custom_draw = .{ .draw = draw, .user = user } }) catch {};
    }

    /// Register an interactive canvas area with custom drag/press handling by the caller.
    pub fn customArea(self: *Context, id: Id, style: BoxStyle) State {
        self.registerWidget(id, .custom, true, true, .none, 0);
        const idx = self.beginBox(style);
        self.closeBox();
        self.nodes.items[idx].widget_id = id;
        self.nodes.items[idx].clip_rect = self.nodes.items[idx].rect;
        return self.stateOf(id);
    }

    // ================= endFrame =================

    pub fn endFrame(self: *Context, cnv: *Canvas) void {
        const root_w: f32 = @floatFromInt(cnv.width);
        const root_h: f32 = @floatFromInt(cnv.height);
        const full = Rect.init(0, 0, root_w, root_h);
        _ = self.measureNode(self.root_idx, root_w, root_h);
        self.layoutNode(self.root_idx, full, full);
        if (self.overlay_idx) |oi| {
            _ = self.measureNode(oi, root_w, root_h);
            self.layoutNode(oi, full, full);
        }

        // write back laid-out rects to persistent state for next frame's input
        for (self.nodes.items) |n| {
            if (n.widget_id) |id| {
                if (self.states.getPtr(id)) |d| {
                    d.rect = n.rect;
                    d.clip = n.clip_rect;
                }
                if (self.metas.getPtr(id)) |m| {
                    m.rect = n.rect;
                    m.clip = n.clip_rect;
                }
            }
        }
        // set clip for custom widgets' states to their own rect
        for (self.nodes.items) |n| {
            if (n.widget_id) |wid| {
                if (self.findMeta(wid)) |m| {
                    if (m.kind == .custom) {
                        if (self.states.getPtr(wid)) |d| d.clip = n.clip_rect;
                    }
                }
            }
        }

        // Skip full-screen clear when a full-canvas opaque background will overwrite it.
        var skip_clear = false;
        if (self.nodes.items[self.root_idx].first_child) |ci| {
            const n = self.nodes.items[ci];
            if (n.style.bg != null and n.style.radius == 0 and n.rect.w >= root_w and n.rect.h >= root_h) {
                skip_clear = true;
            }
        }
        if (!skip_clear) cnv.clear(self.theme.bg);
        self.renderNode(cnv, self.root_idx);
        if (self.overlay_idx) |oi| self.renderNode(cnv, oi);

        // clean focus if focused widget disappeared
        if (self.focus_id != 0) {
            if (!self.metas.contains(self.focus_id)) self.focus_id = 0;
        }
        self.key_events.clearRetainingCapacity();
    }

    // ================= Flex layout =================

    fn measureNode(self: *Context, idx: usize, avail_w: f32, avail_h: f32) [2]f32 {
        const st = self.nodes.items[idx].style;
        const pad_w = self.s(st.pad.left + st.pad.right);
        const pad_h = self.s(st.pad.top + st.pad.bottom);
        const min_w = self.s(st.w.min);
        const min_h = self.s(st.h.min);
        const max_w = self.s(st.w.max);
        const max_h = self.s(st.h.max);
        if (self.nodes.items[idx].first_child == null and self.nodes.items[idx].visual == null) {
            const mw = std.math.clamp(if (st.w.kind == .fixed) self.s(st.w.value) else 0, min_w, max_w);
            const mh = std.math.clamp(if (st.h.kind == .fixed) self.s(st.h.value) else 0, min_h, max_h);
            self.nodes.items[idx].measured_w = mw;
            self.nodes.items[idx].measured_h = mh;
            return .{ mw, mh };
        }

        // intrinsic size of leaf with visual
        var intrinsic_w: f32 = 0;
        var intrinsic_h: f32 = 0;
        var n_children: usize = 0;
        if (self.nodes.items[idx].visual) |v| {
            const sz = self.visualIntrinsic(v, st);
            intrinsic_w = sz[0] + pad_w;
            intrinsic_h = sz[1] + pad_h;
        } else {
            var c = self.nodes.items[idx].first_child;
            while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
                const cst = self.nodes.items[ci].style;
                const aw: f32 = if (cst.w.kind == .fixed) self.s(cst.w.value) else avail_w;
                const ah: f32 = if (cst.h.kind == .fixed) self.s(cst.h.value) else avail_h;
                const sz = self.measureNode(ci, aw, ah);
                n_children += 1;
                if (st.dir == .row) {
                    if (cst.w.kind != .grow) intrinsic_w += sz[0];
                    intrinsic_h = @max(intrinsic_h, sz[1]);
                } else {
                    if (cst.h.kind != .grow) intrinsic_h += sz[1];
                    intrinsic_w = @max(intrinsic_w, sz[0]);
                }
            }
            if (n_children > 1) {
                const g = self.s(st.gap) * @as(f32, @floatFromInt(n_children - 1));
                if (st.dir == .row) intrinsic_w += g else intrinsic_h += g;
            }
            intrinsic_w += pad_w;
            intrinsic_h += pad_h;
        }

        var mw: f32 = switch (st.w.kind) {
            .fixed => self.s(st.w.value),
            .fit => intrinsic_w,
            .grow => @min(avail_w, @max(intrinsic_w, min_w)),
        };
        var mh: f32 = switch (st.h.kind) {
            .fixed => self.s(st.h.value),
            .fit => intrinsic_h,
            .grow => @min(avail_h, @max(intrinsic_h, min_h)),
        };
        mw = std.math.clamp(mw, min_w, max_w);
        mh = std.math.clamp(mh, min_h, max_h);
        self.nodes.items[idx].measured_w = mw;
        self.nodes.items[idx].measured_h = mh;
        return .{ mw, mh };
    }

    fn visualIntrinsic(self: *Context, v: WidgetVisual, st: BoxStyle) [2]f32 {
        const t = self.theme;
        switch (v) {
            .button => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), true);
                return .{ w + self.s(22), self.s(t.button_h) };
            },
            .icon_button => {
                return .{ 0, 0 }; // size is fixed by BoxStyle
            },
            .toggle => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), false);
                return .{ self.s(36) + (if (w > 0) w + self.s(8) else 0), self.s(22) };
            },
            .checkbox => |b| {
                const w = self.fonts.measure(b.label, self.s(t.font_md), false);
                return .{ self.s(20) + (if (w > 0) w + self.s(8) else 0), self.s(22) };
            },
            .slider => |sl| {
                const h: f32 = if (sl.label.len > 0) self.s(36) else self.s(22);
                return .{ self.s(140), h };
            },
            .text_field => {
                return .{ self.s(180), self.s(32) };
            },
            .progress => return .{ self.s(120), self.s(8) },
            .separator => |sp| {
                return if (sp.vertical) .{ self.s(1), self.s(24) } else .{ self.s(100), self.s(1) };
            },
            .label => |l| {
                const w = self.fonts.measure(l.text, self.s(l.size), l.bold);
                return .{ w, self.fonts.lineHeight(self.s(l.size), l.bold) };
            },
            .mono_label => |l| {
                const w = self.fonts.measureMono(l.text, self.s(l.size));
                return .{ w, self.fonts.lineHeight(self.s(l.size), false) };
            },
            .panel => |p| {
                return .{ self.s(200), if (p.title.len > 0) self.s(32) else self.s(16) };
            },
        }
        _ = st;
    }

    fn layoutNode(self: *Context, idx: usize, r: Rect, parent_clip: Rect) void {
        const st = self.nodes.items[idx].style;
        self.nodes.items[idx].rect = r;
        const self_clip = r.intersect(parent_clip);
        self.nodes.items[idx].clip_rect = self_clip;
        const child_clip = if (st.clip) self_clip else parent_clip;
        if (self.nodes.items[idx].first_child == null) return;

        const ix = r.x + self.s(st.pad.left);
        const iy = r.y + self.s(st.pad.top);
        const iw = @max(0, r.w - self.s(st.pad.left + st.pad.right));
        const ih = @max(0, r.h - self.s(st.pad.top + st.pad.bottom));

        var fixed_main: f32 = 0;
        var grow_count: f32 = 0;
        var count: usize = 0;
        var c = self.nodes.items[idx].first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            count += 1;
            if (st.dir == .row) {
                if (self.nodes.items[ci].style.w.kind == .grow) grow_count += 1 else fixed_main += self.nodes.items[ci].measured_w;
            } else {
                if (self.nodes.items[ci].style.h.kind == .grow) grow_count += 1 else fixed_main += self.nodes.items[ci].measured_h;
            }
        }
        const gaps = if (count > 1) self.s(st.gap) * @as(f32, @floatFromInt(count - 1)) else 0;
        const main_avail = if (st.dir == .row) iw else ih;
        const grow_unit: f32 = if (grow_count > 0) @max(0, main_avail - fixed_main - gaps) / grow_count else 0;

        var cursor: f32 = 0;
        c = self.nodes.items[idx].first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            const cst = self.nodes.items[ci].style;
            var cw: f32 = 0;
            var ch: f32 = 0;
            if (st.dir == .row) {
                cw = switch (cst.w.kind) {
                    .fixed => self.s(cst.w.value),
                    .fit => self.nodes.items[ci].measured_w,
                    .grow => std.math.clamp(grow_unit, self.s(cst.w.min), self.s(cst.w.max)),
                };
                ch = switch (cst.h.kind) {
                    .fixed => self.s(cst.h.value),
                    .fit => self.nodes.items[ci].measured_h,
                    .grow => ih,
                };
            } else {
                ch = switch (cst.h.kind) {
                    .fixed => self.s(cst.h.value),
                    .fit => self.nodes.items[ci].measured_h,
                    .grow => std.math.clamp(grow_unit, self.s(cst.h.min), self.s(cst.h.max)),
                };
                cw = switch (cst.w.kind) {
                    .fixed => self.s(cst.w.value),
                    .fit => self.nodes.items[ci].measured_w,
                    .grow => iw,
                };
            }

            const cross_avail = if (st.dir == .row) ih else iw;
            const cross_size = if (st.dir == .row) ch else cw;
            var cross_off: f32 = 0;
            switch (st.align_items) {
                .stretch => {
                    if (st.dir == .row) ch = cross_avail else cw = cross_avail;
                },
                .start => {},
                .center => cross_off = @max(0, (cross_avail - cross_size) * 0.5),
                .end => cross_off = @max(0, cross_avail - cross_size),
            }

            const cx = if (st.dir == .row) ix + cursor else ix + cross_off;
            const cy = if (st.dir == .row) iy + cross_off else iy + cursor;
            self.layoutNode(ci, Rect.init(cx, cy, cw, ch), child_clip);
            if (st.dir == .row) cursor += cw + self.s(st.gap) else cursor += ch + self.s(st.gap);
        }
    }

    // ================= input dispatch =================

    fn findMeta(self: *Context, id: Id) ?Meta {
        return self.metas.get(id);
    }

    fn hitTest(self: *Context, x: f32, y: f32) ?Id {
        // Traverse in widget registration (paint) order, topmost (last drawn) wins.
        var i = self.meta_order.items.len;
        while (i > 0) {
            i -= 1;
            const id = self.meta_order.items[i];
            if (self.metas.get(id)) |m| {
                if (!m.enabled) continue;
                const r = m.rect.intersect(m.clip);
                if (r.contains(x, y)) return id;
            }
        }
        return null;
    }

    fn dispatchEvents(self: *Context) void {
        self.changed_ids.clearRetainingCapacity();
        self.key_events.clearRetainingCapacity();
        // keyboard & mouse events processed in order
        for (self.events.items) |ev| {
            switch (ev.kind) {
                .mouse_move => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    if (self.mouse_down and self.active_id != 0) {
                        self.dispatching_id = self.active_id;
                        if (self.findMeta(self.active_id)) |m| {
                            if (m.kind == .slider and m.enabled) self.dragSlider(m, ev.x);
                            if (m.kind == .custom and m.enabled) {
                                if (self.states.getPtr(self.active_id)) |d| {
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                }
                            }
                        }
                    }
                },
                .mouse_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.mouse_down = true;
                    self.mouse_shift = ev.shift;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        self.dispatching_id = id;
                        const m = self.findMeta(id).?;
                        self.active_id = id;
                        self.focus_id = if (m.focusable) id else 0;
                        if (m.kind == .slider) self.dragSlider(m, ev.x);
                        if (m.kind == .text_field) self.placeCaret(id, m, ev.x, ev.shift);
                        if (m.kind == .custom) {
                            if (self.states.getPtr(id)) |d| {
                                d.just_pressed = true;
                                d.press_x = ev.x - m.rect.x;
                                d.press_y = ev.y - m.rect.y;
                                d.local_x = d.press_x;
                                d.local_y = d.press_y;
                            }
                        }
                    } else {
                        self.active_id = 0;
                        self.focus_id = 0;
                    }
                },
                .key_up => {
                    self.key_events.append(self.alloc, ev) catch {};
                },
                .right_up => {
                    self.right_down = false;
                },
                .middle_up => {
                    self.middle_down = false;
                },
                .middle_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.middle_down = true;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        if (self.findMeta(id)) |m| {
                            if (m.kind == .custom) {
                                if (self.states.getPtr(id)) |d| {
                                    d.middle_clicked = true;
                                    d.press_x = ev.x - m.rect.x;
                                    d.press_y = ev.y - m.rect.y;
                                    d.local_x = d.press_x;
                                    d.local_y = d.press_y;
                                }
                            }
                        }
                    }
                },
                .right_down => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.right_down = true;
                    self.mouse_shift = ev.shift;
                    if (self.hitTest(ev.x, ev.y)) |id| {
                        if (self.findMeta(id)) |m| {
                            if (m.kind == .custom) {
                                if (self.states.getPtr(id)) |d| {
                                    d.right_clicked = true;
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                    d.press_x = d.local_x;
                                    d.press_y = d.local_y;
                                }
                            }
                        }
                    }
                },
                .mouse_up => {
                    self.mouse_x = ev.x;
                    self.mouse_y = ev.y;
                    self.mouse_down = false;
                    if (self.active_id != 0) {
                        self.dispatching_id = self.active_id;
                        if (self.findMeta(self.active_id)) |m| {
                            const r = m.rect.intersect(m.clip);
                            if (m.enabled and r.contains(ev.x, ev.y)) {
                                self.activateWidget(self.active_id, m);
                            }
                            if (m.kind == .custom) {
                                if (self.states.getPtr(self.active_id)) |d| {
                                    d.just_released = true;
                                    d.local_x = ev.x - m.rect.x;
                                    d.local_y = ev.y - m.rect.y;
                                }
                            }
                        }
                    }
                    self.active_id = 0;
                },
                .wheel, .hwheel => {
                    self.key_events.append(self.alloc, ev) catch {};
                    // Never hijack wheel for piano roll / timeline scrolling!
                    // Only adjust slider on Alt+wheel while actively hovered.
                    if (ev.alt and self.active_id == 0 and self.focus_id != 0) {
                        if (self.findMeta(self.focus_id)) |m| {
                            if (m.kind == .slider and m.binding == .slider and m.rect.contains(self.mouse_x, self.mouse_y)) {
                                const b = m.binding.slider;
                                self.setSlider(m, b.value, b.value.* + @as(f32, if (ev.wheel > 0) 1 else -1) * b.step * 4);
                            }
                        }
                    }
                },
                .key_down => {
                    self.key_events.append(self.alloc, ev) catch {};
                    if (self.key_hook) |hook| {
                        if (hook(self, ev)) {
                            self.key_events.items[self.key_events.items.len - 1].consumed = true;
                            continue;
                        }
                    }
                    if (ev.key == .tab) {
                        self.tabFocus(ev.shift);
                    } else if (ev.key == .escape) {
                        self.focus_id = 0;
                    } else if (self.focus_id != 0) {
                        self.dispatching_id = self.focus_id;
                        if (self.findMeta(self.focus_id)) |m| {
                            if (!m.enabled) continue;
                            switch (m.kind) {
                                .text_field => self.handleTextKey(m, ev),
                                .button, .toggle, .checkbox => {
                                    // Only Enter activates focused button via keyboard; Space is reserved for transport play/pause
                                    if (ev.key == .enter and !ev.ctrl and !ev.alt) self.activateWidget(self.focus_id, m);
                                },
                                .slider => {
                                    if (m.binding == .slider) {
                                        const b = m.binding.slider;
                                        if (ev.key == .left or ev.key == .down) self.setSlider(m, b.value, b.value.* - b.step);
                                        if (ev.key == .right or ev.key == .up) self.setSlider(m, b.value, b.value.* + b.step);
                                    }
                                },
                                else => {},
                            }
                        }
                    }
                },
                .char => {
                    self.key_events.append(self.alloc, ev) catch {};
                    if (self.focus_id != 0) {
                        self.dispatching_id = self.focus_id;
                        if (self.findMeta(self.focus_id)) |m| {
                            if (m.kind == .text_field and m.enabled and m.binding == .text) {
                                self.insertChar(m, ev.char);
                            }
                        }
                    }
                },
            }
        }

        // update per-widget flags
        var it = self.metas.iterator();
        while (it.next()) |entry| {
            const m = entry.value_ptr.*;
            if (self.states.getPtr(entry.key_ptr.*)) |d| {
                const r = m.rect.intersect(m.clip);
                d.hovered = m.enabled and r.contains(self.mouse_x, self.mouse_y);
                d.pressed = m.enabled and self.mouse_down and self.active_id == entry.key_ptr.*;
                d.focused = m.enabled and self.focus_id == entry.key_ptr.*;
            }
        }
        for (self.changed_ids.items) |cid| {
            if (self.states.getPtr(cid)) |d| d.changed = true;
        }
    }

    fn markChanged(self: *Context, id: Id) void {
        for (self.changed_ids.items) |existing| {
            if (existing == id) return;
        }
        self.changed_ids.append(self.alloc, id) catch {};
    }

    fn tabFocus(self: *Context, backwards: bool) void {
        // walk registered focusables in deterministic build order: collect from metas? use last frame's focus_order
        // focus_order was cleared in beginFrame AFTER dispatch, so it still holds previous frame's order
        const list = self.focus_order.items;
        if (list.len == 0) return;
        var cur: ?usize = null;
        for (list, 0..) |fid, i| {
            if (fid == self.focus_id) cur = i;
        }
        if (cur) |ci| {
            const n = list.len;
            self.focus_id = if (backwards) list[(ci + n - 1) % n] else list[(ci + 1) % n];
        } else {
            self.focus_id = list[0];
        }
    }

    fn activateWidget(self: *Context, id: Id, m: Meta) void {
        const d = self.states.getPtr(id) orelse return;
        switch (m.kind) {
            .button => d.clicked = true,
            .toggle, .checkbox => {
                d.clicked = true;
                if (m.binding == .toggle) {
                    m.binding.toggle.* = !m.binding.toggle.*;
                    d.changed = true;
                }
            },
            else => {},
        }
    }

    fn setSlider(self: *Context, m: Meta, ptr: *f32, v: f32) void {
        const next = std.math.clamp(v, m.binding.slider.min, m.binding.slider.max);
        if (ptr.* != next) {
            ptr.* = next;
            self.markChanged(self.dispatching_id);
        }
    }

    fn dragSlider(self: *Context, m: Meta, mx: f32) void {
        if (m.binding != .slider) return;
        const b = m.binding.slider;
        // Match visual track rect: slider label occupies top ~20 logical px and side inset ~7px
        const inset = self.s(if (m.kind == .slider) 7 else 0);
        const r_x = m.rect.x + inset;
        const r_w = @max(1, m.rect.w - inset * 2);
        if (r_w <= 0) return;
        const t = std.math.clamp((mx - r_x) / r_w, 0, 1);
        const raw = b.min + t * (b.max - b.min);
        const stepped = if (b.step > 0) std.math.round(raw / b.step) * b.step else raw;
        b.value.* = std.math.clamp(stepped, b.min, b.max);
        self.markChanged(self.dispatching_id);
    }

    fn placeCaret(self: *Context, id: Id, m: Meta, mx: f32, shift: bool) void {
        if (m.binding != .text) return;
        const tb = m.binding.text;
        const r = m.rect.intersect(m.clip);
        const pad = self.s(8);
        const avail = @max(1, r.w - pad * 2);
        const txt = tb.text();
        const d = self.states.getPtr(id) orelse return;
        const before_w = self.fonts.measure(txt[0..@min(d.cursor, txt.len)], self.s(self.theme.font_md), false);
        const scroll_off: f32 = if (before_w > avail) before_w - avail else 0;
        const target_x = mx - (r.x + pad) + scroll_off;

        var x: f32 = 0;
        var i: usize = 0;
        var best: usize = txt.len;
        while (i < txt.len) {
            const l = std.unicode.utf8ByteSequenceLength(txt[i]) catch 1;
            const end = @min(txt.len, i + l);
            const w = self.fonts.measure(txt[i..end], self.s(self.theme.font_md), false);
            if (target_x <= x + w * 0.5) {
                best = i;
                break;
            }
            x += w;
            i = end;
        }
        d.cursor = best;
        if (!shift) d.anchor = best;
    }

    fn insertChar(self: *Context, m: Meta, cp: u21) void {
        if (cp < 32 or cp == 127) return;
        const tb = m.binding.text;
        if (tb.filter) |f| {
            if (!f(cp)) return;
        }
        const id = self.dispatching_id;
        const d = self.states.getPtr(id) orelse return;
        self.deleteSelection(tb, d);
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch return;
        if (tb.buf.items.len + n > tb.max_len) return;
        tb.buf.insertSlice(tb.alloc, d.cursor, tmp[0..n]) catch return;
        d.cursor += n;
        d.anchor = d.cursor;
        self.markChanged(id);
    }

    fn deleteSelection(_: *Context, tb: *TextBuffer, d: *State) void {
        if (d.cursor == d.anchor) return;
        const lo = @min(d.cursor, d.anchor);
        const hi = @max(d.cursor, d.anchor);
        const n = hi - lo;
        const end = @min(tb.buf.items.len, hi);
        const start = @min(tb.buf.items.len, lo);
        if (start < end) {
            // shift tail left
            const tail = tb.buf.items.len - end;
            std.mem.copyForwards(u8, tb.buf.items[start .. start + tail], tb.buf.items[end .. end + tail]);
            tb.buf.items.len -= n;
        }
        d.cursor = start;
        d.anchor = start;
        d.changed = true;
    }

    fn handleTextKey(self: *Context, m: Meta, ev: Event) void {
        if (m.binding != .text) return;
        const id = self.dispatching_id;
        const d = self.states.getPtr(id) orelse return;
        const tb = m.binding.text;
        const txt = tb.text();
        switch (ev.key) {
            .backspace => {
                if (d.cursor != d.anchor) {
                    self.deleteSelection(tb, d);
                } else if (d.cursor > 0) {
                    d.anchor = prevBoundary(txt, d.cursor);
                    self.deleteSelection(tb, d);
                }
            },
            .delete => {
                if (d.cursor != d.anchor) {
                    self.deleteSelection(tb, d);
                } else if (d.cursor < txt.len) {
                    d.anchor = nextBoundary(txt, d.cursor);
                    self.deleteSelection(tb, d);
                }
            },
            .left => {
                if (d.cursor != d.anchor and !ev.shift) {
                    d.cursor = @min(d.cursor, d.anchor);
                } else if (d.cursor > 0) {
                    d.cursor = prevBoundary(txt, d.cursor);
                }
                if (!ev.shift) d.anchor = d.cursor;
            },
            .right => {
                if (d.cursor != d.anchor and !ev.shift) {
                    d.cursor = @max(d.cursor, d.anchor);
                } else if (d.cursor < txt.len) {
                    d.cursor = nextBoundary(txt, d.cursor);
                }
                if (!ev.shift) d.anchor = d.cursor;
            },
            .home => {
                d.cursor = 0;
                if (!ev.shift) d.anchor = 0;
            },
            .end => {
                d.cursor = txt.len;
                if (!ev.shift) d.anchor = txt.len;
            },
            .enter => self.focus_id = 0,
            else => {
                if (ev.ctrl) {
                    switch (ev.key) {
                        .a => {
                            d.anchor = 0;
                            d.cursor = txt.len;
                        },
                        .c => {
                            if (d.cursor != d.anchor) {
                                const lo = @min(d.cursor, d.anchor);
                                const hi = @min(txt.len, @max(d.cursor, d.anchor));
                                self.setClipboard(txt[lo..hi]);
                            }
                        },
                        .x => {
                            if (d.cursor != d.anchor) {
                                const lo = @min(d.cursor, d.anchor);
                                const hi = @min(txt.len, @max(d.cursor, d.anchor));
                                self.setClipboard(txt[lo..hi]);
                                self.deleteSelection(tb, d);
                            }
                        },
                        .v => {
                            const clip = self.getClipboard();
                            self.deleteSelection(tb, d);
                            for (clip) |ch| {
                                if (ch < 0x20 or ch == 0x7f) continue;
                                if (tb.filter) |f| {
                                    if (!f(ch)) continue;
                                }
                                if (tb.buf.items.len >= tb.max_len) break;
                                tb.buf.insert(tb.alloc, d.cursor, ch) catch break;
                                d.cursor += 1;
                                d.anchor = d.cursor;
                            }
                            d.changed = true;
                        },
                        else => {},
                    }
                }
            },
        }
    }

    // ================= render =================

    fn renderNode(self: *Context, cnv: *Canvas, idx: usize) void {
        const node = &self.nodes.items[idx];
        const old_clip = cnv.clip;
        if (node.style.shadow) {
            cnv.dropShadow(node.rect, self.s(node.style.radius), self.s(18), self.s(6), render.withAlpha(0x000000, 0.35));
        }
        if (node.style.bg) |bg| cnv.fillRoundRect(node.rect, self.s(node.style.radius), bg);
        if (node.style.border) |bc| {
            cnv.strokeRoundRect(node.rect, self.s(node.style.radius), self.s(node.style.border_width), render.withAlpha(bc, 1.0));
        }
        cnv.setClip(node.clip_rect.intersect(old_clip));
        for (node.cmds.items) |cmd| self.execCmd(cnv, cmd, node.rect);
        if (node.visual) |v| self.paintVisual(cnv, v, node);
        var c = node.first_child;
        while (c) |ci| : (c = self.nodes.items[ci].next_sibling) {
            self.renderNode(cnv, ci);
        }
        cnv.setClip(old_clip);
    }

    fn execCmd(self: *Context, cnv: *Canvas, cmd: PaintCmd, node_rect: Rect) void {
        switch (cmd) {
            .rect => |c| cnv.fillRoundRect(c.r, c.radius, c.col),
            .border => |c| cnv.strokeRoundRect(c.r, c.radius, c.width, render.withAlpha(c.col, 1.0)),
            .gradient => |c| cnv.fillLinearGradient(c.r, c.radius, c.top, c.bottom),
            .shadow => |c| cnv.dropShadow(c.r, c.radius, c.blur, c.oy, c.col),
            .circle => |c| cnv.fillCircle(c.cx, c.cy, c.r, c.col),
            .line => |c| cnv.strokeLine(c.x0, c.y0, c.x1, c.y1, c.width, c.col),
            .text => |c| _ = self.fonts.draw(cnv, c.x, c.y, c.s, c.size, c.col, c.bold),
            .widget_bg => {},
            .custom_draw => |cd| cd.draw(cnv, self, node_rect, cd.user),
        }
    }

    fn paintVisual(self: *Context, cnv: *Canvas, v: WidgetVisual, node: *const Node) void {
        const t = self.theme;
        const r = node.rect;
        const sc = self.scale;
        switch (v) {
            .button => |b| {
                var bg: ?Color = null;
                var fg: Color = t.text_secondary;
                switch (b.kind) {
                    .normal => {
                        if (!b.enabled) {
                            fg = t.text_muted;
                        } else if (b.wd.pressed) {
                            bg = render.mixColor(t.bg, t.accent, 0.24);
                            fg = t.text;
                        } else if (b.wd.hovered) {
                            bg = render.mixColor(t.bg, t.accent, 0.14);
                            fg = t.text;
                        }
                    },
                    .accent => {
                        bg = if (!b.enabled) render.mixColor(t.bg, t.accent, 0.2) else if (b.wd.pressed) t.accent_pressed else if (b.wd.hovered) t.accent_hover else t.accent;
                        fg = 0xffffff;
                    },
                    .danger => {
                        bg = t.danger;
                        fg = 0xffffff;
                        if (b.wd.pressed) fg = 0xf0f0f0;
                    },
                    .ghost => {
                        if (b.wd.hovered and b.enabled) bg = render.mixColor(t.bg, t.accent, 0.12);
                        fg = if (b.wd.hovered and b.enabled) t.text else t.text_secondary;
                    },
                }
                if (bg) |c| cnv.fillRoundRect(r, self.s(t.radius_sm), c);
                _ = self.fonts.drawCentered(cnv, r, b.label, self.s(t.font_md), fg, b.kind == .accent);
            },
            .icon_button => |ib| {
                var bg: Color = 0x242e42; // dark-gray secondary control
                var fg: Color = 0xdbe4f7;
                switch (ib.kind) {
                    .accent => {
                        bg = if (ib.wd.pressed) t.accent_pressed else if (ib.wd.hovered) t.accent_hover else t.accent;
                        fg = 0xffffff;
                    },
                    .normal => {
                        if (ib.wd.pressed) bg = 0x303d58 else if (ib.wd.hovered) bg = 0x2c3850;
                    },
                    .danger => { bg = t.danger; fg = 0xffffff; },
                    .ghost => { bg = if (ib.wd.hovered) 0x242e42 else 0x1b2334; },
                }
                cnv.fillRoundRect(r, self.s(t.radius_sm), bg);
                const cx = r.centerX();
                const cy = r.centerY();
                const u = self.s(1.0);
                switch (ib.icon) {
                    .play => {
                        // Right-pointing play triangle
                        cnv.fillTriangle(
                            .{ .x = cx - 6 * u, .y = cy - 9 * u },
                            .{ .x = cx - 6 * u, .y = cy + 9 * u },
                            .{ .x = cx + 9 * u, .y = cy },
                            fg,
                        );
                    },
                    .pause => {
                        cnv.fillRect(Rect.init(cx - 7 * u, cy - 9 * u, 5 * u, 18 * u), fg);
                        cnv.fillRect(Rect.init(cx + 2 * u, cy - 9 * u, 5 * u, 18 * u), fg);
                    },
                    .stop => {
                        cnv.fillRoundRect(Rect.init(cx - 8 * u, cy - 8 * u, 16 * u, 16 * u), self.s(2), fg);
                    },
                    .rewind => {
                        // Bar + left-pointing triangle (jump to start)
                        cnv.fillRect(Rect.init(cx - 10 * u, cy - 9 * u, 3 * u, 18 * u), fg);
                        cnv.fillTriangle(
                            .{ .x = cx + 8 * u, .y = cy - 9 * u },
                            .{ .x = cx + 8 * u, .y = cy + 9 * u },
                            .{ .x = cx - 6 * u, .y = cy },
                            fg,
                        );
                    },
                    .loop => {
                        cnv.strokeRoundRect(Rect.init(cx - 10 * u, cy - 7 * u, 20 * u, 14 * u), 6 * u, 2 * u, render.withAlpha(fg, 1.0));
                        cnv.fillTriangle(
                            .{ .x = cx + 6 * u, .y = cy - 11 * u },
                            .{ .x = cx + 12 * u, .y = cy - 7 * u },
                            .{ .x = cx + 5 * u, .y = cy - 3 * u },
                            fg,
                        );
                    },
                }
            },
            .toggle => |tg| {
                const pill_w = self.s(36);
                const pill_h = self.s(20);
                const px = r.x;
                const py = r.y + (r.h - pill_h) * 0.5;
                const pill_r = Rect.init(px, py, pill_w, pill_h);
                const on = tg.value;
                const bg: Color = if (!on) t.border_strong else if (tg.wd.hovered) t.accent_hover else t.accent;
                cnv.fillRoundRect(pill_r, pill_h * 0.5, bg);
                const knob_r = pill_h - self.s(4);
                const kx = if (on) px + pill_w - knob_r - self.s(2) else px + self.s(2);
                cnv.fillCircle(kx + knob_r * 0.5, py + pill_h * 0.5, knob_r * 0.5, render.withAlpha(0xffffff, 1.0));
                if (tg.label.len > 0) {
                    _ = self.fonts.draw(cnv, px + pill_w + self.s(8), r.y + (r.h - self.fonts.lineHeight(self.s(t.font_md), false)) * 0.5, tg.label, self.s(t.font_md), t.text, false);
                }
            },
            .checkbox => |cb| {
                const box = self.s(18);
                const bx = r.x;
                const by = r.y + (r.h - box) * 0.5;
                const br = Rect.init(bx, by, box, box);
                const rad = self.s(4);
                cnv.fillRoundRect(br, rad, if (cb.value) t.accent else t.field);
                cnv.strokeRoundRect(br, rad, 1.2, render.withAlpha(if (cb.value) t.accent else t.border_strong, 1.0));
                if (cb.value) {
                    const cx = br.centerX();
                    const cy = br.centerY();
                    cnv.strokeLine(cx - self.s(4), cy, cx - self.s(1), cy + self.s(3.5), self.s(2), render.withAlpha(0xffffff, 1));
                    cnv.strokeLine(cx - self.s(1), cy + self.s(3.5), cx + self.s(4.5), cy - self.s(3), self.s(2), render.withAlpha(0xffffff, 1));
                }
                if (cb.label.len > 0) {
                    _ = self.fonts.draw(cnv, bx + box + self.s(8), r.y + (r.h - self.fonts.lineHeight(self.s(t.font_md), false)) * 0.5, cb.label, self.s(t.font_md), t.text, false);
                }
            },
            .slider => |sl| {
                var top_y = r.y;
                if (sl.label.len > 0) {
                    _ = self.fonts.draw(cnv, r.x, r.y, sl.label, self.s(t.font_sm), t.text_secondary, false);
                    if (sl.show_value) {
                        var buf: [32]u8 = undefined;
                        const vs = if (sl.step >= 1)
                            std.fmt.bufPrint(&buf, "{d:.0}", .{sl.value}) catch ""
                        else
                            std.fmt.bufPrint(&buf, "{d:.2}", .{sl.value}) catch "";
                        const vw = self.fonts.measure(vs, self.s(t.font_sm), false);
                        _ = self.fonts.draw(cnv, r.right() - vw, r.y, vs, self.s(t.font_sm), t.text, false);
                    }
                    top_y += self.s(20);
                }
                const inset = self.s(7);
                const track_h = self.s(4);
                const ty = top_y + self.s(7) - track_h * 0.5;
                const track = Rect.init(r.x + inset, ty, r.w - inset * 2, track_h);
                cnv.fillRoundRect(track, track_h * 0.5, 0x232d42);
                const ratio: f32 = if (sl.max > sl.min) std.math.clamp((sl.value - sl.min) / (sl.max - sl.min), 0, 1) else 0;
                const fill_w = (r.w - inset * 2) * ratio;
                if (fill_w > 1) cnv.fillRoundRect(Rect.init(r.x + inset, ty, fill_w, track_h), track_h * 0.5, t.accent);
                const knob_x = r.x + inset + fill_w;
                const knob_r = self.s(if (sl.wd.hovered or sl.wd.pressed) 7.5 else 6);
                cnv.fillCircle(knob_x, ty + track_h * 0.5, knob_r, render.withAlpha(if (sl.wd.pressed) t.accent_hover else 0xffffff, 1));
            },
            .text_field => |tf| {
                const rad = self.s(t.radius_sm);
                cnv.fillRoundRect(r, rad, t.field);
                const bcol: Color = if (tf.wd.focused) t.accent else if (tf.wd.hovered) t.border_strong else t.border;
                cnv.strokeRoundRect(r, rad, if (tf.wd.focused) 1.6 else 1.0, render.withAlpha(bcol, 1.0));
                if (tf.wd.focused) {
                    cnv.strokeRoundRect(r.inset(-self.s(2), -self.s(2)), rad + self.s(2), 1, render.withAlpha(t.accent, 0.25));
                }
                const pad = self.s(9);
                const inner_r = Rect.init(r.x + pad, r.y, @max(0, r.w - pad * 2), r.h);
                const old_c = cnv.clip;
                cnv.setClip(inner_r.intersect(old_c));

                const size = self.s(t.font_md);
                const txt = tf.buffer.text();
                const lh = self.fonts.lineHeight(size, false);
                const ty = r.y + (r.h - lh) * 0.5;

                const cursor_clamped = @min(tf.cursor, txt.len);
                const before_w = self.fonts.measure(txt[0..cursor_clamped], size, false);
                const avail = inner_r.w;
                var scroll_x: f32 = 0;
                if (before_w > avail) scroll_x = before_w - avail;

                if (txt.len == 0) {
                    if (tf.placeholder.len > 0) _ = self.fonts.draw(cnv, inner_r.x, ty, tf.placeholder, size, t.text_muted, false);
                } else {
                    // selection highlight
                    if (tf.wd.focused and tf.anchor != cursor_clamped) {
                        const a = @min(tf.anchor, cursor_clamped);
                        const z = @min(@max(tf.anchor, cursor_clamped), txt.len);
                        const ax = inner_r.x + self.fonts.measure(txt[0..a], size, false) - scroll_x;
                        const zx = inner_r.x + self.fonts.measure(txt[0..z], size, false) - scroll_x;
                        cnv.blendRoundRect(Rect.init(ax, r.y + self.s(5), @max(1, zx - ax), r.h - self.s(10)), self.s(2), render.withAlpha(t.accent, 0.38));
                    }
                    _ = self.fonts.draw(cnv, inner_r.x - scroll_x, ty, txt, size, t.text, false);
                }

                // caret
                if (tf.wd.focused and (self.time_ms / 500) % 2 == 0) {
                    const cx = inner_r.x + before_w - scroll_x;
                    cnv.fillRect(Rect.init(cx, r.y + self.s(7), self.s(1.5), r.h - self.s(14)), t.accent);
                }
                cnv.setClip(old_c);
            },
            .progress => |pg| {
                const bar_h = @min(r.h, self.s(6));
                const by = r.y + (r.h - bar_h) * 0.5;
                const bar = Rect.init(r.x, by, r.w, bar_h);
                cnv.fillRoundRect(bar, bar_h * 0.5, t.border);
                const ratio = if (pg.max > 0) std.math.clamp(pg.value / pg.max, 0, 1) else 0;
                if (ratio > 0) cnv.fillRoundRect(Rect.init(r.x, by, r.w * ratio, bar_h), bar_h * 0.5, t.accent);
            },
            .separator => |sp| {
                if (sp.vertical) {
                    cnv.fillRect(Rect.init(r.x + r.w * 0.5, r.y, 1, r.h), t.border);
                } else {
                    cnv.fillRect(Rect.init(r.x, r.y, r.w, 1), t.border);
                }
            },
            .label => |l| {
                const col = l.col orelse t.text;
                const lh = self.fonts.lineHeight(self.s(l.size), l.bold);
                _ = self.fonts.draw(cnv, r.x, r.y + (r.h - lh) * 0.5, l.text, self.s(l.size), col, l.bold);
            },
            .mono_label => |l| {
                const lh = self.fonts.lineHeight(self.s(l.size), false);
                _ = self.fonts.drawMono(cnv, r.x, r.y + (r.h - lh) * 0.5, l.text, self.s(l.size), l.col);
            },
            .panel => |p| {
                if (p.title.len > 0) {
                    const pad = self.s(12);
                    _ = self.fonts.draw(cnv, r.x + pad, r.y + self.s(9), p.title, self.s(t.font_md), t.text, true);
                    cnv.fillRect(Rect.init(r.x + 1, r.y + self.s(32), @max(0, r.w - 2), 1), t.border);
                }
            },
        }
        _ = sc;
    }
};

fn prevBoundary(s: []const u8, from: usize) usize {
    if (from == 0) return 0;
    var i = from - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn nextBoundary(s: []const u8, from: usize) usize {
    if (from >= s.len) return s.len;
    var i = from + 1;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    return i;
}
