# Design

> What spinip is for, what shape it takes, and why each decision was made.
> The usage is in the [README](README.md); this file is the reasoning.

---

## The goal

**Make the traffic you actually make faster.**

Not "measure CDNs", not "rank edges": the user wants their browser, their
package manager and their model downloads to be quicker. Everything below
is in service of that, and anything that does not serve it was cut.

## Four facts that shape everything

### 1. A hosts entry speaks about exactly one name

`/etc/hosts` maps a name to an address. Pinning `cdn.jsdelivr.net` says
nothing about `yourcompany.com`, even when both sit behind the same CDN
and the same edge would answer for both.

⇒ **The unit of work is a name.** "Make the web faster" is therefore a
*list* of names, and the list is the asset. That is why there is a domain
table, and why `spinip apply` takes names.

### 2. One provider's edge can serve many of its names

Cloudflare routes by SNI: an address that is not even in a name's DNS
answer still answers for it. Measured, 2026-12-27:

| provider | one edge serves its other names? | how it was measured |
|---|---|---|
| cloudflare | yes | `cdnjs.cloudflare.com` through an address outside its DNS answer → the same 166 993 bytes |
| fastly | yes | `cdn.jsdelivr.net` through `www.fastly.com`'s address → its own redirect |
| cloudfront | yes | a Hugging Face name through `awsstatic`'s CloudFront address → the edge answered for the SNI |
| frontdoor | yes | `wamsvc.azurefd.net` through another `*.azurefd.net` address → Front Door's own page |
| bunny, imperva, cachefly, github | no | per-customer pools: `objects.githubusercontent.com` through `github.com`'s address → 404, a different pool with different content |

⇒ **The macro path exists**: one measured edge per provider, pinned for
every name that provider serves. It is the shape the Cloudflare IP tools
use, and it only works for the providers in the "yes" rows.

### 3. Which names belong to which provider is data, and it can be measured

The CF IP tools do not hand-write their name lists either: they resolve a
candidate list and keep the names whose answer falls inside the provider's
published ranges.

⇒ The same derivation here: Tranco's top 20,000 as candidates, each
resolved over DoH, each answer read back (2026-12-28) ⇒ **6,572 names
over seven providers** — cloudflare 4,355, cloudfront 1,458, fastly 499,
imperva 145, frontdoor 53, bunny 32, github 30. It is a file in the
repository (`src/domains.tsv`), and `spinip domains` prints it.

### 4. Two axes, not one

A handshake is paid on **every request**; a bandwidth only matters once
there are **bytes to move**. An edge that answers 154 ms later but
downloads 7× faster is better for a download and worse for a page.

⇒ **A pin is weighed on both**, added up over a one-megabyte reference
transfer — the size where the two meet. The verdict prints the trade:
`tls 2.2× slower (288 vs 134 ms) · bandwidth 7.4× more (10.5 vs 1.4 Mb/s)
· a 1 MB transfer takes 1.09 s vs 6.13 s`.

## The shape

### The ladder

One command per question, from the narrowest to the widest:

```
spinip speedtest <domain>   one site, measured, nothing written      ~10 s
spinip apply <domain>        that one name, measured on its own      ~10 s
spinip apply <service>       every name of a service                ~30 s
spinip apply <provider>      every name that provider answers for    ~1 min
spinip apply                 everything spinip knows                 ~5 min
```

Plus **your own list** — the names you actually use, written down:

```json
{ "accelerate": ["github.com", "cdn.jsdelivr.net", "mycompany.com"] }
```

### Two paths, and why they are different

| | precise | macro |
|---|---|---|
| used for | a name you spelled out | a provider's names from the table |
| measurements | the name's own DNS answer, its own race | one edge for the provider |
| per name | a full race | one handshake (does that edge serve this name?) |
| names that belong to two providers | always measured | never assumed — which provider is faster is a question only a measurement answers |

### Two knobs

- **Coverage** — how many names the run touches: one, a service, a
  provider, everything.
- **Verification** — whether each name is checked against the edge
  (`--no-verify` turns the check off, the way the CF IP tools do it:
  seconds instead of minutes, and unproven).

### Look before you write

`plan` and `apply` measure the same thing; `plan` writes the block to a
file (`~/.local/cache/spinip/hosts.txt` ✓ — beside the scan cache ✓)
instead of into `/etc/hosts` ✓. The block can be read, edited — and
installed later with one command that measures nothing again ✓. A tool
that edits `/etc/hosts` should be able to show you what it would do
first ✓.

### The run speaks

A run over thousands of names takes minutes, so it says what it is doing
while it works — silence is not a report.

## The data spinip keeps

| what | where | what it is |
|---|---|---|
| the domain table | `src/domains.tsv` | the names per provider, measured |
| the service library | `src/sites.zig` | known services, their names, the path that returns bytes |
| the scan cache | `~/.local/cache/spinip` | each provider's ranking, one day old |
| your own list | `spinip.json` | the names to accelerate, the addresses to measure |

## Decisions and their reasons

- **Pin a hostname, never a provider's own site.** `speed.cloudflare.com`
  is a benchmark host and `www.fastly.com` a company site: pinning them
  accelerates nothing anybody visits. (A provider's own site is still the
  right thing to *measure* — that is what `spinip check` does.)
- **A pin is written against the name, and the name owns the line.** The
  owner is the hostname, so a later run that measures the same name
  replaces its own line and nobody else's.
- **The hosts write is idempotent on the addresses.** The note in a line is
  the measurement behind it and moves every run; the address is the
  promise. A run that wants the same addresses leaves the file alone —
  no rewrite, no mtime change, no sudo prompt.
- **The measurement endpoints are real content.** A provider is measured
  on a file on its own edge (Cloudflare's byte generator, the PyPI index,
  a script on CloudFront, Bunny's demo asset), not on the vendor's
  homepage. Imperva is a WAF and hands no body to a crawler: its
  bandwidth stays `unknown`, and it says so.
- **The membership of a name is asked, not assumed.** Whether an edge
  serves a name is a handshake with that name's own SNI — the same
  question the pin answers, one name at a time.

## Deliberately not done

- **A local resolver.** The only way to accelerate *every* name on a CDN
  without naming them is to answer DNS ourselves: see a name resolve into
  Cloudflare's ranges, answer with Cloudflare's fastest edge. It needs
  port 53 and root, browsers with their own DoH bypass it, and a wrong
  edge breaks a name outright. It is the right next product, not this one.
- **Reading the browser's history.** The names you use are knowable, but
  not by rummaging through your profile directory. The list is yours to
  write.
- **A promised multiplier.** The number depends on which address DNS
  handed you and what the network was doing that minute. spinip speaks for
  your path, not for a factor.

## Open questions

- **The table goes stale.** A name can move providers, and a provider can
  publish new ranges. The table needs a refresh path that does not need
  the network — or a note that says how old it is.
- **The verification default.** Every name is checked by default, which
  costs ~0.85 s per name. `--no-verify` exists; whether it should be the
  default for a provider whose edges are known to serve all of its names
  is still open.
- **The macro path compares handshakes only.** Comparing bandwidths per
  name would cost a download per name — hours over the whole table. The
  edge's bandwidth comes from the provider's own measurement instead.
