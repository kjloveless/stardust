const app = @import("../browser/api.zig");

pub const png = @embedFile("fixtures/script-page/preview.png");

pub fn respond(id: u64, status: c_uint, mime: [*:0]const u8, bytes: []const u8) void {
    app.browser_response(id, status, null, mime, bytes.ptr, bytes.len, null);
}

pub fn redirect(id: u64, status: c_uint, location: [*:0]const u8) void {
    app.browser_response(id, status, location, null, null, 0, null);
}

pub fn document(id: u64, html: []const u8, csp: ?[*:0]const u8) void {
    app.browser_response_with_headers(id, 200, null, "text/html", html.ptr, html.len, null, csp, null, 0);
}

pub fn complete(status: c_uint, mime: [*:0]const u8, bytes: []const u8) void {
    respond(app.browser.pending.?.request.id, status, mime, bytes);
}
