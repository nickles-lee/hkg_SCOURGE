#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""TEST-ONLY fixture generator for packages/install host/VM tests (issue #20).

Generates deterministic SYNTHETIC binaries (no OEM bytes) plus matching
tables: the schema-2 sigless patch table (patch_table.json + patch_table.tsv)
and the schema-1 manager gate table (update_gates.json, same derivation as
tools/gen_update_gates.py).  Used by tests/test_bootstrap.sh and
scripts/build_vm_payload.sh; the on-unit bootstrap never needs python3
(the vendor rootfs has none — Tier B runs through apply_patch.sh + TSV).

Usage: gen_fixtures.py --out DIR
Writes DIR/bin/{launcher,appupgrade,scomo,dmclient,unknown}.bin,
DIR/patch_table.tsv, DIR/patch_table.json and DIR/update_gates.json.
The committed copies under tests/fixtures/sigless/ must match a fresh run
(parity check in test_bootstrap.sh).
"""
import argparse
import hashlib
import json
import os

SIZE = 256
TAB = chr(9)
NL = chr(10)

KINDS = {
    "launcher": {
        "label": "AppLauncher",
        "path": "/app/bin/AppLauncher",
        "file": "launcher.bin",
        "seed": 7,
        "stub_hex": "b801000000c3",
        "patches": [
            {"name": "FIX_LAUNCHER_A", "offset": 32,
             "expect_hex": "deadbeefcafe", "patch_hex": "b801000000c3"},
            {"name": "FIX_LAUNCHER_B", "offset": 64,
             "expect_hex": "0badf00dbaad", "patch_hex": "b801000000c3"},
        ],
    },
    "appupgrade": {
        "label": "AppUpgrade",
        "path": "/app/bin/AppUpgrade",
        "file": "appupgrade.bin",
        "seed": 17,
        "stub_hex": "31c0c3",
        "patches": [
            {"name": "FIX_APPUPGRADE_A", "offset": 32,
             "expect_hex": "deadbeefcafe", "patch_hex": "31c0c3"},
        ],
    },
    "scomo": {
        "label": "AppScomoDM",
        "path": "/app/bin/AppScomoDM",
        "file": "scomo.bin",
        "seed": 27,
        "stub_hex": "31c0c3",
        "patches": [
            {"name": "FIX_SCOMO_A", "offset": 48,
             "expect_hex": "deadbeefcafe", "patch_hex": "31c0c3"},
        ],
    },
    "dmclient": {
        "label": "AppDMClient",
        "path": "/app/bin/AppDMClient",
        "file": "dmclient.bin",
        "seed": 37,
        "stub_hex": "31c0c3",
        "patches": [
            {"name": "FIX_DMCLIENT_A", "offset": 48,
             "expect_hex": "deadbeefcafe", "patch_hex": "31c0c3"},
        ],
    },
}

VALIDATION = ("synthetic fixture entry for host/VM tests only; "
              "not car-validated")

# Fixture SMACK facet: matches the smack_plain() fixture root in
# test_bootstrap.sh (stock smack_setup.sh content) and the fixture manager
# stub's apply-builtin sigfree behavior (flag file + anchor line).
# SMACK_STOCK_SCRIPT is the exact stock /etc/smack_setup.sh fixture content
# (79 bytes, trailing newline); its sha256 is the gates stock_sha256 below
# and the fixture manager stub compares target scripts against it.
SMACK_STOCK_SCRIPT = NL.join([
    "#!/bin/sh",
    "# synthetic smack_setup.sh fixture (no OEM bytes)",
    "onlycap=Privileged",
    "",
])
SMACK_FLAG_TEXT = "scourge-fixture-flag" + NL
SMACK_ANCHOR = "if [ -f /etc/smack_permissive ]; then :; fi" + NL
SMACK_ONLYCAP_LINE = "onlycap=Privileged" + NL


def stock_bytes(seed):
    return bytearray(((i * seed + 13) % 256) for i in range(SIZE))


def octal_escape(hex_str):
    """printf %b-ready octal escapes for the TSV patch_octal column."""
    return "".join(chr(92) + "%03o" % b for b in bytes.fromhex(hex_str))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", required=True, help="output directory")
    args = ap.parse_args()
    out = args.out
    bin_dir = os.path.join(out, "bin")
    os.makedirs(bin_dir, exist_ok=True)

    kinds_json = {}
    gates_binaries = []
    tsv_lines = []
    for kind, spec in KINDS.items():
        stock = stock_bytes(spec["seed"])
        for p in spec["patches"]:
            expect = bytes.fromhex(p["expect_hex"])
            stock[p["offset"]:p["offset"] + len(expect)] = expect
        patched = bytearray(stock)
        for p in spec["patches"]:
            patch = bytes.fromhex(p["patch_hex"])
            patched[p["offset"]:p["offset"] + len(patch)] = patch
        stock_sha = hashlib.sha256(bytes(stock)).hexdigest()
        patched_sha = hashlib.sha256(bytes(patched)).hexdigest()
        with open(os.path.join(bin_dir, spec["file"]), "wb") as handle:
            handle.write(bytes(stock))
        kinds_json[kind] = {
            "label": spec["label"],
            "path": spec["path"],
            "entries": [{
                "stock_sha256": stock_sha,
                "patched_sha256": patched_sha,
                "size": SIZE,
                "firmware": ["FIXTURE"],
                "validation": VALIDATION,
                "patches": [dict(p) for p in spec["patches"]],
            }],
        }
        gates_binaries.append({
            "kind": kind,
            "label": spec["label"],
            "path": spec["path"],
            "size": SIZE,
            "stock_sha256": stock_sha,
            "patched_sha256": patched_sha,
            "stub_hex": spec["stub_hex"],
            "patches": [
                {"name": p["name"], "offset": p["offset"],
                 "expect_hex": p["expect_hex"]}
                for p in spec["patches"]
            ],
        })
        tsv_lines.append(TAB.join(["KIND", kind, spec["label"], spec["path"]]))
        tsv_lines.append(TAB.join(["ENTRY", kind, stock_sha, patched_sha,
                                   str(SIZE), "FIXTURE", VALIDATION]))
        for p in spec["patches"]:
            tsv_lines.append(TAB.join([
                "PATCH", kind, stock_sha, p["name"], str(p["offset"]),
                p["expect_hex"], p["patch_hex"], octal_escape(p["patch_hex"]),
            ]))

    with open(os.path.join(bin_dir, "unknown.bin"), "wb") as handle:
        handle.write(bytes(stock_bytes(11)))

    table = {
        "schema": 2,
        "generated_by": ("packages/install/tests/fixtures/gen_fixtures.py "
                         "(TEST-ONLY synthetic fixtures)"),
        "kinds": kinds_json,
    }
    with open(os.path.join(out, "patch_table.json"), "w") as handle:
        json.dump(table, handle, indent=2)
        handle.write(NL)
    with open(os.path.join(out, "patch_table.tsv"), "w") as handle:
        handle.write(NL.join(tsv_lines) + NL)

    # Schema-1 manager gate table (same shape as tools/gen_update_gates.py
    # output; stub_hex/patched_sha256 agree with the sigless table above
    # because both derive from the same patch specs).
    gates = {
        "schema": 1,
        "firmware": "FIXTURE",
        "generated_by": ("packages/install/tests/fixtures/gen_fixtures.py "
                         "(TEST-ONLY synthetic fixtures)"),
        "binary_order": list(KINDS.keys()),
        "binaries": gates_binaries,
        "smack_permissive": {
            "script": "/etc/smack_setup.sh",
            "flag": "/etc/smack_permissive",
            "flag_text": SMACK_FLAG_TEXT,
            "stock_sha256": hashlib.sha256(
                SMACK_STOCK_SCRIPT.encode()).hexdigest(),
            "provisioned": True,
            "replacements": [
                {"label": "onlycap", "old": SMACK_ONLYCAP_LINE,
                 "new": SMACK_ANCHOR},
            ],
        },
        "limits": {
            "max_payload_file_bytes": 1024,
            "max_total_backup_bytes": 4096,
            "free_space_margin_bytes": 0,
        },
    }
    with open(os.path.join(out, "update_gates.json"), "w") as handle:
        json.dump(gates, handle, indent=2)
        handle.write(NL)
    print("gen_fixtures: wrote %s (bin/, patch_table.tsv, patch_table.json, "
          "update_gates.json)" % out)


if __name__ == "__main__":
    main()
