const std = @import("std");
const nav = @import("navigation.zig");

const Allocator = std.mem.Allocator;
const origin = "https://commons.wikimedia.org";
const path = "/wiki/Special:MediaSearch";
pub const fallback_link = "stardust:search-commons-images";

pub fn address(allocator: Allocator, encoded_query: []const u8) ![]u8 {
    const url = try std.fmt.allocPrint(allocator, origin ++ path ++ "?type=image&search={s}", .{encoded_query});
    errdefer allocator.free(url);
    _ = try nav.checked(url);
    return url;
}

fn query(url: []const u8) ?[]const u8 {
    const uri = nav.checked(url) catch return null;
    if (!nav.sameOrigin(url, origin) or !std.mem.eql(u8, uri.path.percent_encoded, path)) return null;
    const raw = uri.query orelse return null;
    var pairs = std.mem.splitScalar(u8, raw.percent_encoded, '&');
    var image = false;
    var search: ?[]const u8 = null;
    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, pair, "type=image")) image = true;
        if (std.mem.startsWith(u8, pair, "search=") and pair.len > 7) search = pair[7..];
    }
    return if (image) search else null;
}

pub fn isSearch(url: []const u8) bool {
    return query(url) != null;
}

pub fn thumbnail(url: []const u8) bool {
    const uri = nav.checked(url) catch return false;
    return (nav.sameOrigin(url, "https://thumb.wikimedia.org") or nav.sameOrigin(url, "https://upload.wikimedia.org")) and
        std.mem.startsWith(u8, uri.path.percent_encoded, "/wikipedia/commons/thumb/");
}
