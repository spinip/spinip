# spinip

**Rust client for [spinip](https://spinip.github.io/) — rank CDN edge IPs by real throughput and pin the fastest one into `/etc/hosts`.**

spinip measures which edge answers fastest *from this machine* — the resolver's
average is not your path. This crate is the typed view over that measurement.

Measured, same file, same runner:

| network | target | dns default | pinned best | gain |
|---|---|---|---|---|
| Azure centralus | `bunny` | 3.5 Mb/s · 171 ms | 40.4 Mb/s · 18.5 ms | **11.5× · 9×** |
| mainland China | `github` — 151 candidates | 8.0 Mb/s | 11.2 Mb/s | **1.4×** |
| Azure centralus | jsDelivr, with path | 257.5 Mb/s | 321.7 Mb/s | **1.25×** |

## Install

The CLI — one command, no Zig, no compiler:

```bash
cargo install spinip
spinip check github
```

The library — add it to a project:

```bash
cargo add spinip
```

## Use it from Rust

```rust
use spinip::Client;

fn main() -> Result<(), spinip::Error> {
    let client = Client::new()?;

    // Measure a preset or a group. Nothing is written to /etc/hosts here.
    for section in client.check(&["github"])? {
        if section.kind != "ranking" {
            continue;
        }
        if let Some(best) = section.best() {
            println!(
                "{} → {} · {:.1} Mb/s · {} · {}",
                section.preset, best.ip, best.mbps, best.colo,
                best.http.map(|c| c.to_string()).unwrap_or_default(),
            );
        }
        if let Some(gain) = section.gain() {
            println!("  {:.2}× the address the resolver would have given you", gain);
        }
    }
    Ok(())
}
```

Domain tests work the same way, and a URL keeps its path:

```rust
let sections = client.test(&["cdn.jsdelivr.net/npm/vue@3/dist/vue.global.js"])?;
```

`client.apply(&["github.com"])` is the one call that writes to `/etc/hosts` — it
needs sudo, and it only ever touches the block between spinip's own markers.
Its targets are hostnames, not providers: a hosts entry speaks about one
name, so `apply` pins the name you name.

## What you get back

One `Section` per target, tagged by `kind`:

| kind | what it holds |
|---|---|
| `ranking` | `rows` (rank, ip, tls/ttfb ms, **Mb/s**, colo, http status), the dns `baseline` to compare against, `failures` labelled `tcp` / `tls` / `http`, and which CDNs serve the target |
| `hosts` | the pins currently in `/etc/hosts` — owner, ip, host |
| `status` | what the run did: `phase`, `outcome`, `note` |

Throughput is **Mb/s** (megabits). The CLI reports megabits and says so; this
crate keeps the same unit.

## How it works

This crate does not measure anything — the spinip binary does. The client runs
`spinip … --json` and parses the answer into structs, so there is exactly one
implementation of the measurement and one source of truth for the numbers.

The binary is found through `SPINIP_BIN`, then `PATH`. If `cargo install
spinip` put the launcher on your `PATH`, it hands over to the real executable,
downloading the release for your platform on first use and verifying its
checksum.

The launcher fetches the CLI of **the same version as the crate**, so the two
cannot drift apart. The JSON it reads gained its `kind` tag in CLI **0.2.0**;
every version since then works.

## Links

- Website: <https://spinip.github.io/>
- Source: <https://github.com/spinip/spinip>
- Docs: <https://docs.rs/spinip>

MIT licensed.
