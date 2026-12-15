const std = @import("std");
const html = @import("document.zig");
const nav = @import("navigation.zig");
const session_cookies = @import("session_cookies.zig");
const wire = @import("script_wire.zig");
const Allocator = std.mem.Allocator;

const Context = *opaque {};
const String = *opaque {};
const Value = *opaque {};
const Callback = *const fn (Context, Value, Value, usize, ?[*]const Value, *?Value) callconv(.c) ?Value;

extern fn platform_jsc_symbol(name: [*:0]const u8) ?*anyopaque;
extern fn platform_script_monotonic_ns() u64;

const Api = struct {
    JSGlobalContextCreate: *const fn (?*anyopaque) callconv(.c) ?Context,
    JSGlobalContextRelease: *const fn (Context) callconv(.c) void,
    JSContextGetGlobalObject: *const fn (Context) callconv(.c) Value,
    JSStringCreateWithCharacters: *const fn ([*]const u16, usize) callconv(.c) ?String,
    JSStringRelease: *const fn (String) callconv(.c) void,
    JSStringGetLength: *const fn (String) callconv(.c) usize,
    JSStringGetCharactersPtr: *const fn (String) callconv(.c) ?[*]const u16,
    JSStringGetMaximumUTF8CStringSize: *const fn (String) callconv(.c) usize,
    JSStringGetUTF8CString: *const fn (String, [*]u8, usize) callconv(.c) usize,
    JSObjectMakeArray: *const fn (Context, usize, ?[*]const Value, *?Value) callconv(.c) ?Value,
    JSObjectMakeFunctionWithCallback: *const fn (Context, String, Callback) callconv(.c) Value,
    JSObjectSetProperty: *const fn (Context, Value, String, Value, c_uint, *?Value) callconv(.c) void,
    JSObjectCallAsFunction: *const fn (Context, Value, ?Value, usize, ?[*]const Value, *?Value) callconv(.c) ?Value,
    JSObjectIsFunction: *const fn (Context, Value) callconv(.c) bool,
    JSValueIsObject: *const fn (Context, Value) callconv(.c) bool,
    JSValueToNumber: *const fn (Context, Value, *?Value) callconv(.c) f64,
    JSValueToStringCopy: *const fn (Context, Value, *?Value) callconv(.c) ?String,
    JSValueMakeNull: *const fn (Context) callconv(.c) Value,
    JSValueMakeUndefined: *const fn (Context) callconv(.c) Value,
    JSValueMakeBoolean: *const fn (Context, bool) callconv(.c) Value,
    JSValueMakeNumber: *const fn (Context, f64) callconv(.c) Value,
    JSValueMakeString: *const fn (Context, String) callconv(.c) Value,
    JSValueProtect: *const fn (Context, Value) callconv(.c) void,
    JSValueUnprotect: *const fn (Context, Value) callconv(.c) void,
    JSEvaluateScript: *const fn (Context, String, ?Value, ?String, c_int, *?Value) callconv(.c) ?Value,

    fn load() !Api {
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |field| {
            const symbol = platform_jsc_symbol(field) orelse return error.JavaScriptCoreUnavailable;
            @field(api, field) = @ptrCast(@alignCast(symbol));
        }
        return api;
    }
};

const Listener = struct { target: html.NodeId, function: Value };
const Timer = struct { id: u32, deadline: u64, function: Value, nesting: u8, interval_ms: ?u32 };
const max_pending_timers = 128;
var active: ?*Runtime = null;

const LocationProperty = enum(u8) {
    href,
    protocol,
    host,
    hostname,
    port,
    pathname,
    search,
    hash,
    origin,
};

const Location = struct {
    arena: std.heap.ArenaAllocator,
    url: []const u8,
    values: [@typeInfo(LocationProperty).@"enum".field_names.len][]const u8,

    fn init(allocator: Allocator, input: []const u8) !Location {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const temporary = arena.allocator();
        const url = try temporary.dupe(u8, input);
        const uri = try nav.checked(url);
        const hostname = try std.ascii.allocLowerString(temporary, uri.host.?.percent_encoded);
        const port = if (uri.port) |number|
            if (number == 443) "" else try std.fmt.allocPrint(temporary, "{d}", .{number})
        else
            "";
        const host = if (port.len == 0) hostname else try std.fmt.allocPrint(temporary, "{s}:{s}", .{ hostname, port });
        const origin = try std.fmt.allocPrint(temporary, "https://{s}", .{host});
        const path = if (uri.path.isEmpty()) "/" else uri.path.percent_encoded;
        const query = if (uri.query) |value| try std.fmt.allocPrint(temporary, "?{s}", .{value.percent_encoded}) else "";
        const fragment = if (uri.fragment) |value| try std.fmt.allocPrint(temporary, "#{s}", .{value.percent_encoded}) else "";
        const href = try std.fmt.allocPrint(temporary, "{s}{s}{s}{s}", .{ origin, path, query, fragment });
        return .{
            .arena = arena,
            .url = url,
            .values = .{ href, "https:", host, hostname, port, path, if (query.len > 1) query else "", if (fragment.len > 1) fragment else "", origin },
        };
    }
};

const NavigationRequest = struct { url: []u8, replace: bool };
const CookieWrite = struct { field: []u8, written_at: u64 };
const FetchJob = struct { id: u32, complete: Value };
const FetchRequest = struct { id: u32, url: []u8 };

pub const Runtime = struct {
    api: Api,
    context: Context,
    document: *html.Document,
    listeners: std.ArrayList(Listener) = .empty,
    changed: bool = false,
    image_requests: std.ArrayList(wire.Image) = .empty,
    diagnostic: ?[]u8 = null,
    document_ready: ?Value = null,
    current_script: ?html.NodeId = null,
    timers: std.ArrayList(Timer) = .empty,
    next_timer_id: u32 = 1,
    timer_nesting: u8 = 0,
    location: ?Location = null,
    cookies: session_cookies.Jar = .{},
    cookies_enabled: bool = false,
    cookie_writes: std.ArrayList(CookieWrite) = .empty,
    navigation: ?NavigationRequest = null,
    fetch_jobs: std.ArrayList(FetchJob) = .empty,
    fetch_requests: std.ArrayList(FetchRequest) = .empty,
    next_fetch_id: u32 = 1,
    time_origin_ns: u64 = 0,
    allocator: Allocator,

    pub fn create(allocator: Allocator, document: *html.Document, page_url: ?[]const u8) !Runtime {
        const api = try Api.load();
        var runtime: Runtime = .{
            .api = api,
            .context = api.JSGlobalContextCreate(null) orelse return error.ContextCreationFailed,
            .document = document,
            .allocator = allocator,
        };
        errdefer runtime.deinit();
        try runtime.install("__find", find);
        try runtime.install("__query", queryNodes);
        try runtime.install("__get", getText);
        try runtime.install("__set", setText);
        try runtime.install("__inspect", inspectNode);
        try runtime.install("__attribute", getAttribute);
        try runtime.install("__listen", listen);
        try runtime.install("__appendImage", appendImage);
        if (page_url) |url| {
            runtime.time_origin_ns = platform_script_monotonic_ns();
            runtime.location = try Location.init(allocator, url);
            try runtime.install("__readLocation", readLocation);
            try runtime.install("__requestNavigation", requestNavigation);
            try runtime.install("__readCookies", readCookies);
            try runtime.install("__writeCookie", writeCookie);
            try runtime.install("__cookiesEnabled", cookiesEnabled);
            try runtime.install("__scheduleTimeout", scheduleTimeout);
            try runtime.install("__cancelTimeout", cancelTimeout);
            try runtime.install("__requestFetch", requestFetch);
            try runtime.install("__performanceNow", performanceNow);
            try runtime.install("__encodeBase64", encodeBase64);
            try runtime.evaluate(@embedFile("encoding.js"));
        }
        const document_ready = (try runtime.evaluateValue(bootstrap)) orelse return error.ContextCreationFailed;
        runtime.api.JSValueProtect(runtime.context, document_ready);
        runtime.document_ready = document_ready;
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        for (self.document.nodes.items) |*node| {
            if (node.replacement) |text| self.allocator.free(text);
            node.replacement = null;
        }
        for (self.listeners.items) |entry| self.api.JSValueUnprotect(self.context, entry.function);
        self.listeners.deinit(self.allocator);
        self.clearImages();
        self.image_requests.deinit(self.allocator);
        if (self.diagnostic) |message| self.allocator.free(message);
        if (self.document_ready) |callback| self.api.JSValueUnprotect(self.context, callback);
        for (self.timers.items) |timer| self.api.JSValueUnprotect(self.context, timer.function);
        self.timers.deinit(self.allocator);
        self.clearTaskRequests();
        self.cookie_writes.deinit(self.allocator);
        self.fetch_requests.deinit(self.allocator);
        for (self.fetch_jobs.items) |job| self.api.JSValueUnprotect(self.context, job.complete);
        self.fetch_jobs.deinit(self.allocator);
        self.cookies.deinit(self.allocator);
        if (self.location) |*location| location.arena.deinit();
        self.api.JSGlobalContextRelease(self.context);
    }

    pub fn clearImages(self: *Runtime) void {
        for (self.image_requests.items) |image| {
            self.allocator.free(image.src);
            self.allocator.free(image.alt);
        }
        self.image_requests.clearRetainingCapacity();
    }

    pub fn clearTaskRequests(self: *Runtime) void {
        for (self.cookie_writes.items) |write| self.allocator.free(write.field);
        self.cookie_writes.clearRetainingCapacity();
        if (self.navigation) |request| self.allocator.free(request.url);
        self.navigation = null;
        for (self.fetch_requests.items) |request| self.allocator.free(request.url);
        self.fetch_requests.clearRetainingCapacity();
    }

    pub fn prepareTask(self: *Runtime, url: []const u8, cookies: []const session_cookies.Cookie) !void {
        const current = if (self.location) |*location| location else return error.NoDocumentLocation;
        if (!nav.sameOrigin(current.url, url)) return error.InvalidDocumentLocation;
        if (!std.mem.eql(u8, current.url, url)) {
            const next = try Location.init(self.allocator, url);
            current.arena.deinit();
            current.* = next;
        }
        self.cookies.restoreScriptCookies(self.allocator, current.url, cookies) catch |err| {
            if (err != error.CookiePathNotAllowed or cookies.len != 0) return err;
            self.cookies.deinit(self.allocator);
            self.cookies_enabled = false;
            return;
        };
        self.cookies_enabled = true;
    }

    fn install(self: *Runtime, name: []const u8, callback: Callback) !void {
        const key = try self.string(name);
        defer self.api.JSStringRelease(key);
        const function = self.api.JSObjectMakeFunctionWithCallback(self.context, key, callback);
        var exception: ?Value = null;
        self.api.JSObjectSetProperty(self.context, self.api.JSContextGetGlobalObject(self.context), key, function, 0, &exception);
        if (exception != null) return error.JavaScriptException;
    }

    pub fn evaluate(self: *Runtime, source: []const u8) !void {
        _ = try self.evaluateValue(source);
    }

    fn evaluateValue(self: *Runtime, source: []const u8) !?Value {
        const script = try self.string(source);
        defer self.api.JSStringRelease(script);
        var exception: ?Value = null;
        std.debug.assert(active == null);
        active = self;
        defer active = null;
        const result = self.api.JSEvaluateScript(self.context, script, null, null, 1, &exception);
        if (exception) |value| {
            self.recordException(value);
            return error.JavaScriptException;
        }
        return result;
    }

    pub fn evaluateScript(self: *Runtime, node: html.NodeId, source: []const u8) void {
        self.current_script = node;
        defer self.current_script = null;
        self.evaluate(source) catch {};
    }

    pub fn documentReady(self: *Runtime, command: wire.Command) void {
        const callback = self.document_ready orelse return;
        std.debug.assert(active == null);
        active = self;
        defer active = null;
        var exception: ?Value = null;
        const phase: []const u8 = switch (command) {
            .document_interactive => "interactive",
            .document_ready => "DOMContentLoaded",
            .window_load => "complete",
            else => unreachable,
        };
        const args = [_]Value{self.stringValue(phase)};
        _ = self.api.JSObjectCallAsFunction(self.context, callback, null, 1, &args, &exception);
        if (exception) |value| self.recordException(value);
    }

    fn nextTimer(self: *const Runtime) ?usize {
        if (self.timers.items.len == 0) return null;
        var next: usize = 0;
        for (self.timers.items[1..], 1..) |timer, index| {
            if (timer.deadline < self.timers.items[next].deadline) next = index;
        }
        return next;
    }

    pub fn nextTimerDelay(self: *const Runtime) ?u32 {
        const index = self.nextTimer() orelse return null;
        const remaining = self.timers.items[index].deadline -| platform_script_monotonic_ns();
        const milliseconds = std.math.divCeil(u64, remaining, std.time.ns_per_ms) catch unreachable;
        return @intCast(milliseconds);
    }

    pub fn runTimer(self: *Runtime) void {
        const index = self.nextTimer() orelse return;
        if (self.timers.items[index].deadline > platform_script_monotonic_ns()) return;
        const timer = self.timers.orderedRemove(index);
        defer self.api.JSValueUnprotect(self.context, timer.function);
        std.debug.assert(active == null);
        active = self;
        defer active = null;
        // Keep the interval's ID live during its callback so either clear API
        // can cancel the next tick. The running callback retains its own root.
        if (timer.interval_ms) |delay| {
            var next = timer;
            next.nesting +|= 1;
            const effective_delay = if (timer.nesting > 5) @max(delay, 4) else delay;
            next.deadline = platform_script_monotonic_ns() + @as(u64, effective_delay) * std.time.ns_per_ms;
            self.api.JSValueProtect(self.context, next.function);
            self.timers.appendAssumeCapacity(next);
        }
        self.timer_nesting = timer.nesting;
        defer self.timer_nesting = 0;
        var exception: ?Value = null;
        _ = self.api.JSObjectCallAsFunction(self.context, timer.function, null, 0, null, &exception);
        if (exception) |value| self.recordException(value);
    }

    pub fn completeFetch(self: *Runtime, id: u32, result: wire.FetchResult) void {
        const index = for (self.fetch_jobs.items, 0..) |job, i| {
            if (job.id == id) break i;
        } else return;
        const job = self.fetch_jobs.orderedRemove(index);
        defer self.api.JSValueUnprotect(self.context, job.complete);

        const body = if (std.mem.startsWith(u8, result.body, "\xef\xbb\xbf")) result.body[3..] else result.body;
        const url_value = self.stringValue(result.url);
        self.api.JSValueProtect(self.context, url_value);
        defer self.api.JSValueUnprotect(self.context, url_value);
        const body_value = self.stringValue(body);
        self.api.JSValueProtect(self.context, body_value);
        defer self.api.JSValueUnprotect(self.context, body_value);
        const status: u32 = if (result.failed) 0 else result.status;
        const args = [_]Value{ self.api.JSValueMakeNumber(self.context, @floatFromInt(status)), url_value, body_value };

        std.debug.assert(active == null);
        active = self;
        defer active = null;
        var exception: ?Value = null;
        _ = self.api.JSObjectCallAsFunction(self.context, job.complete, null, args.len, &args, &exception);
        if (exception) |value| self.recordException(value);
    }

    pub fn handlesClick(self: *const Runtime, id: html.NodeId) bool {
        for (self.listeners.items) |entry| if (entry.target == id) return true;
        return false;
    }

    pub fn click(self: *Runtime, id: html.NodeId) void {
        self.changed = false;
        std.debug.assert(active == null);
        active = self;
        defer active = null;
        for (self.listeners.items) |entry| {
            if (entry.target != id) continue;
            var exception: ?Value = null;
            const callback = entry.function;
            self.api.JSValueProtect(self.context, callback);
            defer self.api.JSValueUnprotect(self.context, callback);
            _ = self.api.JSObjectCallAsFunction(self.context, callback, null, 0, null, &exception);
            if (exception) |value| self.recordException(value);
            return;
        }
    }

    fn string(self: *const Runtime, text: []const u8) !String {
        const utf16 = try std.unicode.utf8ToUtf16LeAlloc(self.allocator, text);
        defer self.allocator.free(utf16);
        return self.api.JSStringCreateWithCharacters(utf16.ptr, utf16.len) orelse error.JavaScriptStringFailed;
    }

    fn valueText(self: *Runtime, value: Value, exception: *?Value) ?[]u8 {
        const value_string = self.api.JSValueToStringCopy(self.context, value, exception) orelse return null;
        defer self.api.JSStringRelease(value_string);
        const capacity = self.api.JSStringGetMaximumUTF8CStringSize(value_string);
        if (capacity == 0 or capacity > 256 * 1024) return null;
        const utf8 = self.allocator.alloc(u8, capacity) catch return null;
        defer self.allocator.free(utf8);
        const length = self.api.JSStringGetUTF8CString(value_string, utf8.ptr, capacity);
        if (length == 0) return null;
        return self.allocator.dupe(u8, utf8[0 .. length - 1]) catch null;
    }

    fn nodeId(self: *Runtime, value: Value, exception: *?Value) ?html.NodeId {
        const id = self.readableNodeId(value, exception) orelse return null;
        return if (id == 0) null else id;
    }

    fn readableNodeId(self: *Runtime, value: Value, exception: *?Value) ?html.NodeId {
        const number = self.api.JSValueToNumber(self.context, value, exception);
        if (!std.math.isFinite(number) or number < 0 or @trunc(number) != number or
            number >= @as(f64, @floatFromInt(self.document.nodes.items.len))) return null;
        return @intFromFloat(number);
    }

    fn stringValue(self: *Runtime, text: []const u8) Value {
        const value = self.string(text) catch return self.api.JSValueMakeNull(self.context);
        defer self.api.JSStringRelease(value);
        return self.api.JSValueMakeString(self.context, value);
    }

    fn nodeValue(self: *Runtime, id: ?html.NodeId) Value {
        return if (id) |node| self.api.JSValueMakeNumber(self.context, @floatFromInt(node)) else self.api.JSValueMakeNull(self.context);
    }

    fn recordException(self: *Runtime, value: Value) void {
        var nested: ?Value = null;
        if (self.diagnostic) |message| self.allocator.free(message);
        self.diagnostic = self.valueText(value, &nested);
    }
};

fn performanceNow(context: Context, _: Value, _: Value, _: usize, _: ?[*]const Value, _: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const elapsed = platform_script_monotonic_ns() -| self.time_origin_ns;
    // The controlled context is not cross-origin isolated.
    const tenths = elapsed / (100 * std.time.ns_per_us);
    return self.api.JSValueMakeNumber(context, @as(f64, @floatFromInt(tenths)) / 10);
}

fn cookiesEnabled(context: Context, _: Value, _: Value, _: usize, _: ?[*]const Value, _: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    return self.api.JSValueMakeBoolean(context, self.cookies_enabled);
}

fn encodeBase64(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 1) return none;
    const string = self.api.JSValueToStringCopy(context, arguments.?[0], exception) orelse return none;
    defer self.api.JSStringRelease(string);
    const length = self.api.JSStringGetLength(string);
    if (length == 0) return self.stringValue("");
    const code_units = self.api.JSStringGetCharactersPtr(string) orelse return none;
    const latin1 = self.allocator.alloc(u8, length) catch return none;
    defer self.allocator.free(latin1);
    for (code_units[0..length], latin1) |unit, *byte| {
        byte.* = std.math.cast(u8, unit) orelse return self.api.JSValueMakeUndefined(context);
    }
    const encoder = std.base64.standard.Encoder;
    const encoded = self.allocator.alloc(u8, encoder.calcSize(length)) catch return none;
    defer self.allocator.free(encoded);
    return self.stringValue(encoder.encode(encoded, latin1));
}

fn readLocation(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    const location = if (self.location) |*value| value else return none;
    if (count != 1) return none;
    const index = self.api.JSValueToNumber(context, arguments.?[0], exception);
    if (!std.math.isFinite(index) or index < 0 or @trunc(index) != index or
        index >= @as(f64, @floatFromInt(location.values.len))) return none;
    return self.stringValue(location.values[@intFromFloat(index)]);
}

fn requestNavigation(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const undefined_value = self.api.JSValueMakeUndefined(context);
    if (self.location == null or count != 2) return undefined_value;
    const args = arguments.?;
    const mode = self.api.JSValueToNumber(context, args[1], exception);
    if (mode != 1 and mode != 2) return undefined_value;
    const raw = self.valueText(args[0], exception) orelse return undefined_value;
    defer self.allocator.free(raw);
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0 or url.len > nav.max_url) return undefined_value;
    for (url) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\') return undefined_value;
    }
    const copy = self.allocator.dupe(u8, url) catch return undefined_value;
    if (self.navigation) |prior| self.allocator.free(prior.url);
    self.navigation = .{ .url = copy, .replace = mode == 2 };
    return undefined_value;
}

fn readCookies(_: Context, _: Value, _: Value, _: usize, _: ?[*]const Value, _: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const location = if (self.location) |*value| value else return self.stringValue("");
    const cookies = self.cookies.scriptHeader(self.allocator, location.url) catch return self.stringValue("");
    if (cookies) |value| {
        defer self.allocator.free(value);
        return self.stringValue(value);
    }
    return self.stringValue("");
}

fn writeCookie(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const undefined_value = self.api.JSValueMakeUndefined(context);
    const location = if (self.location) |*value| value else return undefined_value;
    if (count != 1 or self.cookie_writes.items.len >= wire.max_cookie_writes) return undefined_value;
    const field = self.valueText(arguments.?[0], exception) orelse return undefined_value;
    var queued = false;
    defer if (!queued) self.allocator.free(field);
    if (field.len == 0 or field.len > wire.max_cookie_field) return undefined_value;
    self.cookie_writes.ensureUnusedCapacity(self.allocator, 1) catch return undefined_value;
    const written_at = session_cookies.now();
    self.cookies.acceptScriptAt(self.allocator, location.url, field, written_at) catch return undefined_value;
    self.cookie_writes.appendAssumeCapacity(.{ .field = field, .written_at = written_at });
    queued = true;
    return undefined_value;
}

fn requestFetch(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 2 or self.location == null or self.fetch_jobs.items.len >= wire.max_fetch_jobs) return none;
    const args = arguments.?;
    const complete = args[1];
    if (!self.api.JSValueIsObject(context, complete) or !self.api.JSObjectIsFunction(context, complete)) return none;
    const raw = self.valueText(args[0], exception) orelse return none;
    defer self.allocator.free(raw);
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0 or url.len > nav.max_url or self.next_fetch_id == 0) return none;
    for (url) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\') return none;
    }

    self.fetch_jobs.ensureUnusedCapacity(self.allocator, 1) catch return none;
    self.fetch_requests.ensureUnusedCapacity(self.allocator, 1) catch return none;
    const copy = self.allocator.dupe(u8, url) catch return none;
    const id = self.next_fetch_id;
    self.next_fetch_id +%= 1;
    self.api.JSValueProtect(context, complete);
    self.fetch_jobs.appendAssumeCapacity(.{ .id = id, .complete = complete });
    self.fetch_requests.appendAssumeCapacity(.{ .id = id, .url = copy });
    return self.api.JSValueMakeNumber(context, @floatFromInt(id));
}

fn scheduleTimeout(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 3 or self.timers.items.len >= max_pending_timers) return none;
    const args = arguments.?;
    const function = args[0];
    if (!self.api.JSValueIsObject(context, function) or !self.api.JSObjectIsFunction(context, function)) return none;
    const requested = self.api.JSValueToNumber(context, args[1], exception);
    if (!std.math.isFinite(requested) or requested < 0 or requested > wire.max_timer_delay_ms) return none;
    const minimum: u32 = if (self.timer_nesting > 5) 4 else 0;
    const delay = @max(minimum, @as(u32, @intFromFloat(requested)));
    const id = self.next_timer_id;
    if (id > std.math.maxInt(i32)) return none;
    self.timers.append(self.allocator, .{
        .id = id,
        .deadline = platform_script_monotonic_ns() + @as(u64, delay) * std.time.ns_per_ms,
        .function = function,
        .nesting = self.timer_nesting +| 1,
        .interval_ms = if (self.api.JSValueToNumber(context, args[2], exception) == 1) delay else null,
    }) catch return none;
    self.next_timer_id += 1;
    self.api.JSValueProtect(context, function);
    return self.api.JSValueMakeNumber(context, @floatFromInt(id));
}

fn cancelTimeout(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const undefined_value = self.api.JSValueMakeUndefined(context);
    if (count != 1) return undefined_value;
    const number = self.api.JSValueToNumber(context, arguments.?[0], exception);
    if (!std.math.isFinite(number) or number < 1 or number > std.math.maxInt(i32)) return undefined_value;
    const id: u32 = @intFromFloat(number);
    for (self.timers.items, 0..) |timer, index| {
        if (timer.id != id) continue;
        _ = self.timers.orderedRemove(index);
        self.api.JSValueUnprotect(context, timer.function);
        break;
    }
    return undefined_value;
}

fn queryNodes(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 3) return none;
    const args = arguments.?;
    const scope = self.readableNodeId(args[0], exception) orelse return none;
    const index = self.api.JSValueToNumber(context, args[1], exception);
    if (!std.math.isFinite(index) or index < 0 or index > 255 or @trunc(index) != index) return none;
    const mode = std.enums.fromInt(html.Document.Query, @as(u8, @intFromFloat(index))) orelse return none;
    const text = self.valueText(args[2], exception) orelse return none;
    defer self.allocator.free(text);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const ids = self.document.query(arena.allocator(), scope, mode, text) catch |err| {
        return if (err == error.InvalidSelector) self.api.JSValueMakeUndefined(context) else none;
    };
    if (mode != .all) return self.nodeValue(if (ids.len == 0) null else ids[0]);
    const values = arena.allocator().alloc(Value, ids.len) catch return none;
    for (values, ids) |*value, id| value.* = self.nodeValue(id);
    return self.api.JSObjectMakeArray(context, values.len, values.ptr, exception);
}

fn find(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    if (count != 0) {
        if (self.valueText(arguments.?[0], exception)) |id_text| {
            defer self.allocator.free(id_text);
            return self.nodeValue(self.document.find(id_text));
        }
    }
    return self.api.JSValueMakeNull(context);
}

fn getText(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    if (count != 0) {
        if (self.nodeId(arguments.?[0], exception)) |id| {
            const text = self.document.textContent(self.allocator, id) catch return self.api.JSValueMakeNull(context);
            defer self.allocator.free(text);
            return self.stringValue(text);
        }
    }
    return self.api.JSValueMakeNull(context);
}

// The bootstrap passes these selectors from its node getters.
const NodeProperty = enum(u8) {
    kind = 0,
    name = 1,
    parent = 2,
    first = 3,
    last = 4,
    next = 5,
    previous = 6,
    title = 7,
    current_script = 8,
};

fn inspectNode(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 2) return none;
    const args = arguments.?;
    const id = self.readableNodeId(args[0], exception) orelse return none;
    const index = self.api.JSValueToNumber(context, args[1], exception);
    if (!std.math.isFinite(index) or index < 0 or index > 255 or @trunc(index) != index) return none;
    const property = std.enums.fromInt(NodeProperty, @as(u8, @intFromFloat(index))) orelse return none;
    const node = self.document.get(id);
    return switch (property) {
        .kind => self.api.JSValueMakeNumber(context, switch (node.tag) {
            .root => 9,
            .text => 3,
            else => 1,
        }),
        .name => self.stringValue(node.name),
        .parent => self.nodeValue(node.parent),
        .first => self.nodeValue(node.first),
        .last => self.nodeValue(node.last),
        .next => self.nodeValue(node.next),
        .previous => self.nodeValue(previousSibling(self.document, id)),
        .current_script => self.nodeValue(self.current_script),
        .title => if (id == 0) self.stringValue(self.document.title) else none,
    };
}

fn previousSibling(document: *const html.Document, id: html.NodeId) ?html.NodeId {
    const parent = document.get(id).parent orelse return null;
    var sibling = document.get(parent).first;
    var previous: ?html.NodeId = null;
    while (sibling) |child| : (sibling = document.get(child).next) {
        if (child == id) return previous;
        previous = child;
    }
    return null;
}

fn getAttribute(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const none = self.api.JSValueMakeNull(context);
    if (count != 2) return none;
    const args = arguments.?;
    const id = self.nodeId(args[0], exception) orelse return none;
    const name = self.valueText(args[1], exception) orelse return none;
    defer self.allocator.free(name);
    const value = self.document.get(id).getAttribute(name) orelse return none;
    return self.stringValue(value);
}

fn setText(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    if (count >= 2) {
        if (self.nodeId(arguments.?[0], exception)) |id| {
            if (self.valueText(arguments.?[1], exception)) |text| {
                const node = &self.document.nodes.items[id];
                if (node.replacement) |previous| self.allocator.free(previous);
                node.replacement = text;
                self.changed = true;
            }
        }
    }
    return self.api.JSValueMakeUndefined(context);
}

fn listen(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const done = self.api.JSValueMakeUndefined(context);
    if (count != 2) return done;
    const id = self.nodeId(arguments.?[0], exception) orelse return done;
    const function = arguments.?[1];
    const add = self.api.JSValueIsObject(context, function) and self.api.JSObjectIsFunction(context, function);
    for (self.listeners.items, 0..) |entry, index| {
        if (entry.target != id) continue;
        if (!add) {
            self.api.JSValueUnprotect(context, entry.function);
            _ = self.listeners.swapRemove(index);
        }
        return done;
    }
    if (add and self.listeners.items.len < 128) {
        self.listeners.append(self.allocator, .{ .target = id, .function = function }) catch return done;
        self.api.JSValueProtect(context, function);
    }
    return done;
}

fn appendImage(context: Context, _: Value, _: Value, count: usize, arguments: ?[*]const Value, exception: *?Value) callconv(.c) ?Value {
    const self = active orelse return null;
    const undefined_value = self.api.JSValueMakeUndefined(context);
    if (count != 3 or self.image_requests.items.len >= 32) return undefined_value;
    const args = arguments.?;
    const parent = self.nodeId(args[0], exception) orelse return undefined_value;
    const src = self.valueText(args[1], exception) orelse return undefined_value;
    defer self.allocator.free(src);
    if (src.len == 0 or src.len > 8192 or std.mem.indexOfScalar(u8, src, 0) != null) return undefined_value;
    const alt = self.valueText(args[2], exception) orelse return undefined_value;
    defer self.allocator.free(alt);
    if (alt.len > 1024 or std.mem.indexOfScalar(u8, alt, 0) != null) return undefined_value;
    const image_src = self.allocator.dupe(u8, src) catch return undefined_value;
    const image_alt = self.allocator.dupe(u8, alt) catch {
        self.allocator.free(image_src);
        return undefined_value;
    };
    self.image_requests.append(self.allocator, .{ .parent = parent, .src = image_src, .alt = image_alt }) catch {
        self.allocator.free(image_src);
        self.allocator.free(image_alt);
    };
    return undefined_value;
}

const bootstrap = @embedFile("bootstrap.js");
