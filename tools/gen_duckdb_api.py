#!/usr/bin/env python3
"""Generate the Zig mirror of DuckDB's extension API struct.

DuckDB hands an extension a struct of function pointers — 357 of them in
the oldest API version this extension supports — and the offsets are part
of the ABI. The struct is generated from the header rather than typed by
hand, and it is the *oldest* supported version on purpose: the members are
only ever appended, so an extension built against the old struct keeps
working on a newer DuckDB (DuckDB serves its current struct and the
extension copies the prefix it knows).

The header is preprocessed first, with the API version pinned, because
the header guards some members behind version macros.

    python3 tools/gen_duckdb_api.py tools/duckdb_extension_150.h src/duckdb_api.zig
"""
import os
import re
import subprocess
import sys
import tempfile

HEADER = sys.argv[1] if len(sys.argv) > 1 else "tools/duckdb_extension_150.h"
OUT = sys.argv[2] if len(sys.argv) > 2 else "src/duckdb_api.zig"

# The API version this extension is built against: the oldest one it needs.
API_MAJOR, API_MINOR, API_PATCH = 1, 2, 0

# DuckDB's own types. The opaque ones are pointers on the C side, so a
# pointer here is the same size; the ones with a layout are mirrored.
OPAQUE = [
    "duckdb_logical_type", "duckdb_data_chunk", "duckdb_vector", "duckdb_function_info",
    "duckdb_bind_info", "duckdb_init_info", "duckdb_connection", "duckdb_database",
    "duckdb_result", "duckdb_value", "duckdb_prepared_statement", "duckdb_arrow",
    "duckdb_arrow_schema", "duckdb_arrow_array", "duckdb_table_function",
    "duckdb_scalar_function", "duckdb_scalar_function_set", "duckdb_aggregate_function",
    "duckdb_extension_info", "duckdb_config", "duckdb_error", "duckdb_appender",
    "duckdb_query_arrow", "duckdb_logical_type_info", "duckdb_create_type_info",
    "duckdb_execution_context", "duckdb_client_context", "duckdb_copy_function",
    "duckdb_delete_callback_t",
]

# Typedefs that are function pointers: the layout does not care, but the
# ones we call are cast at the call site.
CALLBACKS = [
    "duckdb_scalar_function_t", "duckdb_table_function_t", "duckdb_table_function_init_t",
    "duckdb_table_function_bind_t", "duckdb_delete_callback_t", "duckdb_copy_callback_t",
    "duckdb_copy_function_global_init_t",
]


def preprocess(path):
    """The header as the compiler sees it for the pinned API version."""
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "header.h")
        subprocess.run(
            [
                os.environ.get("CC", "cc"), "-E", "-P",
                f"-DDUCKDB_EXTENSION_API_VERSION_MAJOR={API_MAJOR}",
                f"-DDUCKDB_EXTENSION_API_VERSION_MINOR={API_MINOR}",
                f"-DDUCKDB_EXTENSION_API_VERSION_PATCH={API_PATCH}",
                "-I", os.path.dirname(os.path.abspath(path)) or ".",
                path, "-o", out,
            ],
            check=True,
        )
        return open(out, encoding="utf-8").read()


# Types that travel by value rather than as a pointer.
VALUE_TYPES = {"duckdb_string_t": "duckdb_string_t"}


def c_type(text):
    t = " ".join(text.split())
    if t in VALUE_TYPES:
        return VALUE_TYPES[t]
    if not t:
        return "void"
    if t == "void":
        return "void"
    if t == "bool":
        return "bool"
    if t in ("int", "duckdb_state", "duckdb_type", "duckdb_error_type", "duckdb_statement_type",
             "duckdb_query_progress_type", "duckdb_result_statement_type"):
        return "c_int"
    if t in ("idx_t", "uint64_t", "size_t", "duckdb_uint64"):
        return "u64"
    if t in ("uint32_t", "duckdb_uint32"):
        return "u32"
    if t in ("int64_t", "duckdb_int64"):
        return "i64"
    if t in ("int32_t", "duckdb_int32"):
        return "i32"
    if t in ("int16_t",):
        return "i16"
    if t in ("int8_t",):
        return "i8"
    if t == "float":
        return "f32"
    if t == "double":
        return "f64"
    if t == "char":
        return "u8"
    if t in OPAQUE:
        # DuckDB's opaque types are pointer typedefs in C
        # ("typedef struct {...} * duckdb_value"), so the Zig alias is
        # already a pointer — one level, not two.
        return t
    if t in CALLBACKS:
        return "?*anyopaque"
    if t.endswith("**"):
        base = t[:-2].strip().replace("const ", "").strip()
        const = t.startswith("const ")
        if base == "char":
            return "[*c][*c]const u8" if const else "[*c][*c]u8"
        if base in OPAQUE:
            return f"*const {base}" if const else f"*{base}"
        return "?*anyopaque"
    if t.endswith("*"):
        base = t[:-1].strip()
        const = base.startswith("const ")
        base = base.replace("const ", "").strip()
        if base == "void":
            return "?*const anyopaque" if const else "?*anyopaque"
        if base == "char":
            return "[*c]const u8" if const else "[*c]u8"
        if base in OPAQUE:
            return f"*const {base}" if const else f"*{base}"
        return "?*anyopaque"
    if t.startswith("struct "):
        name = t[len("struct "):].strip()
        return f"?*const {name}" if t.startswith("const struct") else f"?*{name}"
    return "?*anyopaque"


def param_type(text):
    p = " ".join(text.split())
    if not p or p == "void":
        return "void"
    if "(" in p and "(*)" in p:
        return "?*anyopaque"
    m = re.match(r"^(.*?[\s\*])([A-Za-z_]\w*)$", p)
    if m and m.group(1).strip():
        return c_type(m.group(1))
    return c_type(p)


def main():
    src = preprocess(HEADER)
    i = src.index("} duckdb_ext_api_v1;")
    j = src.rindex("typedef struct {", 0, i)
    body = src[j:i].replace("\n", " ")

    members = []
    for decl in body.split(";"):
        decl = decl.strip()
        if not decl:
            continue
        m = re.match(r"^(.*?)\(\s*\*\s*(\w+)\s*\)\s*\((.*)\)$", decl, re.S)
        if not m:
            sys.exit(f"cannot parse: {decl[:90]}")
        ret, name, args = m.group(1).strip(), m.group(2), m.group(3).strip()
        members.append((ret, name, args))

    lines = [
        "// Generated from DuckDB's duckdb_extension.h by tools/gen_duckdb_api.py",
        "// — do not edit by hand.",
        "//",
        f"// The extension API of DuckDB v{API_MAJOR}.{API_MINOR}.{API_PATCH}: the struct",
        "// SQLite-style, an extension receives it at load time. The members are only",
        "// ever appended, so an extension built against this version keeps working on",
        "// a newer DuckDB — it copies the prefix it knows.",
        "",
        "const std = @import(\"std\");",
        "",
        "pub const duckdb_state = c_int;",
        "pub const duckdb_type = c_int;",
        "pub const idx_t = u64;",
        "",
    ]
    for name in sorted(set(OPAQUE) | {"duckdb_extension_info"}):
        # The C type is a pointer to an incomplete struct; the alias is
        # that pointer, so a value of it is one level deep.
        lines.append(f"pub const {name} = ?*{name[0].upper()}{name[1:]};")
        lines.append(f"pub const {name[0].upper()}{name[1:]} = opaque {{}};")
    lines.append("")
    lines.append("/// What DuckDB hands the extension at load time: the access to the")
    lines.append("/// database, the error channel, and the API struct itself.")
    lines.append("pub const duckdb_extension_access = extern struct {")
    lines.append("    set_error: *const fn (duckdb_extension_info, [*c]const u8) callconv(.c) void,")
    lines.append("    get_database: *const fn (duckdb_extension_info) callconv(.c) duckdb_database,")
    lines.append("    get_api: *const fn (duckdb_extension_info, [*c]const u8) callconv(.c) ?*const anyopaque,")
    lines.append("};")
    lines.append("")
    lines.append("/// The string DuckDB passes around: up to twelve bytes inline, the rest")
    lines.append("/// behind a pointer.")
    lines.append("pub const duckdb_string_t = extern union {")
    lines.append("    pointer: extern struct {")
    lines.append("        length: u32,")
    lines.append("        prefix: [4]u8,")
    lines.append("        ptr: ?[*:0]u8,")
    lines.append("    },")
    lines.append("    inlined: extern struct {")
    lines.append("        length: u32,")
    lines.append("        inlined: [12]u8,")
    lines.append("    },")
    lines.append("};")
    lines.append("")
    lines.append("pub const ExtApiV1 = extern struct {")
    for ret, name, args in members:
        if args == "()":
            sig = ""
        else:
            ptypes = [param_type(p) for p in args.split(",") if p.strip()]
            sig = ", ".join(f"a{i}: {t}" for i, t in enumerate(ptypes))
        lines.append(f"    {name}: *const fn ({sig}) callconv(.c) {c_type(ret)},")
    lines.append("};")
    lines.append("")

    os.makedirs(os.path.dirname(OUT) or ".", exist_ok=True)
    open(OUT, "w", encoding="utf-8").write("\n".join(lines))
    print(f"{len(members)} members -> {OUT}")


if __name__ == "__main__":
    main()
