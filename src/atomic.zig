const std = @import("std");
const Io = std.Io;

const sudo = @import("sudo.zig");

// Block-level idempotent editing of a hosts file. spinip owns exactly the
// lines between its markers; every other byte of the file is preserved.
// Writes land via same-directory rename so readers never see a half-written
// file, and a run whose pins already match the block leaves the file (and
// its mtime, and the sudo prompt) untouched.

/// Where the new hosts file waits for the privileged step: the same cache
/// directory the scan results live in, so nothing else can read it.
pub const cache_subdir = ".local/cache/spinip";

pub const marker_start = "# >>> spinip start >>>";
pub const marker_end = "# <<< spinip end <<<";

/// When the file's own last line has no newline of its own, the block
/// cannot start on a line of its own without one being added. That one
/// newline is spinip's, so the marker says so — and clean takes it away
/// again, leaving the file byte for byte what it was.
pub const marker_start_added = "# >>> spinip start >>> (added a newline)";

pub const Entry = struct {
    /// Provider this line belongs to. A line tagged `spinip:<owner>` whose
    /// owner is not part of the current run is preserved verbatim, so
    // `spinip --preset cloudflare` must not drop a pinned fastly line.
    owner: []const u8,
    ip: []const u8,
    host: []const u8,
    note: []const u8 = "",
};

pub const hosts_path: []const u8 = switch (@import("builtin").os.tag) {
    .windows => "C:/Windows/System32/drivers/etc/hosts",
    else => "/etc/hosts",
};

pub const Outcome = enum {
    /// File content changed on disk.
    written,
    /// Desired state already present; nothing was written.
    unchanged,
};

pub fn writeHosts(io: Io, arena: std.mem.Allocator, entries: []const Entry, home: ?[]const u8) !Outcome {
    return writeHostsDropping(io, arena, entries, home, &.{});
}

/// Put a generated block into the hosts file. The text is a hosts file
/// with spinip's markers; its block replaces the one in /etc/hosts, and
/// everything outside the markers there is left untouched.
pub fn installBlock(io: Io, arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) !Outcome {
    var etc = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(hosts_path) orelse "/", .{});
    defer etc.close(io);

    const base = std.fs.path.basename(hosts_path);
    const span = try findBlock(text) orelse return error.NoBlock;
    const block = text[span.start..span.end];

    const content = etc.readFileAlloc(io, base, arena, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const old = try findBlock(content);
    const eol = lineEndingOf(content);
    const added = if (old) |sp| sp.added_newline else (content.len > 0 and content[content.len - 1] != '\n');
    const new_content = try splice(arena, content, old, block, added);
    if (std.mem.eql(u8, new_content, content)) return .unchanged;
    storeDirect(io, etc, base, new_content) catch |err| switch (err) {
        error.AccessDenied => try storeSudo(io, arena, hosts_path, new_content, home),
        else => return err,
    };
    _ = eol;
    return .written;
}

/// The block as it would be written, without writing it: the same
/// markers, the same lines, the same preservation of what is already
/// there — just text. A caller can show it, diff it, or write it into a
/// file of its own.
pub fn blockText(io: Io, arena: std.mem.Allocator, entries: []const Entry, drop: []const []const u8) ![]const u8 {
    var etc = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(hosts_path) orelse "/", .{});
    defer etc.close(io);

    const p = try plan(io, arena, etc, std.fs.path.basename(hosts_path), entries, drop);
    return p.new_content;
}

/// The same write, but a line owned by `drop` is taken out of the block
/// instead of being preserved. The pin model changed once: a hosts entry
/// speaks about the name written on it, so a provider's own site is not a
/// pin target any more — and a name must not carry two addresses.
pub fn writeHostsDropping(io: Io, arena: std.mem.Allocator, entries: []const Entry, home: ?[]const u8, drop: []const []const u8) !Outcome {
    var etc = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(hosts_path) orelse "/", .{});
    defer etc.close(io);

    const p = try plan(io, arena, etc, std.fs.path.basename(hosts_path), entries, drop);
    if (!p.changed) return .unchanged;
    storeDirect(io, etc, std.fs.path.basename(hosts_path), p.new_content) catch |err| switch (err) {
        error.AccessDenied => try storeSudo(io, arena, hosts_path, p.new_content, home),
        else => return err,
    };
    return .written;
}

pub fn cleanHosts(io: Io, arena: std.mem.Allocator, home: ?[]const u8) !Outcome {
    var etc = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(hosts_path) orelse "/", .{});
    defer etc.close(io);
    const base = std.fs.path.basename(hosts_path);
    const cleaned = (try cleanedContent(io, arena, etc, base)) orelse return .unchanged;
    // Cleaning is the way out of a pin, so it needs the same privilege
    // path apply does: a root-owned hosts file is cleaned through one
    // sudo, exactly like it was written.
    storeDirect(io, etc, base, cleaned) catch |err| switch (err) {
        error.AccessDenied => try storeSudo(io, arena, hosts_path, cleaned, home),
        else => return err,
    };
    return .written;
}

/// The spinip-tagged lines currently pinned in the hosts file — what
/// `spinip info` shows. Foreign lines inside the block are skipped.
pub fn listPins(io: Io, arena: std.mem.Allocator) ![]Entry {
    var etc = try Io.Dir.openDirAbsolute(io, std.fs.path.dirname(hosts_path) orelse "/", .{});
    defer etc.close(io);
    return pinsIn(io, arena, etc, std.fs.path.basename(hosts_path));
}

/// Byte range of the spinip block: the first byte of the start-marker line
/// through the first byte after the end-marker line's newline.
const Span = struct {
    start: usize,
    end: usize,
    /// The block added a newline before itself to start on a line of its
    /// own; that newline belongs to the block.
    added_newline: bool = false,
};

fn findBlock(content: []const u8) !?Span {
    var start: ?usize = null;
    var added = false;
    var off: usize = 0;
    while (off <= content.len) {
        const nl = std.mem.indexOfScalarPos(u8, content, off, '\n') orelse content.len;
        const line = content[off..nl];
        if (isMarkerLine(line, marker_start) or isMarkerLine(line, marker_start_added)) {
            if (start != null) return error.StrayMarker;
            start = off;
            added = isMarkerLine(line, marker_start_added);
        } else if (isMarkerLine(line, marker_end)) {
            if (start == null) return error.StrayMarker;
            // A newline the block added to start on a line of its own
            // belongs to the block: taking the block away takes it along,
            // or the file comes back with a newline it never had.
            const s = if (added and start.? > 0 and content[start.? - 1] == '\n') start.? - 1 else start.?;
            return Span{ .start = s, .end = if (nl < content.len) nl + 1 else content.len, .added_newline = added };
        }
        if (nl == content.len) break;
        off = nl + 1;
    }
    if (start != null) return error.UnterminatedBlock;
    return null;
}

fn isMarkerLine(line: []const u8, marker: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), marker);
}

/// Any of the block's own marker lines — including the variant that says
/// a newline was added before the block.
fn isBlockMarker(line: []const u8) bool {
    return isMarkerLine(line, marker_start) or isMarkerLine(line, marker_start_added) or isMarkerLine(line, marker_end);
}

const Plan = struct {
    new_content: []const u8,
    changed: bool,
};

fn plan(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, sub_path: []const u8, entries: []const Entry, drop: []const []const u8) !Plan {
    // A hosts file with a few thousand pinned names runs past a megabyte.
    const content = base_dir.readFileAlloc(io, sub_path, arena, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const span = try findBlock(content);
    // The block speaks the file's own line ending: a Windows hosts file is
    // CRLF, and a block written with LF into it is a block half the file
    // no longer agrees with.
    const eol = lineEndingOf(content);
    // A file whose last line has no newline of its own needs one before
    // the block can start on a line of its own. The old block knows whether
    // it added one; a first write decides by looking at the file.
    const added_newline = if (span) |sp| sp.added_newline else (content.len > 0 and content[content.len - 1] != '\n');

    // Lines the current run does not re-own survive verbatim.
    var preserved: std.ArrayList([]const u8) = .empty;
    if (span) |s| {
        var it = std.mem.splitScalar(u8, content[s.start..s.end], '\n');
        while (it.next()) |line| {
            if (isBlockMarker(line)) continue;
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            var replaced = false;
            if (ownerOf(t)) |o| {
                for (entries) |e| {
                    if (std.mem.eql(u8, o, e.owner)) {
                        replaced = true;
                        break;
                    }
                }
            }
            if (!replaced) {
                var dropped = false;
                if (ownerOf(t)) |o| {
                    for (drop) |d| {
                        if (std.mem.eql(u8, o, d)) {
                            dropped = true;
                            break;
                        }
                    }
                }
                if (!dropped) try preserved.append(arena, t);
            }
        }
    }

    // The addresses are the promise; the note is the measurement behind
    // them, and it moves every run. Two runs that want the same addresses
    // leave the file alone — no rewrite, no mtime change, no sudo prompt.
    if (try pinsUnchanged(arena, entries, content, span)) {
        return .{ .new_content = content, .changed = false };
    }

    const block = try renderBlock(arena, entries, preserved.items, eol, added_newline);
    const new_content = try splice(arena, content, span, block, added_newline);
    return .{ .new_content = new_content, .changed = !std.mem.eql(u8, new_content, content) };
}

/// Is every pin this run wants already written with the same address, and
/// is every pin in the block one this run wants? Only then has nothing
/// changed — the note may differ, and that is not a change of the promise.
fn pinsUnchanged(arena: std.mem.Allocator, entries: []const Entry, content: []const u8, span: ?Span) !bool {
    _ = arena;
    const s = span orelse return false;
    var have: usize = 0;
    var it = std.mem.splitScalar(u8, content[s.start..s.end], '\n');
    while (it.next()) |line| {
        if (isBlockMarker(line)) continue;
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        const pin = parsePin(t) orelse continue;
        have += 1;
        var found = false;
        for (entries) |e| {
            if (std.mem.eql(u8, pin.owner, e.owner) and
                std.mem.eql(u8, pin.ip, e.ip) and
                std.mem.eql(u8, pin.host, e.host))
            {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    if (have != entries.len) return false;
    return true;
}

/// One line of the block, read back: the address, the name and the owner.
const Pin = struct { ip: []const u8, host: []const u8, owner: []const u8 };

fn parsePin(line: []const u8) ?Pin {
    const owner = ownerOf(line) orelse return null;
    // The address and the name come before the tag: "1.2.3.4  host  # spinip:owner ..."
    const at = std.mem.indexOf(u8, line, "spinip:") orelse return null;
    const head = std.mem.trim(u8, line[0..at], " \t");
    var fields = std.mem.tokenizeAny(u8, head, " \t");
    const ip = fields.next() orelse return null;
    const host = fields.next() orelse return null;
    return .{ .ip = ip, .host = host, .owner = owner };
}

/// The `spinip:<owner>` token tagging a block line, or null for foreign lines.
fn ownerOf(line: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, line, "spinip:") orelse return null;
    const rest = line[at + "spinip:".len ..];
    const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

fn renderBlock(arena: std.mem.Allocator, entries: []const Entry, preserved: []const []const u8, eol: []const u8, added_newline: bool) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, if (added_newline) marker_start_added else marker_start);
    try buf.appendSlice(arena, eol);
    for (preserved) |line| {
        try buf.appendSlice(arena, line);
        try buf.appendSlice(arena, eol);
    }
    for (entries) |e| {
        const sep: []const u8 = if (e.note.len > 0 and e.note[0] != ' ') " " else "";
        const line = try std.fmt.allocPrint(arena, "{s:<16} {s:<26} # spinip:{s}{s}{s}", .{ e.ip, e.host, e.owner, sep, e.note });
        try buf.appendSlice(arena, line);
        try buf.appendSlice(arena, eol);
    }
    try buf.appendSlice(arena, marker_end);
    try buf.appendSlice(arena, eol);
    return buf.toOwnedSlice(arena);
}

/// The line ending a file already uses: CRLF if any line ends that way,
/// LF otherwise. An empty file gets LF.
fn lineEndingOf(content: []const u8) []const u8 {
    var off: usize = 0;
    while (std.mem.indexOfScalarPos(u8, content, off, '\n')) |nl| {
        if (nl > 0 and content[nl - 1] == '\r') return "\r\n";
        off = nl + 1;
    }
    return "\n";
}

fn splice(arena: std.mem.Allocator, content: []const u8, span: ?Span, block: []const u8, added_newline: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const head = if (span) |s| content[0..s.start] else content;
    try out.appendSlice(arena, head);
    // The one newline the block may have added to start on a line of its
    // own goes before it, and the marker says so, so clean can take it
    // away with the block.
    if (added_newline) try out.append(arena, '\n');
    try out.appendSlice(arena, block);
    if (span) |s| try out.appendSlice(arena, content[s.end..]);
    return out.toOwnedSlice(arena);
}

/// Testable core of `writeHosts` for dirs the caller can already write.
fn writeIn(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, sub_path: []const u8, entries: []const Entry) !Outcome {
    const p = try plan(io, arena, base_dir, sub_path, entries, &.{});
    if (!p.changed) return .unchanged;
    try storeDirect(io, base_dir, sub_path, p.new_content);
    return .written;
}

fn cleanIn(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, sub_path: []const u8) !Outcome {
    const cleaned = (try cleanedContent(io, arena, base_dir, sub_path)) orelse return .unchanged;
    try storeDirect(io, base_dir, sub_path, cleaned);
    return .written;
}

/// The file's content with the spinip block removed, or null when there is
/// no block to remove.
fn cleanedContent(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, sub_path: []const u8) !?[]const u8 {
    const content = base_dir.readFileAlloc(io, sub_path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const span = (try findBlock(content)) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, content[0..span.start]);
    try out.appendSlice(arena, content[span.end..]);
    return try out.toOwnedSlice(arena);
}

fn pinsIn(io: Io, arena: std.mem.Allocator, base_dir: Io.Dir, sub_path: []const u8) ![]Entry {
    const content = base_dir.readFileAlloc(io, sub_path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    const span = (try findBlock(content)) orelse return &.{};
    var out: std.ArrayList(Entry) = .empty;
    var it = std.mem.splitScalar(u8, content[span.start..span.end], '\n');
    while (it.next()) |line| {
        if (isBlockMarker(line)) continue;
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        const owner = ownerOf(t) orelse continue;
        var tok = std.mem.tokenizeAny(u8, t, " \t");
        const ip = tok.next() orelse continue;
        const host = tok.next() orelse continue;
        const at = std.mem.indexOf(u8, t, "spinip:") orelse continue;
        const rest = t[at + "spinip:".len ..];
        const after = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        try out.append(arena, .{ .owner = owner, .ip = ip, .host = host, .note = std.mem.trim(u8, rest[after..], " \t") });
    }
    return out.toOwnedSlice(arena);
}

fn storeDirect(io: Io, base_dir: Io.Dir, sub_path: []const u8, content: []const u8) !void {
    var af = try base_dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, content);
    af.replace(io) catch |err| switch (err) {
        // Containers bind-mount /etc/hosts; renaming over the mount is
        // refused with EBUSY, and the only write a mount accepts is in
        // place.
        error.FileBusy => try storeInPlace(io, base_dir, sub_path, content),
        else => return err,
    };
}

fn storeInPlace(io: Io, base_dir: Io.Dir, sub_path: []const u8, content: []const u8) !void {
    var f = try base_dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer f.close(io);
    try f.setLength(io, 0);
    try f.writeStreamingAll(io, content);
}

/// Privilege-isolated fallback for root-owned hosts files: one sudo
/// invocation that stages the new content in a sibling temp file and renames
/// it over the target, so the swap stays atomic.
fn storeSudo(io: Io, arena: std.mem.Allocator, abs_path: []const u8, content: []const u8, home: ?[]const u8) !void {
    const h = home orelse return error.NoStagingDir;
    var seed: [8]u8 = undefined;
    io.random(&seed);
    const rand = @as(u64, @bitCast(seed));

    // The content is staged in a file rather than piped in: a pipe would
    // take the very stdin sudo needs for its password prompt.
    var home_dir = try Io.Dir.openDirAbsolute(io, h, .{});
    defer home_dir.close(io);
    try home_dir.createDirPath(io, cache_subdir);
    const staged = try std.fmt.allocPrint(arena, "{s}/hosts.staged.{x}", .{ cache_subdir, rand });
    var af = try home_dir.createFileAtomic(io, staged, .{ .make_path = true, .replace = true, .permissions = @enumFromInt(0o600) });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, content);
    try af.replace(io);

    const staged_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ h, staged });
    const tmp = try std.fmt.allocPrint(arena, "{s}.spinip{x}.tmp", .{ abs_path, rand });
    const script = try std.fmt.allocPrint(
        arena,
        "cp '{s}' '{s}' && chmod 644 '{s}' && mv -f '{s}' '{s}' && rm -f '{s}'",
        .{ staged_path, tmp, tmp, tmp, abs_path, staged_path },
    );
    try sudo.run(io, arena, script);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn seedFile(io: Io, dir: Io.Dir, sub_path: []const u8, content: []const u8) !void {
    var f = try dir.createFile(io, sub_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, content);
}

fn readBack(io: Io, arena: std.mem.Allocator, dir: Io.Dir, sub_path: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, sub_path, arena, .limited(1 << 20));
}

test "write creates the block in a missing file and is idempotent" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com", .note = " tls 130ms SIN" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &entries));
    const once = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, once, marker_start) != null);
    try testing.expect(std.mem.indexOf(u8, once, "104.16.1.1") != null);

    try testing.expectEqual(Outcome.unchanged, try writeIn(io, arena, tmp.dir, "hosts", &entries));
    try testing.expectEqualStrings(once, try readBack(io, arena, tmp.dir, "hosts"));
}

test "foreign content survives byte for byte across rewrites" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const before = "127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n";
    try seedFile(io, tmp.dir, "hosts", before);

    const first = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &first));
    const second = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.9.9", .host = "speed.cloudflare.com" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &second));

    const after = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.startsWith(u8, after, before));
    try testing.expect(std.mem.indexOf(u8, after, "104.16.9.9") != null);
    try testing.expect(std.mem.indexOf(u8, after, "104.16.1.1") == null);
}

test "lines of providers not in the current run are preserved" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const both = [_]Entry{
        .{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" },
        .{ .owner = "fastly", .ip = "151.101.1.1", .host = "www.fastly.com" },
    };
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &both));

    // A later `spinip --preset cloudflare` must not drop the fastly pin.
    const only_cf = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.2.2", .host = "speed.cloudflare.com" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &only_cf));

    const after = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, after, "151.101.1.1") != null);
    try testing.expect(std.mem.indexOf(u8, after, "104.16.2.2") != null);
}

test "clean restores the pre-spinip file exactly" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const before = "127.0.0.1\tlocalhost\n::1\tlocalhost\n";
    try seedFile(io, tmp.dir, "hosts", before);
    const entries = [_]Entry{.{ .owner = "bunny", .ip = "89.187.188.227", .host = "bunny.net" }};
    _ = try writeIn(io, arena, tmp.dir, "hosts", &entries);
    try testing.expectEqual(Outcome.written, try cleanIn(io, arena, tmp.dir, "hosts"));
    try testing.expectEqualStrings(before, try readBack(io, arena, tmp.dir, "hosts"));
    try testing.expectEqual(Outcome.unchanged, try cleanIn(io, arena, tmp.dir, "hosts"));
}

test "malformed blocks are refused, not guessed at" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1 localhost\n" ++ marker_start ++ "\n1.2.3.4 example.com\n");
    const entries = [_]Entry{.{ .owner = "x", .ip = "1.1.1.1", .host = "example.org" }};
    try testing.expectError(error.UnterminatedBlock, writeIn(io, arena, tmp.dir, "hosts", &entries));

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1 localhost\n" ++ marker_end ++ "\n");
    try testing.expectError(error.StrayMarker, writeIn(io, arena, tmp.dir, "hosts", &entries));
}

test "owner token parsing" {
    try testing.expectEqualStrings("cloudflare", ownerOf("104.16.1.1  speed.cloudflare.com  # spinip:cloudflare tls 130ms") orelse return error.Miss);
    try testing.expect(ownerOf("1.2.3.4 hand.added.example.com") == null);
    try testing.expect(ownerOf("# spinip:") == null);
}

test "pinsIn reads back owner, host and note, skipping foreign lines" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]Entry{
        .{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com", .note = "tls 130ms 11.0Mb/s SIN" },
        .{ .owner = "fastly", .ip = "151.101.1.1", .host = "www.fastly.com" },
    };
    _ = try writeIn(io, arena, tmp.dir, "hosts", &entries);

    const pins = try pinsIn(io, arena, tmp.dir, "hosts");
    try testing.expectEqual(@as(usize, 2), pins.len);
    try testing.expectEqualStrings("cloudflare", pins[0].owner);
    try testing.expectEqualStrings("104.16.1.1", pins[0].ip);
    try testing.expectEqualStrings("speed.cloudflare.com", pins[0].host);
    try testing.expectEqualStrings("tls 130ms 11.0Mb/s SIN", pins[0].note);
    try testing.expectEqualStrings("fastly", pins[1].owner);
    try testing.expectEqualStrings("", pins[1].note);
}

test "a CRLF hosts file keeps its line endings" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Windows hosts files are CRLF; the block must speak the same.
    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost\r\n255.255.255.255\tbroadcasthost\r\n");

    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &entries));

    const after = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, after, marker_start ++ "\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, after, marker_end ++ "\r\n") != null);
    // No bare LF anywhere: every newline is part of a CRLF.
    var off: usize = 0;
    while (std.mem.indexOfScalarPos(u8, after, off, '\n')) |nl| {
        try testing.expect(nl > 0 and after[nl - 1] == '\r');
        off = nl + 1;
    }

    // And it round-trips: the pins read back, and clean restores the file.
    const pins = try pinsIn(io, arena, tmp.dir, "hosts");
    try testing.expectEqual(@as(usize, 1), pins.len);
    try testing.expectEqualStrings("104.16.1.1", pins[0].ip);

    try testing.expectEqual(Outcome.written, try cleanIn(io, arena, tmp.dir, "hosts"));
    try testing.expectEqualStrings(
        "127.0.0.1\tlocalhost\r\n255.255.255.255\tbroadcasthost\r\n",
        try readBack(io, arena, tmp.dir, "hosts"),
    );
}

test "an LF hosts file keeps its line endings" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost\n");
    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    _ = try writeIn(io, arena, tmp.dir, "hosts", &entries);

    const after = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, after, marker_start ++ "\n") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\r") == null);
}

test "a hosts file that ends without a newline comes back exactly" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Docker writes /etc/hosts without a trailing newline; the block must
    // not quietly add one.
    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost");

    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &entries));

    try testing.expectEqual(Outcome.written, try cleanIn(io, arena, tmp.dir, "hosts"));
    try testing.expectEqualStrings(
        "127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost",
        try readBack(io, arena, tmp.dir, "hosts"),
    );
}

test "a second write over the same block changes nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost\n");
    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    _ = try writeIn(io, arena, tmp.dir, "hosts", &entries);
    const once = try readBack(io, arena, tmp.dir, "hosts");

    try testing.expectEqual(Outcome.unchanged, try writeIn(io, arena, tmp.dir, "hosts", &entries));
    try testing.expectEqualStrings(once, try readBack(io, arena, tmp.dir, "hosts"));
}

test "the block does not add a blank line to a file that ends with a newline" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost\n");
    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};
    _ = try writeIn(io, arena, tmp.dir, "hosts", &entries);

    // The file's own last line ends where it did; the block starts on the
    // next line, with nothing in between.
    const after = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, after, "127.0.0.1\tlocalhost\n" ++ marker_start) != null);
    try testing.expect(std.mem.indexOf(u8, after, "\n\n") == null);

    // And the marker is the plain one: nothing was added.
    try testing.expect(std.mem.indexOf(u8, after, marker_start ++ "\n") != null);
}

test "a second write over a block that added a newline does not duplicate it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try seedFile(io, tmp.dir, "hosts", "127.0.0.1\tlocalhost");
    const entries = [_]Entry{.{ .owner = "cloudflare", .ip = "104.16.1.1", .host = "speed.cloudflare.com" }};

    try testing.expectEqual(Outcome.written, try writeIn(io, arena, tmp.dir, "hosts", &entries));
    const once = try readBack(io, arena, tmp.dir, "hosts");
    try testing.expect(std.mem.indexOf(u8, once, marker_start_added) != null);
    try testing.expect(std.mem.indexOf(u8, once, marker_start ++ "\n") == null);

    // The second write replaces the block, not stacks another one on it.
    try testing.expectEqual(Outcome.unchanged, try writeIn(io, arena, tmp.dir, "hosts", &entries));
    try testing.expectEqualStrings(once, try readBack(io, arena, tmp.dir, "hosts"));

    // And the file still comes back exactly.
    try testing.expectEqual(Outcome.written, try cleanIn(io, arena, tmp.dir, "hosts"));
    try testing.expectEqualStrings("127.0.0.1\tlocalhost", try readBack(io, arena, tmp.dir, "hosts"));
}
