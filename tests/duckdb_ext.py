#!/usr/bin/env python3
"""The DuckDB extension: the same measurements, reachable from a query.

    python3 tests/duckdb_ext.py [path/to/spinip.duckdb_extension]

Needs the `duckdb` module (pip install duckdb) and a local build with the
footer written — see tools/duckdb_footer.py.
"""
import json
import os
import shutil
import subprocess
import sys

import duckdb

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

VERSION = "0.5.0"
CAPI_VERSION = "v1.2.0"

PLATFORMS = {
    "darwin": "osx",
    "linux": "linux",
    "windows": "windows",
}


def platform_string():
    machine = os.uname().machine if hasattr(os, "uname") else os.environ.get("PROCESSOR_ARCHITECTURE", "")
    arch = "arm64" if machine in ("arm64", "aarch64", "ARM64") else "amd64"
    return "%s_%s" % (PLATFORMS[sys.platform], arch)


def build_extension(library=None):
    """Build the library and give it DuckDB's footer."""
    if library is None:
        library = os.path.join(ROOT, "zig-out", "spinip.so")
        if not os.path.exists(library):
            subprocess.run(["zig", "build", "-Doptimize=ReleaseFast"], cwd=ROOT, check=True)
    target = os.path.join(ROOT, "zig-out", "spinip.duckdb_extension")
    shutil.copyfile(library, target)
    subprocess.run(
        [sys.executable, os.path.join(ROOT, "tools", "duckdb_footer.py"), target, VERSION, CAPI_VERSION, platform_string()],
        cwd=ROOT,
        check=True,
    )
    return target


def main():
    given = sys.argv[1] if len(sys.argv) > 1 else None
    path = build_extension(given) if given is None or given.endswith(".so") else given

    failures = 0

    def check(ok, what):
        nonlocal failures
        print(("ok   " if ok else "FAIL ") + what)
        if not ok:
            failures += 1

    con = duckdb.connect(config={"allow_unsigned_extensions": "true"})
    con.load_extension(path)
    check(True, "the extension loads")

    check(con.execute("select spinip_version()").fetchone()[0].startswith("spinip "), "spinip_version answers")

    cached = con.execute("select spinip_cached('cloudflare')").fetchone()[0]
    check('"kind":"ranking"' in cached, "the cached ranking comes back as JSON")

    pins = con.execute("select * from spinip_pins()").fetchall()
    check(len(pins) >= 0 and all(len(row) == 3 for row in pins), "the pins table is queryable")

    rows = con.execute(
        "select rank, ip, round(mbps, 2), colo from spinip_edges('cdn.jsdelivr.net')"
    ).fetchall()
    check(len(rows) > 0, "a domain measures through SQL")
    check(all(row[1].count(".") == 3 for row in rows), "the measured rows carry addresses")

    print("%d failed" % failures)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
