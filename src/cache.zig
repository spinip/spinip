const std = @import("std");
const Io = std.Io;

// Scan-result cache under ~/.local/cache/spinip.
// Entries older than `ttl_seconds` are treated as missing; `--no-cache`
// skips both the lookup and the refresh.

pub const ttl_seconds: i64 = 24 * 60 * 60;

pub const ProbeResult = struct {
    ip: []const u8,
    tls_ms: f64,
    ttfb_ms: f64 = 0,
    throughput_mbps: f64 = 0,
    colo: []const u8 = "",
    /// HTTP status-line code; 0 = none seen. Absent in caches written
    /// before it existed, which parse as 0.
    http_status: u16 = 0,
};

pub const Entry = struct {
    key: []const u8,
    scanned_at: i64, // unix seconds
    results: []const ProbeResult = &.{},
    /// The dns-default measurement captured alongside the scan, so `info`
    /// can replay the comparison without probing.
    baseline: ?ProbeResult = null,
    /// CDNs verified to serve a tested domain — a union across runs, since
    /// DNS rotation reveals one pool per round. Preset scans leave it empty.
    on: []const []const u8 = &.{},
};

pub fn nowSeconds(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

pub fn isValid(entry: Entry, now_secs: i64) bool {
    const age = now_secs - entry.scanned_at;
    return age >= 0 and age < ttl_seconds;
}

/// "preset:cloudflare" -> "preset_cloudflare" — filesystem-safe, injective
/// for the key shapes spinip produces.
pub fn keyToFilename(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, key);
    for (out) |*c| switch (c.*) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
        else => c.* = '_',
    };
    return out;
}

fn cachePath(allocator: std.mem.Allocator, filename: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".local/cache/spinip/{s}.json", .{filename});
}

/// Atomically writes `entry` under `base_dir`, creating
/// <base_dir>/.local/cache/spinip as needed. `base_dir` is $HOME in
/// production and a temp dir in tests.
pub fn save(io: Io, gpa: std.mem.Allocator, base_dir: Io.Dir, entry: Entry) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, entry, .{ .emit_null_optional_fields = false });
    defer gpa.free(json);

    const filename = try keyToFilename(gpa, entry.key);
    defer gpa.free(filename);
    const sub_path = try cachePath(gpa, filename);
    defer gpa.free(sub_path);

    var af = try base_dir.createFileAtomic(io, sub_path, .{ .make_path = true, .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, json);
    try af.replace(io);
}

/// Returns the cached entry when it exists, parses, and is within TTL.
/// Any read or parse failure is a cache miss.
pub fn load(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, key: []const u8) !?Entry {
    const entry = (try loadAny(io, arena, base_dir, key)) orelse return null;
    if (!isValid(entry, nowSeconds(io))) return null;
    return entry;
}

/// Same as `load` but ignores TTL, so callers can show aged rankings and
/// decide themselves what to refresh.
pub fn loadAny(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, key: []const u8) !?Entry {
    const filename = try keyToFilename(arena, key);
    const sub_path = try cachePath(arena, filename);

    const data = base_dir.readFileAlloc(io, sub_path, arena, .limited(4 << 20)) catch return null;

    return std.json.parseFromSliceLeaky(Entry, arena, data, .{}) catch null;
}

pub fn ageString(allocator: std.mem.Allocator, entry: Entry, now_secs: i64) ![]u8 {
    const age = @max(0, now_secs - entry.scanned_at);
    const hours = @divTrunc(age, 3600);
    const minutes = @divTrunc(@mod(age, 3600), 60);
    if (hours > 0) {
        return std.fmt.allocPrint(allocator, "{d}h {d}m", .{ hours, minutes });
    }
    return std.fmt.allocPrint(allocator, "{d}m", .{minutes});
}

test "json roundtrip preserves fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = Entry{
        .key = "github.com",
        .scanned_at = 1765900000,
        .results = &.{
            .{ .ip = "140.82.112.3", .tls_ms = 42.5, .throughput_mbps = 8.1, .colo = "SJC" },
            .{ .ip = "140.82.113.4", .tls_ms = 51.0, .ttfb_ms = 90.2 },
        },
        .baseline = .{ .ip = "140.82.99.99", .tls_ms = 88.0, .ttfb_ms = 120.5, .throughput_mbps = 3.2, .colo = "HKG" },
    };

    const json = try std.json.Stringify.valueAlloc(arena, original, .{});
    const parsed = try std.json.parseFromSliceLeaky(Entry, arena, json, .{});

    try std.testing.expectEqualStrings(original.key, parsed.key);
    try std.testing.expectEqual(original.scanned_at, parsed.scanned_at);
    try std.testing.expectEqual(original.results.len, parsed.results.len);
    try std.testing.expectEqualStrings(original.results[0].ip, parsed.results[0].ip);
    try std.testing.expectEqual(original.results[0].tls_ms, parsed.results[0].tls_ms);
    try std.testing.expectEqualStrings(original.results[1].colo, parsed.results[1].colo);
    try std.testing.expect(parsed.baseline != null);
    try std.testing.expectEqualStrings(original.baseline.?.ip, parsed.baseline.?.ip);
    try std.testing.expectEqual(original.baseline.?.tls_ms, parsed.baseline.?.tls_ms);
    try std.testing.expectEqual(original.baseline.?.throughput_mbps, parsed.baseline.?.throughput_mbps);
    try std.testing.expectEqualStrings(original.baseline.?.colo, parsed.baseline.?.colo);

    // A cache written before baselines existed still parses, with null.
    const legacy = try std.json.Stringify.valueAlloc(arena, Entry{ .key = "k", .scanned_at = 1, .results = &.{} }, .{});
    const parsed_legacy = try std.json.parseFromSliceLeaky(Entry, arena, legacy, .{});
    try std.testing.expect(parsed_legacy.baseline == null);
}

test "ttl boundary" {
    const entry = Entry{ .key = "k", .scanned_at = 1_000_000, .results = &.{} };
    try std.testing.expect(isValid(entry, 1_000_000 + ttl_seconds - 1));
    try std.testing.expect(!isValid(entry, 1_000_000 + ttl_seconds));
    try std.testing.expect(!isValid(entry, 1_000_000 - 1)); // clock skew guard
}

test "key sanitization" {
    const a = std.testing.allocator;
    const f1 = try keyToFilename(a, "preset:cloudflare");
    defer a.free(f1);
    try std.testing.expectEqualStrings("preset_cloudflare", f1);
    const f2 = try keyToFilename(a, "github.com");
    defer a.free(f2);
    try std.testing.expectEqualStrings("github.com", f2);
}

test "save and load roundtrip through the filesystem" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = Entry{
        .key = "github.com",
        .scanned_at = nowSeconds(io),
        .results = &.{
            .{ .ip = "140.82.112.3", .tls_ms = 42.5, .throughput_mbps = 8.1, .colo = "SJC" },
        },
    };

    try save(io, arena, tmp.dir, original);

    const loaded = (try load(io, arena, tmp.dir, "github.com")) orelse return error.Miss;
    try std.testing.expectEqualStrings("github.com", loaded.key);
    try std.testing.expectEqual(original.scanned_at, loaded.scanned_at);
    try std.testing.expectEqual(original.results.len, loaded.results.len);
    try std.testing.expectEqualStrings(original.results[0].ip, loaded.results[0].ip);
    try std.testing.expectEqual(original.results[0].tls_ms, loaded.results[0].tls_ms);

    // A stale entry must read back as a miss, but loadAny still returns it.
    const stale = Entry{ .key = "github.com", .scanned_at = nowSeconds(io) - ttl_seconds - 1, .results = &.{} };
    try save(io, arena, tmp.dir, stale);
    try std.testing.expect((try load(io, arena, tmp.dir, "github.com")) == null);
    const aged = (try loadAny(io, arena, tmp.dir, "github.com")) orelse return error.Miss;
    try std.testing.expectEqual(stale.scanned_at, aged.scanned_at);
}
