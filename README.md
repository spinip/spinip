# SpinIP

> **Speed-pin the fastest edge IPs to your /etc/hosts.**
> A zero-daemon, blazing-fast Zig CLI to benchmark Anycast / multi-homed endpoints and atomically update /etc/hosts.

![release](https://img.shields.io/github/v/release/spinip/spinip)
![license](https://img.shields.io/badge/license-MIT-blue)
![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)

## Why

CDN front doors are Anycast: the same hostname is served by many edge IPs, and the one your resolver picks is not always the fastest from your network. SpinIP benchmarks candidate IPs with **real traffic** — TCP handshake, then a real TLS handshake with SNI, then an HTTP download — and pins the winners into `/etc/hosts`, atomically and idempotently.

- **Zero daemon** — runs once, exits; nothing of spinip stays resident. The optional `service` verb only registers a schedule with your OS's own service manager (launchd / systemd / schtasks). Privilege escalation happens only at the explicit `apply` write — a bare `spinip` never escalates.
- **Tiny, dependency-free** — ~95% Zig standard library (`std.net`, `std.crypto.tls`, `std.json`, `std.Thread.Pool`); a single 1–2 MB static binary per platform.
- **Three sources of candidates**:
  - **CIDR** — sample official public ranges (Cloudflare, Fastly, CloudFront, Bunny, Gcore, Imperva, CacheFly, Azure Front Door)
  - **DoH** — ask public resolvers worldwide (1.1.1.1, 8.8.8.8, 223.5.5.5) and merge every IP a big site resolves to globally — for GitHub, HuggingFace and friends
  - **Static** — your own list, from `spinip.json`: `spinip --config spinip.json check mycdn` measures exactly the addresses you name, every time

> [!NOTE]
> SpinIP is intended **for lawful network connectivity testing, operations monitoring, and evaluation of self-hosted multi-node links only.**

## Install

**One-liner** (macOS / Linux):

```sh
curl -fsSL https://spinip.github.io/install.sh | sh
```

Installs to `~/.local/bin` (override with `SPINIP_INSTALL_DIR`). Windows: download the `.zip` from [Releases](https://github.com/spinip/spinip/releases) and add it to your `PATH`. Every release asset ships with a `.sha256` sidecar; the installer verifies it before installing.

## Usage

```sh
spinip                       # show the current data: cached rankings per preset, instantly
spinip info                  # the default, spelled out: instant cache replay, never probes
spinip check                 # run the verification and show the winners — reads only
spinip apply                 # pin the winners into /etc/hosts (the only sudo step)
spinip host                  # show the host table: what spinip has pinned in /etc/hosts
spinip clean                 # remove the spinip block from /etc/hosts
spinip service start         # re-verify every 6 h via launchd/systemd/schtasks
spinip cloudflare            # a preset name as a plain argument — same as --preset (cf works too)
spinip test github.com hf.co # speedtest: DoH-resolve, find which CDNs serve it, rank the edges
spinip github.com            # shorthand: a bare domain routes into test
spinip --force               # rescan everything now, ignoring the cache
spinip check --lite          # metered link: cap every download at the first 64 KiB
spinip test cdn.jsdelivr.net --prefer cloudflare   # race just one provider's candidates
spinip --config spinip.json  # your own candidate list, measured as given
spinip -v                    # the table view (default: compact tree); -V lists everything live
```

A bare `spinip` is `info`: an instant replay of the cached rankings, no
probing at all. `check` runs the live verification — reads only, never
escalates. Writing hosts is the explicit `apply`, and installing
the periodic schedule is the explicit `service start` — both cost one sudo,
and a run whose pins already match leaves the file (and the sudo prompt)
untouched. `info` and `host` are instant reads from the cache and
`/etc/hosts` respectively — no probing.

`spinip test <domain>...` speedtests any site: each domain is resolved over
DNS-over-HTTPS (Cloudflare, Google and AliDNS resolvers, answers merged so
you see the IPs the domain resolves to globally), then the resolved IPs
flow through the same TLS/HTTP funnel and print one ranking per domain.
It also answers **how many CDNs this site is on**: each preset's
known-good edges get one handshake with the domain's own SNI, and the
verdict — real answer, or the CDN's own unknown-domain page / a
certificate that does not cover the domain — builds the `on` list
(`on cloudflare + fastly`). Multi-CDN domains steer per client region, so
the resolvers are also asked with **EDNS-client-subnet hints** for other
regions — one run sees every branch the steering offers (jsdelivr lands
on Fastly from a China subnet, Cloudflare from US/Japan). The membership
answer additionally **unions across runs** in the per-domain cache, so a
branch one run missed still shows up later. It is read-only and never
touches `/etc/hosts`; typing a bare domain without a verb
(`spinip github.com`) routes into it.

Two flags tune what a run measures:

- **`--lite`** caps every download at the first 64 KiB (`Range: bytes=0-65535`),
  for metered links. The full L3 fetch is the only traffic heavyweight — with a
  couple of 20 Mb/s edges in the top 15, one scan can burn 100–300 MB. Lite
  bounds the whole scan to a few MB on the wire whatever the link speed, and
  TLS/TTFB are enough to catch the cross-ocean detours metered users actually
  suffer. The dns baseline is measured under the same cap so the comparison
  stays honest, and lite results keep their own `@lite` cache — burst-rate
  measurements never mix with 2-second-window ones.
- **`--prefer <cdn>`** (domain tests only) narrows the race to one provider's
  candidates before the funnel — `spinip test cdn.jsdelivr.net --prefer
  cloudflare` when your resolver handed you the other family. It filters, never
  reweights: the `on`/`cdn` answers still see the full pool, and a match of
  zero falls back to ranking all candidates with a note saying so.

Every ranking row also carries the **HTTP status** the edge returned, and a
domain test's dead candidates are attributed by layer — `tcp` (no answer in
the L1 window), `tls` (handshake refused or timed out; a certificate that
does not cover the SNI is called out as such), `http` (handshake ok, no first
byte). For an SRE staring at a status page that is all green, that is the
difference between "the node is timing out" and "the edge declines this
domain" — different incidents, different fixes.

Runs are incremental: for each provider in table order, the cached best IP
is re-verified with a single handshake — while it stays healthy nothing is
rescanned. If it degraded, the previously ranked IPs are retried in order
and the first healthy one is promoted; only when none of the known-good IPs
answers does spinip redo the full ~6000-candidate sweep. The first run (or
`--force`) scans everything.

Each scan probes one IP per /24 (capped at 2000 per provider) and prints
the top 15 edge IPs ranked by throughput, with TLS latency, TTFB and the
datacenter (colo) each IP landed in. The colo comes from a header the
provider itself writes (Cloudflare's `cf-ray`), so it is filled in for
Cloudflare and left empty for providers that publish no datacenter code —
an empty cell means "the provider did not say", not "the probe failed". The human view has three tiers: the
default is a compact tree — top 3 edges plus the dns default as leaves
under each preset — `-v` widens to the aligned table, `-V` lists every
row and narrates the scan live. Output is streaming: each target is
printed the moment it is measured. Machine modes always carry the
complete data. Every
ranking also carries a **dns baseline**: the first answer the DoH
resolvers return for the host, measured with the same funnel, printed as
its own `dns` row so pinned-vs-default reads as a direct comparison —
DoH bypasses `/etc/hosts`, so the baseline stays honest even when the
host is already pinned, and a ranking whose baseline went unmeasured
says so instead of silently dropping the comparison.

Scan results are cached under `~/.local/cache/spinip` for one day; the cache is
per-key JSON that any later run can print instantly.

SpinIP only ever edits between its own markers and never touches the rest of your hosts file:

```
# >>> spinip start >>>
104.18.42.189   speed.cloudflare.com   # spinip:cloudflare tls 223ms 10.8Mb/s SIN
# <<< spinip end <<<
```

## Output modes

Output defaults to **auto**: a tty gets the human view, a pipe gets the
machine format. `--tsv` / `--tty` / `--yml` / `--json` override auto
(mutually exclusive); scan narration is a `-V` feature and goes to stderr
except in the tty view, so piped output stays parseable. Output is
streaming — every target is emitted the moment it settles.

The pipe default is a **wide TSV**: one row per target, the top 3 edges
side by side with the dns default, so every row reads as a direct
comparison; `on` carries a domain test's CDN membership. Non-ranking
sections keep a `---` metadata block:

```
preset	top1	top2	top3	dns	on	status
cloudflare	172.64.50.179	172.64.41.50	172.64.155.173	162.159.140.220		cached
cdn.jsdelivr.net	151.101.193.229	151.101.1.229	151.101.65.229	151.101.1.229	cloudflare,fastly	
---
phase: test
outcome: measured
---
```

`--yml` emits one YAML document per section, `--json` one JSON array of
section objects (`spinip --json | jq '.[0].rows[0]'`) — both stream
section by section as each target lands.

## Use it from Rust or Go

spinip is a CLI; both clients are thin typed views over its JSON output. The
measurement stays in the binary — one implementation, one set of numbers.

| ecosystem | install | what you get |
|---|---|---|
| Rust | `cargo install spinip` · `cargo add spinip` | the CLI, plus a `spinip::Client` library — [crates.io/crates/spinip](https://crates.io/crates/spinip) |
| Go | `go install github.com/spinip/spinip/golang/cmd/spinip@latest` · `go get github.com/spinip/spinip/golang` | the CLI, plus a `spinip.Client` package — [golang/README.md](golang/README.md) |

```rust
let client = spinip::Client::new()?;
for section in client.check(&["github"])? {
    if let Some(best) = section.best() {
        println!("{} → {} {:.1} Mb/s", section.preset, best.ip, best.mbps);
    }
}
```

```go
client, err := spinip.New()
sections, err := client.Check("github")
```

Both need the CLI **0.2.0 or newer** — that is where the JSON output gained
its `kind` tag.

## Your own candidates

`spinip.json` names the addresses to measure, instead of sampling a
provider's published ranges:

```json
{
  "presets": {
    "cloudflare": ["104.18.42.189", "172.64.50.179"],
    "mycdn": { "host": "my.cdn.example", "ips": ["203.0.113.7"] }
  }
}
```

The array form replaces a built-in preset's candidates and keeps its host;
the object form names the host too, so it can introduce a preset the
binary never heard of. The same addresses are measured in the same order
every time — which is what makes a run repeatable, and what lets a test
drive the whole path without asking a range for a fresh sample.

## How it works

Candidates flow through a measurement funnel, so slow or dead nodes never waste time in the expensive stages:

| Stage | What it measures | Survivors |
|---|---|---|
| L1 · TCP connect | reachability, RTT (800 ms socket timeout) | Top 60 |
| L2 · TLS handshake | real SNI handshake latency against `IP:443` | Top 15 |
| L3 · HTTP download | throughput (Mb/s), TTFB, colo code over a 2 s fetch | ranked |

Probes run in a bounded thread pool (default concurrency 128 — friendly to home-router NAT tables), each worker on its own arena allocator. Providers that publish scattered single hosts instead of anycast ranges (Bunny, Gcore) probe at a lower fixed width: a 128-wide SYN burst to such ranges gets dropped wholesale by NATs and rate filters.

### Every candidate has a deadline

A dead candidate costs its deadline and nothing more — the scan always
finishes.

On macOS and Linux the socket operations carry their own deadlines. On
Windows they cannot: Zig's `Io` talks to `\Device\Afd` directly there and
issues overlapped I/O, and its timed-read path is unimplemented — while a
socket-level timeout (`SO_RCVTIMEO`) only exists on the *blocking* Winsock
API. So on Windows spinip speaks Winsock itself ([`src/winsock.zig`](src/winsock.zig)):
a blocking socket, a connect bounded by `WSAPoll`, and a receive timeout
re-armed with the time left before every read.

## Tests

Three layers, each one saying something the others cannot:

| layer | what it checks | how to run it |
|---|---|---|
| **unit** | the pieces — the argv a privileged step runs, the config parser, the hosts block (CRLF, a file that ends without a newline, idempotence) | `zig build test` |
| **contract** | what the CLI exits with and prints, offline, the same file on every platform | `SPINIP=./zig-out/bin/spinip bash tests/cli_contract.sh` |
| **end to end** | a real measurement, a real hosts file, a real scheduled job | `bash tests/e2e_hosts.sh` · `bash tests/e2e_service.sh` |

The end-to-end layer writes to the real hosts file and installs a real
scheduled job, so run it where that is safe: a CI runner, or a container.
It backs the file up and restores it on the way out, whatever happens.

The end-to-end suite needs a candidate list it can count on — the wide SYN
burst a range scan sends gets dropped by NATs and rate filters, which is
how a test ends up measuring the network instead of the tool. `--config`
([above](#your-own-candidates)) names the addresses, so the run is the
same every time.

### What the matrix covers

`.github/workflows/ci.yml` runs the unit and contract layers on Ubuntu,
macOS and Windows, and the end-to-end layer per platform, because the
scheduler is per platform:

| job | what runs |
|---|---|
| `test` | unit + contract on ubuntu / macos / windows |
| `e2e-linux` | the hosts file (with sudo) and the systemd timer |
| `e2e-macos` | the launchd daemon |
| `e2e-windows` | the hosts file (as an administrator) and the scheduled task |
| `container-smoke` | the Linux binary in a container, the whole hosts path |

A release is cut from a commit whose run is green; the release workflow
re-runs the same gate.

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

Releases are cut by pushing a `v*` tag — one Ubuntu runner `zig build`s all six targets (macOS / Linux / Windows × amd64 / arm64) via [`.github/workflows/release.yml`](.github/workflows/release.yml), packages them as `.tar.xz` (`.zip` on Windows) with `.sha256` sidecars, and publishes bilingual release notes from [`changelog/`](changelog/).

## CI/CD pre-step

When a build runner's network is the flaky part, pin its edges before the
heavy pulls — a rescanned runner keeps its pins, so the sudo prompt (and the
hosts write) only happen when something actually changed:

```yaml
- run: sudo spinip apply || true   # pin the fastest edges before npm install / docker pull
```

## Roadmap

- [x] M1 — probe funnel: `spinip --dry-run --preset <name>` prints a real ranking
- [x] M2 — atomic, idempotent hosts refresh + verbs + DNS flush + `service` + output modes
- [x] M3a — `spinip test <domain>...`: DoH aggregation across public resolvers + ranking
- [ ] M3b — fast health check, pinning bare domains (`--config` shipped)
- [x] M4 — v0.1.0 release
- [x] M5 — `--lite` metered mode, `--prefer` provider filter, HTTP status + failure attribution

## License

[MIT](LICENSE)
