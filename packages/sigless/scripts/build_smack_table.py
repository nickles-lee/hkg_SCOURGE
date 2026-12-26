#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate the shell-friendly DeSMACK table (TSV) from schema-1 gates JSON.

TARGET: Ioniq 5 Gen5W_L (Linux), EU,
        firmware NE_E.EUR.S5W_L.001.001.260128 (gates supplied at build time).

Reads the `smack_permissive` facet of a schema-1 `update_gates.json` (as
emitted by tools/gen_update_gates.py) and writes a deterministic literal-tab
TSV consumed by scripts/apply_smack.sh on the vendor head-unit rootfs (which
has no python3):

  SCRIPT\t<path>
  FLAG\t<path>
  PROVISIONED\t1|0
  STOCK_SHA256\t<64hex or empty>
  FLAG_OCTAL\t<octal escapes of flag_text bytes>
  REPL\t<label>\t<old_octal>\t<new_octal>

Every text payload is UTF-8 encoded and emitted as three-digit octal escapes
(\\ooo per byte) so shell `printf "$oct"` reproduces exact multi-line, tab and
UTF-8 content. Malformed gates fail closed without writing the output.

Usage:
  packages/sigless/scripts/build_smack_table.py --gates FILE --out FILE
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
import tempfile

HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")


def _fail(message: str):
    raise SystemExit("build_smack_table: " + message)


def _encode_text_octal(text, what: str) -> str:
    if not isinstance(text, str) or not text:
        _fail("%s must be a non-empty string" % what)
    try:
        data = text.encode("utf-8")
    except UnicodeEncodeError as exc:
        _fail("%s is not encodable as UTF-8: %s" % (what, exc))
    return "".join("\\%03o" % byte for byte in data)


def _validate_path(value, what: str) -> str:
    if not isinstance(value, str) or not value or not value.startswith("/"):
        _fail("%s must be an absolute path string" % what)
    if len(value) < 2:
        _fail("%s must name a file" % what)
    if any(ch in value for ch in "\t\r\n\x00"):
        _fail("%s contains a control/tab/newline character" % what)
    if ".." in value.split("/"):
        _fail("%s must not contain '..' segments" % what)
    return value


def _validate_label(value, what: str) -> str:
    if not isinstance(value, str) or not value:
        _fail("%s must be a non-empty string" % what)
    if any(ch in value for ch in "\t\r\n\x00"):
        _fail("%s contains a control/tab/newline character" % what)
    return value


def build_tsv(gates_path: Path) -> tuple[str, bool, int]:
    try:
        raw = gates_path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        _fail("cannot read gates file %s: %s" % (gates_path, exc))
    try:
        gates = json.loads(raw)
    except ValueError as exc:
        _fail("invalid gates JSON: %s" % exc)
    if not isinstance(gates, dict):
        _fail("gates top level must be an object")
    schema = gates.get("schema")
    if type(schema) is not int or schema != 1:
        _fail("unsupported gates schema %r (want 1)" % (schema,))
    sp = gates.get("smack_permissive")
    if not isinstance(sp, dict):
        _fail("gates smack_permissive must be an object")

    script = _validate_path(sp.get("script"), "smack_permissive.script")
    flag = _validate_path(sp.get("flag"), "smack_permissive.flag")
    flag_text = sp.get("flag_text")
    if not isinstance(flag_text, str) or not flag_text:
        _fail("smack_permissive.flag_text must be a non-empty string")
    flag_octal = _encode_text_octal(flag_text, "smack_permissive.flag_text")

    provisioned = sp.get("provisioned")
    if type(provisioned) is not bool:
        _fail("smack_permissive.provisioned must be a boolean")
    stock_raw = sp.get("stock_sha256")
    if stock_raw is None or stock_raw == "":
        stock = ""
    elif isinstance(stock_raw, str) and HEX64_RE.fullmatch(stock_raw):
        stock = stock_raw.lower()
    else:
        _fail("smack_permissive.stock_sha256 must be 64 hex chars or null/empty")
    if provisioned and not stock:
        _fail("provisioned smack_permissive requires a 64-hex stock_sha256")

    replacements = sp.get("replacements")
    if not isinstance(replacements, list) or not replacements:
        _fail("smack_permissive.replacements must be a non-empty list")
    rows = []
    seen_labels = set()
    for index, item in enumerate(replacements):
        where = "smack_permissive.replacements[%d]" % index
        if not isinstance(item, dict):
            _fail("%s must be an object" % where)
        label = _validate_label(item.get("label"), where + ".label")
        if label in seen_labels:
            _fail("duplicate replacement label %r" % label)
        seen_labels.add(label)
        old = item.get("old")
        new = item.get("new")
        if not isinstance(old, str) or not old:
            _fail("%s.old must be a non-empty string" % where)
        if not isinstance(new, str) or not new:
            _fail("%s.new must be a non-empty string" % where)
        if old == new:
            _fail("%s.old and .new must differ" % where)
        old_octal = _encode_text_octal(old, where + ".old")
        new_octal = _encode_text_octal(new, where + ".new")
        rows.append((label, old_octal, new_octal))

    lines = [
        "\t".join(("SCRIPT", script)),
        "\t".join(("FLAG", flag)),
        "\t".join(("PROVISIONED", "1" if provisioned else "0")),
        "\t".join(("STOCK_SHA256", stock)),
        "\t".join(("FLAG_OCTAL", flag_octal)),
    ]
    for label, old_octal, new_octal in rows:
        lines.append("\t".join(("REPL", label, old_octal, new_octal)))
    return "\n".join(lines) + "\n", provisioned, len(rows)


def _write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=path.name + ".", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="Generate the DeSMACK TSV table from schema-1 gates JSON "
                    "(WIP/offline-only).")
    ap.add_argument("--gates", required=True, type=Path,
                    help="schema-1 update_gates.json")
    ap.add_argument("--out", required=True, type=Path,
                    help="output smack TSV path")
    args = ap.parse_args(argv)

    text, provisioned, repl_count = build_tsv(args.gates)
    _write_atomic(args.out, text)
    print("%s: smack table provisioned=%d replacements=%d" %
          (args.out, 1 if provisioned else 0, repl_count))
    return 0


if __name__ == "__main__":
    sys.exit(main())
