//! Narrow permissions for optional integrations. These never choose a
//! different parser, style sheet, layout, or navigation destination.
const cookies = @import("session_cookies.zig");
const google = @import("google_images.zig");
const commons = @import("commons_images.zig");

pub const search_cookies: cookies.Scope = .{ .host = "www.google.com", .parent = "google.com" };

pub fn allowsExternalImage(page_url: []const u8, url: []const u8) bool {
    return google.allowsImage(page_url, url) or (commons.isSearch(page_url) and commons.thumbnail(url));
}
