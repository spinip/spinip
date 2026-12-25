# spinip for Go

**Go client for [spinip](https://spinip.github.io/) — rank CDN edge IPs by real throughput and pin the fastest one into `/etc/hosts`.**

spinip measures which edge answers fastest *from this machine* — the resolver's
average is not your path. This package is the typed view over that measurement.

Measured, same file, same runner:

| network | target | dns default | pinned best | gain |
|---|---|---|---|---|
| Azure centralus | `bunny` | 3.5 Mb/s · 171 ms | 40.4 Mb/s · 18.5 ms | **11.5× · 9×** |
| mainland China | `github` — 151 candidates | 8.0 Mb/s | 11.2 Mb/s | **1.4×** |
| Azure centralus | jsDelivr, with path | 257.5 Mb/s | 321.7 Mb/s | **1.25×** |

## Install

As a library:

```bash
go get github.com/spinip/spinip/golang
```

As the CLI:

```bash
go install github.com/spinip/spinip/golang/cmd/spinip@latest
spinip check github
```

The launcher finds the real executable — already installed, or downloaded from
the GitHub release for your platform (checksum verified) — and hands every
argument over to it.

## Use it from Go

```go
package main

import (
	"fmt"
	"log"

	"github.com/spinip/spinip/golang"
)

func main() {
	client, err := spinip.New()
	if err != nil {
		log.Fatal(err)
	}

	// Measure a preset or a group. Nothing is written to /etc/hosts here.
	sections, err := client.Check("github")
	if err != nil {
		log.Fatal(err)
	}
	for _, s := range sections {
		if s.Kind != "ranking" {
			continue
		}
		if best := s.Best(); best != nil {
			fmt.Printf("%s → %s · %.1f Mb/s · %s\n", s.Preset, best.IP, best.Mbits, best.Colo)
		}
		if gain, ok := s.Gain(); ok {
			fmt.Printf("  %.2f× the address the resolver would have given you\n", gain)
		}
	}
}
```

Domain tests work the same way, and a URL keeps its path:

```go
sections, err := client.Test("cdn.jsdelivr.net/npm/vue@3/dist/vue.global.js")
```

`client.Apply("github")` is the one call that writes to `/etc/hosts` — it needs
sudo, and it only ever touches the block between spinip's own markers.

## What you get back

One `Section` per target, tagged by `Kind`:

| Kind | what it holds |
|---|---|
| `ranking` | `Rows` (rank, ip, tls/ttfb ms, **Mb/s**, colo, http status), the dns `Baseline` to compare against, `Failures` labelled `tcp` / `tls` / `http`, and which CDNs serve the target |
| `hosts` | the pins currently in `/etc/hosts` — owner, ip, host |
| `status` | what the run did: `Phase`, `Outcome`, `Note` |

Throughput is **Mb/s** (megabits). The CLI reports megabits and says so; this
package keeps the same unit.

## How it works

This package does not measure anything — the spinip binary does. The client runs
`spinip … --json` and parses the answer, so there is exactly one implementation
of the measurement and one source of truth for the numbers.

The binary is found through `SPINIP_BIN`, then `PATH`; if it is not there,
the release for this platform is downloaded and its checksum checked, the
same way the Rust launcher does it.

The launcher fetches the CLI of **the same version as the module**, so the two
cannot drift apart. The JSON it reads gained its `kind` tag in CLI **0.2.0**;
every version since then works.

## Versioning

This module lives in a subdirectory of the spinip repository, so its tags are
`golang/vX.Y.Z`. `go get` and `go install` resolve those.

## Links

- Website: <https://spinip.github.io/>
- Source: <https://github.com/spinip/spinip>
- The Rust client: <https://crates.io/crates/spinip>

MIT licensed.
