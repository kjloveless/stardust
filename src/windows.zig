const std = @import("std");
const win = @import("win32");
const nav = @import("navigation.zig");
const forms = @import("forms.zig");
const Rect = @import("layout.zig").Rect;

const allocator = std.heap.c_allocator;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const response_message = win.WM_APP + 1;
const back_id = 10;
const forward_id = 11;
const reload_id = 12;
const demo_id = 13;
const copy_error_id = 14;
const form_editor_id = 16;
const max_set_cookies = 32;
const FormChoice = extern struct { title: [*:0]const u8, disabled: bool };

extern fn browser_start() void;
extern fn browser_shutdown() void;
extern fn browser_address([*:0]const u8) void;
extern fn browser_step(bool) void;
extern fn browser_follow_page_link(bool) void;
extern fn browser_reload() void;
extern fn browser_demo() void;
extern fn browser_check_jsc() bool;
extern fn browser_check_controlled_script() bool;
extern fn browser_check_navigation() bool;
extern fn browser_resize(f32) void;
extern fn browser_click(f32, f32) void;
extern fn browser_link_at(f32, f32) ?[*:0]const u8;
extern fn browser_interactive(f32, f32) bool;
extern fn browser_form_edit(u32, [*:0]const u8) void;
extern fn browser_form_end(u32) void;
extern fn browser_form_key(c_int) bool;
extern fn browser_set_script_origin([*:0]const u8) bool;
const CacheHeaders = @import("resource_cache.zig").Headers;
extern fn browser_frame(u64) void;
extern fn browser_cache_path([*:0]const u8) void;
extern fn browser_network_response(u64, c_uint, ?[*:0]const u8, ?[*:0]const u8, ?[*]const u8, usize, ?[*:0]const u8, ?[*:0]const u8, ?[*]const [*:0]const u8, usize, ?*const CacheHeaders) void;
extern fn win_create_child(parent: win.HWND, class: [*:0]const u16, label: [*:0]const u16, extended: win.DWORD, style: win.DWORD, id: usize) win.HWND;
extern fn win_cursor(interactive: bool) win.HCURSOR;
extern fn win_graphics_start() bool;
extern fn win_graphics_stop() void;
extern fn win_paint(win.HWND, f32, f32) void;

var window: win.HWND = null;
var view: win.HWND = null;
var back: win.HWND = null;
var forward: win.HWND = null;
var edit: win.HWND = null;
var reload: win.HWND = null;
var status_line: win.HWND = null;
var copy_error: win.HWND = null;
var height: c_int = 0;
var scroll: c_int = 0;
var scroll_x: c_int = 0;
var document_width_px: c_int = 0;
var writing_address = false;
var edited = false;
var ui_font: win.HFONT = null;
var status_busy = false;
var showing_preview = false;
var active_requests: usize = 0;
var http_session: win.HINTERNET = null;
var frame_generation: u64 = 0;
const frame_timer = 0x5344;

export fn platform_schedule_frame(generation: u64) bool {
    frame_generation = generation;
    return win.SetTimer(window, frame_timer, 16, null) != 0;
}

fn openCache() void {
    var path: [32768]u16 = undefined;
    const len = win.GetEnvironmentVariableW(wide("LOCALAPPDATA"), &path, path.len);
    if (len == 0 or len >= path.len) return;
    const root = std.unicode.utf16LeToUtf8Alloc(allocator, path[0..len]) catch return;
    defer allocator.free(root);
    const dir = std.fmt.allocPrintSentinel(allocator, "{s}\\Stardust\\http-v1", .{root}, 0) catch return;
    defer allocator.free(dir);
    browser_cache_path(dir.ptr);
}

var form_editor: win.HWND = null;
var editor_rect: Rect = undefined;
var editor_node: u32 = 0;
var editor_kind: c_int = 0;

export fn platform_run() c_int {
    var count: c_int = 0;
    var fixture = false;
    var script_fixture = false;
    const args = win.CommandLineToArgvW(win.GetCommandLineW(), &count);
    if (args != null) {
        defer _ = win.LocalFree(@ptrCast(args));
        for (1..@intCast(count)) |i| {
            const argument = std.mem.span(@as([*:0]const u16, @ptrCast(args[i])));
            if (std.mem.eql(u16, argument, wide("--smoke-jsc"))) script_fixture = true;
            if (std.mem.eql(u16, argument, wide("--smoke-browser"))) fixture = true;
            if (std.mem.eql(u16, argument, wide("--script-origin"))) {
                if (i != 1 or count != 3) return 1;
                const origin = std.unicode.utf16LeToUtf8AllocZ(allocator, std.mem.span(@as([*:0]const u16, @ptrCast(args[2])))) catch return 1;
                defer allocator.free(origin);
                if (!browser_set_script_origin(origin.ptr)) return 1;
                break;
            }
        }
    }
    if (!win_graphics_start()) {
        if (!fixture) showError("Direct2D, DirectWrite, or Windows Imaging Component could not start.");
        return 1;
    }
    defer win_graphics_stop();
    if (fixture) return if (browser_check_navigation()) 0 else 1;
    if (script_fixture) return if (browser_check_jsc() and browser_check_controlled_script()) 0 else 1;
    openCache();
    const instance = win.GetModuleHandleW(null);
    if (!register(instance, wide("StardustWindow"), windowProc) or !register(instance, wide("StardustPage"), pageProc))
        return startupFailure("register window class");
    window = win.CreateWindowExW(0, wide("StardustWindow"), wide("Stardust"), win.WS_OVERLAPPEDWINDOW | win.WS_CLIPCHILDREN, win.CW_USEDEFAULT, win.CW_USEDEFAULT, 1000, 720, null, null, instance, null);
    if (window == null) return startupFailure("create browser window");
    _ = win.ShowWindow(window, win.SW_SHOW);
    _ = win.UpdateWindow(window);
    browser_start();
    defer browser_shutdown();
    focusAddress();
    var msg: win.MSG = undefined;
    while (true) {
        const result = win.GetMessageW(&msg, null, 0, 0);
        if (result < 0) return startupFailure("read window messages");
        if (result == 0) break;
        if (handleShortcut(msg)) continue;
        _ = win.TranslateMessage(&msg);
        _ = win.DispatchMessageW(&msg);
    }
    return 0;
}

fn startupFailure(stage: []const u8) c_int {
    const code = win.GetLastError();
    var buf: [192]u8 = undefined;
    showError(std.fmt.bufPrint(&buf, "Could not {s} (Windows error {d}).", .{ stage, code }) catch "Window initialization failed.");
    return 1;
}

fn register(instance: win.HINSTANCE, name: [*:0]const u16, procedure: win.WNDPROC) bool {
    var class: win.WNDCLASSEXW = std.mem.zeroes(win.WNDCLASSEXW);
    class.cbSize = @sizeOf(win.WNDCLASSEXW);
    class.hInstance = instance;
    class.lpszClassName = name;
    class.lpfnWndProc = procedure;
    class.hCursor = win_cursor(false);
    class.hbrBackground = win.GetSysColorBrush(win.COLOR_WINDOW);
    return win.RegisterClassExW(&class) != 0;
}

fn child(owner: win.HWND, class: [*:0]const u16, label: [*:0]const u16, style: win.DWORD, id: usize) win.HWND {
    return win_create_child(owner, class, label, if (id == 1) win.WS_EX_CLIENTEDGE else 0, style, id);
}

fn windowProc(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    switch (message) {
        win.WM_CREATE => {
            window = hwnd;
            back = child(hwnd, wide("BUTTON"), wide("Back"), win.WS_TABSTOP, back_id);
            forward = child(hwnd, wide("BUTTON"), wide("Forward"), win.WS_TABSTOP, forward_id);
            reload = child(hwnd, wide("BUTTON"), wide("Reload"), win.WS_TABSTOP, reload_id);
            edit = child(hwnd, wide("EDIT"), wide(""), win.WS_TABSTOP | win.ES_AUTOHSCROLL, 1);
            view = child(hwnd, wide("StardustPage"), wide("Page"), win.WS_VSCROLL | win.WS_TABSTOP | win.WS_CLIPCHILDREN, 2);
            status_line = child(hwnd, wide("EDIT"), wide(""), win.ES_READONLY | win.ES_AUTOHSCROLL | win.WS_TABSTOP, 3);
            copy_error = child(hwnd, wide("BUTTON"), wide("Copy Error"), win.WS_TABSTOP, copy_error_id);
            if (back == null or forward == null or reload == null or edit == null or view == null or
                status_line == null or copy_error == null) return -1;
            _ = win.ShowWindow(copy_error, win.SW_HIDE);
            ui_font = win.CreateFontW(-15, 0, 0, 0, win.FW_NORMAL, 0, 0, 0, win.DEFAULT_CHARSET, win.OUT_DEFAULT_PRECIS, win.CLIP_DEFAULT_PRECIS, win.CLEARTYPE_QUALITY, win.DEFAULT_PITCH, wide("Segoe UI"));
            const font: win.HGDIOBJ = if (ui_font != null) @ptrCast(ui_font) else win.GetStockObject(win.DEFAULT_GUI_FONT);
            for ([_]win.HWND{ back, forward, reload, edit, status_line, copy_error }) |control| {
                _ = win.SendMessageW(control, win.WM_SETFONT, @intFromPtr(font), 1);
            }
            _ = win.SendMessageW(edit, win.EM_SETLIMITTEXT, nav.max_url, 0);
            _ = win.SendMessageW(edit, win.EM_SETMARGINS, win.EC_LEFTMARGIN | win.EC_RIGHTMARGIN, 8 | (8 << 16));
            const cue_banner = 0x1501; // EM_SETCUEBANNER
            _ = win.SendMessageW(edit, cue_banner, 1, @bitCast(@intFromPtr(wide("HTTPS address or images <query>"))));
            const menu = win.CreateMenu();
            const navigation = win.CreatePopupMenu();
            if (menu != null and navigation != null) {
                _ = win.AppendMenuW(navigation, win.MF_STRING, back_id, wide("Back\tAlt+Left"));
                _ = win.AppendMenuW(navigation, win.MF_STRING, forward_id, wide("Forward\tAlt+Right"));
                _ = win.AppendMenuW(navigation, win.MF_STRING, reload_id, wide("Reload\tCtrl+R"));
                _ = win.AppendMenuW(navigation, win.MF_SEPARATOR, 0, null);
                _ = win.AppendMenuW(navigation, win.MF_STRING, demo_id, wide("JavaScriptCore Demo"));
                _ = win.AppendMenuW(menu, win.MF_POPUP, @intFromPtr(navigation), wide("Navigate"));
                _ = win.SetMenu(hwnd, menu);
            }
            return 0;
        },
        win.WM_SIZE => {
            const width: c_int = low(lparam);
            const viewport: c_int = high(lparam);
            _ = win.MoveWindow(back, 10, 10, 54, 30, 1);
            _ = win.MoveWindow(forward, 68, 10, 74, 30, 1);
            _ = win.MoveWindow(reload, 146, 10, 66, 30, 1);
            _ = win.MoveWindow(edit, 222, 10, @max(1, width - 234), 30, 1);
            _ = win.MoveWindow(view, 0, 50, width, @max(1, viewport - 78), 1);
            _ = win.MoveWindow(status_line, 8, @max(0, viewport - 22), @max(1, width - 110), 19, 1);
            _ = win.MoveWindow(copy_error, @max(0, width - 94), @max(0, viewport - 25), 86, 23, 1);
            return 0;
        },
        win.WM_GETMINMAXINFO => {
            const info: *win.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            info.ptMinTrackSize.x = 430;
            info.ptMinTrackSize.y = 300;
            return 0;
        },
        win.WM_COMMAND => {
            switch (wparam & 0xffff) {
                back_id => browser_step(false),
                forward_id => browser_step(true),
                reload_id => browser_reload(),
                demo_id => browser_demo(),
                copy_error_id => copyStatusError(),
                1 => {
                    const notification = (wparam >> 16) & 0xffff;
                    if (notification == win.EN_CHANGE and !writing_address) edited = true;
                    if (notification == win.EN_KILLFOCUS) edited = false;
                },
                else => {},
            }
            return 0;
        },
        win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL => {
            scrollWheel(wparam, message == win.WM_MOUSEHWHEEL);
            return 0;
        },
        win.WM_TIMER => if (wparam == frame_timer) {
            _ = win.KillTimer(hwnd, frame_timer);
            browser_frame(frame_generation);
            return 0;
        } else return win.DefWindowProcW(hwnd, message, wparam, lparam),
        response_message => {
            const result: *Download = @ptrFromInt(@as(usize, @bitCast(lparam)));
            defer result.destroy();
            active_requests -= 1;
            var set_cookies: [max_set_cookies][*:0]const u8 = undefined;
            for (result.set_cookies[0..result.set_cookie_count], 0..) |value, i| set_cookies[i] = value.ptr;
            browser_network_response(
                result.id,
                result.status,
                if (result.location) |value| value.ptr else null,
                if (result.content_type) |value| value.ptr else null,
                result.body.items.ptr,
                result.body.items.len,
                if (result.problem) |value| value.ptr else null,
                if (result.csp) |value| value.ptr else null,
                if (result.set_cookie_count > 0) &set_cookies else null,
                result.set_cookie_count,
                &result.cache_headers,
            );
            return 0;
        },
        win.WM_DESTROY => {
            if (ui_font != null) _ = win.DeleteObject(ui_font);
            win.PostQuitMessage(0);
            return 0;
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
}

fn pageProc(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    switch (message) {
        win.WM_ERASEBKGND => return 1,
        win.WM_SIZE => {
            browser_resize(@floatFromInt(low(lparam)));
            setScroll(scroll);
            return 0;
        },
        win.WM_PAINT => {
            var paint: win.PAINTSTRUCT = undefined;
            _ = win.BeginPaint(hwnd, &paint);
            win_paint(hwnd, @floatFromInt(scroll_x), @floatFromInt(scroll));
            _ = win.EndPaint(hwnd, &paint);
            return 0;
        },
        win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL => {
            scrollWheel(wparam, message == win.WM_MOUSEHWHEEL);
            return 0;
        },
        win.WM_VSCROLL, win.WM_HSCROLL => {
            const horizontal = message == win.WM_HSCROLL;
            const current = if (horizontal) scroll_x else scroll;
            var info = scrollInfo(win.SIF_TRACKPOS | win.SIF_PAGE);
            _ = win.GetScrollInfo(hwnd, if (horizontal) win.SB_HORZ else win.SB_VERT, &info);
            const page: c_int = @intCast(info.nPage);
            const position = switch (wparam & 0xffff) {
                win.SB_TOP => 0,
                win.SB_BOTTOM => if (horizontal) document_width_px else height,
                win.SB_LINEUP => current - 32,
                win.SB_LINEDOWN => current + 32,
                win.SB_PAGEUP => current - page,
                win.SB_PAGEDOWN => current + page,
                win.SB_THUMBTRACK, win.SB_THUMBPOSITION => info.nTrackPos,
                else => current,
            };
            if (horizontal) scroll_x = position;
            setScroll(if (horizontal) scroll else position);
            return 0;
        },
        win.WM_COMMAND => {
            if (form_editor != null and (wparam & 0xffff) == form_editor_id and
                @as(usize, @bitCast(lparam)) == @intFromPtr(form_editor))
            {
                const event = (wparam >> 16) & 0xffff;
                if (event == win.EN_CHANGE or event == win.EN_KILLFOCUS) readFormEditor();
                if (event == win.EN_KILLFOCUS) browser_form_end(editor_node);
                return 0;
            }
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_LBUTTONDOWN => {
            _ = win.SetFocus(hwnd);
            browser_click(@floatFromInt(low(lparam) + scroll_x), @floatFromInt(high(lparam) + scroll));
            return 0;
        },
        win.WM_MOUSEMOVE => {
            if (!status_busy) {
                const link = browser_link_at(@floatFromInt(low(lparam) + scroll_x), @floatFromInt(high(lparam) + scroll));
                if (link) |url| {
                    if (!showing_preview) {
                        var tracking: win.TRACKMOUSEEVENT = .{ .cbSize = @sizeOf(win.TRACKMOUSEEVENT), .dwFlags = win.TME_LEAVE, .hwndTrack = hwnd, .dwHoverTime = 0 };
                        _ = win.TrackMouseEvent(&tracking);
                    }
                    setText(status_line, std.mem.span(url));
                    showing_preview = true;
                } else clearPreview();
            }
            return 0;
        },
        win.WM_MOUSELEAVE => {
            clearPreview();
            return 0;
        },
        win.WM_SETCURSOR => {
            var cursor: win.POINT = undefined;
            if ((lparam & 0xffff) == win.HTCLIENT and win.GetCursorPos(&cursor) != 0 and
                win.ScreenToClient(hwnd, &cursor) != 0)
            {
                const interactive = browser_interactive(@floatFromInt(cursor.x + scroll_x), @floatFromInt(cursor.y + scroll));
                _ = win.SetCursor(win_cursor(interactive));
                return 1;
            }
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
}

fn clearPreview() void {
    if (showing_preview) setText(status_line, "");
    showing_preview = false;
}

fn low(value: win.LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)));
}

fn high(value: win.LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)) >> 16);
}

fn focusAddress() void {
    _ = win.SetFocus(edit);
    _ = win.SendMessageW(edit, win.EM_SETSEL, 0, -1);
}

fn handleShortcut(msg: win.MSG) bool {
    if (msg.message != win.WM_KEYDOWN and msg.message != win.WM_SYSKEYDOWN) return false;
    const focus = win.GetFocus();
    const control = win.GetKeyState(win.VK_CONTROL) < 0;
    const alt = win.GetKeyState(win.VK_MENU) < 0;
    if (control and msg.wParam == 'L') {
        focusAddress();
        return true;
    }
    if ((control and msg.wParam == 'R') or msg.wParam == win.VK_F5) {
        browser_reload();
        return true;
    }
    if (alt and (msg.wParam == win.VK_LEFT or msg.wParam == win.VK_RIGHT)) {
        if (win.GetKeyState(win.VK_SHIFT) < 0)
            browser_follow_page_link(msg.wParam == win.VK_RIGHT)
        else
            browser_step(msg.wParam == win.VK_RIGHT);
        return true;
    }
    if (focus == edit and msg.wParam == win.VK_RETURN) {
        var value: [nav.max_url + 1]u16 = undefined;
        const length = win.GetWindowTextW(edit, &value, value.len);
        const input = std.unicode.utf16LeToUtf8AllocZ(allocator, value[0..@intCast(length)]) catch return true;
        defer allocator.free(input);
        _ = win.SetFocus(view);
        edited = false;
        browser_address(input);
        return true;
    }
    if (focus == status_line and control and msg.wParam == 'A') {
        _ = win.SendMessageW(status_line, win.EM_SETSEL, 0, -1);
        return true;
    }
    const editing_form = form_editor != null and focus == form_editor;
    if (editing_form or focus == view) {
        const reverse = win.GetKeyState(win.VK_SHIFT) < 0;
        const form_key: c_int = switch (msg.wParam) {
            win.VK_TAB => if (reverse) 2 else 1,
            win.VK_RETURN => if (editing_form and editor_kind == 3) 0 else 3,
            win.VK_ESCAPE => 4,
            win.VK_SPACE => if (editing_form) 0 else 5,
            else => 0,
        };
        if (form_key != 0) {
            if (editing_form) readFormEditor();
            if (browser_form_key(form_key)) return true;
        }
    }
    if (focus == view and msg.wParam != win.VK_TAB) {
        const position = switch (msg.wParam) {
            win.VK_UP => scroll - 32,
            win.VK_DOWN => scroll + 32,
            win.VK_HOME => 0,
            win.VK_END => height,
            else => return false,
        };
        setScroll(position);
        return true;
    }
    if (msg.wParam == win.VK_TAB) {
        const controls = [_]win.HWND{ back, forward, reload, edit, view, status_line, copy_error };
        const reverse = win.GetKeyState(win.VK_SHIFT) < 0;
        var index: usize = 0;
        for (controls, 0..) |handle, i| if (handle == focus) {
            index = i;
            break;
        };
        for (0..controls.len) |_| {
            index = if (reverse) (index + controls.len - 1) % controls.len else (index + 1) % controls.len;
            if (win.IsWindowVisible(controls[index]) != 0 and win.IsWindowEnabled(controls[index]) != 0) {
                _ = win.SetFocus(controls[index]);
                break;
            }
        }
        return true;
    }
    return false;
}

fn copyStatusError() void {
    if (win.IsWindowVisible(copy_error) == 0) return;
    var start: win.DWORD = 0;
    var end: win.DWORD = 0;
    _ = win.SendMessageW(status_line, win.EM_GETSEL, @intFromPtr(&start), @bitCast(@intFromPtr(&end)));
    _ = win.SendMessageW(status_line, win.EM_SETSEL, 0, -1);
    _ = win.SendMessageW(status_line, win.WM_COPY, 0, 0);
    _ = win.SendMessageW(status_line, win.EM_SETSEL, start, end);
}

fn scrollInfo(mask: win.UINT) win.SCROLLINFO {
    var info: win.SCROLLINFO = std.mem.zeroes(win.SCROLLINFO);
    info.cbSize = @sizeOf(win.SCROLLINFO);
    info.fMask = mask;
    return info;
}

fn setScroll(position: c_int) void {
    if (view == null) return;
    var rect: win.RECT = undefined;
    if (win.GetClientRect(view, &rect) == 0) return;
    const client_width = @max(1, rect.right);
    scroll_x = std.math.clamp(scroll_x, 0, @max(0, document_width_px - client_width));
    var horizontal = scrollInfo(win.SIF_RANGE | win.SIF_PAGE | win.SIF_POS);
    horizontal.nMax = @max(0, document_width_px - 1);
    horizontal.nPage = @intCast(client_width);
    horizontal.nPos = scroll_x;
    _ = win.SetScrollInfo(view, win.SB_HORZ, &horizontal, 1);
    // Toggling the horizontal bar changes the page height.
    if (win.GetClientRect(view, &rect) == 0) return;
    const bounds = @max(1, rect.bottom);
    scroll = std.math.clamp(position, 0, @max(0, height - bounds));
    var info = scrollInfo(win.SIF_RANGE | win.SIF_PAGE | win.SIF_POS | win.SIF_DISABLENOSCROLL);
    info.nMax = @max(0, height - 1);
    info.nPage = @intCast(bounds);
    info.nPos = scroll;
    _ = win.SetScrollInfo(view, win.SB_VERT, &info, 1);
    if (form_editor != null) moveFormEditor();
    _ = win.InvalidateRect(view, null, 0);
}

fn scrollWheel(wparam: win.WPARAM, horizontal: bool) void {
    const delta: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
    const distance = @divTrunc(@as(c_int, delta) * 96, 120);
    if (horizontal or (wparam & win.MK_SHIFT) != 0) {
        scroll_x += if (horizontal) distance else -distance;
        setScroll(scroll);
    } else setScroll(scroll - distance);
}

fn setText(handle: win.HWND, text: []const u8) void {
    const utf16 = std.unicode.utf8ToUtf16LeAllocZ(allocator, text) catch return;
    defer allocator.free(utf16);
    _ = win.SetWindowTextW(handle, utf16.ptr);
}

fn showError(text: []const u8) void {
    const utf16 = std.unicode.utf8ToUtf16LeAllocZ(allocator, text) catch return;
    defer allocator.free(utf16);
    _ = win.MessageBoxW(null, utf16.ptr, wide("Stardust"), win.MB_OK | win.MB_ICONERROR);
}

export fn platform_state(title: [*:0]const u8, url: [*:0]const u8, can_back: bool, can_forward: bool, loading: bool, problem: [*:0]const u8) void {
    const name = std.mem.span(title);
    if (std.mem.eql(u8, name, "Stardust")) {
        setText(window, name);
    } else {
        const caption = std.fmt.allocPrint(allocator, "{s} — Stardust", .{name}) catch return;
        defer allocator.free(caption);
        setText(window, caption);
    }
    if (!edited) {
        writing_address = true;
        setText(edit, std.mem.span(url));
        writing_address = false;
    }
    _ = win.EnableWindow(back, @intFromBool(can_back));
    _ = win.EnableWindow(forward, @intFromBool(can_forward));
    const diagnostic = std.mem.span(problem);
    showing_preview = false;
    status_busy = loading or diagnostic.len != 0;
    setText(status_line, if (diagnostic.len != 0) diagnostic else if (loading) "Loading…" else "");
    if (diagnostic.len == 0 and win.GetFocus() == copy_error) _ = win.SetFocus(view);
    _ = win.ShowWindow(copy_error, if (diagnostic.len != 0) win.SW_SHOW else win.SW_HIDE);
}

export fn platform_redraw(document_width: f32, document_height: f32, scroll_to: f32) void {
    document_width_px = @intFromFloat(@ceil(@min(document_width, 10_000_000)));
    if (scroll_to >= 0) scroll_x = 0;
    height = @intFromFloat(@ceil(@min(document_height, 10_000_000)));
    setScroll(if (scroll_to < 0) scroll else @intFromFloat(@min(scroll_to, 10_000_000)));
}

fn readFormEditor() void {
    if (form_editor == null) return;
    const length = win.GetWindowTextLengthW(form_editor);
    if (length < 0 or length > forms.max_value_bytes) return;
    const size: usize = @intCast(length);
    const buffer = allocator.alloc(u16, size + 1) catch return;
    defer allocator.free(buffer);
    const copied = win.GetWindowTextW(form_editor, buffer.ptr, @intCast(buffer.len));
    const text = std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0..@intCast(copied)]) catch return;
    defer allocator.free(text);
    browser_form_edit(editor_node, text.ptr);
}

fn moveFormEditor() void {
    _ = win.MoveWindow(form_editor, @as(c_int, @intFromFloat(editor_rect.x)) - scroll_x, @as(c_int, @intFromFloat(editor_rect.y)) - scroll, @intFromFloat(@max(1, editor_rect.width)), @intFromFloat(@max(1, editor_rect.height)), 1);
}

export fn platform_form_open(id: u32, rect: Rect, kind: c_int, value: [*:0]const u8, hint: [*:0]const u8, read_only: bool) void {
    if (view == null) return;
    platform_form_close();
    const value_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, std.mem.span(value)) catch return;
    defer allocator.free(value_w);
    const style: win.DWORD = @as(win.DWORD, win.WS_TABSTOP) |
        (if (kind == 3) @as(win.DWORD, win.ES_MULTILINE | win.ES_AUTOVSCROLL | win.ES_WANTRETURN | win.WS_VSCROLL) else win.ES_AUTOHSCROLL) |
        (if (kind == 2) @as(win.DWORD, win.ES_PASSWORD) else 0) |
        (if (read_only) @as(win.DWORD, win.ES_READONLY) else 0);
    form_editor = win_create_child(view, wide("EDIT"), value_w.ptr, win.WS_EX_CLIENTEDGE, style, form_editor_id);
    if (form_editor == null) return;
    editor_node = id;
    editor_kind = kind;
    editor_rect = rect;
    const font = win.GetStockObject(win.DEFAULT_GUI_FONT);
    _ = win.SendMessageW(form_editor, win.WM_SETFONT, @intFromPtr(font), 1);
    _ = win.SendMessageW(form_editor, win.EM_SETLIMITTEXT, forms.max_value_bytes / 3, 0);
    if (kind != 3 and hint[0] != 0) {
        if (std.unicode.utf8ToUtf16LeAllocZ(allocator, std.mem.span(hint))) |hint_w| {
            defer allocator.free(hint_w);
            const set_cue_banner = 0x1501;
            _ = win.SendMessageW(form_editor, set_cue_banner, 1, @bitCast(@intFromPtr(hint_w.ptr)));
        } else |_| {}
    }
    moveFormEditor();
    _ = win.SetFocus(form_editor);
    _ = win.SendMessageW(form_editor, win.EM_SETSEL, value_w.len, @intCast(value_w.len));
}

export fn platform_form_position(rect: Rect) void {
    if (form_editor == null) return;
    editor_rect = rect;
    moveFormEditor();
}

export fn platform_form_close() void {
    if (form_editor == null) return;
    const old = form_editor;
    form_editor = null;
    _ = win.DestroyWindow(old);
}

export fn platform_form_page_focus() void {
    if (view != null) _ = win.SetFocus(view);
}

export fn platform_form_reveal(rect: Rect) void {
    if (view == null) return;
    var client: win.RECT = undefined;
    if (win.GetClientRect(view, &client) == 0) return;
    const top: c_int = @intFromFloat(rect.y);
    const bottom: c_int = @intFromFloat(@ceil(rect.y + rect.height));
    const left: c_int = @intFromFloat(rect.x);
    const right: c_int = @intFromFloat(@ceil(rect.x + rect.width));
    if (right > scroll_x + client.right) scroll_x = right - client.right;
    if (left < scroll_x) scroll_x = left;
    setScroll(if (top < scroll) top else @max(scroll, bottom - client.bottom));
}

export fn platform_form_choose(rect: Rect, choices: [*]const FormChoice, count: usize) u32 {
    if (view == null) return 0;
    const menu = win.CreatePopupMenu();
    if (menu == null) return 0;
    defer _ = win.DestroyMenu(menu);
    for (choices[0..count], 0..) |choice, index| {
        const text = std.unicode.utf8ToUtf16LeAllocZ(allocator, std.mem.span(choice.title)) catch return 0;
        defer allocator.free(text);
        const flags: win.UINT = @intCast(win.MF_STRING | if (choice.disabled) win.MF_GRAYED else @as(c_long, 0));
        if (win.AppendMenuW(menu, flags, index + 1, text.ptr) == 0) return 0;
    }
    var origin: win.POINT = .{ .x = @as(c_int, @intFromFloat(rect.x)) - scroll_x, .y = @as(c_int, @intFromFloat(rect.y + rect.height)) - scroll };
    if (win.ClientToScreen(view, &origin) == 0) return 0;
    return @intCast(win.TrackPopupMenu(menu, win.TPM_RETURNCMD | win.TPM_NONOTIFY, origin.x, origin.y, 0, window, null));
}

const Download = struct {
    session: win.HINTERNET,
    cache_headers: CacheHeaders = .{},
    validators: ?[:0]u16 = null,
    id: u64,
    limit: usize,
    owner: win.HWND,
    url: [:0]u16,
    form_body: ?[]u8 = null,
    cookie_header: ?[:0]u16 = null,
    status: c_uint = 0,
    body: std.ArrayList(u8) = .empty,
    location: ?[:0]u8 = null,
    content_type: ?[:0]u8 = null,
    csp: ?[:0]u8 = null,
    set_cookies: [max_set_cookies][:0]u8 = undefined,
    set_cookie_count: usize = 0,
    problem: ?[:0]const u8 = null,

    fn destroy(self: *Download) void {
        allocator.free(self.url);
        if (self.validators) |v| allocator.free(v);
        inline for (@typeInfo(CacheHeaders).@"struct".field_names) |name| {
            if (@field(self.cache_headers, name)) |value| allocator.free(std.mem.span(value));
        }
        if (self.form_body) |data| allocator.free(data);
        if (self.cookie_header) |value| allocator.free(value);
        self.body.deinit(allocator);
        if (self.location) |value| allocator.free(value);
        if (self.content_type) |value| allocator.free(value);
        if (self.csp) |value| allocator.free(value);
        for (self.set_cookies[0..self.set_cookie_count]) |value| allocator.free(value);
        allocator.destroy(self);
    }

    fn fetch(self: *Download) !void {
        const started = win.GetTickCount64();
        var components: win.URL_COMPONENTS = std.mem.zeroes(win.URL_COMPONENTS);
        components.dwStructSize = @sizeOf(win.URL_COMPONENTS);
        components.dwSchemeLength = 1;
        components.dwHostNameLength = 1;
        components.dwUserNameLength = 1;
        components.dwPasswordLength = 1;
        components.dwUrlPathLength = 1;
        components.dwExtraInfoLength = 1;
        if (win.WinHttpCrackUrl(self.url.ptr, @intCast(self.url.len), win.ICU_REJECT_USERPWD, &components) == 0 or
            components.nScheme != win.INTERNET_SCHEME_HTTPS or components.dwHostNameLength == 0 or
            components.dwUserNameLength != 0 or components.dwPasswordLength != 0)
            return error.Address;
        const host = try allocator.dupeSentinel(u16, components.lpszHostName[0..components.dwHostNameLength], 0);
        defer allocator.free(host);
        var request_path: std.ArrayList(u16) = .empty;
        defer request_path.deinit(allocator);
        try request_path.appendSlice(allocator, if (components.dwUrlPathLength == 0)
            wide("/")
        else
            components.lpszUrlPath[0..components.dwUrlPathLength]);
        if (components.dwExtraInfoLength != 0)
            try request_path.appendSlice(allocator, components.lpszExtraInfo[0..components.dwExtraInfoLength]);
        try request_path.append(allocator, 0);
        const connection = win.WinHttpConnect(self.session, host.ptr, components.nPort, 0) orelse return error.Transport;
        defer _ = win.WinHttpCloseHandle(connection);
        const request = win.WinHttpOpenRequest(connection, if (self.form_body != null) wide("POST") else wide("GET"), @ptrCast(request_path.items.ptr), null, null, null, win.WINHTTP_FLAG_SECURE) orelse return error.Transport;
        defer _ = win.WinHttpCloseHandle(request);
        var flags: win.DWORD = win.WINHTTP_DISABLE_REDIRECTS | win.WINHTTP_DISABLE_COOKIES | win.WINHTTP_DISABLE_AUTHENTICATION;
        if (win.WinHttpSetOption(request, win.WINHTTP_OPTION_DISABLE_FEATURE, &flags, @sizeOf(win.DWORD)) == 0)
            return error.Transport;
        var decompress: win.DWORD = win.WINHTTP_DECOMPRESSION_FLAG_GZIP | win.WINHTTP_DECOMPRESSION_FLAG_DEFLATE;
        if (win.WinHttpSetOption(request, win.WINHTTP_OPTION_DECOMPRESSION, &decompress, @sizeOf(win.DWORD)) == 0)
            return error.Transport;
        if (self.cookie_header) |value| {
            if (win.WinHttpAddRequestHeaders(request, value.ptr, @intCast(value.len), win.WINHTTP_ADDREQ_FLAG_ADD) == 0)
                return error.Transport;
        }
        if (self.validators) |value| {
            if (win.WinHttpAddRequestHeaders(request, value.ptr, @intCast(value.len), win.WINHTTP_ADDREQ_FLAG_ADD) == 0) return error.Transport;
        }
        const content_header = wide("Content-Type: application/x-www-form-urlencoded\r\n");
        const body = self.form_body;
        const length: win.DWORD = if (body) |data| @intCast(data.len) else 0;
        const outgoing: win.LPVOID = if (body != null and length != 0) @ptrCast(body.?.ptr) else null;
        if (win.WinHttpSendRequest(request, if (body != null) content_header else null, if (body != null) content_header.len else 0, outgoing, length, length, 0) == 0 or win.WinHttpReceiveResponse(request, null) == 0) {
            return switch (win.GetLastError()) {
                win.ERROR_WINHTTP_SECURE_FAILURE, win.ERROR_WINHTTP_SECURE_CERT_DATE_INVALID, win.ERROR_WINHTTP_SECURE_CERT_CN_INVALID, win.ERROR_WINHTTP_SECURE_INVALID_CA => error.Certificate,
                win.ERROR_WINHTTP_TIMEOUT => error.Timeout,
                else => error.Transport,
            };
        }
        var size: win.DWORD = @sizeOf(win.DWORD);
        if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_STATUS_CODE | win.WINHTTP_QUERY_FLAG_NUMBER, null, &self.status, &size, null) == 0) return error.Transport;
        try self.readSetCookies(request);
        if (nav.isRedirect(self.status)) {
            self.location = try header(request, win.WINHTTP_QUERY_LOCATION);
            return;
        }
        if (self.status == 200 or self.status == 304) {
            inline for (@typeInfo(CacheHeaders).@"struct".field_names, .{
                win.WINHTTP_QUERY_CACHE_CONTROL, win.WINHTTP_QUERY_VARY, win.WINHTTP_QUERY_ETAG,
                win.WINHTTP_QUERY_LAST_MODIFIED, win.WINHTTP_QUERY_DATE, win.WINHTTP_QUERY_AGE,
                win.WINHTTP_QUERY_EXPIRES,
            }) |name, field| {
                const value = cacheHeader(request, field) catch {
                    // Ambiguous or oversized metadata makes this response uncacheable.
                    if (self.cache_headers.control) |old| allocator.free(std.mem.span(old));
                    self.cache_headers.control = null;
                    self.cache_headers.control = (try allocator.dupeSentinel(u8, "no-store", 0)).ptr;
                    break;
                };
                if (value) |v| @field(self.cache_headers, name) = v.ptr;
            }
        }
        if (self.status == 304) return;
        self.content_type = try header(request, win.WINHTTP_QUERY_CONTENT_TYPE);
        if (self.status >= 200 and self.status < 300) self.csp = try contentSecurityPolicy(request);
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            if (win.GetTickCount64() - started > 30_000) return error.Timeout;
            var bytes: win.DWORD = 0;
            if (win.WinHttpReadData(request, &buffer, buffer.len, &bytes) == 0) return error.Transport;
            if (bytes == 0) break;
            if (bytes > self.limit - self.body.items.len) return error.TooLarge;
            try self.body.appendSlice(allocator, buffer[0..bytes]);
        }
    }

    fn readSetCookies(self: *Download, request: win.HINTERNET) !void {
        var index: win.DWORD = 0;
        var buffer: [4097]u16 = undefined;
        while (index < max_set_cookies) {
            const requested = index;
            var size: win.DWORD = @sizeOf(@TypeOf(buffer));
            if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_SET_COOKIE, null, &buffer, &size, &index) == 0) {
                if (win.GetLastError() != win.ERROR_INSUFFICIENT_BUFFER) break;
                index = requested + 1;
                continue;
            }
            const value = buffer[0 .. size / @sizeOf(u16)];
            if (std.mem.indexOfScalar(u16, value, 0) != null) continue;
            const cookie = std.unicode.utf16LeToUtf8AllocZ(allocator, value) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            self.set_cookies[self.set_cookie_count] = cookie;
            self.set_cookie_count += 1;
        }
    }
};

fn cacheHeader(request: win.HINTERNET, field: win.DWORD) !?[:0]u8 {
    var buffer: [2048]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    var index: win.DWORD = 0;
    if (win.WinHttpQueryHeaders(request, field, null, &buffer, &size, &index) == 0) {
        if (win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return null;
        return error.InvalidHeader;
    }
    const len = size / 2;
    size = 0;
    if (win.WinHttpQueryHeaders(request, field, null, null, &size, &index) != 0 or win.GetLastError() != win.ERROR_WINHTTP_HEADER_NOT_FOUND)
        return error.DuplicateHeader;
    return try std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0..len]);
}

fn header(request: win.HINTERNET, field: win.DWORD) !?[:0]u8 {
    var buffer: [nav.max_url + 1]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    if (win.WinHttpQueryHeaders(request, field, null, &buffer, &size, null) == 0) return null;
    const value = buffer[0 .. size / @sizeOf(u16)];
    if (value.len > 0 and value[value.len - 1] == 0)
        return try std.unicode.utf16LeToUtf8AllocZ(allocator, value[0 .. value.len - 1]);
    return try std.unicode.utf16LeToUtf8AllocZ(allocator, value);
}

fn contentSecurityPolicy(request: win.HINTERNET) !?[:0]u8 {
    const name = wide("Content-Security-Policy");
    var buffer: [4096]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    var index: win.DWORD = 0;
    if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_CUSTOM, name, &buffer, &size, &index) == 0) {
        if (win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return null;
        return try allocator.dupeSentinel(u8, "unsupported", 0);
    }
    const value = try std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0 .. size / @sizeOf(u16)]);
    errdefer allocator.free(value);
    size = 0;
    if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_CUSTOM, name, null, &size, &index) == 0 and
        win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return value;
    const unsupported = try allocator.dupeSentinel(u8, "unsupported", 0);
    allocator.free(value);
    return unsupported;
}

fn worker(pointer: ?*anyopaque) callconv(.winapi) win.DWORD {
    const request: *Download = @ptrCast(@alignCast(pointer.?));
    request.fetch() catch |err| {
        request.problem = switch (err) {
            error.Address => "The HTTPS address is not valid.",
            error.Certificate => "The connection failed certificate validation.",
            error.Timeout => "The HTTPS connection timed out.",
            error.TooLarge => "The response exceeded the download limit.",
            else => "The HTTPS request could not complete.",
        };
    };
    if (win.PostMessageW(request.owner, response_message, 0, @bitCast(@intFromPtr(request))) == 0)
        request.destroy();
    return 0;
}

export fn platform_request(id: u64, url: [*:0]const u8, limit: usize, body: ?[*]const u8, body_length: usize, cookie: ?[*:0]const u8, etag: ?[*:0]const u8, modified: ?[*:0]const u8) bool {
    if (active_requests >= 24 or window == null) return false;
    // One process-lifetime session allows WinHTTP to reuse connections
    // across concurrent workers. Each worker owns its request handles.
    if (http_session == null) {
        const session = win.WinHttpOpen(wide("Stardust/0.1"), win.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, 0) orelse return false;
        if (win.WinHttpSetTimeouts(session, 5000, 12000, 12000, 12000) == 0) {
            _ = win.WinHttpCloseHandle(session);
            return false;
        }
        var protocols: win.DWORD = win.WINHTTP_PROTOCOL_FLAG_HTTP2;
        _ = win.WinHttpSetOption(session, win.WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, &protocols, @sizeOf(win.DWORD));
        http_session = session;
    }
    const request = allocator.create(Download) catch return false;
    request.* = .{
        .session = http_session,
        .id = id,
        .limit = limit,
        .owner = window,
        .url = std.unicode.utf8ToUtf16LeAllocZ(allocator, std.mem.span(url)) catch {
            allocator.destroy(request);
            return false;
        },
    };
    if (body) |data| {
        request.form_body = allocator.dupe(u8, data[0..body_length]) catch {
            request.destroy();
            return false;
        };
    }
    if (cookie) |value| {
        const field = std.fmt.allocPrint(allocator, "Cookie: {s}\r\n", .{std.mem.span(value)}) catch {
            request.destroy();
            return false;
        };
        defer allocator.free(field);
        request.cookie_header = std.unicode.utf8ToUtf16LeAllocZ(allocator, field) catch {
            request.destroy();
            return false;
        };
    }
    if (etag != null or modified != null) {
        var buf: [2200]u8 = undefined;
        const validators = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}{s}", .{
            if (etag != null) "If-None-Match: " else "",         if (etag) |v| std.mem.span(v) else "",     if (etag != null) "\r\n" else "",
            if (modified != null) "If-Modified-Since: " else "", if (modified) |v| std.mem.span(v) else "", if (modified != null) "\r\n" else "",
        }) catch {
            request.destroy();
            return false;
        };
        request.validators = std.unicode.utf8ToUtf16LeAllocZ(allocator, validators) catch {
            request.destroy();
            return false;
        };
    }
    const task = win.CreateThread(null, 0, worker, request, 0, null) orelse {
        request.destroy();
        return false;
    };
    active_requests += 1;
    _ = win.CloseHandle(task);
    return true;
}
