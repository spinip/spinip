# SpinIP

> **Speed-pin the fastest edge IPs to your /etc/hosts.**
> A zero-daemon, blazing-fast Zig CLI to benchmark Anycast / multi-homed endpoints and atomically update /etc/hosts.

![status](https://img.shields.io/badge/status-v0.1.0%20in%20development-orange)
![license](https://img.shields.io/badge/license-MIT-blue)
![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)

## Why

CDN front doors are Anycast: the same hostname is served by many edge IPs, and the one your resolver picks is not always the fastest from your network. SpinIP benchmarks candidate IPs with **real traffic** — TCP handshake, then a real TLS handshake with SNI, then an HTTP download — and pins the winners into `/etc/hosts`, atomically and idempotently.

- **Zero daemon** — runs once, exits. No background service, nothing to uninstall. Privilege escalation happens only at the final `/etc/hosts` write (and only if needed).
- **Tiny, dependency-free** — ~95% Zig standard library (`std.net`, `std.crypto.tls`, `std.json`, `std.Thread.Pool`); a single 1–2 MB static binary per platform.
- **Three sources, one interface** — every IP source implements `IpProvider`:
  - **CIDR** — sample official public ranges (Cloudflare, Fastly, CloudFront, Bunny)
  - **DoH** — ask public resolvers worldwide (1.1.1.1, 8.8.8.8, 9.9.9.9, 223.5.5.5) and merge every IP a big site resolves to globally — for GitHub, HuggingFace and friends
  - **Static** — your own multi-node list from `spinip.json`

> [!NOTE]
> SpinIP is intended **for lawful network connectivity testing, operations monitoring, and evaluation of self-hosted multi-node links only.**

## Install

**One-liner** (macOS / Linux):

```sh
curl -fsSL https://spinip.github.io/install.sh | sh
```

Installs to `~/.local/bin` (override with `SPINIP_INSTALL_DIR`). Windows: download the `.zip` from [Releases](https://github.com/spinip/spinip/releases) and add it to your `PATH`.

Until `v0.1.0` is tagged, build from source — see below.

## Usage

```sh
spinip                       # scan all built-in presets: cloudflare, fastly, cloudfront, bunny
spinip --preset cloudflare   # scan one provider
spinip --force               # rescan everything now, ignoring the cache
spinip github.com            # probe a domain's own IPs (Milestone 3)
spinip --check               # 0.5s health check of current pins (Milestone 3)
spinip clean                 # remove the spinip block from /etc/hosts (Milestone 2)
```

Runs are incremental: for each provider in table order, the cached best IP
is re-verified with a single handshake — while it stays healthy nothing is
rescanned. If it degraded, the previously ranked IPs are retried in order
and the first healthy one is promoted; only when none of the known-good IPs
answers does spinip redo the full ~6000-candidate sweep. The first run (or
`--force`) scans everything.

Each scan probes one IP per /24 (capped at 2000 per provider) and prints
the top 15 edge IPs ranked by throughput, with TLS latency, TTFB and the
datacenter (colo) each IP landed in. Writing `/etc/hosts` arrives with
Milestone 2.

Scan results are cached under `~/.local/cache/spinip` for one day; the cache is
per-key JSON that any later run can print instantly.

SpinIP only ever edits between its own markers and never touches the rest of your hosts file:

```
# >>> spinip start >>>
140.82.x.x  github.com
# <<< spinip end <<<
```

## How it works

Candidates flow through a measurement funnel, so slow or dead nodes never waste time in the expensive stages:

| Stage | What it measures | Survivors |
|---|---|---|
| L1 · TCP connect | reachability, RTT (800 ms socket timeout) | Top 60 |
| L2 · TLS handshake | real SNI handshake latency against `IP:443` | Top 15 |
| L3 · HTTP download | throughput (MB/s), TTFB, colo code over a 2 s fetch | ranked |

Probes run in a bounded thread pool (default concurrency 128 — friendly to home-router NAT tables), each worker on its own arena allocator. Providers that publish scattered single hosts instead of anycast ranges (Bunny) probe at a lower fixed width: a 128-wide SYN burst to such ranges gets dropped wholesale by NATs and rate filters.

## Build from source

Requires [Zig](https://ziglang.org/download/) 0.17.1.

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/spinip --version
```

Zig cross-compiles natively, so any host can build any target:

```sh
zig build -Doptimize=ReleaseFast -Dtarget=aarch64-macos
zig build -Doptimize=ReleaseFast -Dtarget=x86_64-windows
```

Releases are cut by pushing a `v*` tag — one Ubuntu runner `zig build`s all six targets (macOS / Linux / Windows × amd64 / arm64) via [`.github/workflows/release.yml`](.github/workflows/release.yml).

## Roadmap

- [x] M1 — probe funnel: `spinip --dry-run --preset <name>` prints a real ranking
- [ ] M2 — atomic, idempotent hosts refresh + `clean` + DNS cache flush
- [ ] M3 — fast health check, DoH aggregation for bare domains, `--config`
- [ ] M4 — v0.1.0 release

## License

[MIT](LICENSE)
