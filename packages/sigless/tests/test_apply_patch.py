#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Offline host tests for the sigless patch table and applier.

Synthetic binaries and fixture tables only: no OEM bytes, no root, no car.
Covers stock -> patched verification, already-patched idempotency, dry-run
read-only behavior, unknown hash stop, partial/wrong expect bytes stop,
multi-entry hash dispatch, mode preservation, malformed fail-closed gates,
and generator parity with the committed patch_table.json.
"""
from __future__ import annotations

import copy
import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[1]
APPLY = ROOT / "scripts" / "apply_patch.py"
GEN = ROOT / "scripts" / "build_patch_table.py"
TABLE = ROOT / "patch_table.json"
TSV = ROOT / "patch_table.tsv"

SIZE = 256
OFF_ONE = 32
OFF_TWO = 128
STOCK_ONE = bytes.fromhex("1122334455667788")
PATCH_ONE = bytes.fromhex("aabbcc")
STOCK_TWO = bytes.fromhex("0a0b0c0d0e0f1011")
PATCH_TWO = bytes.fromhex("deadbeef01")


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def default_patches():
    return [
        {"name": "SITE_ONE", "offset": OFF_ONE,
         "expect_hex": STOCK_ONE.hex(), "patch_hex": PATCH_ONE.hex()},
        {"name": "SITE_TWO", "offset": OFF_TWO,
         "expect_hex": STOCK_TWO.hex(), "patch_hex": PATCH_TWO.hex()},
    ]


def make_stock(seed: int = 11) -> bytes:
    data = bytearray(((i * 37 + seed) & 0xFF) for i in range(SIZE))
    data[OFF_ONE:OFF_ONE + len(STOCK_ONE)] = STOCK_ONE
    data[OFF_TWO:OFF_TWO + len(STOCK_TWO)] = STOCK_TWO
    return bytes(data)


def make_patched(stock: bytes) -> bytes:
    data = bytearray(stock)
    data[OFF_ONE:OFF_ONE + len(PATCH_ONE)] = PATCH_ONE
    data[OFF_TWO:OFF_TWO + len(PATCH_TWO)] = PATCH_TWO
    return bytes(data)


def make_entry(stock: bytes, patched: bytes, patches=None, **overrides):
    entry = {
        "stock_sha256": sha256(stock),
        "patched_sha256": sha256(patched),
        "size": len(stock),
        "firmware": ["NE_E.SYNTH.S5W_L.001.001.000001"],
        "validation": "synthetic host fixture; not car-validated",
        "patches": default_patches() if patches is None else patches,
    }
    entry.update(overrides)
    return entry


def make_table(entries, kind="synthetic", path="/app/bin/Synthetic",
               label="Synthetic"):
    return {
        "schema": 2,
        "generated_by": "packages/sigless/tests/test_apply_patch.py",
        "kinds": {
            kind: {
                "label": label,
                "path": path,
                "entries": entries,
            }
        },
    }


def parse_kv(text: str) -> dict:
    fields = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key] = value
    return fields


def run_tool(script: Path, *args, cwd=None):
    return subprocess.run(
        [sys.executable, str(script), *[str(a) for a in args]],
        capture_output=True, text=True, cwd=cwd)


class SiglessApplyTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.stock = make_stock()
        self.patched = make_patched(self.stock)
        self.entry = make_entry(self.stock, self.patched)

    def write_table(self, table, name="table.json") -> Path:
        path = self.tmp / name
        path.write_text(json.dumps(table, indent=2) + "\n", encoding="utf-8")
        return path

    def place_binary(self, data=None, rel="app/bin/Synthetic") -> Path:
        target = self.tmp / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(self.stock if data is None else data)
        return target

    def test_stock_to_patched_and_already_patched(self):
        table = self.write_table(make_table([self.entry]))
        target = self.place_binary()
        os.chmod(target, 0o751)
        before = target.stat()

        res = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                       "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["mode"], "apply")
        self.assertEqual(fields["kind"], "synthetic")
        self.assertEqual(fields["path"], str(target))
        self.assertEqual(fields["sha256"], self.entry["stock_sha256"])
        self.assertEqual(fields["patched_sha256"],
                         self.entry["patched_sha256"])
        self.assertEqual(target.read_bytes(), self.patched)
        self.assertEqual(sha256(target.read_bytes()),
                         self.entry["patched_sha256"])
        self.assertEqual(fields["patched_sites"], "2")
        self.assertEqual(fields["already_patched_sites"], "0")

        after = target.stat()
        self.assertEqual(stat.S_IMODE(after.st_mode), 0o751)
        self.assertEqual(after.st_uid, before.st_uid)
        self.assertEqual(after.st_gid, before.st_gid)
        self.assertNotEqual(after.st_ino, before.st_ino)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

        # Re-run: whole-file patched hash matches, no rewrite.
        res2 = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                        "--binary", target, "--apply")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "already-patched")
        self.assertEqual(target.read_bytes(), self.patched)
        again = target.stat()
        self.assertEqual(again.st_ino, after.st_ino)
        self.assertEqual(stat.S_IMODE(again.st_mode), 0o751)

    def test_dry_run_and_default_write_nothing(self):
        table = self.write_table(make_table([self.entry]))
        target = self.place_binary()
        os.chmod(target, 0o640)
        before = target.stat()
        original = target.read_bytes()

        for extra in ((), ("--dry-run",)):
            res = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                           "--binary", target, *extra)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            fields = parse_kv(res.stdout)
            self.assertEqual(fields["status"], "would-patch")
            self.assertEqual(fields["mode"], "dry-run")
            after = target.stat()
            self.assertEqual(target.read_bytes(), original)
            self.assertEqual(after.st_ino, before.st_ino)
            self.assertEqual(after.st_mtime_ns, before.st_mtime_ns)
            self.assertEqual(stat.S_IMODE(after.st_mode), 0o640)
            self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                             ["Synthetic"])

        bad = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                       "--binary", target, "--apply", "--dry-run")
        self.assertEqual(bad.returncode, 2)
        self.assertEqual(target.read_bytes(), original)

    def test_unknown_hash_stops_with_actionable_fields(self):
        table = self.write_table(make_table([self.entry]))
        mutated = bytearray(self.stock)
        mutated[5] ^= 0xFF
        mutated = bytes(mutated)
        target = self.place_binary(mutated)

        res = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                       "--binary", target, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-binary")
        self.assertEqual(fields["kind"], "synthetic")
        self.assertEqual(fields["path"], str(target))
        self.assertEqual(fields["sha256"], sha256(mutated))
        self.assertEqual(fields["size"], str(len(mutated)))
        self.assertIn("docs/10", fields["hint"])
        self.assertIn("Ghidra", fields["hint"])
        self.assertIn("REA", fields["hint"])
        self.assertEqual(target.read_bytes(), mutated)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_wrong_expect_bytes_stop(self):
        # Break the second patch's expected stock window while keeping the
        # stock/patched hashes in the table (the expect gate must reject it).
        target = self.place_binary()
        patches = default_patches()
        patches[1]["expect_hex"] = "ffffffffffffffff"
        entry = make_entry(self.stock, self.patched, patches=patches)
        table_path = self.write_table(make_table([entry]), "bad_expect.json")
        original = target.read_bytes()

        res = run_tool(APPLY, "--table", table_path, "--kind", "synthetic",
                       "--binary", target, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unexpected-bytes")
        self.assertIn("SITE_TWO", fields["detail"])
        self.assertEqual(target.read_bytes(), original)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_partial_patch_site_idempotency(self):
        partial = bytearray(self.stock)
        partial[OFF_ONE:OFF_ONE + len(PATCH_ONE)] = PATCH_ONE
        partial = bytes(partial)
        entry = make_entry(partial, self.patched)
        table = self.write_table(make_table([entry]), "partial.json")
        target = self.place_binary(partial)

        res = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                       "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["already_patched_sites"], "1")
        self.assertEqual(fields["patched_sites"], "1")
        self.assertEqual(target.read_bytes(), self.patched)

        # A corrupted suffix after an already-patched site is unexpected bytes.
        bad_partial = bytearray(partial)
        bad_partial[OFF_ONE + len(PATCH_ONE)] ^= 0xFF
        bad_partial = bytes(bad_partial)
        bad_entry = make_entry(bad_partial, self.patched)
        bad_table = self.write_table(make_table([bad_entry]), "badpartial.json")
        bad_target = self.place_binary(bad_partial, "app/bin/BadSynthetic")

        res2 = run_tool(APPLY, "--table", bad_table, "--kind", "synthetic",
                        "--binary", bad_target, "--apply")
        self.assertEqual(res2.returncode, 1)
        self.assertEqual(parse_kv(res2.stdout)["error"], "unexpected-bytes")
        self.assertEqual(bad_target.read_bytes(), bad_partial)

    def test_multiple_entries_dispatch_by_hash(self):
        stock_b = bytearray(self.stock)
        stock_b[200] = 0x7F
        stock_b = bytes(stock_b)
        patched_b = make_patched(stock_b)
        entry_b = make_entry(stock_b, patched_b)
        table = self.write_table(make_table([self.entry, entry_b]))

        target_a = self.place_binary(self.stock, "app/bin/A")
        target_b = self.place_binary(stock_b, "app/bin/B")

        res_a = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                         "--binary", target_a, "--apply")
        self.assertEqual(res_a.returncode, 0, res_a.stdout + res_a.stderr)
        self.assertEqual(parse_kv(res_a.stdout)["status"], "patched")
        self.assertEqual(target_a.read_bytes(), self.patched)

        res_b = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                         "--binary", target_b, "--apply", "--json")
        self.assertEqual(res_b.returncode, 0, res_b.stdout + res_b.stderr)
        payload = json.loads(res_b.stdout)
        self.assertEqual(payload["status"], "patched")
        self.assertEqual(payload["sha256"], entry_b["stock_sha256"])
        self.assertEqual(payload["patched_sha256"],
                         entry_b["patched_sha256"])
        self.assertEqual(payload["firmware"],
                         ["NE_E.SYNTH.S5W_L.001.001.000001"])
        self.assertEqual(target_b.read_bytes(), patched_b)
        self.assertNotEqual(patched_b, self.patched)

    def test_fs_root_resolves_kind_path(self):
        table = self.write_table(make_table([self.entry]))
        target = self.place_binary()
        res = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                       "--fs-root", self.tmp, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["path"], str(target))
        self.assertEqual(target.read_bytes(), self.patched)

    def test_unknown_kind_and_missing_binary_fail_closed(self):
        table = self.write_table(make_table([self.entry]))
        target = self.place_binary()
        original = target.read_bytes()

        res = run_tool(APPLY, "--table", table, "--kind", "nope",
                       "--binary", target, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-kind")
        self.assertEqual(target.read_bytes(), original)

        missing = self.tmp / "does-not-exist"
        res2 = run_tool(APPLY, "--table", table, "--kind", "synthetic",
                        "--binary", missing, "--apply")
        self.assertEqual(res2.returncode, 1)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "FAIL")
        self.assertEqual(fields2["error"], "read-error")
        self.assertFalse(missing.exists())

    def test_malformed_tables_entries_and_offsets_fail_closed(self):
        base = make_table([self.entry])

        def variant(mutator):
            table = copy.deepcopy(base)
            mutator(table)
            return table

        bad_entry = copy.deepcopy(self.entry)
        bad_entry.pop("stock_sha256")
        short_entry = copy.deepcopy(self.entry)
        short_entry["stock_sha256"] = "abcd"
        size0_entry = copy.deepcopy(self.entry)
        size0_entry["size"] = 0
        strsize_entry = copy.deepcopy(self.entry)
        strsize_entry["size"] = "256"
        empty_patches = copy.deepcopy(self.entry)
        empty_patches["patches"] = []
        odd_expect = copy.deepcopy(self.entry)
        odd_expect["patches"][0]["expect_hex"] = "abc"
        nonhex_expect = copy.deepcopy(self.entry)
        nonhex_expect["patches"][0]["expect_hex"] = "zzzzzzzzzzzzzzzz"
        bad_patch_hex = copy.deepcopy(self.entry)
        bad_patch_hex["patches"][0]["patch_hex"] = "xyz"
        long_patch = copy.deepcopy(self.entry)
        long_patch["patches"][0]["patch_hex"] = "00" * 10
        neg_offset = copy.deepcopy(self.entry)
        neg_offset["patches"][0]["offset"] = -1
        bool_offset = copy.deepcopy(self.entry)
        bool_offset["patches"][0]["offset"] = True
        str_offset = copy.deepcopy(self.entry)
        str_offset["patches"][0]["offset"] = "32"
        past_end = copy.deepcopy(self.entry)
        past_end["patches"][0]["offset"] = 252

        cases = [
            ("invalid-json", "{not json", "malformed-table"),
            ("top-level-list", [], "malformed-table"),
            ("schema-1", variant(lambda t: t.update(schema=1)),
             "malformed-table"),
            ("schema-string", variant(lambda t: t.update(schema="2")),
             "malformed-table"),
            ("kinds-empty", {"schema": 2, "kinds": {}}, "malformed-table"),
            ("entries-not-list",
             variant(lambda t: t["kinds"]["synthetic"].update(entries={})),
             "malformed-table"),
            ("relative-path",
             variant(lambda t: t["kinds"]["synthetic"].update(
                 path="app/bin/Synthetic")), "malformed-table"),
            ("path-traversal",
             variant(lambda t: t["kinds"]["synthetic"].update(
                 path="/app/../bin/Synthetic")), "malformed-table"),
            ("missing-stock-sha", make_table([bad_entry]), "malformed-entry"),
            ("short-stock-sha", make_table([short_entry]), "malformed-entry"),
            ("zero-size", make_table([size0_entry]), "malformed-entry"),
            ("string-size", make_table([strsize_entry]), "malformed-entry"),
            ("empty-patches", make_table([empty_patches]), "malformed-entry"),
            ("odd-expect", make_table([odd_expect]), "malformed-entry"),
            ("nonhex-expect", make_table([nonhex_expect]), "malformed-entry"),
            ("bad-patch-hex", make_table([bad_patch_hex]), "malformed-entry"),
            ("long-patch", make_table([long_patch]), "malformed-offset"),
            ("negative-offset", make_table([neg_offset]), "malformed-offset"),
            ("bool-offset", make_table([bool_offset]), "malformed-offset"),
            ("string-offset", make_table([str_offset]), "malformed-offset"),
            ("past-end-offset", make_table([past_end]), "malformed-offset"),
            ("duplicate-stock",
             make_table([self.entry, copy.deepcopy(self.entry)]),
             "malformed-entry"),
        ]

        target = self.place_binary()
        original = target.read_bytes()
        for name, payload, want_error in cases:
            with self.subTest(case=name):
                path = self.tmp / ("bad_%s.json" % name)
                if isinstance(payload, str):
                    path.write_text(payload, encoding="utf-8")
                else:
                    path.write_text(json.dumps(payload, indent=2),
                                    encoding="utf-8")
                res = run_tool(APPLY, "--table", path, "--kind", "synthetic",
                               "--binary", target, "--apply")
                self.assertEqual(res.returncode, 1, name)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields.get("status"), "FAIL", name)
                self.assertEqual(fields.get("error"), want_error, name)
                self.assertEqual(target.read_bytes(), original, name)
                self.assertEqual(
                    sorted(p.name for p in target.parent.iterdir()),
                    ["Synthetic"], name)


class PatchTableParityTests(unittest.TestCase):
    def test_generator_parity_with_committed_table(self):
        self.assertTrue(TABLE.is_file(), "missing committed patch_table.json")
        self.assertTrue(TSV.is_file(), "missing committed patch_table.tsv")
        committed = TABLE.read_bytes()
        committed_tsv = TSV.read_bytes()
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            out1 = tmp / "one.json"
            out2 = tmp / "two.json"
            res1 = run_tool(GEN, "--out", out1, cwd=td)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            res2 = run_tool(GEN, "--out", out2, cwd=td)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertEqual(out1.read_bytes(), committed)
            self.assertEqual(out2.read_bytes(), committed)
            self.assertEqual(out1.with_suffix(".tsv").read_bytes(),
                             committed_tsv)
            self.assertEqual(out2.with_suffix(".tsv").read_bytes(),
                             committed_tsv)
            out3 = tmp / "explicit.json"
            tsv3 = tmp / "custom.tsv"
            res3 = run_tool(GEN, "--out", out3, "--tsv", tsv3, cwd=td)
            self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
            self.assertEqual(out3.read_bytes(), committed)
            self.assertEqual(tsv3.read_bytes(), committed_tsv)

        table = json.loads(committed)
        self.assertEqual(table["schema"], 2)
        self.assertEqual(table["generated_by"],
                         "packages/sigless/scripts/build_patch_table.py")
        self.assertEqual(list(table["kinds"]),
                         ["launcher", "appupgrade", "scomo", "dmclient"])
        total_patches = 0
        for kind, info in table["kinds"].items():
            self.assertEqual(len(info["entries"]), 1, kind)
            entry = info["entries"][0]
            self.assertEqual(len(entry["stock_sha256"]), 64, kind)
            self.assertEqual(len(entry["patched_sha256"]), 64, kind)
            self.assertEqual(entry["firmware"],
                             ["NE_E.EUR.S5W_L.001.001.260128"], kind)
            self.assertIn("offline-only", entry["validation"], kind)
            total_patches += len(entry["patches"])
            for patch in entry["patches"]:
                self.assertIsInstance(patch["offset"], int, kind)
                bytes.fromhex(patch["expect_hex"])
                bytes.fromhex(patch["patch_hex"])
        self.assertEqual(total_patches, 11)

        tsv_text = committed_tsv.decode("utf-8")
        self.assertTrue(tsv_text.endswith("\n"))
        self.assertNotIn("\r", tsv_text)
        kind_rows = []
        entry_rows = []
        patch_rows = []
        for line in tsv_text.splitlines():
            fields = line.split("\t")
            if fields[0] == "KIND":
                self.assertEqual(len(fields), 4)
                kind_rows.append(fields)
            elif fields[0] == "ENTRY":
                self.assertEqual(len(fields), 7)
                entry_rows.append(fields)
            elif fields[0] == "PATCH":
                self.assertEqual(len(fields), 8)
                patch_rows.append(fields)
            else:
                self.fail("unexpected TSV record %r" % fields[0])
        self.assertEqual([r[1] for r in kind_rows],
                         ["launcher", "appupgrade", "scomo", "dmclient"])
        self.assertEqual(len(entry_rows), 4)
        self.assertEqual(len(patch_rows), 11)
        for row in patch_rows:
            patch_hex = row[6]
            expected_octal = "".join(
                "\\%03o" % b for b in bytes.fromhex(patch_hex))
            self.assertEqual(row[7], expected_octal)
        self.assertIn(
            "PATCH\tlauncher\t"
            "c8d6d56bc254ad0731e81f40bd83aa9b3be6b49bcbd8efb291157a06c4a84268\t"
            "FUN_00115b50\t88912\t4157be1000000041\tb801000000c3\t"
            "\\270\\001\\000\\000\\000\\303",
            tsv_text)


if __name__ == "__main__":
    unittest.main()
