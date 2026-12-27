#!/bin/sh
# spinip installer — fetches a prebuilt binary from GitHub Releases.
#   curl -fsSL https://spinip.github.io/install.sh | sh
set -eu

REPO="spinip/spinip"
INSTALL_DIR="${SPINIP_INSTALL_DIR:-${HOME}/.local/bin}"

log() { printf '==> %s\n' "$*"; }
err() { printf 'spinip: error: %s\n' "$*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || err "curl is required"
command -v tar >/dev/null 2>&1 || err "tar is required"
# GNU tar shells out to the xz binary; bsdtar (macOS) has lzma built in.
[ "$(uname -s)" = "Linux" ] && ! command -v xz >/dev/null 2>&1 \
  && err "xz is required to extract the .tar.xz release (apt: xz-utils / apk: xz / dnf: xz)"

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS" in
  Darwin) OS='macos' ;;
  Linux)  OS='linux' ;;
  *) err "unsupported OS: $OS — on Windows, download the .zip from https://github.com/${REPO}/releases" ;;
esac
case "$ARCH" in
  x86_64 | amd64)  ARCH='x86_64' ;;
  aarch64 | arm64) ARCH='aarch64' ;;
  *) err "unsupported architecture: $ARCH" ;;
esac

# Linux comes in two flavours: a musl build (statically linked, needs no
# libc at all — it runs on Alpine) and a glibc one. Try musl first, fall
# back to gnu; on macOS there is only one.
if [ "$OS" = 'linux' ]; then
  CANDIDATES="${ARCH}-linux-musl ${ARCH}-linux-gnu"
else
  CANDIDATES="${ARCH}-${OS}"
fi

log "resolving latest release"
# /releases/latest 404s while every release is marked prerelease, so resolve
# from the list endpoint (newest first, prereleases included) instead.
VERSION="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=5" \
  | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
[ -n "$VERSION" ] || err "could not resolve the latest release — is the repo public yet?"
VERSION="${VERSION#v}"

TMPDIR_INSTALL="$(mktemp -d)"
cleanup() { rm -rf "$TMPDIR_INSTALL"; }
trap cleanup EXIT INT TERM

BASE=""
# A missing asset (404) and a failed download (the network wobbled) are
# different problems, and the reader can only act on one of them.
DOWNLOAD_FAILED=0
for t in $CANDIDATES; do
  base="spinip-${VERSION}-${t}"
  url="https://github.com/${REPO}/releases/download/v${VERSION}/${base}.tar.xz"
  log "downloading ${base}.tar.xz"
  if curl -fsSL -o "$TMPDIR_INSTALL/${base}.tar.xz" "$url" \
  && curl -fsSL -o "$TMPDIR_INSTALL/${base}.tar.xz.sha256" "${url}.sha256"; then
    BASE="$base"
    break
  fi
  # curl exits 22 on an HTTP error (a missing asset) and something else
  # on a broken transfer.
  [ $? -eq 22 ] || DOWNLOAD_FAILED=1
  rm -f "$TMPDIR_INSTALL/${base}.tar.xz" "$TMPDIR_INSTALL/${base}.tar.xz.sha256"
done
if [ -z "$BASE" ]; then
  [ "$DOWNLOAD_FAILED" -eq 0 ] \
    || err "the download failed for every candidate (${CANDIDATES}) in v${VERSION} — the network, not the release, is the problem; try again"
  err "no release asset for ${CANDIDATES} in v${VERSION} — download it from https://github.com/${REPO}/releases"
fi

log "verifying checksum"
(cd "$TMPDIR_INSTALL" && sed 's/  .*/  '"${BASE}"'.tar.xz/' "${BASE}.tar.xz.sha256" > check.sum && shasum -a 256 -c check.sum 2>/dev/null || sha256sum -c check.sum)

log "installing to ${INSTALL_DIR}"
mkdir -p "$INSTALL_DIR"
tar -xJf "$TMPDIR_INSTALL/${BASE}.tar.xz" -C "$TMPDIR_INSTALL"
mv "$TMPDIR_INSTALL/${BASE}/spinip" "$INSTALL_DIR/spinip"
chmod +x "$INSTALL_DIR/spinip"

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*) ;;
  *) printf 'note: %s is not on your PATH — add it:\n  export PATH="%s:$PATH"\n' "$INSTALL_DIR" "$INSTALL_DIR" ;;
esac

log "installed: $("$INSTALL_DIR/spinip" --version)"
