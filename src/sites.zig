//! The built-in service library: the sites spinip knows how to accelerate,
//! and the names each of them is reached by.
//!
//! A hosts entry speaks about exactly one name, so a service is pinned
//! name by name — the site itself, the raw files, the tarballs. The
//! first name carries the path a measurement downloads; the others are
//! the same service's other doors.
//!
//! A domain test ranks bandwidth by downloading from the host. Many hosts
//! answer their root path with a redirect or an error page, so every
//! candidate measures 0.0 MB/s and the ranking falls back to handshake
//! latency. This library carries, for the hosts we know, a path that
//! actually returns bytes — and says so when a host has none.
const std = @import("std");

pub const Service = struct {
    /// Short name: `spinip apply jsdelivr`, `spinip site`.
    name: []const u8,
    /// The names this service is reached by. The first one is the one a
    /// measurement downloads from; the rest are its other doors.
    names: []const []const u8,
    /// The path the download goes to. "/" is the default; a host whose
    /// root answers without a body needs a path that carries bytes, or
    /// its bandwidth cannot be measured at all.
    path: []const u8 = "/",
    /// Whether `path` returns a body big enough to rank bandwidth.
    body: bool = false,
    /// One line for `spinip site`.
    what: []const u8 = "",
};

pub const all = [_]Service{
    .{ .name = "jsdelivr", .names = &.{"cdn.jsdelivr.net"}, .path = "/npm/vue@3/dist/vue.global.js", .body = true, .what = "multi-CDN package CDN — one file, both providers race" },
    .{ .name = "jsdelivr-gh", .names = &.{"cdn.jsdelivr.net"}, .path = "/gh/mrdoob/three.js@r160/build/three.module.js", .body = true, .what = "same host, a bigger file (1.2 MB) for a longer window" },
    .{ .name = "cdnjs", .names = &.{"cdnjs.cloudflare.com"}, .path = "/ajax/libs/vue/3.3.4/vue.global.min.js", .body = true, .what = "Cloudflare's own library CDN" },
    .{ .name = "github", .names = &.{ "github.com", "objects.githubusercontent.com", "codeload.github.com" }, .path = "/spinip/spinip", .body = true, .what = "GitHub — the site, the raw files and the tarballs are three separate pools" },
    .{ .name = "steam", .names = &.{"steamcdn-a.akamaihd.net"}, .path = "/client/steam_client_win32", .body = true, .what = "Steam content CDN — the client bootstrapper is the one public file" },
    .{ .name = "epic", .names = &.{"download.epicgames.com"}, .what = "Epic downloads — root answers 403, bandwidth not measurable" },
    .{ .name = "riot", .names = &.{"riotgames.com"}, .what = "Riot — small pool, handshake ranking only" },
    .{ .name = "hf", .names = &.{ "huggingface.co", "transfer.xethub.hf.co", "cdn-lfs-us-1.hf.co" }, .path = "/api/models?limit=1", .body = true, .what = "Hugging Face — the site, the model transfers and the LFS store" },
    .{ .name = "hf-xet", .names = &.{"transfer.xethub.hf.co"}, .what = "Hugging Face transfers — root answers 403, bandwidth not measurable" },
    .{ .name = "hf-lfs", .names = &.{"cdn-lfs-us-1.hf.co"}, .what = "Hugging Face LFS — root answers without a body" },
};

pub fn find(name: []const u8) ?Service {
    for (all) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

/// The service a host belongs to — any of its names.
pub fn findByName(host: []const u8) ?Service {
    for (all) |s| {
        for (s.names) |n| {
            if (std.mem.eql(u8, n, host)) return s;
        }
    }
    return null;
}

/// The service whose *first* name is this host: the one that carries the
/// measuring path.
pub fn findByHost(host: []const u8) ?Service {
    for (all) |s| {
        if (s.names.len > 0 and std.mem.eql(u8, s.names[0], host)) return s;
    }
    return null;
}
