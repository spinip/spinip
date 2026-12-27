//! The domain table: the names the built-in providers serve.
//!
//! A hosts entry speaks about one name, so accelerating "the web" means
//! knowing which names a provider answers for and pinning each of them to
//! that provider's fastest edge. The table is the list of those names —
//! one per line, a tab, and the provider whose edges answer for it.
//!
//! The table in the repository is a starter: every line was measured by
//! resolving the name and reading the address back. A custom table
//! replaces it (`spinip --domains <file>`), and `spinip domains` prints
//! the one in hand.
const std = @import("std");

pub const Entry = struct {
    name: []const u8,
    provider: []const u8,
};

pub const Table = struct {
    entries: []const Entry = &.{},

    /// The table as it is maintained in the repository.
    pub const builtin = @embedFile("domains.tsv");

    /// Parse a table: one `name<TAB>provider` per line, `#` starts a
    /// comment, blank lines are skipped. A line without a tab, or with
    /// an empty half, is skipped rather than guessed at.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !Table {
        var out: std.ArrayList(Entry) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const name = std.mem.trim(u8, line[0..tab], " \t\r");
            const provider = std.mem.trim(u8, line[tab + 1 ..], " \t\r");
            if (name.len == 0 or provider.len == 0) continue;
            try out.append(arena, .{ .name = name, .provider = provider });
        }
        return .{ .entries = out.items };
    }

    /// The names one provider serves.
    pub fn namesFor(self: Table, arena: std.mem.Allocator, provider: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.provider, provider)) try out.append(arena, e.name);
        }
        return out.items;
    }

    /// The providers the table mentions, in table order.
    pub fn providers(self: Table, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.entries) |e| {
            var seen = false;
            for (out.items) |p| {
                if (std.mem.eql(u8, p, e.provider)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try out.append(arena, e.provider);
        }
        return out.items;
    }

    /// The provider that serves this name, if the table knows it.
    pub fn find(self: Table, name: []const u8) ?Entry {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }
};
