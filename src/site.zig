// The network policy only extends static resource loading to standard HTTPS
// hosts with a recognized registrable domain. Keep IDNs and addresses on the
// exact-origin path until URL parsing supports full host canonicalization.
const std = @import("std");
const nav = @import("navigation.zig");

const data = @embedFile("public_suffixes.dat");
const rules = blk: {
    @setEvalBranchQuota(10000);
    break :blk data[(std.mem.indexOf(u8, data, "\n\n").? + 2)..];
};

fn hasRule(name: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = rules.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const start = if (std.mem.lastIndexOfScalar(u8, rules[lo..mid], '\n')) |p| lo + p + 1 else lo;
        const end = start + std.mem.indexOfScalar(u8, rules[start..hi], '\n').?;
        switch (std.mem.order(u8, name, rules[start..end])) {
            .lt => hi = start,
            .gt => lo = end + 1,
            .eq => return true,
        }
    }
    return false;
}

fn registrable(host: []const u8) ?[]const u8 {
    if (host.len > 253) return null;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-' or std.ascii.startsWithIgnoreCase(label, "xn--")) return null;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return null;
    }

    // Longest matching suffix wins. A wildcard consumes one label. An
    // exception (e.g. !www.ck) makes the exceptional name registrable.
    var storage: [255]u8 = undefined;
    const lower = std.ascii.lowerString(storage[2..], host);
    var previous: ?usize = null;
    var start: usize = 0;
    while (true) {
        const suffix = lower[start..];
        const dot = std.mem.indexOfScalar(u8, suffix, '.');
        var wildcard = false;
        if (dot) |i| {
            const rest = suffix[i + 1 ..];
            var key: [255]u8 = undefined;
            key[0] = '*';
            key[1] = '.';
            @memcpy(key[2..][0..rest.len], rest);
            wildcard = hasRule(key[0 .. 2 + rest.len]);
        }
        if (wildcard) {
            storage[start + 1] = '!';
            if (hasRule(storage[start + 1 .. 2 + host.len])) return host[start..];
        }
        if (wildcard or hasRule(suffix)) return host[previous orelse return null ..];
        previous = start;
        start += (dot orelse return null) + 1;
    }
}

pub fn permitsStaticResource(page: []const u8, resource: []const u8) bool {
    const a = nav.checked(page) catch return false;
    const b = nav.checked(resource) catch return false;
    if ((a.port orelse 443) != 443 or (b.port orelse 443) != 443) return false;
    const first = registrable(a.host.?.percent_encoded) orelse return false;
    const second = registrable(b.host.?.percent_encoded) orelse return false;
    return std.ascii.eqlIgnoreCase(first, second);
}

test "static resources match the registrable domain including wildcard, exception and private rules" {
    const page = "https://www.library.co.uk/books";
    try std.testing.expect(permitsStaticResource(page, "https://CDN.library.co.uk/theme.css"));
    try std.testing.expect(permitsStaticResource("https://www.ck", "https://img.www.ck/"));
    try std.testing.expect(!permitsStaticResource("https://a.foo.ck", "https://b.foo.ck/"));
    try std.testing.expect(!permitsStaticResource("https://a.github.io", "https://b.github.io/"));
    for ([_][]const u8{ "https://other.co.uk/", "http://cdn.library.co.uk/", "https://cdn.library.co.uk:8443/", "https://library.co.uk.example.com/", "https://bad..library.co.uk/", "https://127.0.0.1/", "https://cdn%2elibrary.co.uk/" }) |target|
        try std.testing.expect(!permitsStaticResource(page, target));
}
