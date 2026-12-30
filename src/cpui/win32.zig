//! Win32 host for cpui: native window + StretchDIBits presentation + event pump
//! and OS clipboard integration.
const std = @import("std");
const ctx_mod = @import("context.zig");
const render = @import("render.zig");

const win32 = struct {
    pub const HANDLE = ?*anyopaque;
    pub const HWND = HANDLE;
    pub const HDC = HANDLE;
    pub const HBITMAP = HANDLE;
    pub const HGDIOBJ = HANDLE;
    pub const HCURSOR = HANDLE;
    pub const HBRUSH = HANDLE;
    pub const HINSTANCE = HANDLE;

    pub const POINT = extern struct { x: i32 = 0, y: i32 = 0 };
    pub const MSG = extern struct {
        hwnd: HWND = null,
        message: u32 = 0,
        wParam: usize = 0,
        lParam: isize = 0,
        time: u32 = 0,
        pt: POINT = .{},
    };
    pub const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
    pub const BITMAPINFOHEADER = extern struct {
        biSize: u32 = 40,
        biWidth: i32 = 0,
        biHeight: i32 = 0,
        biPlanes: u16 = 1,
        biBitCount: u16 = 32,
        biCompression: u32 = 0,
        biSizeImage: u32 = 0,
        biXPelsPerMeter: i32 = 0,
        biYPelsPerMeter: i32 = 0,
        biClrUsed: u32 = 0,
        biClrImportant: u32 = 0,
    };
    pub const BITMAPINFO = extern struct {
        bmiHeader: BITMAPINFOHEADER = .{},
        bmiColors: [3]u32 = .{ 0, 0, 0 },
    };
    pub const WNDCLASSEXW = extern struct {
        cbSize: u32 = @sizeOf(WNDCLASSEXW),
        style: u32 = 0,
        lpfnWndProc: ?*const fn (HWND, u32, usize, isize) callconv(.winapi) isize = null,
        cbClsExtra: i32 = 0,
        cbWndExtra: i32 = 0,
        hInstance: HINSTANCE = null,
        hIcon: HANDLE = null,
        hCursor: HCURSOR = null,
        hbrBackground: HBRUSH = null,
        lpszMenuName: ?[*:0]const u16 = null,
        lpszClassName: ?[*:0]const u16 = null,
        hIconSm: HANDLE = null,
    };
    pub const PAINTSTRUCT = extern struct {
        hdc: HDC = null,
        fErase: i32 = 0,
        rcPaint: RECT = .{},
        fRestore: i32 = 0,
        fIncUpdate: i32 = 0,
        rgbReserved: [32]u8 = @splat(0),
    };
    pub const DEVMODEW = extern struct {
        dmDeviceName: [32]u16 = @splat(0),
        dmSpecVersion: u16 = 0,
        dmDriverVersion: u16 = 0,
        dmSize: u16 = @sizeOf(DEVMODEW),
        dmDriverExtra: u16 = 0,
        dmFields: u32 = 0,
        dmPosition: POINT = .{},
        dmDisplayOrientation: u32 = 0,
        dmDisplayFixedOutput: u32 = 0,
        dmColor: i16 = 0,
        dmDuplex: i16 = 0,
        dmYResolution: i16 = 0,
        dmTTOption: i16 = 0,
        dmCollate: i16 = 0,
        dmFormName: [32]u16 = @splat(0),
        dmLogPixels: u16 = 0,
        dmBitsPerPel: u32 = 0,
        dmPelsWidth: u32 = 0,
        dmPelsHeight: u32 = 0,
        dmDisplayFlags: u32 = 0,
        dmDisplayFrequency: u32 = 0,
        dmICMMethod: u32 = 0,
        dmICMIntent: u32 = 0,
        dmMediaType: u32 = 0,
        dmDitherType: u32 = 0,
        dmReserved1: u32 = 0,
        dmReserved2: u32 = 0,
        dmPanningWidth: u32 = 0,
        dmPanningHeight: u32 = 0,
    };

    pub extern "user32" fn RegisterClassExW(wc: *const WNDCLASSEXW) u16;
    pub extern "user32" fn CreateWindowExW(ex_style: u32, cls: [*:0]const u16, title: [*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: HWND, menu: HANDLE, inst: HINSTANCE, param: ?*anyopaque) HWND;
    pub extern "user32" fn DefWindowProcW(hwnd: HWND, msg: u32, w: usize, l: isize) isize;
    pub extern "user32" fn GetMessageW(msg: *MSG, hwnd: HWND, min: u32, max: u32) i32;
    pub extern "user32" fn PeekMessageW(msg: *MSG, hwnd: HWND, min: u32, max: u32, remove: u32) i32;
    pub extern "user32" fn TranslateMessage(msg: *const MSG) i32;
    pub extern "user32" fn DispatchMessageW(msg: *const MSG) isize;
    pub extern "user32" fn PostQuitMessage(exit_code: i32) void;
    pub extern "user32" fn GetDC(hwnd: HWND) HDC;
    pub extern "user32" fn ReleaseDC(hwnd: HWND, dc: HDC) i32;
    pub extern "user32" fn StretchDIBits(dc: HDC, xDest: i32, yDest: i32, wDest: i32, hDest: i32, xSrc: i32, ySrc: i32, wSrc: i32, hSrc: i32, bits: ?*const anyopaque, bmi: *const BITMAPINFO, usage: u32, rop: u32) i32;
    pub extern "user32" fn BeginPaint(hwnd: HWND, ps: *PAINTSTRUCT) HDC;
    pub extern "user32" fn EndPaint(hwnd: HWND, ps: *const PAINTSTRUCT) i32;
    pub extern "user32" fn InvalidateRect(hwnd: HWND, rect: ?*const RECT, erase: i32) i32;
    pub extern "user32" fn DestroyWindow(hwnd: HWND) i32;
    pub extern "user32" fn ShowWindow(hwnd: HWND, cmd: i32) i32;
    pub extern "user32" fn UpdateWindow(hwnd: HWND) i32;
    pub extern "user32" fn SetWindowPos(hwnd: HWND, after: HWND, x: i32, y: i32, cx: i32, cy: i32, flags: u32) i32;
    pub extern "user32" fn SetTimer(hwnd: HWND, id: usize, ms: u32, proc: ?*anyopaque) usize;
    pub extern "user32" fn KillTimer(hwnd: HWND, id: usize) i32;
    pub extern "user32" fn LoadCursorW(inst: HINSTANCE, name: usize) HCURSOR;
    pub extern "user32" fn GetClientRect(hwnd: HWND, rect: *RECT) i32;
    pub extern "user32" fn GetWindowRect(hwnd: HWND, rect: *RECT) i32;
    pub extern "user32" fn ClientToScreen(hwnd: HWND, pt: *POINT) i32;
    pub extern "user32" fn AdjustWindowRectEx(rect: *RECT, style: u32, menu: i32, ex_style: u32) i32;
    pub extern "user32" fn GetWindowLongPtrW(hwnd: HWND, idx: i32) isize;
    pub extern "user32" fn SetWindowLongPtrW(hwnd: HWND, idx: i32, val: isize) isize;
    pub extern "user32" fn SetCapture(hwnd: HWND) HWND;
    pub extern "user32" fn ReleaseCapture() i32;
    pub extern "user32" fn SetFocus(hwnd: HWND) HWND;
    pub extern "user32" fn GetKeyState(vk: i32) i16;
    pub extern "user32" fn GetDpiForWindow(hwnd: HWND) u32;
    pub extern "user32" fn GetSystemMetrics(idx: i32) i32;
    pub extern "user32" fn SetProcessDpiAwarenessContext(ctx: isize) i32;
    pub extern "user32" fn EnumDisplaySettingsW(device: ?[*:0]const u16, mode_num: u32, devmode: *DEVMODEW) i32;
    pub extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) HINSTANCE;
    pub extern "kernel32" fn GetTickCount64() u64;
    pub extern "kernel32" fn Sleep(ms: u32) void;
    pub extern "gdi32" fn CreateSolidBrush(color: u32) HBRUSH;
    pub extern "gdi32" fn CreateRoundRectRgn(x1: i32, y1: i32, x2: i32, y2: i32, w: i32, h: i32) ?*anyopaque;
    pub extern "gdi32" fn DeleteObject(obj: ?*anyopaque) i32;
    pub extern "user32" fn SetWindowRgn(hwnd: HWND, rgn: ?*anyopaque, redraw: i32) i32;
    pub extern "dwmapi" fn DwmSetWindowAttribute(hwnd: HWND, attr: u32, value: *const i32, size: u32) i32;
    pub extern "dwmapi" fn DwmFlush() i32;

    // clipboard
    pub extern "user32" fn OpenClipboard(hwnd: HWND) i32;
    pub extern "user32" fn CloseClipboard() i32;
    pub extern "user32" fn EmptyClipboard() i32;
    pub extern "user32" fn GetClipboardData(format: u32) HANDLE;
    pub extern "user32" fn SetClipboardData(format: u32, mem: HANDLE) HANDLE;
    pub extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) HANDLE;
    pub extern "kernel32" fn GlobalLock(mem: HANDLE) ?*anyopaque;
    pub extern "kernel32" fn GlobalUnlock(mem: HANDLE) i32;
    pub extern "kernel32" fn GlobalSize(mem: HANDLE) usize;
};

const WM_DESTROY: u32 = 0x0002;
const WM_SIZE: u32 = 0x0005;
const WM_PAINT: u32 = 0x000F;
const WM_QUIT: u32 = 0x0012;
const WM_CLOSE: u32 = 0x0010;
const WM_MOUSEMOVE: u32 = 0x0200;
const WM_LBUTTONDOWN: u32 = 0x0201;
const WM_LBUTTONUP: u32 = 0x0202;
const WM_RBUTTONDOWN: u32 = 0x0204;
const WM_RBUTTONUP: u32 = 0x0205;
const WM_MBUTTONDOWN: u32 = 0x0207;
const WM_MBUTTONUP: u32 = 0x0208;
const WM_MOUSEWHEEL: u32 = 0x020A;
const WM_MOUSEHWHEEL: u32 = 0x020E;
const WM_KEYDOWN: u32 = 0x0100;
const WM_KEYUP: u32 = 0x0101;
const WM_CHAR: u32 = 0x0102;
const WM_ERASEBKGND: u32 = 0x0014;

const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const WS_POPUP: u32 = 0x80000000;
const DWMWA_WINDOW_CORNER_PREFERENCE: u32 = 33;
const GWLP_USERDATA: i32 = -21;

const HostState = struct {
    ctx: *ctx_mod.Context,
    fb: std.ArrayListUnmanaged(u32) = .empty,
    gdi_buf: std.ArrayListUnmanaged(u32) = .empty,
    w: i32 = 0,
    h: i32 = 0,
    dpi: f32 = 96,
    pending_render: bool = true,
    dragging: bool = false,
    drag_x: i32 = 0,
    drag_y: i32 = 0,
};

fn loWord(v: isize) i16 {
    return @bitCast(@as(u16, @truncate(@as(usize, @bitCast(v)))));
}
fn hiWord(v: isize) i16 {
    return @bitCast(@as(u16, @truncate(@as(usize, @bitCast(v >> 16)))));
}

fn modifiers(hwnd: win32.HWND) struct { ctrl: bool, shift: bool, alt: bool } {
    _ = hwnd;
    const ctrl = (@as(u16, @bitCast(win32.GetKeyState(0x11))) & 0x8000) != 0;
    const shift = (@as(u16, @bitCast(win32.GetKeyState(0x10))) & 0x8000) != 0;
    const alt = (@as(u16, @bitCast(win32.GetKeyState(0x12))) & 0x8000) != 0;
    return .{ .ctrl = ctrl, .shift = shift, .alt = alt };
}

fn mapKey(vk: u32) ctx_mod.Key {
    return switch (vk) {
        0x08 => .backspace,
        0x09 => .tab,
        0x0D => .enter,
        0x1B => .escape,
        0x20 => .space,
        0x25 => .left,
        0x26 => .up,
        0x27 => .right,
        0x28 => .down,
        0x24 => .home,
        0x23 => .end,
        0x2E => .delete,
        'A' => .a,
        'C' => .c,
        'V' => .v,
        'X' => .x,
        'Z' => .z,
        'B' => .b, 'D' => .d, 'E' => .e, 'F' => .f, 'G' => .g, 'H' => .h, 'I' => .i, 'J' => .j, 'K' => .k, 'L' => .l, 'M' => .m, 'N' => .n, 'O' => .o, 'P' => .p, 'Q' => .q, 'R' => .r, 'S' => .s, 'T' => .t, 'U' => .u, 'W' => .w, 'Y' => .y,
        '0' => .n0, '1' => .n1, '2' => .n2, '3' => .n3, '4' => .n4, '5' => .n5, '6' => .n6, '7' => .n7, '8' => .n8, '9' => .n9,
        else => .other,
    };
}

fn applyRoundCorners(hwnd: win32.HWND, cw: i32, ch: i32) void {
    // DWM rounded corner preference (Windows 11 native) + region clip (works on any Windows)
    const round: i32 = 2; // DWMWCP_ROUND
    _ = win32.DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &round, @sizeOf(i32));
    const r = @max(10, @divTrunc(@min(cw, ch), 60));
    if (win32.CreateRoundRectRgn(0, 0, cw + 1, ch + 1, r * 2, r * 2)) |rgn| {
        _ = win32.SetWindowRgn(hwnd, rgn, 1);
        // Windows takes ownership of rgn after SetWindowRgn succeeds; do NOT DeleteObject here
    }
}

fn wndProc(hwnd: win32.HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    const ptr = win32.GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    const st: ?*HostState = if (ptr == 0) null else @ptrFromInt(@as(usize, @bitCast(ptr)));
    const ctx = if (st) |s| s.ctx else null;

    switch (msg) {
        WM_ERASEBKGND => return 1,
        WM_CLOSE => {
            _ = win32.DestroyWindow(hwnd);
            return 0;
        },
        WM_DESTROY => {
            win32.PostQuitMessage(0);
            return 0;
        },
        WM_PAINT => {
            var ps: win32.PAINTSTRUCT = undefined;
            const dc = win32.BeginPaint(hwnd, &ps);
            if (st) |s| present(s.ctx, hwnd, &s.fb, &s.gdi_buf, &s.w, &s.h, dc);
            _ = win32.EndPaint(hwnd, &ps);
            return 0;
        },
        WM_SIZE => {
            if (st) |s| {
                const nw: i32 = @as(u16, @truncate(@as(usize, @bitCast(l))));
                const nh: i32 = @as(u16, @truncate(@as(usize, @bitCast(l >> 16))));
                if (nw > 0 and nh > 0 and (nw != s.w or nh != s.h)) {
                    s.w = nw;
                    s.h = nh;
                    s.fb.resize(s.ctx.alloc, @intCast(nw * nh)) catch {};
                    applyRoundCorners(hwnd, nw, nh);
                }
            }
            return 0;
        },
        else => {},
    }

    if (ctx) |c| {
        switch (msg) {
            WM_MOUSEMOVE => {
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                if (st) |s| {
                    if (s.dragging) {
                        var wp: win32.POINT = .{ .x = @intFromFloat(mx), .y = @intFromFloat(my) };
                        _ = win32.ClientToScreen(hwnd, &wp);
                        _ = win32.SetWindowPos(hwnd, null, wp.x - s.drag_x, wp.y - s.drag_y, 0, 0, 0x0001); // SWP_NOSIZE
                        return 0;
                    }
                }
                c.pushEvent(.{ .kind = .mouse_move, .x = mx, .y = my });
                return 0;
            },
            WM_LBUTTONDOWN => {
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                // Borderless window close button hot zone (matches drawn rect)
                if (st) |s| {
                    const scale = s.ctx.scale;
                    const btn: ctx_mod.Rect = .init(@as(f32, @floatFromInt(s.w)) - 46 * scale, 10 * scale, 28 * scale, 26 * scale);
                    if (btn.contains(mx, my)) {
                        _ = win32.DestroyWindow(hwnd);
                        return 0;
                    }
                }
                // Top strip drag-to-move (only when Alt held or on empty top margin, never over buttons)
                if (st != null and my < 6 * (st.?.ctx.scale) and (modifiers(hwnd).alt or mx < 100 * (st.?.ctx.scale))) {
                    st.?.dragging = true;
                    var wp: win32.POINT = .{ .x = @intFromFloat(mx), .y = @intFromFloat(my) };
                    _ = win32.ClientToScreen(hwnd, &wp);
                    var wr: win32.RECT = undefined;
                    _ = win32.GetWindowRect(hwnd, &wr);
                    st.?.drag_x = wp.x - wr.left;
                    st.?.drag_y = wp.y - wr.top;
                    _ = win32.SetCapture(hwnd);
                    return 0;
                }
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .mouse_down, .x = mx, .y = my, .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                _ = win32.SetCapture(hwnd);
                _ = win32.SetFocus(hwnd);
                return 0;
            },
            WM_LBUTTONUP => {
                if (st) |s| {
                    if (s.dragging) {
                        s.dragging = false;
                        _ = win32.ReleaseCapture();
                        return 0;
                    }
                }
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .mouse_up, .x = mx, .y = my, .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                _ = win32.ReleaseCapture();
                return 0;
            },
            WM_RBUTTONDOWN => {
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .right_down, .x = mx, .y = my, .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                return 0;
            },
            WM_RBUTTONUP => {
                _ = win32.ReleaseCapture();
                return 0;
            },
            WM_MBUTTONDOWN => {
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                c.pushEvent(.{ .kind = .middle_down, .x = mx, .y = my });
                _ = win32.SetCapture(hwnd);
                return 0;
            },
            WM_MBUTTONUP => {
                const mx: f32 = @floatFromInt(loWord(l));
                const my: f32 = @floatFromInt(hiWord(l));
                c.pushEvent(.{ .kind = .middle_up, .x = mx, .y = my });
                _ = win32.ReleaseCapture();
                return 0;
            },
            WM_MOUSEWHEEL => {
                // hiWord(w) is a SIGNED i16: wheel down = -120 (must sign-extend, not zero-extend!)
                const raw_delta: i16 = @bitCast(@as(u16, @truncate(w >> 16)));
                const delta: f32 = @as(f32, @floatFromInt(raw_delta)) / 120.0;
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .wheel, .wheel = delta, .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                return 0;
            },
            WM_MOUSEHWHEEL => {
                const raw_delta: i16 = @bitCast(@as(u16, @truncate(w >> 16)));
                const delta: f32 = @as(f32, @floatFromInt(raw_delta)) / 120.0;
                c.pushEvent(.{ .kind = .hwheel, .wheel = delta });
                return 0;
            },
            WM_KEYDOWN => {
                const vk: u32 = @truncate(w);
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .key_down, .key = mapKey(vk), .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                return 0;
            },
            WM_KEYUP => {
                const vk: u32 = @truncate(w);
                const m = modifiers(hwnd);
                c.pushEvent(.{ .kind = .key_up, .key = mapKey(vk), .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt });
                return 0;
            },
            WM_CHAR => {
                const cp: u21 = @intCast(w & 0xffff);
                c.pushEvent(.{ .kind = .char, .char = cp });
                return 0;
            },
            else => {},
        }
    }
    return win32.DefWindowProcW(hwnd, msg, w, l);
}

fn osClipboardGet(c: *ctx_mod.Context) ?[]const u8 {
    c.internal_clip.clearRetainingCapacity();
    if (win32.OpenClipboard(null) == 0) return null;
    defer _ = win32.CloseClipboard();
    const h = win32.GetClipboardData(13) orelse return null; // CF_UNICODETEXT
    const locked = win32.GlobalLock(h) orelse return null;
    const sz = win32.GlobalSize(h);
    const p: [*]const u16 = @ptrCast(@alignCast(locked));
    var len: usize = 0;
    while (len * 2 + 2 <= sz and p[len] != 0) : (len += 1) {}
    const utf8 = std.unicode.utf16LeToUtf8Alloc(c.alloc, p[0..len]) catch {
        _ = win32.GlobalUnlock(h);
        return null;
    };
    defer c.alloc.free(utf8);
    c.internal_clip.appendSlice(c.alloc, utf8) catch {};
    _ = win32.GlobalUnlock(h);
    return c.internal_clip.items;
}

fn osClipboardSet(c: *ctx_mod.Context, txt: []const u8) void {
    const wide = std.unicode.utf8ToUtf16LeAlloc(c.alloc, txt) catch return;
    defer c.alloc.free(wide);
    if (win32.OpenClipboard(null) == 0) return;
    defer _ = win32.CloseClipboard();
    _ = win32.EmptyClipboard();
    const bytes = (wide.len + 1) * 2;
    const mem = win32.GlobalAlloc(0x0042, bytes) orelse return; // GMEM_MOVEABLE | GMEM_ZEROINIT
    if (win32.GlobalLock(mem)) |locked| {
        const dst: [*]u16 = @ptrCast(@alignCast(locked));
        @memcpy(dst[0..wide.len], wide);
        dst[wide.len] = 0;
        _ = win32.GlobalUnlock(mem);
        _ = win32.SetClipboardData(13, mem);
    }
}

fn present(ctx: *ctx_mod.Context, hwnd: win32.HWND, fb: *std.ArrayListUnmanaged(u32), gdi_buf: *std.ArrayListUnmanaged(u32), w: *i32, h: *i32, dc: ?*anyopaque) void {
    var rc: win32.RECT = undefined;
    _ = win32.GetClientRect(hwnd, &rc);
    const cw = rc.right - rc.left;
    const ch = rc.bottom - rc.top;
    if (cw <= 0 or ch <= 0) return;
    if (cw != w.* or ch != h.* or fb.items.len != @as(usize, @intCast(cw * ch))) {
        w.* = cw;
        h.* = ch;
        fb.resize(ctx.alloc, @intCast(cw * ch)) catch return;
    }
    var canvas = render.Canvas.fromBuffer(fb.items, cw, ch);
    ctx.beginFrame(@floatFromInt(cw), @floatFromInt(ch));
    // Note: app builder callback is invoked via global hook below
    if (build_hook) |hook| hook(ctx);
    ctx.endFrame(&canvas);
    if (paint_hook) |ph| ph(ctx, &canvas);

    // Borderless window close button (rounded, always on top)
    const s = ctx.scale;
    const btn: render.Rect = .init(@as(f32, @floatFromInt(cw)) - 46 * s, 10 * s, 28 * s, 26 * s);
    const hover_x = btn.contains(ctx.mouse_x, ctx.mouse_y);
    canvas.fillRoundRect(btn, 6 * s, if (hover_x) 0xd94362 else 0x212a3d);
    _ = ctx.fonts.drawCentered(&canvas, btn, "×", 15 * s, if (hover_x) 0xffffff else 0xa7b2c9, false);

    gdi_buf.clearRetainingCapacity();
    gdi_buf.resize(ctx.alloc, @intCast(cw * ch)) catch return;
    for (canvas.px, 0..) |p, i| {
        // canvas.px is 0xAARRGGBB. On little-endian x86, BGRA byte order in memory is:
        // byte0=B, byte1=G, byte2=R, byte3=A -> u32 value = 0xAARRGGBB (identical!).
        // (Previously swapped R/B here, turning purple into pink, orange into blue!)
        gdi_buf.items[i] = p | 0xff000000;
    }

    var bmi: win32.BITMAPINFO = .{};
    bmi.bmiHeader.biWidth = cw;
    bmi.bmiHeader.biHeight = -ch;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    _ = win32.StretchDIBits(dc, 0, 0, cw, ch, 0, 0, cw, ch, gdi_buf.items.ptr, &bmi, 0, 0x00CC0020);
}

pub const BuildHook = *const fn (*ctx_mod.Context) void;
pub const PaintHook = *const fn (*ctx_mod.Context, *render.Canvas) void;
var build_hook: ?BuildHook = null;
var paint_hook: ?PaintHook = null;

/// Query the primary monitor's current refresh rate (Hz). Falls back to 60 Hz.
fn displayRefreshHz() f32 {
    var dm = win32.DEVMODEW{};
    if (win32.EnumDisplaySettingsW(null, 0xFFFFFFFF, &dm) != 0) {
        if (dm.dmDisplayFrequency >= 30 and dm.dmDisplayFrequency <= 360) {
            return @floatFromInt(dm.dmDisplayFrequency);
        }
    }
    return 60;
}

pub fn run(alloc: std.mem.Allocator, title: []const u8, width: i32, height: i32, scale: f32, hook: BuildHook) !void {
    try runWithPaint(alloc, title, width, height, scale, hook, null);
}

pub fn runWithPaint(alloc: std.mem.Allocator, title: []const u8, width: i32, height: i32, scale: f32, hook: BuildHook, ph: ?PaintHook) !void {
    paint_hook = ph;
    defer paint_hook = null;
    const ctx = try alloc.create(ctx_mod.Context);
    defer {
        ctx.deinit();
        alloc.destroy(ctx);
    }
    ctx.* = ctx_mod.Context.init(alloc);
    ctx.scale = scale;
    ctx.clipboard_get = osClipboardGet;
    ctx.clipboard_set = osClipboardSet;
    build_hook = hook;
    defer build_hook = null;

    _ = win32.SetProcessDpiAwarenessContext(-4); // PER_MONITOR_AWARE_V2
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("CpuiHostWindow");
    const wc = win32.WNDCLASSEXW{
        .style = 0x0003,
        .lpfnWndProc = wndProc,
        .hInstance = win32.GetModuleHandleW(null),
        .hCursor = win32.LoadCursorW(null, 32512),
        .hbrBackground = win32.CreateSolidBrush(0x001a1a1a),
        .lpszClassName = class_name,
    };
    _ = win32.RegisterClassExW(&wc);

    const title_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, title);
    defer alloc.free(title_w);

    var hs = HostState{ .ctx = ctx, .w = width, .h = height };
    defer hs.fb.deinit(alloc);
    defer hs.gdi_buf.deinit(alloc);

    // Create window first to query real DPI, then size to fit within the screen work area
    _ = win32.SetProcessDpiAwarenessContext(-4);
    const screen_w: f32 = @floatFromInt(win32.GetSystemMetrics(0)); // SM_CXSCREEN
    const screen_h: f32 = @floatFromInt(win32.GetSystemMetrics(1)); // SM_CYSCREEN
    // Borderless popup window: no title bar, no system frame
    const hwnd = win32.CreateWindowExW(
        0,
        class_name,
        title_w.ptr,
        WS_POPUP,
        40,
        30,
        @intFromFloat(@min(screen_w - 80, @as(f32, @floatFromInt(width)) * 1.5)),
        @intFromFloat(@min(screen_h - 80, @as(f32, @floatFromInt(height)) * 1.5)),
        null,
        null,
        win32.GetModuleHandleW(null),
        null,
    ) orelse return error.CreateWindowFailed;

    const dpi: f32 = @floatFromInt(win32.GetDpiForWindow(hwnd));
    if (scale <= 0) ctx.scale = dpi / 96.0 else ctx.scale = scale * (dpi / 96.0);
    // Desired client size in physical pixels, clamped to fit inside screen with margin
    const ww: i32 = @intFromFloat(@min(screen_w - 40, @as(f32, @floatFromInt(width)) * (dpi / 96.0)));
    const wh: i32 = @intFromFloat(@min(screen_h - 40, @as(f32, @floatFromInt(height)) * (dpi / 96.0)));
    const wx: i32 = @intFromFloat(@max(0, (screen_w - @as(f32, @floatFromInt(ww))) * 0.5));
    const wy: i32 = @intFromFloat(@max(0, (screen_h - @as(f32, @floatFromInt(wh))) * 0.5));
    // HWND_NOTOPMOST (-2): never topmost, but activates normally so the first click on a button always works
    const not_topmost: win32.HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
    _ = win32.SetWindowPos(hwnd, not_topmost, wx, wy, ww, wh, 0x0040);
    applyRoundCorners(hwnd, ww, wh);

    _ = win32.SetWindowLongPtrW(hwnd, GWLP_USERDATA, @bitCast(@intFromPtr(&hs)));
    ctx.refresh_hz = displayRefreshHz();
    _ = win32.ShowWindow(hwnd, 5); // SW_SHOW
    _ = win32.UpdateWindow(hwnd);

    // Render exactly once per display refresh (vsync via DwmFlush), not on a fixed 16ms timer.
    const fallback_ms: u32 = @intFromFloat(@round(1000.0 / ctx.refresh_hz));
    var msg: win32.MSG = undefined;
    var running = true;
    while (running) {
        while (win32.PeekMessageW(&msg, null, 0, 0, 1) != 0) {
            if (msg.message == WM_QUIT) {
                running = false;
                break;
            }
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
        if (!running) break;
        ctx.time_ms = win32.GetTickCount64();
        _ = win32.InvalidateRect(hwnd, null, 0);
        _ = win32.UpdateWindow(hwnd);
        if (win32.DwmFlush() < 0) win32.Sleep(fallback_ms);
    }
}

