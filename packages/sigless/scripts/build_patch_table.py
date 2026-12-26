#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate packages/sigless/patch_table.json (schema 2, WIP/offline-only).

TARGET: Ioniq 5 Gen5W_L (Linux), EU,
        firmware NE_E.EUR.S5W_L.001.001.260128.

The offsets, expected stock windows, stub bytes and stock/patched sha256
hashes have one source of truth: payload/patch_validators.py KINDS.  The
shipping pins live in config/firmware_locks.env.  This generator joins them
and refuses to emit anything if the two disagree: a hash, size or byte
mismatch is a stop, never a silent pick (AGENTS.md rules 3, 4).

Output is deterministic and must byte-match the committed
packages/sigless/patch_table.json (the test suite checks parity).

Usage:
  packages/sigless/scripts/build_patch_table.py --out FILE [--tsv FILE]
  (--tsv defaults to the .tsv path alongside --out)
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
PATCH_VALIDATORS = ROOT / "payload" / "patch_validators.py"
LOCKS = ROOT / "config" / "firmware_locks.env"
DEFAULT_OUT = ROOT / "packages" / "sigless" / "patch_table.json"

KIND_ORDER = ("launcher", "appupgrade", "scomo", "dmclient")
KIND_PATHS = {
    "launcher": "/app/bin/AppLauncher",
    "appupgrade": "/app/bin/AppUpgrade",
    "scomo": "/app/bin/AppScomoDM",
    "dmclient": "/app/bin/AppDMClient",
}
LOCK_PREFIX = {
    "launcher": "APPLAUNCHER",
    "appupgrade": "APPUPGRADE",
    "scomo": "APPSCOMODM",
    "dmclient": "APPDMCLIENT",
}
VALIDATION_NOTE = "car-validated build-5 chain (docs/17); applier offline-only"
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def _fail(message: str):
    raise SystemExit("build_patch_table: " + message)


def load_patch_validators(path: Path = PATCH_VALIDATORS):
    if not path.is_file():
        _fail("missing %s" % path)
    spec = importlib.util.spec_from_file_location(
        "scourge_patch_validators", path)
    if spec is None or spec.loader is None:
        _fail("cannot load %s" % path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_locks(path: Path = LOCKS):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        _fail("cannot read %s: %s" % (path, exc))
    values = {}
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values[key] = value
    return values


def _is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def build_table():
    pv = load_patch_validators()
    locks = read_locks()

    firmware = locks.get("SCOURGE_FIRMWARE_ID", "")
    if not firmware:
        _fail("SCOURGE_FIRMWARE_ID missing from config/firmware_locks.env")

    kinds_source = getattr(pv, "KINDS", None)
    if not isinstance(kinds_source, dict):
        _fail("payload/patch_validators.py KINDS is not a dict")
    if set(kinds_source) != set(KIND_ORDER):
        _fail("KINDS keys %r do not match expected kinds %r" %
              (sorted(kinds_source), list(KIND_ORDER)))

    kinds = {}
    for kind in KIND_ORDER:
        record = kinds_source[kind]
        if not isinstance(record, (tuple, list)) or len(record) != 6:
            _fail("%s: malformed KINDS record" % kind)
        size, patches, stub, label, stock_sha, patched_sha = record
        prefix = LOCK_PREFIX[kind]

        if not _is_int(size) or size <= 0:
            _fail("%s: invalid size %r" % (kind, size))
        if not isinstance(stub, (bytes, bytearray)) or not stub:
            _fail("%s: invalid stub bytes" % kind)
        stub = bytes(stub)
        if not isinstance(label, str) or not label:
            _fail("%s: invalid label %r" % (kind, label))
        for field, digest in (("stock_sha256", stock_sha),
                              ("patched_sha256", patched_sha)):
            if not isinstance(digest, str) or not HEX64_RE.fullmatch(digest):
                _fail("%s: invalid %s %r" % (kind, field, digest))

        expected_locks = {
            prefix + "_SIZE": str(size),
            prefix + "_STOCK_SHA256": stock_sha,
            prefix + "_PATCHED_SHA256": patched_sha,
        }
        for key, expected in expected_locks.items():
            if key not in locks:
                _fail("%s missing from config/firmware_locks.env" % key)
            if locks[key] != expected:
                _fail("%s: config/firmware_locks.env (%r) and "
                      "payload/patch_validators.py (%r) disagree" %
                      (key, locks[key], expected))

        if not isinstance(patches, (tuple, list)) or not patches:
            _fail("%s: patches must be a non-empty sequence" % kind)

        patch_rows = []
        for item in patches:
            if not isinstance(item, (tuple, list)) or len(item) != 3:
                _fail("%s: malformed patch record %r" % (kind, item))
            name, offset, expect = item
            if not isinstance(name, str) or not name:
                _fail("%s: invalid patch name %r" % (kind, name))
            if not _is_int(offset) or offset < 0:
                _fail("%s/%s: invalid offset %r" % (kind, name, offset))
            if not isinstance(expect, (bytes, bytearray)) or not expect:
                _fail("%s/%s: invalid expect bytes" % (kind, name))
            expect = bytes(expect)
            if len(stub) > len(expect):
                _fail("%s/%s: stub (%d B) longer than expect window (%d B)" %
                      (kind, name, len(stub), len(expect)))
            if offset + len(expect) > size:
                _fail("%s/%s: expect window at %d+%d exceeds size %d" %
                      (kind, name, offset, len(expect), size))
            if offset + len(stub) > size:
                _fail("%s/%s: patch at %d+%d exceeds size %d" %
                      (kind, name, offset, len(stub), size))
            patch_rows.append({
                "name": name,
                "offset": offset,
                "expect_hex": expect.hex(),
                "patch_hex": stub.hex(),
            })

        kinds[kind] = {
            "label": label,
            "path": KIND_PATHS[kind],
            "entries": [
                {
                    "stock_sha256": stock_sha,
                    "patched_sha256": patched_sha,
                    "size": size,
                    "firmware": [firmware],
                    "validation": VALIDATION_NOTE,
                    "patches": patch_rows,
                }
            ],
        }

    return {
        "schema": 2,
        "generated_by": "packages/sigless/scripts/build_patch_table.py",
        "kinds": kinds,
    }


def _patch_count(table) -> int:
    return sum(
        len(entry["patches"])
        for kind in table["kinds"].values()
        for entry in kind["entries"]
    )


def render_table(table) -> str:
    return json.dumps(table, indent=2) + "\n"


def _tsv_field(value, what: str) -> str:
    if not isinstance(value, str) or any(ch in value for ch in "\t\r\n"):
        raise SystemExit("build_patch_table: invalid TSV %s field %r" %
                         (what, value))
    return value


def patch_octal(hex_bytes: str) -> str:
    """Patch bytes as shell printf octal escapes: "\\270\\001..."."""
    data = bytes.fromhex(hex_bytes)
    return "".join("\\%03o" % byte for byte in data)


def render_tsv(table) -> str:
    lines = []
    for kind, info in table["kinds"].items():
        kind_s = _tsv_field(kind, "kind")
        label = _tsv_field(info["label"], "label")
        path = _tsv_field(info["path"], "path")
        lines.append("\t".join(("KIND", kind_s, label, path)))
        for entry in info["entries"]:
            stock = _tsv_field(entry["stock_sha256"], "stock_sha256")
            patched = _tsv_field(entry["patched_sha256"], "patched_sha256")
            size = str(entry["size"])
            firmware = ",".join(
                _tsv_field(fw, "firmware") for fw in entry.get("firmware", []))
            validation = _tsv_field(entry.get("validation", ""), "validation")
            lines.append("\t".join((
                "ENTRY", kind_s, stock, patched, size, firmware, validation)))
            for patch in entry["patches"]:
                name = _tsv_field(patch["name"], "patch name")
                offset = str(patch["offset"])
                expect_hex = _tsv_field(patch["expect_hex"], "expect_hex")
                patch_hex = _tsv_field(patch["patch_hex"], "patch_hex")
                octal = patch_octal(patch_hex)
                lines.append("\t".join((
                    "PATCH", kind_s, stock, name, offset,
                    expect_hex, patch_hex, octal)))
    return "\n".join(lines) + ("\n" if lines else "")


def _write_outputs(outputs):
    staged = []
    try:
        for path, text in outputs:
            path.parent.mkdir(parents=True, exist_ok=True)
            fd, tmp = tempfile.mkstemp(prefix=path.name + ".",
                                       dir=str(path.parent))
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(text)
                handle.flush()
                os.fsync(handle.fileno())
            staged.append((tmp, path))
        for tmp, path in staged:
            os.replace(tmp, path)
    except BaseException:
        for tmp, _path in staged:
            try:
                os.unlink(tmp)
            except OSError:
                pass
        raise


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="Generate the schema-2 sigless patch table (WIP/offline-only).")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT,
                    help="output JSON path (default: committed patch_table.json)")
    ap.add_argument("--tsv", type=Path, default=None,
                    help="output TSV path (default: .tsv alongside --out)")
    args = ap.parse_args(argv)
    if args.tsv is None:
        args.tsv = args.out.with_suffix(".tsv")

    table = build_table()
    json_text = render_table(table)
    tsv_text = render_tsv(table)
    _write_outputs([(args.out, json_text), (args.tsv, tsv_text)])
    print("%s: schema 2, %d kinds, %d patches" %
          (args.out, len(table["kinds"]), _patch_count(table)))
    print("%s: schema 2 TSV" % args.tsv)
    return 0


if __name__ == "__main__":
    sys.exit(main())
