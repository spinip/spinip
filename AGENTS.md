# AGENTS.md —— spinip

**spinip** measures CDN edge IPs with real traffic and pins the fast ones into
`/etc/hosts`. It is a Zig CLI, and the same code is also a shared library
that SQLite and DuckDB can load.

- `DESIGN.md` — why the tool has the shape it has: the four facts, the
  ladder, the two paths, the decisions and what was deliberately left
  out. Change it when a decision changes, not when the code moves.

## The code

- `src/main.zig` — the CLI. The verbs live in one dispatch; the shared
  machinery lives in the modules beside it.
- `src/prober.zig` — the measurement funnel (TCP → TLS → HTTP).
- `src/winsock.zig` — the socket layer on Windows, where Zig's `Io` has no
  timed read. **Do not simplify this back into `Io`.**
- `src/abi.zig` — the C ABI; `src/sqlite_ext.zig` and `src/duckdb_ext.zig` —
  the two host shells on top of it.
- `src/sqlite_api.zig`, `src/duckdb_api.zig` — **generated**. Do not edit them;
  regenerate with `tools/gen_sqlite_api.py` / `tools/gen_duckdb_api.py`.

## The tests

Four layers, each answering something the others cannot:

| layer | what it answers |
|---|---|
| unit (`zig build test`) | are the pieces right |
| contract (`tests/cli_contract.sh`) | what the CLI exits with and prints, offline, the same on every platform |
| end to end (`tests/e2e_hosts.sh`, `tests/e2e_service.sh`) | does a real measurement, a real hosts file and a real scheduled job work |
| hosts (`tests/sqlite_ext.sh`, `tests/duckdb_ext.py`, `tests/abi_smoke.c`) | can a host load the library and get the same numbers |

The end-to-end layer writes the real hosts file: run it on a runner or in a
container, not on your machine.

## Writing

The documents are the front door: `README.md` and `changelog/`. Rules for
them, which the house style (see `edwinjhlee/ai`, the skill
`开门见山-客户价值第一标题无废话文章写法`) asks for:

- **Open with the reader's gain, in one or two sentences.** What problem does
  this solve for the person reading, and what do they get? Not the
  implementation.
- **The title carries the value.** The strongest number that stands up goes
  in the title; the conditions go in the body. One title, one claim.
- **Every section: value → evidence or a command → one line of take-away.**
- **Numbers must be true and must agree with each other.** Before writing,
  audit every figure in the document against the code, the CI and the
  release assets. A number written down and never measured is a to-do, not a
  fact — say what was measured and where.
- **No translationese.** Say "use this package", not "consume this package";
  say "we found", not "it was found". No long English word order.
- **Do not attack the reader.** The reader is someone who wants their
  network to be faster.
- **End with something to run.** One command, not "hope this helps".
- **Changelog entries are release notes**: what changed, what it means, how to
  try it. The measurement belongs in the entry as a real output, not a
  promise.
- **Chinese and English move together.** A change to one is a change to
  both.

## Releasing

1. `zig build test`, the contract layer, the end-to-end layer, the host
   layer — all green.
2. Bump `src/main.zig`'s `version`, `crates/spinip/Cargo.toml` and the lock
   file.
3. Write `changelog/vX.Y.Z.md` and `changelog/vX.Y.Z.cn.md`.
4. Tag `vX.Y.Z` **and** `golang/vX.Y.Z`; publish the crate.
5. The release workflow builds the eight targets and the library for each.
6. **Sync `install.sh` to the site** (`spinip/spinip.github.io`) — the site
   serves that copy, and the one-liner comes from it. A copy that drifts
   breaks the install for everybody, silently: the site's installer asked for
   an asset name no release ever shipped, and Linux users got a 404.
