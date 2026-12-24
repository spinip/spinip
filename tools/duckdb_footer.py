#!/usr/bin/env python3
"""Append DuckDB's extension footer to a shared library.

DuckDB's `.duckdb_extension` file is a shared library with a 512-byte
footer: eight 32-byte fields first (read back to front — the magic
value, the platform, the C API version, the extension version, and the
ABI), then the signature (empty for an extension that is not signed).

    python3 tools/duckdb_footer.py spinip.so 0.5.0 v1.2.0 osx_arm64
"""
import sys

FOOTER_SIZE = 512
SIGNATURE_SIZE = 256


def field(text):
    """One 32-byte field, zero padded."""
    return text.encode()[:32].ljust(32, b"\0")


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    path, version, capi_version, platform = sys.argv[1:5]

    footer = bytearray(FOOTER_SIZE)
    # The eight fields come first, read back to front: the magic value is
    # the last one. The signature follows them, empty for an extension
    # that is not signed.
    footer[96:128] = field("C_STRUCT")
    footer[128:160] = field(version)
    footer[160:192] = field(capi_version)
    footer[192:224] = field(platform)
    footer[224:256] = field("4")

    with open(path, "ab") as f:
        f.write(footer)
    print(f"{path}: footer written ({version}, {capi_version}, {platform})")


if __name__ == "__main__":
    main()
