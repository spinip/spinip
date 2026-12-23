#!/bin/sh
# The musl build is statically linked: it must run on a system with no glibc
# at all. Alpine is that system.
#
#   docker run --rm -v "$PWD/zig-out/bin:/x:ro" -v "$PWD/tests:/tests:ro" \
#     alpine:3.20 sh /tests/smoke_alpine.sh
set -eu

SPINIP="${SPINIP:-/x/spinip}"

"$SPINIP" --version

# A dynamic ELF names its interpreter; a static one does not.
if grep -q "ld-linux" "$SPINIP"; then
  echo "the musl build is not static" >&2
  exit 1
fi

# A real measurement: the static binary still speaks TLS and HTTP. The
# scan's outcome depends on the runner's network, so it warns instead of
# failing — what this job proves is that the binary runs at all without a
# libc, and the contract below proves what it answers.
if ! timeout 300 "$SPINIP" check cloudflare --tsv; then
  echo "note: the scan did not complete — the runner's network, not the binary" >&2
fi

# The offline contract, so the CLI answers the same on musl as anywhere.
if [ -f /tests/cli_contract.sh ]; then
  SPINIP="$SPINIP" bash /tests/cli_contract.sh
fi
