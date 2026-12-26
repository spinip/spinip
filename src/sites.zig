//! The built-in site library: known CDN endpoints with a probe path.
//!
//! A domain test ranks bandwidth by downloading from the host. Many hosts
//! answer their root path with a redirect or an error page, so every
//! candidate measures 0.0 MB/s and the ranking falls back to handshake
//! latency. This library carries, for the hosts we know, a path that
//! actually returns bytes — and says so when a host has none.
const std = @import("std");

pub const Site = struct {
    /// Short name: `spinip test jsdelivr`, `spinip site jsdelivr`.
    name: []const u8,
    host: []const u8,
    /// What a test requests from this host.
    path: []const u8 = "/",
    /// Whether `path` returns a body big enough to rank bandwidth.
    body: bool = false,
    /// One line for `spinip site`.
    what: []const u8 = "",
};

pub const all = [_]Site{
    .{ .name = "jsdelivr", .host = "cdn.jsdelivr.net", .path = "/npm/vue@3/dist/vue.global.js", .body = true, .what = "multi-CDN package CDN — one file, both providers race" },
    .{ .name = "jsdelivr-gh", .host = "cdn.jsdelivr.net", .path = "/gh/mrdoob/three.js@r160/build/three.module.js", .body = true, .what = "same host, a bigger file (1.2 MB) for a longer window" },
    .{ .name = "cdnjs", .host = "cdnjs.cloudflare.com", .path = "/ajax/libs/vue/3.3.4/vue.global.min.js", .body = true, .what = "Cloudflare's own library CDN" },
    .{ .name = "steam", .host = "steamcdn-a.akamaihd.net", .path = "/client/steam_client_win32", .body = true, .what = "Steam content CDN — the client bootstrapper is the one public file" },
    .{ .name = "epic", .host = "download.epicgames.com", .what = "Epic downloads — root answers 403, bandwidth not measurable" },
    .{ .name = "riot", .host = "riotgames.com", .what = "Riot — small pool, handshake ranking only" },
    .{ .name = "hf", .host = "huggingface.co", .path = "/api/models?limit=1", .body = true, .what = "Hugging Face itself — the transfer hosts are hf-xet / hf-lfs" },
    .{ .name = "hf-xet", .host = "transfer.xethub.hf.co", .what = "Hugging Face transfers — root answers 403, bandwidth not measurable" },
    .{ .name = "hf-lfs", .host = "cdn-lfs-us-1.hf.co", .what = "Hugging Face LFS — root answers without a body" },
};

pub fn find(name: []const u8) ?Site {
    for (all) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

pub fn findByHost(host: []const u8) ?Site {
    for (all) |s| {
        if (std.mem.eql(u8, s.host, host) and s.body) return s;
    }
    return null;
}
