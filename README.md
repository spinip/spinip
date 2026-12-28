# SpinIP

> **Speed-pin the fastest edge IPs to your /etc/hosts.**

![release](https://img.shields.io/github/v/release/spinip/spinip)
![license](https://img.shields.io/badge/license-MIT-blue)
![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)

**The CDN gave your site a slow edge. Measure the edges with real traffic and
pin the fast one into `/etc/hosts` — 1.1 MB, one command, no daemon.**

```sh
spinip check cloudflare      # measure a provider's edges, print the ranking
spinip apply github.com     # pin that hostname to its fastest edge (one sudo)
```

> The reasoning behind the shape — the ladder, the two paths, the two
> knobs, and what was deliberately left out — is in
> [DESIGN.md](DESIGN.md).

## Why

CDN front doors are Anycast: the same hostname is served by many edge IPs, and the one your resolver picks is not always the fastest from your network. SpinIP benchmarks candidate IPs with **real traffic** — TCP handshake, then a real TLS handshake with SNI, then an HTTP download — and pins the winners into `/etc/hosts`, atomically and idempotently.

A hosts entry speaks about exactly one name, so the pin target is a **hostname**: `spinip apply github.com` races the edges that actually serve `github.com` — the resolver's own answer plus the edges of the providers that carry it — and writes the winner against that name. A provider's own site (`speed.cloudflare.com`) is not a pin target: pinning it would speed up nothing you visit. `spinip check <provider>` still measures a provider; it just never writes.

**Two paths, and the difference is what the run costs.** A name you spell out is measured on its own: its own DNS answer, its own race. A **provider** is the macro: one edge is measured for that provider, and every name the domain table gives it is checked against that edge **one by one** — the edge has to answer for the name (a handshake with the name's own SNI), and the pin is only written when it beats the resolver's own answer. That is the shape the Cloudflare IP tools use — one address, every name the provider answers for — with the check they skip.

**The domain table** (`src/domains.tsv`, printed by `spinip domains`) is the list of names per provider: one name, a tab, and the provider whose edges answer for it. Every line was measured by resolving the name and reading the address back. A custom table replaces it: `spinip --domains <file> apply`.

**`spinip apply` with no name pins a whole set of services** — the built-in library (`spinip site` lists them), every name each service is reached by, plus whatever this machine had pinned before. GitHub is three names — `github.com`, `objects.githubusercontent.com`, `codeload.github.com` — because a hosts entry speaks about one name; Hugging Face is three more (`huggingface.co`, `transfer.xethub.hf.co`, `cdn-lfs-us-1.hf.co`). Each name is measured on its own, so a name that has a faster edge of its own gets it — a service's other door is not forced onto the first door's edge, which can be much slower for it.

**Accelerating a site means accelerating the names it loads.** A hosts entry speaks about one name, so `spinip apply --site example.com` reads the page, takes the hostnames it points at, and keeps the ones the same edge network serves (the provider is read off the resolved addresses — the published ranges — so it costs one lookup and no probing). Those names are then pinned by the same measurement as any other hostname.

One Cloudflare edge serves every Cloudflare hostname it carries: `cdnjs.cloudflare.com` through an address that is not even in its DNS answer returns the same 166 993 bytes. Fastly and Azure Front Door do the same. GitHub does not — `objects.githubusercontent.com` through `github.com`'s address answers 404, a different pool with different content — so those names are pinned on their own.

The providers measure **a file on their edge**, not the vendor's homepage: Cloudflare's own byte generator (1 000 000 B), the index of every package on PyPI (50 638 903 B), a script on AWS's CloudFront (300 433 B), Bunny's demo asset (2 863 701 B), Gcore's homepage (837 863 B), CacheFly's site (1 589 164 B). Imperva is a WAF and hands no body to a crawler — its bandwidth stays `unknown`, and it says so.

A pin is weighed on **both** axes. A handshake is paid on every request; a bandwidth only matters once there are bytes to move — so the two are added up over a **one-megabyte reference transfer**, and the winner is pinned when it delivers that sooner. An edge that answers 154 ms later but downloads 7× faster still wins a megabyte (1.09 s against 6.13 s); an edge that is slower on both axes does not. The verdict says so in the same terms: `tls 2.2× slower (288 vs 134 ms) · bandwidth 7.4× more (10.5 vs 1.4 Mb/s) · a 1 MB transfer takes 1.09 s vs 6.13 s`.

- **Zero daemon** — runs once, exits; nothing of spinip stays resident. The optional `service` verb only registers a schedule with your OS's own service manager (launchd / systemd / schtasks). Privilege escalation happens only at the explicit `apply` write — a bare `spinip` never escalates.
- **Tiny, dependency-free** — no third-party packages at all; one binary per platform, 1.1 MB on macOS and 1.5 MB on Linux, where it is statically linked and needs no libc.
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

On Linux the installer takes the **statically linked musl build** first — it needs no libc at all, so it runs on Alpine, on a musl system and on a glibc system alike. If that asset is missing from a release, it falls back to the glibc build.

## Usage

spinip answers one question: **which edge should this name resolve to?** It
measures the candidates with real traffic — TCP, then a TLS handshake with
the name's own SNI, then a download — and writes the winner into
`/etc/hosts`.

### The ladder

Start where you are. Each step up covers more names and takes longer.

```sh
spinip speedtest cdn.jsdelivr.net   # 1. how fast is this one site, from here?
spinip apply cdn.jsdelivr.net        # 2. pin that one name to its fastest edge
spinip apply hf                      # 3. pin every name that service is reached by
spinip apply cloudflare              # 4. pin every name that provider answers for
spinip apply                         # 5. pin everything spinip knows
```

| command | what it covers | what it costs |
|---|---|---|
| `spinip speedtest <domain>` | one site, measured, nothing written | ~10 s |
| `spinip apply <domain>` | that one name, measured on its own | ~10 s |
| `spinip apply <service>` | every name of a service — `hf`, `github`, `jsdelivr`, `cdnjs`, `steam`, `epic`, `riot` | ~30 s |
| `spinip apply <provider>` | every name the domain table gives that provider | ~1 min |
| `spinip apply` | the whole table, every service, and whatever you had pinned | ~5 min |
| `spinip apply --no-verify` | the same, without checking each name against the edge | seconds |

**Your own traffic.** The table covers the whole web; what you actually
use is a short list. Write it down and spinip accelerates exactly that:

```json
{
  "accelerate": ["github.com", "cdn.jsdelivr.net", "mycompany.com"]
}
```

```sh
spinip --config spinip.json apply
```

The same file can also give a hostname its own candidate list
(`"hosts"`) and a provider its own addresses (`"presets"`) — see
[Your own candidates](#your-own-candidates).

### Four things worth knowing

1. **A hosts entry speaks about exactly one name.** Pinning
   `cdn.jsdelivr.net` says nothing about `yourcompany.com`, even when both
   sit behind the same CDN. That is why the tool works in names, and why
   "the web" needs a list of names — the domain table.

2. **One provider's edge serves many of its names.** Cloudflare routes by
   SNI: an address that is not even in a name's DNS answer still answers
   for it. Fastly, CloudFront and Azure Front Door do the same. So one
   measured edge can be pinned for a whole provider's names — which is what
   `spinip apply cloudflare` does. GitHub, Bunny, Imperva and CacheFly run
   per-customer pools: there, one edge is one customer's, and those names
   are measured one by one.

3. **The domain table says which names belong to which provider.** It is a
   file in the repository (`src/domains.tsv`), every line measured by
   resolving the name and reading the address back. `spinip domains`
   prints it; `spinip --domains <file>` uses another one.

4. **Two axes, and a pin is weighed on both.** A handshake is paid on
   every request; a bandwidth only matters once there are bytes to move.
   So the decision adds them up over a one-megabyte reference transfer: an
   edge that answers 154 ms later but downloads 7× faster still wins a
   megabyte (1.09 s against 6.13 s), and one that is slower on both axes
   does not. The verdict line prints the trade in the same terms.

### Look before you write

`plan` measures exactly what `apply` measures and writes **nothing** — the
hosts file stays as it is. Use it to see the block, keep it, install it
later:

```sh
spinip plan github                # write the block it would make, to the default file
sudo spinip install               # put that file in place — one command, no measuring again
```

The plan waits in `~/.local/cache/spinip/hosts.txt` ✓ — beside the scan
cache, where the tool already keeps what it has measured ✓. `--out <path>`
puts it elsewhere ✓ ("-" is stdout ✓).

`spinip apply` is the same thing with the write done for you — one command,
and the only privileged step in the tool.

### The defaults, stated

- **`spinip apply` with no name** covers everything spinip knows: every
  name in the domain table, every name each service is reached by, and
  whatever this machine had pinned before.
- **Every name is checked** against the edge it is pinned to. `--no-verify`
  skips that check: seconds instead of minutes, and unproven.
- **A pin is written only when it beats the resolver's own answer** —
  weighed over a one-megabyte transfer, so both the handshake and the
  bandwidth count.
- **Only `spinip apply` and `spinip install` write `/etc/hosts`.** Every
  other verb is read-only, and a bare `spinip` never escalates.

### The rest of the verbs

```sh
spinip                       # show the current data: cached rankings per preset, instantly
spinip info                  # the default, spelled out: instant cache replay, never probes
spinip check                 # measure the providers' edges — reads only, never writes
spinip check cloudflare      # one provider: its edges, ranked
spinip domains               # the domain table: the names each provider answers for
spinip site                  # the service library: known hosts and a probe path that returns bytes
spinip apply --site <domain> # a domain and the names its pages load from the same edge network
spinip host                  # what spinip has pinned in /etc/hosts
spinip clean                 # remove the spinip block from /etc/hosts
spinip service start         # re-verify every 6 h via launchd/systemd/schtasks
spinip --force               # rescan everything now, ignoring the cache
spinip check --lite          # metered link: cap every download at the first 64 KiB
spinip -v                    # the table view (default: compact tree); -V lists everything live
```

A bare `spinip` is `info`: an instant replay of the cached rankings, no
probing at all. `check` runs the live verification — reads only, never
escalates. Writing hosts is the explicit `apply <hostname>`, and installing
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
104.18.42.189   github.com   # spinip:github.com tls 223ms 10.8Mb/s SIN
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

Both fetch the CLI of the same version as the client. The JSON they read
gained its `kind` tag in **0.2.0**, so a client from that version on works
against any newer CLI.

## As a library

The same code, behind a C ABI. Any host that can `dlopen` the file can drive a
measurement — SQLite is one of them, and only one of them.

```sh
sqlite3 :memory: ".load ./spinip.so" \
  "create virtual table e using spinip_edges;
   select rank, ip, round(mbps, 2), colo from e where host = 'cdn.jsdelivr.net';"
```

| in SQL | what it gives | SQLite | DuckDB |
|---|---|---|---|
| `spinip_version()` | the version | `spinip_version()` | `spinip_version()` |
| `spinip_rank('host')` | the ranking of a domain, as JSON — a real measurement | `spinip_rank('host')` | `spinip_rank('host')` |
| `spinip_cached('preset')` | the cached ranking, as JSON — no probing | `spinip_cached('preset')` | `spinip_cached('preset')` |
| `spinip_pins` | what spinip has pinned | `spinip_pins` | `spinip_pins()` |
| `spinip_edges` | the measured edges of a domain | `spinip_edges` | `spinip_edges('host')` |

The two hosts differ in how they take arguments: SQLite's virtual tables take a
`host` column in a `where` clause, DuckDB's table functions take it in
brackets.

For hosts that are not SQLite, the C ABI:

```c
spinip_ctx *spinip_ctx_new(void);
void spinip_ctx_free(spinip_ctx *ctx);
int spinip_run(spinip_ctx *ctx, const char *const *argv, int argc, char **out, size_t *out_len);
int spinip_rank(spinip_ctx *ctx, const char *host, char **out, size_t *out_len);
int spinip_pins(spinip_ctx *ctx, char **out, size_t *out_len);
const char *spinip_version(void);
void spinip_free(void *p, size_t len);
```

`spinip_run` takes the CLI's own arguments and gives back what the command
printed — the same bytes the binary would print, so the library and the
binary cannot drift apart.

⇒ One implementation, one set of numbers.

### DuckDB

The same library is a DuckDB extension too — DuckDB is another host, not
another implementation:

```sh
duckdb --unsigned -c ".load ./spinip.duckdb_extension" \
  "select rank, ip, round(mbps, 2), colo from spinip_edges('cdn.jsdelivr.net');"
```

The `--unsigned` switch is DuckDB's own: the file spinip publishes is not
signed by DuckDB, so the host has to say that it accepts an unsigned
extension. It can only be given when the database is opened.

The same five names work in DuckDB — the table functions take their argument in
brackets there (`spinip_edges('host')`), where SQLite's virtual tables take a
`host` column in a `where` clause.

DuckDB has its own rules for an extension file:

- **The name decides the entry point.** `spinip.duckdb_extension` is loaded as
  `spinip_init_c_api`; a file called `spinip-0.5.0-x86_64-linux-gnu.so` would
  be looked up under a name no symbol has.
- **The file carries a 512-byte footer** — the magic value, the platform, the C
  API version, the extension version and the ABI. `tools/duckdb_footer.py`
  writes it.
- **The C API version is `v1.2.0`** — the oldest one this extension needs.
  DuckDB accepts any v1.x at or below its own, and the members are only ever
  appended, so the same file keeps working on a newer DuckDB.
- **The engine has to be linked for extensions.** DuckDB keeps the ability to
  load external extensions inside the engine, but the *registration* of the
  built-in ones lives in an archive nothing references — so it has to be
  linked **whole**, or the linker drops it and the engine says: *"Loading
  external extensions is not supported: this build does not link the
  loadable_extensions library"*. That message is about the link, not about the
  file. See the package's own instructions for the per-platform recipe.
- **An unsigned local extension needs `allow_unsigned_extensions`** — and it
  has to be set when the database is opened: a later `SET` is refused
  ("Cannot change allow_unsigned_extensions setting while database is
  running").

### Loading it into DuckDB, end to end

Two things have to be right, and they are on different sides of the link.

**The host has to accept an unsigned extension.** The file spinip publishes is
not signed by DuckDB, so the database has to be opened with the switch:

```c
duckdb_config cfg;
duckdb_create_config(&cfg);
duckdb_set_config(cfg, "allow_unsigned_extensions", "true");
duckdb_open_ext(NULL, &db, cfg, &err);   /* a later SET is refused */
```

**The engine has to be linked so its registration survives.** DuckDB keeps the
registration of the built-in extensions in an archive nothing references, so a
linker drops it unless it is told to take it whole — and a program that lost
it is told *"this build does not link the loadable_extensions library"*, which
reads like the extension's fault and is not. Per platform:

| platform | the registration | the engine |
|---|---|---|
| macOS | `-Wl,-force_load,<pkg>/libduckdb_static_extension_autoregister.a` | `<pkg>/libduckdb_static.a` |
| Linux | `-Wl,--whole-archive <pkg>/libduckdb_static_extension_autoregister.a -Wl,--no-whole-archive` | `<pkg>/libduckdb_static.a` |
| Windows | `/WHOLEARCHIVE:libduckdb_static_extension_autoregister.lib` | `libduckdb_static.lib` |

⇒ The **Rust** shape needs neither: the crate that carries the link
instructions already takes the registration whole ⇒ ⇒ ⇒ so `duckdbx`'s own
consumers were never affected ⇒ ⇒ ⇒ and what was broken was a **C program
that reads the package's instructions** ⇒ ⇒ ⇒ which is why the package now
documents the recipe.

⇒ What is left is the host's half, and it is small: the switch above, at open
time. The official DuckDB extensions are signed, so they do not need it; an
extension built outside DuckDB's own repository does.

**In Rust** — the shape the DuckDB bindings use — the switch is one call, and
the whole thing is a copy-paste:

```rust
let cfg = duckdb::Config::default().allow_unsigned_extensions()?;
let conn = duckdb::Connection::open_with_flags(":memory:", cfg)?;
conn.execute_batch(&format!("LOAD '{path}'"))?;
```

**From a command line** — the official DuckDB CLI calls the switch
`--unsigned`, and `dudb` (a DuckDB distribution for agents) takes it as a
flag or an environment variable and says how to turn it on when it refuses:

```sh
duckdb --unsigned -c "LOAD './spinip.duckdb_extension'; select spinip_version();"

dudb --allow-unsigned-extensions sql "LOAD './spinip.duckdb_extension'; select spinip_version();"
DUCKDB_ALLOW_UNSIGNED_EXTENSIONS=1 dudb sql "LOAD './spinip.duckdb_extension'; select * from spinip_edges('cdn.jsdelivr.net');"
```

### The file names

Both hosts derive the entry point from the file name, so the name is part of
the interface:

| host | the file is called | the entry point |
|---|---|---|
| SQLite | `spinip.so` (`spinip.dll` on Windows) | `sqlite3_spinip_init` |
| DuckDB | `spinip.duckdb_extension` | `spinip_init_c_api` |

SQLite keeps only the letters of the name, so `spinip-0.5.0-x86_64-linux-gnu.so`
would be looked up as `sqlite3_spinipxlinuxgnu_init`. The release archives ship
the library under the names that work; if you take a versioned asset instead,
rename it.

A measurement blocks the query while it runs — that is what measuring is. The
cached answers do not block.

## Your own candidates

`spinip.json` has three sections, and each one answers a different
question.

**Which names to accelerate.** The list is the whole set: spinip
accelerates exactly these, and nothing else.

```json
{
  "accelerate": ["github.com", "cdn.jsdelivr.net", "mycompany.com"]
}
```

**Which addresses a hostname is measured against.** The array replaces the
resolver's answer with your own list.

```json
{
  "hosts": {
    "github.com": ["140.82.112.3", "140.82.113.4"]
  }
}
```

**Which addresses a provider is measured against.** The array replaces a
built-in preset's sampled candidates and keeps its host; the object form
names the host too, so it can introduce a preset the binary never heard
of.

```json
{
  "presets": {
    "cloudflare": ["104.18.42.189", "172.64.50.179"],
    "mycdn": { "host": "my.cdn.example", "ips": ["203.0.113.7"] }
  }
}
```

The same addresses are measured in the same order every time — which is
what makes a run repeatable, and what lets a test drive the whole path
without asking a range for a fresh sample.

## How it works

[![spinip 的数据流：候选从哪来、测完去哪](https://www.x-cmd.com/draw/dataflow?n=cfg%3Bsource%3B%E5%80%99%E9%80%89%E9%85%8D%E7%BD%AE%3Bspinip.json%20%C2%B7%20config.zig%3Bp40,80,220x66&n=cidr%3Bsource%3B%E9%A2%84%E8%AE%BE%E8%A1%A8%3Bcidr.zig%20%C2%B7%202098%20%E6%9D%A1%20CIDR%3Bp40,220,220x66&n=doh%3Bsource%3BDoH%20%E8%A7%A3%E6%9E%90%3Bdoh.zig%20%C2%B7%20%E5%9F%9F%E5%90%8D%20%E2%86%92%20%E8%BE%B9%E7%BC%98%E5%9C%B0%E5%9D%80%3Bp40,360,220x66&n=sites%3Bsource%3B%E7%AB%99%E7%82%B9%E5%BA%93%3Bsites.zig%20%C2%B7%20%E6%8E%A2%E6%B5%8B%E8%B7%AF%E5%BE%84%3Bp40,500,220x66&n=prober%3Bprocess%3B%E6%8E%A2%E6%B5%8B%E6%BC%8F%E6%96%97%3Bprober.zig%20%C2%B7%20TCP%20%E2%86%92%20TLS%28SNI%29%20%E2%86%92%20HTTP%3Bp370,250,250x90&n=winsock%3Bprocess%3Bsocket%20%E5%B1%82%3Bwinsock.zig%20%C2%B7%20Windows%20%E4%B8%8A%E8%87%AA%E5%B7%B1%E8%AE%B2%20Winsock%3Bp370,470,250x66&n=rank%3Bprocess%3B%E6%8E%92%E5%90%8D%3Bmain.zig%20%C2%B7%20%E5%90%9E%E5%90%90%20%C2%B7%20%E5%BB%B6%E8%BF%9F%20%C2%B7%20dns%20%E5%9F%BA%E7%BA%BF%3Bp700,250,250x66&n=out%3Bprocess%3B%E8%BE%93%E5%87%BA%3Bmain.zig%20%C2%B7%20%E8%A1%A8%20%2F%20TSV%20%2F%20YAML%20%2F%20JSON%3Bp700,80,250x66&n=cache%3Bstore%3B%E7%BC%93%E5%AD%98%3Bcache.zig%20%C2%B7%20%E5%A4%8D%E9%AA%8C%20%C2%B7%20%E9%99%8D%E7%BA%A7%E6%81%A2%E5%A4%8D%3Bp700,470,250x66&n=hosts%3Bstore%3B%2Fetc%2Fhosts%3Batomic.zig%20%C2%B7%20%E6%A0%87%E8%AE%B0%E5%9D%97%E5%86%85%E5%8E%9F%E5%AD%90%E6%9B%BF%E6%8D%A2%3Bp990,470,210x66&n=flush%3Bprocess%3B%E8%A7%A3%E6%9E%90%E7%BC%93%E5%AD%98%E5%88%B7%E6%96%B0%3Bflush.zig%20%C2%B7%20%E6%94%B9%E5%AE%8C%20hosts%20%E5%8F%AB%E9%86%92%E8%A7%A3%E6%9E%90%E5%99%A8%3Bp990,250,210x66&e=cfg%3Bprober%3B%E5%80%99%E9%80%89%3Bmain&e=cidr%3Bprober%3B%E5%80%99%E9%80%89%E6%B1%A0%3Bmain&e=doh%3Bprober%3B%E5%80%99%E9%80%89%3Bmain&e=sites%3Bprober%3B%E8%B7%AF%E5%BE%84%3Bmain&e=prober%3Bwinsock%3Bsocket%20%E5%B1%82%3Bdash&e=prober%3Brank%3B%E5%AE%9E%E6%B5%8B%3Bmain&e=rank%3Bout%3B%E6%89%93%E5%8D%B0%3Bmain&e=rank%3Bcache%3B%E5%86%99%E5%85%A5%3Bmain&e=cache%3Bprober%3B%E5%A4%8D%E9%AA%8C%E5%80%99%E9%80%89%3Bdash&e=rank%3Bhosts%3Bapply%20%C2%B7%20sudo%3Bmain&e=hosts%3Bflush%3B%E6%94%B9%E5%AE%8C%20hosts%3Bmain&w=1240&h=780&title=spinip%20%E2%80%94%E2%80%94%20%E5%80%99%E9%80%89%E4%BB%8E%E5%93%AA%E6%9D%A5%E3%80%81%E6%B5%8B%E5%AE%8C%E5%8E%BB%E5%93%AA)](https://www.x-cmd.com/draw/explore/dataflow?n=cfg%3Bsource%3B%E5%80%99%E9%80%89%E9%85%8D%E7%BD%AE%3Bspinip.json%20%C2%B7%20config.zig%3Bp40,80,220x66&n=cidr%3Bsource%3B%E9%A2%84%E8%AE%BE%E8%A1%A8%3Bcidr.zig%20%C2%B7%202098%20%E6%9D%A1%20CIDR%3Bp40,220,220x66&n=doh%3Bsource%3BDoH%20%E8%A7%A3%E6%9E%90%3Bdoh.zig%20%C2%B7%20%E5%9F%9F%E5%90%8D%20%E2%86%92%20%E8%BE%B9%E7%BC%98%E5%9C%B0%E5%9D%80%3Bp40,360,220x66&n=sites%3Bsource%3B%E7%AB%99%E7%82%B9%E5%BA%93%3Bsites.zig%20%C2%B7%20%E6%8E%A2%E6%B5%8B%E8%B7%AF%E5%BE%84%3Bp40,500,220x66&n=prober%3Bprocess%3B%E6%8E%A2%E6%B5%8B%E6%BC%8F%E6%96%97%3Bprober.zig%20%C2%B7%20TCP%20%E2%86%92%20TLS%28SNI%29%20%E2%86%92%20HTTP%3Bp370,250,250x90&n=winsock%3Bprocess%3Bsocket%20%E5%B1%82%3Bwinsock.zig%20%C2%B7%20Windows%20%E4%B8%8A%E8%87%AA%E5%B7%B1%E8%AE%B2%20Winsock%3Bp370,470,250x66&n=rank%3Bprocess%3B%E6%8E%92%E5%90%8D%3Bmain.zig%20%C2%B7%20%E5%90%9E%E5%90%90%20%C2%B7%20%E5%BB%B6%E8%BF%9F%20%C2%B7%20dns%20%E5%9F%BA%E7%BA%BF%3Bp700,250,250x66&n=out%3Bprocess%3B%E8%BE%93%E5%87%BA%3Bmain.zig%20%C2%B7%20%E8%A1%A8%20%2F%20TSV%20%2F%20YAML%20%2F%20JSON%3Bp700,80,250x66&n=cache%3Bstore%3B%E7%BC%93%E5%AD%98%3Bcache.zig%20%C2%B7%20%E5%A4%8D%E9%AA%8C%20%C2%B7%20%E9%99%8D%E7%BA%A7%E6%81%A2%E5%A4%8D%3Bp700,470,250x66&n=hosts%3Bstore%3B%2Fetc%2Fhosts%3Batomic.zig%20%C2%B7%20%E6%A0%87%E8%AE%B0%E5%9D%97%E5%86%85%E5%8E%9F%E5%AD%90%E6%9B%BF%E6%8D%A2%3Bp990,470,210x66&n=flush%3Bprocess%3B%E8%A7%A3%E6%9E%90%E7%BC%93%E5%AD%98%E5%88%B7%E6%96%B0%3Bflush.zig%20%C2%B7%20%E6%94%B9%E5%AE%8C%20hosts%20%E5%8F%AB%E9%86%92%E8%A7%A3%E6%9E%90%E5%99%A8%3Bp990,250,210x66&e=cfg%3Bprober%3B%E5%80%99%E9%80%89%3Bmain&e=cidr%3Bprober%3B%E5%80%99%E9%80%89%E6%B1%A0%3Bmain&e=doh%3Bprober%3B%E5%80%99%E9%80%89%3Bmain&e=sites%3Bprober%3B%E8%B7%AF%E5%BE%84%3Bmain&e=prober%3Bwinsock%3Bsocket%20%E5%B1%82%3Bdash&e=prober%3Brank%3B%E5%AE%9E%E6%B5%8B%3Bmain&e=rank%3Bout%3B%E6%89%93%E5%8D%B0%3Bmain&e=rank%3Bcache%3B%E5%86%99%E5%85%A5%3Bmain&e=cache%3Bprober%3B%E5%A4%8D%E9%AA%8C%E5%80%99%E9%80%89%3Bdash&e=rank%3Bhosts%3Bapply%20%C2%B7%20sudo%3Bmain&e=hosts%3Bflush%3B%E6%94%B9%E5%AE%8C%20hosts%3Bmain&w=1240&h=780&title=spinip%20%E2%80%94%E2%80%94%20%E5%80%99%E9%80%89%E4%BB%8E%E5%93%AA%E6%9D%A5%E3%80%81%E6%B5%8B%E5%AE%8C%E5%8E%BB%E5%93%AA)

Candidates come from three places — a preset's published ranges, a DNS answer, or a list you wrote — and every one of them goes through the same funnel before it can be ranked. Candidates flow through a measurement funnel, so slow or dead nodes never waste time in the expensive stages:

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

⇒ A scan that starts always finishes, on every platform — which is what makes
the rest of the tool predictable.

## How it's put together

One verb, one job, and the modules it can reach. **main** is the module that does the
work, **key** the ones it has to go through, **shared** the ones it reaches through
those.

| verb | main | key | shared |
|---|---|---|---|
| `info` | `cache.zig` reads the cache | `cidr.zig` expands preset names · `config.zig` reads the candidate config | — |
| `check` | `prober.zig` probes and ranks | `cidr.zig` preset table · `config.zig` candidate config | `doh.zig` dns baseline · `cache.zig` cache |
| `test` | `prober.zig` probes and ranks | `doh.zig` resolves the domain · `sites.zig` supplies the probe path · `cidr.zig` says which CDN serves it · `config.zig` candidate config | `cache.zig` cache |
| `apply` | `atomic.zig` writes hosts | `prober.zig` probes · `sudo.zig` escalates, and only here · `flush.zig` flushes the resolver cache | `cidr.zig` · `doh.zig` · `cache.zig` |
| `host` | `atomic.zig` reads the host table | — | `cache.zig` timestamps |
| `clean` | `atomic.zig` removes the marked block | `sudo.zig` escalates · `flush.zig` flushes the resolver cache | `cache.zig` timestamps |
| `site` | `sites.zig` site library | — | — |
| `service` | `service.zig` scheduling | `sudo.zig` escalates | — |

[![verb × module reachability matrix](https://www.x-cmd.com/draw/echarts?d=%7B%22backgroundColor%22%3A%20%22%23fbfaf7%22%2C%20%22animation%22%3A%20false%2C%20%22tooltip%22%3A%20%7B%22show%22%3A%20false%7D%2C%20%22grid%22%3A%20%7B%22left%22%3A%20110%2C%20%22right%22%3A%2040%2C%20%22top%22%3A%2070%2C%20%22bottom%22%3A%2090%7D%2C%20%22xAxis%22%3A%20%7B%22type%22%3A%20%22category%22%2C%20%22data%22%3A%20%5B%22cidr.zig%22%2C%20%22doh.zig%22%2C%20%22prober.zig%22%2C%20%22cache.zig%22%2C%20%22atomic.zig%22%2C%20%22sudo.zig%22%2C%20%22flush.zig%22%2C%20%22sites.zig%22%2C%20%22service.zig%22%2C%20%22config.zig%22%2C%20%22winsock.zig%22%5D%2C%20%22splitArea%22%3A%20%7B%22show%22%3A%20true%2C%20%22areaStyle%22%3A%20%7B%22color%22%3A%20%5B%22%23ffffff%22%2C%20%22%23f4f1ea%22%5D%7D%7D%2C%20%22axisLabel%22%3A%20%7B%22rotate%22%3A%2035%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%235b6472%22%7D%2C%20%22axisLine%22%3A%20%7B%22lineStyle%22%3A%20%7B%22color%22%3A%20%22%23d8d2c6%22%7D%7D%2C%20%22axisTick%22%3A%20%7B%22show%22%3A%20false%7D%7D%2C%20%22yAxis%22%3A%20%7B%22type%22%3A%20%22category%22%2C%20%22data%22%3A%20%5B%22info%22%2C%20%22check%22%2C%20%22test%22%2C%20%22apply%22%2C%20%22host%22%2C%20%22clean%22%2C%20%22site%22%2C%20%22service%22%5D%2C%20%22inverse%22%3A%20true%2C%20%22axisLabel%22%3A%20%7B%22fontSize%22%3A%2013%2C%20%22color%22%3A%20%22%2317151d%22%2C%20%22fontWeight%22%3A%20%22bold%22%7D%2C%20%22axisLine%22%3A%20%7B%22lineStyle%22%3A%20%7B%22color%22%3A%20%22%23d8d2c6%22%7D%7D%2C%20%22axisTick%22%3A%20%7B%22show%22%3A%20false%7D%2C%20%22splitArea%22%3A%20%7B%22show%22%3A%20true%2C%20%22areaStyle%22%3A%20%7B%22color%22%3A%20%5B%22%23ffffff%22%2C%20%22%23f4f1ea%22%5D%7D%7D%7D%2C%20%22visualMap%22%3A%20%7B%22show%22%3A%20false%2C%20%22min%22%3A%201%2C%20%22max%22%3A%203%2C%20%22inRange%22%3A%20%7B%22color%22%3A%20%5B%22%23e6eaf0%22%2C%20%22%23a8cdf0%22%2C%20%22%231f6feb%22%5D%7D%7D%2C%20%22series%22%3A%20%5B%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%200%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%200%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%200%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%201%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%201%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%201%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%202%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%202%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B7%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%202%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%203%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B5%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B6%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B3%2C%204%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%204%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B3%2C%205%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%205%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B5%2C%205%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B6%2C%205%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B7%2C%206%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B5%2C%207%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B8%2C%207%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%5D%7D)](https://www.x-cmd.com/draw/explore/echarts?d=%7B%22backgroundColor%22%3A%20%22%23fbfaf7%22%2C%20%22animation%22%3A%20false%2C%20%22tooltip%22%3A%20%7B%22show%22%3A%20false%7D%2C%20%22grid%22%3A%20%7B%22left%22%3A%20110%2C%20%22right%22%3A%2040%2C%20%22top%22%3A%2070%2C%20%22bottom%22%3A%2090%7D%2C%20%22xAxis%22%3A%20%7B%22type%22%3A%20%22category%22%2C%20%22data%22%3A%20%5B%22cidr.zig%22%2C%20%22doh.zig%22%2C%20%22prober.zig%22%2C%20%22cache.zig%22%2C%20%22atomic.zig%22%2C%20%22sudo.zig%22%2C%20%22flush.zig%22%2C%20%22sites.zig%22%2C%20%22service.zig%22%2C%20%22config.zig%22%2C%20%22winsock.zig%22%5D%2C%20%22splitArea%22%3A%20%7B%22show%22%3A%20true%2C%20%22areaStyle%22%3A%20%7B%22color%22%3A%20%5B%22%23ffffff%22%2C%20%22%23f4f1ea%22%5D%7D%7D%2C%20%22axisLabel%22%3A%20%7B%22rotate%22%3A%2035%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%235b6472%22%7D%2C%20%22axisLine%22%3A%20%7B%22lineStyle%22%3A%20%7B%22color%22%3A%20%22%23d8d2c6%22%7D%7D%2C%20%22axisTick%22%3A%20%7B%22show%22%3A%20false%7D%7D%2C%20%22yAxis%22%3A%20%7B%22type%22%3A%20%22category%22%2C%20%22data%22%3A%20%5B%22info%22%2C%20%22check%22%2C%20%22test%22%2C%20%22apply%22%2C%20%22host%22%2C%20%22clean%22%2C%20%22site%22%2C%20%22service%22%5D%2C%20%22inverse%22%3A%20true%2C%20%22axisLabel%22%3A%20%7B%22fontSize%22%3A%2013%2C%20%22color%22%3A%20%22%2317151d%22%2C%20%22fontWeight%22%3A%20%22bold%22%7D%2C%20%22axisLine%22%3A%20%7B%22lineStyle%22%3A%20%7B%22color%22%3A%20%22%23d8d2c6%22%7D%7D%2C%20%22axisTick%22%3A%20%7B%22show%22%3A%20false%7D%2C%20%22splitArea%22%3A%20%7B%22show%22%3A%20true%2C%20%22areaStyle%22%3A%20%7B%22color%22%3A%20%5B%22%23ffffff%22%2C%20%22%23f4f1ea%22%5D%7D%7D%7D%2C%20%22visualMap%22%3A%20%7B%22show%22%3A%20false%2C%20%22min%22%3A%201%2C%20%22max%22%3A%203%2C%20%22inRange%22%3A%20%7B%22color%22%3A%20%5B%22%23e6eaf0%22%2C%20%22%23a8cdf0%22%2C%20%22%231f6feb%22%5D%7D%7D%2C%20%22series%22%3A%20%5B%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%200%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%200%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%200%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%201%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%201%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%201%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%201%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%202%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%202%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B7%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%202%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%202%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B0%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B1%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B2%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B3%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%203%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B5%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B6%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B9%2C%203%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B10%2C%203%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B3%2C%204%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%204%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B3%2C%205%2C%201%5D%2C%20%22name%22%3A%20%22shared%22%7D%2C%20%7B%22value%22%3A%20%5B4%2C%205%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%2C%20%7B%22value%22%3A%20%5B5%2C%205%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B6%2C%205%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B7%2C%206%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%2C%20%7B%22type%22%3A%20%22heatmap%22%2C%20%22data%22%3A%20%5B%7B%22value%22%3A%20%5B5%2C%207%2C%202%5D%2C%20%22name%22%3A%20%22key%22%7D%2C%20%7B%22value%22%3A%20%5B8%2C%207%2C%203%5D%2C%20%22name%22%3A%20%22main%22%7D%5D%2C%20%22label%22%3A%20%7B%22show%22%3A%20true%2C%20%22formatter%22%3A%20%22%7Bb%7D%22%2C%20%22fontSize%22%3A%2012%2C%20%22color%22%3A%20%22%231b2430%22%7D%2C%20%22itemStyle%22%3A%20%7B%22borderColor%22%3A%20%22%23fbfaf7%22%2C%20%22borderWidth%22%3A%202%7D%2C%20%22emphasis%22%3A%20%7B%22disabled%22%3A%20true%7D%7D%5D%7D)

`config.zig` is only read when you pass `--config`. `winsock.zig` is the socket layer
under `prober.zig`, and it is what runs on Windows.

The table also proves a promise: `info` reaches neither `doh.zig` nor `prober.zig` nor
`atomic.zig`, so "a bare `spinip` never probes and never escalates" holds by structure,
not by discipline.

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
| `test` | unit + contract on ubuntu / macos / windows — plus the launchd daemon on macOS |
| `e2e-linux` | the hosts file (with sudo) and the systemd timer |
| `e2e-windows` | the hosts file (as an administrator) and the scheduled task |
| `container-smoke` | the Linux binary in a container, the whole hosts path |
| `container-musl` | the static musl binary in Alpine — a system with no glibc at all |
| `library` | the C ABI from a C program, and the SQLite and DuckDB extensions loaded and queried |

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
zig build -Doptimize=ReleaseFast -Dtarget=x86_64-linux-musl   # static: no libc
```

Releases are cut by pushing a `v*` tag — one Ubuntu runner `zig build`s all eight targets (macOS / Linux / Windows × amd64 / arm64, with Linux in both a glibc and a statically linked musl flavour) via [`.github/workflows/release.yml`](.github/workflows/release.yml), packages them as `.tar.xz` (`.zip` on Windows) with `.sha256` sidecars, and publishes bilingual release notes from [`changelog/`](changelog/).

## CI/CD pre-step

When a build runner's network is the flaky part, pin its edges before the
heavy pulls — a rescanned runner keeps its pins, so the sudo prompt (and the
hosts write) only happen when something actually changed:

```yaml
- run: sudo spinip apply github.com npmjs.org || true   # pin those hostnames before the heavy pulls
```

A runner has no hostname to name, so the pinned set is what it already has:
`spinip apply` with no argument re-measures the hostnames already pinned
and refreshes their pins. The write only happens when a pin actually
changed — a runner keeps its pins, so the sudo prompt does not repeat.

## Roadmap

- [x] M1 — probe funnel: `spinip --dry-run --preset <name>` prints a real ranking
- [x] M2 — atomic, idempotent hosts refresh + verbs + DNS flush + `service` + output modes
- [x] M3a — `spinip test <domain>...`: DoH aggregation across public resolvers + ranking
- [x] M3b — your own candidate list (`--config`), so a run is repeatable
- [x] M4 — v0.1.0 release
- [x] M5 — `--lite` metered mode, `--prefer` provider filter, HTTP status + failure attribution
- [x] M6 — the same code as a library: a C ABI, plus SQLite and DuckDB extensions
- [x] M7 — pinning a hostname (`spinip apply example.com`): the pin is written against the name you asked for
- [x] M8 — the domain table: the names each provider answers for, derived by measurement, and the macro path that pins them

## Start here

```sh
spinip domains              # what can be accelerated, and by whom
spinip speedtest github.com # how fast is this one site, from here
spinip apply github.com     # pin that hostname to its fastest edge
spinip apply                # pin everything spinip knows
```

And the two things worth setting up once:

```json
{
  "accelerate": ["github.com", "cdn.jsdelivr.net", "mycompany.com"]
}
```

```sh
spinip --config spinip.json apply   # accelerate exactly these
spinip service start                # and keep them fresh
```

## License

[MIT](LICENSE)
