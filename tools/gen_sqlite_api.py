#!/usr/bin/env python3
"""Generate the Zig mirror of SQLite's sqlite3_api_routines struct.

The layout is part of the ABI, so the struct is generated from the header
rather than hand-written, and check.c compares sizeof/offsetof against the
C compiler's answer.
"""
import re
import sys

HEADER = sys.argv[2] if len(sys.argv) > 2 else "/opt/homebrew/Cellar/sqlite/3.51.2/include/sqlite3ext.h"

src = open(HEADER, encoding="utf-8").read()
start = src.index("struct sqlite3_api_routines {")
body = src[start:]
body = body[body.index("{") + 1 : body.index("};")]
body = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
body = re.sub(r"//[^\n]*", "", body)
body = body.replace("\n", " ")


def split_params(text):
    out, depth, cur = [], 0, ""
    for ch in text:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


members = []
for decl in body.split(";"):
    decl = decl.strip()
    if not decl:
        continue
    m = re.match(r"^(.*?)\(\s*\*\s*(\w+)\s*\)\s*\((.*)\)$", decl, re.S)
    if not m:
        sys.exit(f"cannot parse: {decl[:90]}")
    members.append((m.group(1).strip(), m.group(2), m.group(3).strip()))

OPAQUE = ("sqlite3", "sqlite3_context", "sqlite3_stmt", "sqlite3_value",
          "sqlite3_vfs", "sqlite3_blob", "sqlite3_backup")


def base_ptr(base, const):
    if base == "void":
        return "?*const anyopaque" if const else "?*anyopaque"
    if base == "char" or base == "unsigned char":
        return "[*c]const u8" if const else "[*c]u8"
    if base in OPAQUE:
        return f"?*const {base}" if const else f"?*{base}"
    return "?*anyopaque"


def c_type(text):
    t = " ".join(text.split())
    if not t:
        return "void"
    # A function pointer: ret(*)(params)
    m = re.match(r"^([\w\s\*]+?)\(\s*\*\s*\)\s*\((.*)\)$", t, re.S)
    if m:
        ret = c_type(m.group(1))
        inner = ", ".join(c_type(p) for p in split_params(m.group(2)))
        return f"?*const fn ({inner}) callconv(.c) {ret}"
    if t.endswith("**"):
        base = t[:-2].strip().replace("const ", "").strip()
        const = t.startswith("const ")
        if base == "char":
            return "[*c][*c]const u8" if const else "[*c][*c]u8"
        if base in OPAQUE:
            return f"?*const *{base}" if const else f"?*{base}"
        return "?*anyopaque"
    if t.endswith("*"):
        base = t[:-1].strip()
        const = base.startswith("const ")
        return base_ptr(base.replace("const ", "").strip(), const)
    if t == "void":
        return "void"
    if t == "int":
        return "c_int"
    if t == "unsigned int":
        return "c_uint"
    if t == "double":
        return "f64"
    if t in ("sqlite_int64", "sqlite3_int64"):
        return "i64"
    if t in ("sqlite_uint64", "sqlite3_uint64"):
        return "u64"
    if t in ("char", "unsigned char"):
        return "u8"
    if t == "va_list":
        return "?*anyopaque"
    if t in OPAQUE:
        return f"?*{t}"
    return "?*anyopaque"


def param_type(text):
    p = " ".join(text.split())
    if not p:
        return "void"
    if "(" in p and "(*)" in p:
        return c_type(p)
    # A name glued to the type ("const char*zName", "int nBytes") means the
    # type is everything before the trailing identifier.
    m = re.match(r"^(.*?[\s\*])([A-Za-z_]\w*)$", p)
    if m and m.group(1).strip():
        return c_type(m.group(1))
    return c_type(p)


lines = [
    "// Generated from sqlite3ext.h by tools/gen_sqlite_api.py — do not edit by hand.",
    "//",
    "// SQLite hands an extension this struct of function pointers; the field",
    "// offsets are part of the ABI, so the layout is checked against the C",
    "// compiler in check.c.",
    "",
    "const abi = @import(\"sqlite_abi.zig\");",
    "",
    "pub const sqlite3 = abi.sqlite3;",
    "pub const sqlite3_context = abi.sqlite3_context;",
    "pub const sqlite3_stmt = abi.sqlite3_stmt;",
    "pub const sqlite3_value = abi.sqlite3_value;",
    "pub const sqlite3_vfs = abi.sqlite3_vfs;",
    "pub const sqlite3_blob = abi.sqlite3_blob;",
    "pub const sqlite3_backup = abi.sqlite3_backup;",
    "",
    "pub const ApiRoutines = extern struct {",
]
for ret, name, params in members:
    ptypes = [param_type(p) for p in split_params(params)]
    sig = ", ".join(f"a{i}: {t}" for i, t in enumerate(ptypes))
    lines.append(f"    {name}: *const fn ({sig}) callconv(.c) {c_type(ret)},")
lines.append("};")
lines.append("")

out = sys.argv[1] if len(sys.argv) > 1 else "src/sqlite_api.zig"
open(out, "w", encoding="utf-8").write("\n".join(lines))
print(f"{len(members)} members -> {out}")
