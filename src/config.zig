const std = @import("std");
const Io = std.Io;

const cidr = @import("cidr.zig");

// A provider config (spinip.json): the candidate list for a preset, given
// by hand instead of sampled from the provider's published ranges.
//
//   {
//     "presets": {
//       "cloudflare": ["104.18.42.189", "172.64.50.179"],
//       "mycdn": { "host": "my.cdn.example", "ips": ["203.0.113.7"] }
//     }
//   }
//
// The array form replaces the candidates of a built-in preset and keeps its
// host; the object form also names the host, so it can introduce a preset
// the binary never heard of. A static list is what makes a run repeatable:
// the same IPs, the same order, every time — and what lets a test drive
// the whole path without asking a provider's range for a fresh sample.

pub const Error = error{
    /// The file is not valid JSON, or is not a config at all.
    Malformed,
    /// A preset entry names an IP that is not an IPv4 address.
    BadAddress,
    /// A preset entry has no candidates to measure.
    EmptyPreset,
    /// The config names a preset the binary does not know and does not
    /// give a host for.
    UnknownPreset,
};

pub const Entry = struct {
    name: []const u8,
    /// The SNI/Host to probe. Null means "the built-in preset's host".
    host: ?[]const u8 = null,
    ips: []const [4]u8,
};

/// A hostname's own candidate list: the addresses to race when this name
/// is pinned, given by hand instead of taken from the resolver.
pub const HostEntry = struct {
    host: []const u8,
    ips: []const [4]u8,
};

pub const Config = struct {
    entries: []const Entry = &.{},
    hosts: []const HostEntry = &.{},
    /// The names this machine wants accelerated — the user's own traffic,
    /// written by hand. When the list is there, it is the whole set:
    /// spinip accelerates what the list says and nothing else.
    accelerate: []const []const u8 = &.{},

    pub fn find(self: Config, name: []const u8) ?Entry {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    pub fn findHost(self: Config, host: []const u8) ?HostEntry {
        for (self.hosts) |e| {
            if (std.mem.eql(u8, e.host, host)) return e;
        }
        return null;
    }
};

pub fn load(io: Io, arena: std.mem.Allocator, path: []const u8) !Config {
    // The cwd handle is not ours to close.
    const cwd = Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return err,
    };
    return parse(arena, text);
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) !Config {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, text, .{}) catch return error.Malformed;
    const root = parsed.value;
    if (root != .object) return error.Malformed;
    var out: std.ArrayList(Entry) = .empty;
    var seen = false;
    if (root.object.get("presets")) |presets_value| {
        seen = true;
        if (presets_value != .object) return error.Malformed;
        var it = presets_value.object.iterator();
        while (it.next()) |pair| {
            const name = pair.key_ptr.*;
            const value = pair.value_ptr.*;
            const entry = try parseEntry(arena, name, value);
            try out.append(arena, entry);
        }
    }

    var accelerate: std.ArrayList([]const u8) = .empty;
    // The "accelerate" section is optional: the names to accelerate.
    if (root.object.get("accelerate")) |acc_value| {
        seen = true;
        if (acc_value != .array) return error.Malformed;
        for (acc_value.array.items) |item| {
            if (item != .string) return error.Malformed;
            const name = std.mem.trim(u8, item.string, " \t\r");
            if (name.len == 0) continue;
            try accelerate.append(arena, name);
        }
    }

    // The "hosts" section is optional: it gives a hostname its own
    // candidate list, the same way a preset gets one.
    var hosts: std.ArrayList(HostEntry) = .empty;
    if (root.object.get("hosts")) |hosts_value| {
        seen = true;
        if (hosts_value != .object) return error.Malformed;
        var hit = hosts_value.object.iterator();
        while (hit.next()) |pair| {
            const host = pair.key_ptr.*;
            const value = pair.value_ptr.*;
            if (value != .array) return error.Malformed;
            if (value.array.items.len == 0) return error.EmptyPreset;
            var ips: std.ArrayList([4]u8) = .empty;
            for (value.array.items) |item| {
                if (item != .string) return error.Malformed;
                const ip = cidr.parseIp4(item.string) orelse return error.BadAddress;
                try ips.append(arena, ip);
            }
            try hosts.append(arena, .{ .host = host, .ips = ips.items });
        }
    }
    // A config with neither section says nothing about anything.
    if (!seen) return error.Malformed;
    return .{ .entries = out.items, .hosts = hosts.items, .accelerate = accelerate.items };
}

fn parseEntry(arena: std.mem.Allocator, name: []const u8, value: std.json.Value) !Entry {
    var host: ?[]const u8 = null;
    var list: []const std.json.Value = undefined;

    switch (value) {
        .array => |arr| list = arr.items,
        .object => |obj| {
            if (obj.get("host")) |h| {
                if (h != .string) return error.Malformed;
                host = h.string;
            }
            const ips = obj.get("ips") orelse return error.Malformed;
            if (ips != .array) return error.Malformed;
            list = ips.array.items;
        },
        else => return error.Malformed,
    }

    if (list.len == 0) return error.EmptyPreset;

    var ips: std.ArrayList([4]u8) = .empty;
    for (list) |item| {
        if (item != .string) return error.Malformed;
        const ip = cidr.parseIp4(item.string) orelse return error.BadAddress;
        try ips.append(arena, ip);
    }

    // A name the binary does not know needs a host to probe with.
    if (cidr.findPreset(name) == null and host == null) return error.UnknownPreset;

    return .{ .name = name, .host = host, .ips = ips.items };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "the array form replaces a built-in preset's candidates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = try parse(arena,
        \\{"presets": {"cloudflare": ["104.18.42.189", "172.64.50.179"]}}
    );
    try testing.expectEqual(@as(usize, 1), cfg.entries.len);
    const e = cfg.find("cloudflare").?;
    try testing.expectEqual(@as(usize, 2), e.ips.len);
    try testing.expectEqual(@as(u8, 104), e.ips[0][0]);
    try testing.expectEqual(@as(u8, 172), e.ips[1][0]);
    try testing.expect(e.host == null);
}

test "the object form names a host, so it can introduce a preset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = try parse(arena,
        \\{"presets": {"mycdn": {"host": "my.cdn.example", "ips": ["203.0.113.7"]}}}
    );
    const e = cfg.find("mycdn").?;
    try testing.expectEqualStrings("my.cdn.example", e.host.?);
    try testing.expectEqual(@as(u8, 203), e.ips[0][0]);
}

test "a bad address is rejected by name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.BadAddress, parse(arena,
        \\{"presets": {"cloudflare": ["not.an.ip"]}}
    ));
    try testing.expectError(error.BadAddress, parse(arena,
        \\{"presets": {"cloudflare": ["2001:db8::1"]}}
    ));
}

test "an empty list and a malformed file are rejected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.EmptyPreset, parse(arena,
        \\{"presets": {"cloudflare": []}}
    ));
    try testing.expectError(error.Malformed, parse(arena, "{not json"));
    try testing.expectError(error.Malformed, parse(arena, "{}"));
    try testing.expectError(error.Malformed, parse(arena, "[]"));
}

test "an unknown preset without a host is rejected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.UnknownPreset, parse(arena,
        \\{"presets": {"mycdn": ["203.0.113.7"]}}
    ));
}

test "a missing config file is reported as missing" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(
        error.FileNotFound,
        load(io, arena, "spinip-definitely-not-here.json"),
    );
}
