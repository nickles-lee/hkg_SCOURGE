#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Offline host tests for the DeSMACK smack table generator and POSIX-sh applier.

Synthetic fixtures only (no OEM bytes, no root, no car): generator
determinism/octal round-trip/malformed gates, stock -> applied exact
replacements + flag, already-permissive idempotency, dry-run no writes,
patched-script + missing-flag repair, unknown smack/flag/unprovisioned stops,
missing xattr tools fail closed, malformed table/octal fail closed,
mode/owner/xattr preservation, safe temp handling, and the synthetic
packages/install fixture gates smoke.
"""
from __future__ import annotations

import copy
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[1]
BUILD_SMACK = ROOT / "scripts" / "build_smack_table.py"
APPLY_SMACK = ROOT / "scripts" / "apply_smack.sh"
FIXTURE_GATES = (REPO / "packages" / "install" / "tests" / "fixtures" /
                 "sigless" / "update_gates.json")

FIXTURE_SCRIPT = (
    "#!/bin/sh\n"
    "# synthetic smack_setup.sh fixture (no OEM bytes)\n"
    "onlycap=Privileged\n"
)
FIXTURE_STOCK_SHA = (
    "c7e4b88899233c454b741d48bf2f9fb384d99fe7a4f3b1cf63bca309a1c47a28"
)
FIXTURE_PATCHED_SCRIPT = (
    "#!/bin/sh\n"
    "# synthetic smack_setup.sh fixture (no OEM bytes)\n"
    "if [ -f /etc/smack_permissive ]; then :; fi\n"
)
FIXTURE_FLAG_TEXT = "scourge-fixture-flag\n"

OLD_A = "onlycap=Privileged\n"
NEW_A = "if [ -f /etc/smack_permissive ]; then :; fi\n"
OLD_B = "\techo before\nline-two\n"
NEW_B = "\tprintf 'after'\nline-two-new\n"
STOCK = (
    "#!/bin/sh\n"
    "# synthetic smack fixture\n"
    + OLD_A +
    "echo keep\n"
    + OLD_B +
    "echo tail\n"
)
REPL_A = {"label": "onlycap", "old": OLD_A, "new": NEW_A}
REPL_B = {"label": "other", "old": OLD_B, "new": NEW_B}
DEFAULT_REPLS = [REPL_A, REPL_B]

FAKE_GETFATTR = """#!/bin/sh
attr=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n) attr=${2:-}; shift 2 ;;
        --only-values) shift ;;
        *) shift ;;
    esac
done
case "$attr" in
    security.SMACK64) printf 'val-smack64' ;;
    security.SMACK64EXEC) printf 'val-exec' ;;
    security.SMACK64MMAP) printf 'val-mmap' ;;
    security.SMACK64TRANSMUTE) printf 'val-transmute' ;;
    security.SMACK64IPIN) printf 'val-ipin' ;;
    security.SMACK64IPOUT) printf 'val-ipout' ;;
    *) exit 1 ;;
esac
"""

FAKE_SETFATTR = """#!/bin/sh
attr=""
val=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n) attr=${2:-}; shift 2 ;;
        -v) val=${2:-}; shift 2 ;;
        *) shift ;;
    esac
done
printf '%s=%s\\n' "$attr" "$val" >> "${FAKE_XATTR_LOG:?}"
"""

FAKE_SETFATTR_FAIL_MMAP = """#!/bin/sh
attr=""
val=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n) attr=${2:-}; shift 2 ;;
        -v) val=${2:-}; shift 2 ;;
        *) shift ;;
    esac
done
if [ "$attr" = "security.SMACK64MMAP" ]; then
    exit 1
fi
printf '%s=%s\\n' "$attr" "$val" >> "${FAKE_XATTR_LOG:?}"
"""

EXPECTED_XATTR_LOG = (
    "security.SMACK64=val-smack64",
    "security.SMACK64EXEC=val-exec",
    "security.SMACK64MMAP=val-mmap",
    "security.SMACK64TRANSMUTE=val-transmute",
    "security.SMACK64IPIN=val-ipin",
    "security.SMACK64IPOUT=val-ipout",
)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def decode_octal(text: str) -> bytes:
    if not re.fullmatch(r"(?:\\[0-7]{3})+", text):
        raise ValueError("not octal escapes: %r" % text)
    return bytes(int(text[i + 1:i + 4], 8)
                 for i in range(0, len(text), 4))


def make_gates(stock_bytes=None, replacements=None, flag_text="fixture-flag\n",
               script="/etc/smack_setup.sh", flag="/etc/smack_permissive",
               provisioned=True, stock_sha=None):
    if stock_bytes is None:
        stock_bytes = STOCK.encode("utf-8")
    if replacements is None:
        replacements = copy.deepcopy(DEFAULT_REPLS)
    if stock_sha is None:
        stock_sha = sha256(stock_bytes)
    return {
        "schema": 1,
        "firmware": "FIXTURE",
        "smack_permissive": {
            "script": script,
            "flag": flag,
            "flag_text": flag_text,
            "stock_sha256": stock_sha,
            "provisioned": provisioned,
            "replacements": replacements,
        },
    }


def expected_patched(stock_text: str, replacements) -> bytes:
    text = stock_text
    for repl in replacements:
        text = text.replace(repl["old"], repl["new"], 1)
    return text.encode("utf-8")


def parse_kv(text: str) -> dict:
    fields = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key] = value
    return fields


class SmackTableGeneratorTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.counter = 0

    def write_gates(self, gates, name=None):
        if name is None:
            self.counter += 1
            name = "gates_%d.json" % self.counter
        path = self.tmp / name
        if isinstance(gates, str):
            path.write_text(gates, encoding="utf-8")
        else:
            path.write_text(json.dumps(gates, indent=2) + "\n",
                            encoding="utf-8")
        return path

    def run_gen(self, gates_path, out_path):
        return subprocess.run(
            [sys.executable, str(BUILD_SMACK), "--gates", str(gates_path),
             "--out", str(out_path)],
            capture_output=True, text=True)

    def test_generator_deterministic_and_octal_roundtrip(self):
        flag_text = "fläg\ttab\nline2\n"
        repl = {
            "label": "unicode-tab",
            "old": "alpha\tβ\nsecond\n",
            "new": "Ω\tγ\nreplacement\n",
        }
        stock = ("#!/bin/sh\n# café\nalpha\tβ\nsecond\n").encode("utf-8")
        gates_path = self.write_gates(
            make_gates(stock_bytes=stock, replacements=[repl],
                       flag_text=flag_text))
        out1 = self.tmp / "out1.tsv"
        out2 = self.tmp / "out2.tsv"
        res1 = self.run_gen(gates_path, out1)
        self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
        res2 = self.run_gen(gates_path, out2)
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        self.assertEqual(out1.read_bytes(), out2.read_bytes())

        text = out1.read_text(encoding="utf-8")
        self.assertTrue(text.endswith("\n"))
        self.assertNotIn("\r", text)
        lines = text.splitlines()
        records = [line.split("\t") for line in lines]
        self.assertEqual([r[0] for r in records],
                         ["SCRIPT", "FLAG", "PROVISIONED", "STOCK_SHA256",
                          "FLAG_OCTAL", "REPL"])
        self.assertEqual(records[0], ["SCRIPT", "/etc/smack_setup.sh"])
        self.assertEqual(records[1], ["FLAG", "/etc/smack_permissive"])
        self.assertEqual(records[2], ["PROVISIONED", "1"])
        self.assertEqual(records[3], ["STOCK_SHA256", sha256(stock)])
        self.assertEqual(decode_octal(records[4][1]),
                         flag_text.encode("utf-8"))
        self.assertEqual(records[5][0], "REPL")
        self.assertEqual(records[5][1], "unicode-tab")
        self.assertEqual(decode_octal(records[5][2]),
                         repl["old"].encode("utf-8"))
        self.assertEqual(decode_octal(records[5][3]),
                         repl["new"].encode("utf-8"))
        # every emitted octal char is backslash/digit only
        for row in (records[4][1], records[5][2], records[5][3]):
            self.assertRegex(row, r"^(?:\\[0-7]{3})+$")

    def test_generator_unprovisioned_zero_and_empty_hash(self):
        gates = make_gates(provisioned=False)
        gates["smack_permissive"]["stock_sha256"] = None
        gates_path = self.write_gates(gates)
        out = self.tmp / "unprov.tsv"
        res = self.run_gen(gates_path, out)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        lines = out.read_text(encoding="utf-8").splitlines()
        self.assertIn("PROVISIONED\t0", lines)
        self.assertIn("STOCK_SHA256\t", lines)
        records = [line.split("\t") for line in lines]
        stock_row = [r for r in records if r[0] == "STOCK_SHA256"][0]
        self.assertEqual(stock_row, ["STOCK_SHA256", ""])

    def test_generator_malformed_gates_fail_closed(self):
        base = make_gates()

        def variant(mutator):
            gates = copy.deepcopy(base)
            mutator(gates)
            return gates

        def sp_variant(mutator):
            gates = copy.deepcopy(base)
            mutator(gates["smack_permissive"])
            return gates

        bad_cases = [
            ("invalid-json", "{not json"),
            ("top-level-list", []),
            ("schema-2", variant(lambda g: g.update(schema=2))),
            ("schema-string", variant(lambda g: g.update(schema="1"))),
            ("missing-smack", variant(lambda g: g.pop("smack_permissive"))),
            ("smack-list", variant(lambda g: g.update(smack_permissive=[]))),
            ("missing-script", sp_variant(lambda s: s.pop("script"))),
            ("relative-script", sp_variant(lambda s: s.update(
                script="etc/smack_setup.sh"))),
            ("script-traversal", sp_variant(lambda s: s.update(
                script="/etc/../smack_setup.sh"))),
            ("path-tab", sp_variant(lambda s: s.update(
                script="/etc/smack\tsetup.sh"))),
            ("missing-flag", sp_variant(lambda s: s.pop("flag"))),
            ("relative-flag", sp_variant(lambda s: s.update(
                flag="etc/smack_permissive"))),
            ("missing-flag-text", sp_variant(lambda s: s.pop("flag_text"))),
            ("empty-flag-text", sp_variant(lambda s: s.update(
                flag_text=""))),
            ("flag-text-int", sp_variant(lambda s: s.update(flag_text=1))),
            ("provisioned-string", sp_variant(lambda s: s.update(
                provisioned="true"))),
            ("provisioned-int", sp_variant(lambda s: s.update(
                provisioned=1))),
            ("missing-stock", sp_variant(lambda s: s.pop("stock_sha256"))),
            ("provisioned-empty-stock", sp_variant(lambda s: s.update(
                stock_sha256=None, provisioned=True))),
            ("bad-stock-short", sp_variant(lambda s: s.update(
                stock_sha256="abcd"))),
            ("bad-stock-nonhex", sp_variant(lambda s: s.update(
                stock_sha256="z" * 64))),
            ("missing-replacements", sp_variant(
                lambda s: s.pop("replacements"))),
            ("empty-replacements", sp_variant(lambda s: s.update(
                replacements=[]))),
            ("replacements-dict", sp_variant(lambda s: s.update(
                replacements={}))),
            ("replacement-not-dict", sp_variant(lambda s: s.update(
                replacements=["x"]))),
            ("replacement-missing-label", sp_variant(lambda s: s.update(
                replacements=[{"old": "a\n", "new": "b\n"}]))),
            ("replacement-empty-label", sp_variant(lambda s: s.update(
                replacements=[{"label": "", "old": "a\n", "new": "b\n"}]))),
            ("replacement-label-tab", sp_variant(lambda s: s.update(
                replacements=[{"label": "a\tb", "old": "a\n",
                               "new": "b\n"}]))),
            ("replacement-missing-old", sp_variant(lambda s: s.update(
                replacements=[{"label": "x", "new": "b\n"}]))),
            ("replacement-empty-old", sp_variant(lambda s: s.update(
                replacements=[{"label": "x", "old": "", "new": "b\n"}]))),
            ("replacement-empty-new", sp_variant(lambda s: s.update(
                replacements=[{"label": "x", "old": "a\n", "new": ""}]))),
            ("replacement-same", sp_variant(lambda s: s.update(
                replacements=[{"label": "x", "old": "a\n",
                               "new": "a\n"}]))),
            ("replacement-duplicate-label", sp_variant(lambda s: s.update(
                replacements=[{"label": "x", "old": "a\n", "new": "b\n"},
                              {"label": "x", "old": "c\n",
                               "new": "d\n"}]))),
        ]
        for name, gates in bad_cases:
            with self.subTest(case=name):
                gates_path = self.write_gates(gates, "bad_%s.json" % name)
                out = self.tmp / ("out_%s.tsv" % name)
                res = self.run_gen(gates_path, out)
                self.assertNotEqual(res.returncode, 0, name)
                self.assertFalse(out.exists(), name)


class SmackApplierTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.counter = 0

    def write_gates(self, gates, name="gates.json"):
        path = self.tmp / name
        path.write_text(json.dumps(gates, indent=2) + "\n",
                        encoding="utf-8")
        return path

    def build_table(self, gates, name="smack.tsv"):
        gates_path = self.write_gates(gates, name + ".gates.json")
        out = self.tmp / name
        res = subprocess.run(
            [sys.executable, str(BUILD_SMACK), "--gates", str(gates_path),
             "--out", str(out)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        return out

    def place_root(self, script_text=STOCK, mode=0o751):
        root = self.tmp / "root"
        script = root / "etc" / "smack_setup.sh"
        script.parent.mkdir(parents=True, exist_ok=True)
        script.write_bytes(script_text.encode("utf-8")
                           if isinstance(script_text, str) else script_text)
        script.chmod(mode)
        return root, script, root / "etc" / "smack_permissive"

    def run_apply(self, table, root, *args, env=None):
        full_env = os.environ.copy()
        if env:
            full_env.update(env)
        return subprocess.run(
            ["sh", str(APPLY_SMACK), "--table", str(table),
             "--fs-root", str(root), *[str(a) for a in args]],
            capture_output=True, text=True, env=full_env)

    def write_exec(self, path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        path.chmod(0o755)
        return path

    def test_stock_to_applied_already_permissive_and_metadata(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates())
        before = script.stat()
        patched = expected_patched(STOCK, DEFAULT_REPLS)
        orig_sha = sha256(STOCK.encode())

        res = self.run_apply(table, root, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "applied")
        self.assertEqual(fields["action"], "apply")
        self.assertEqual(fields["script"], str(script))
        self.assertEqual(fields["flag"], str(flag))
        self.assertEqual(fields["sha256"], orig_sha)
        self.assertEqual(script.read_bytes(), patched)
        self.assertEqual(flag.read_bytes(), b"fixture-flag\n")
        self.assertEqual(stat.S_IMODE(flag.stat().st_mode), 0o644)
        after = script.stat()
        self.assertEqual(stat.S_IMODE(after.st_mode), 0o751)
        self.assertEqual(after.st_uid, before.st_uid)
        self.assertEqual(after.st_gid, before.st_gid)
        self.assertNotEqual(after.st_ino, before.st_ino)
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_permissive", "smack_setup.sh"])

        res2 = self.run_apply(table, root, "--apply")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "already-permissive")
        self.assertEqual(fields2["action"], "apply")
        self.assertEqual(fields2["sha256"], sha256(patched))
        self.assertEqual(script.read_bytes(), patched)
        self.assertEqual(script.stat().st_ino, after.st_ino)
        self.assertEqual(flag.read_bytes(), b"fixture-flag\n")

    def test_dry_run_writes_nothing(self):
        root, script, flag = self.place_root(mode=0o640)
        table = self.build_table(make_gates())
        before = script.stat()
        original = script.read_bytes()
        drytmp = self.tmp / "drytmp"
        drytmp.mkdir()
        env = {"TMPDIR": str(drytmp)}

        for extra in ((), ("--dry-run",)):
            res = self.run_apply(table, root, *extra, env=env)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            fields = parse_kv(res.stdout)
            self.assertEqual(fields["status"], "would-apply")
            self.assertEqual(fields["action"], "dry-run")
            self.assertEqual(fields["sha256"], sha256(STOCK.encode()))
            self.assertEqual(script.read_bytes(), original)
            after = script.stat()
            self.assertEqual(after.st_ino, before.st_ino)
            self.assertEqual(after.st_mtime_ns, before.st_mtime_ns)
            self.assertEqual(stat.S_IMODE(after.st_mode), 0o640)
            self.assertFalse(flag.exists())
            self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                             ["smack_setup.sh"])
            self.assertEqual(list(drytmp.iterdir()), [])

        bad = self.run_apply(table, root, "--apply", "--dry-run", env=env)
        self.assertEqual(bad.returncode, 2)
        self.assertEqual(script.read_bytes(), original)

    def test_patched_script_missing_flag_repair(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates())
        patched = expected_patched(STOCK, DEFAULT_REPLS)
        script.write_bytes(patched)
        before = script.stat()
        drytmp = self.tmp / "repairtmp"
        drytmp.mkdir()
        env = {"TMPDIR": str(drytmp)}

        res = self.run_apply(table, root, "--dry-run", env=env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "would-apply")
        self.assertEqual(fields["action"], "dry-run")
        self.assertEqual(script.read_bytes(), patched)
        self.assertFalse(flag.exists())
        self.assertEqual(list(drytmp.iterdir()), [])

        res2 = self.run_apply(table, root, "--apply", env=env)
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "applied")
        self.assertEqual(fields2["action"], "apply")
        self.assertEqual(fields2["sha256"], sha256(patched))
        self.assertEqual(script.read_bytes(), patched)
        self.assertEqual(script.stat().st_ino, before.st_ino)
        self.assertEqual(flag.read_bytes(), b"fixture-flag\n")
        self.assertEqual(stat.S_IMODE(flag.stat().st_mode), 0o644)
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_permissive", "smack_setup.sh"])
        self.assertEqual(list(drytmp.iterdir()), [])

        res3 = self.run_apply(table, root, "--apply", env=env)
        self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
        self.assertEqual(parse_kv(res3.stdout)["status"],
                         "already-permissive")

    def test_utf8_multiline_tab_replacement_roundtrip(self):
        old = "alpha\tβ\nsecond\n"
        new = "Ω\tγ\nreplacement\n"
        stock = "#!/bin/sh\n# café\n" + old + "tail\n"
        repl = {"label": "utf8", "old": old, "new": new}
        flag_text = "fläg\tflag\n"
        root, script, flag = self.place_root(script_text=stock)
        table = self.build_table(make_gates(
            stock_bytes=stock.encode("utf-8"), replacements=[repl],
            flag_text=flag_text))
        res = self.run_apply(table, root, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(res.stdout)["status"], "applied")
        self.assertEqual(script.read_bytes(),
                         expected_patched(stock, [repl]))
        self.assertEqual(flag.read_bytes(), flag_text.encode("utf-8"))

    def test_unknown_smack_hash_and_block_states_stop(self):
        # Wrong whole-file hash with old blocks still present.
        root, script, flag = self.place_root()
        table = self.build_table(make_gates())
        mutated = STOCK.replace("echo keep", "echo KEEP")
        script.write_bytes(mutated.encode("utf-8"))
        res = self.run_apply(table, root, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-smack")
        self.assertEqual(fields["script"], str(script))
        self.assertEqual(fields["flag"], str(flag))
        self.assertEqual(fields["sha256"], sha256(mutated.encode("utf-8")))
        self.assertIn("docs/10", fields["hint"])
        self.assertIn("Ghidra", fields["hint"])
        self.assertIn("REA", fields["hint"])
        self.assertEqual(script.read_bytes(), mutated.encode("utf-8"))
        self.assertFalse(flag.exists())
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_setup.sh"])

        # Duplicate old block with matching pinned hash -> unknown-smack.
        dup_stock = "#!/bin/sh\n" + OLD_A + OLD_A + "tail\n"
        root2, script2, flag2 = self.place_root(script_text=dup_stock)
        table2 = self.build_table(make_gates(
            stock_bytes=dup_stock.encode("utf-8"),
            replacements=[copy.deepcopy(REPL_A)]), "dup.tsv")
        res2 = self.run_apply(table2, root2, "--apply")
        self.assertEqual(res2.returncode, 1)
        self.assertEqual(parse_kv(res2.stdout)["error"], "unknown-smack")
        self.assertEqual(script2.read_bytes(), dup_stock.encode("utf-8"))
        self.assertFalse(flag2.exists())

        # Neither old nor new block with matching hash -> unknown-smack.
        empty_stock = "#!/bin/sh\n# unrelated\n"
        root3, script3, flag3 = self.place_root(script_text=empty_stock)
        table3 = self.build_table(make_gates(
            stock_bytes=empty_stock.encode("utf-8"),
            replacements=[copy.deepcopy(REPL_A)]), "neither.tsv")
        res3 = self.run_apply(table3, root3, "--apply")
        self.assertEqual(res3.returncode, 1)
        self.assertEqual(parse_kv(res3.stdout)["error"], "unknown-smack")
        self.assertEqual(script3.read_bytes(), empty_stock.encode("utf-8"))
        self.assertFalse(flag3.exists())

        # Both old and new present -> unknown-smack.
        both_stock = "#!/bin/sh\n" + OLD_A + NEW_A
        root4, script4, flag4 = self.place_root(script_text=both_stock)
        table4 = self.build_table(make_gates(
            stock_bytes=both_stock.encode("utf-8"),
            replacements=[copy.deepcopy(REPL_A)]), "both.tsv")
        res4 = self.run_apply(table4, root4, "--apply")
        self.assertEqual(res4.returncode, 1)
        self.assertEqual(parse_kv(res4.stdout)["error"], "unknown-smack")
        self.assertFalse(flag4.exists())

    def test_unknown_flag_content_stop(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates())
        flag.write_bytes(b"different-flag-content\n")
        flag_before = flag.stat()
        res = self.run_apply(table, root, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-flag")
        self.assertEqual(fields["script"], str(script))
        self.assertEqual(fields["flag"], str(flag))
        self.assertEqual(fields["sha256"], sha256(STOCK.encode()))
        self.assertEqual(script.read_bytes(), STOCK.encode("utf-8"))
        self.assertEqual(flag.read_bytes(), b"different-flag-content\n")
        self.assertEqual(flag.stat().st_ino, flag_before.st_ino)
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_permissive", "smack_setup.sh"])

    def test_unprovisioned_stop(self):
        root, script, flag = self.place_root()
        gates = make_gates(provisioned=False)
        gates["smack_permissive"]["stock_sha256"] = None
        table = self.build_table(gates, "unprov.tsv")
        original = script.read_bytes()
        for mode in ("--dry-run", "--apply"):
            with self.subTest(mode=mode):
                res = self.run_apply(table, root, mode)
                self.assertEqual(res.returncode, 1)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields["status"], "FAIL")
                self.assertEqual(fields["error"], "unprovisioned")
                self.assertEqual(script.read_bytes(), original)
                self.assertFalse(flag.exists())

    def test_missing_xattr_tools_fail_closed(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates())
        bindir = self.tmp / "minbin"
        bindir.mkdir()
        sh_src = shutil.which("sh")
        self.assertIsNotNone(sh_src)
        os.symlink(sh_src, bindir / "sh")

        for mode in ("--dry-run", "--apply"):
            with self.subTest(case="missing-getfattr", mode=mode):
                res = self.run_apply(table, root, mode,
                                     env={"PATH": str(bindir)})
                self.assertEqual(res.returncode, 1)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields["status"], "FAIL")
                self.assertEqual(fields["error"], "metadata-error")
                self.assertIn("getfattr unavailable",
                              fields.get("detail", ""))
                self.assertEqual(script.read_bytes(), STOCK.encode())
                self.assertFalse(flag.exists())

        # getfattr present, setfattr missing.
        bindir2 = self.tmp / "minbin2"
        bindir2.mkdir()
        os.symlink(sh_src, bindir2 / "sh")
        self.write_exec(bindir2 / "getfattr", "#!/bin/sh\nexit 1\n")
        res2 = self.run_apply(table, root, "--apply",
                              env={"PATH": str(bindir2)})
        self.assertEqual(res2.returncode, 1)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "FAIL")
        self.assertEqual(fields2["error"], "metadata-error")
        self.assertIn("setfattr unavailable", fields2.get("detail", ""))
        self.assertEqual(script.read_bytes(), STOCK.encode())
        self.assertFalse(flag.exists())

    def test_malformed_table_and_octal_fail_closed(self):
        root, script, flag = self.place_root()
        good = self.build_table(make_gates(replacements=[REPL_A]),
                                "good_single.tsv")
        base_text = good.read_text(encoding="utf-8")
        lines = base_text.splitlines()

        def replace_line(index, new_line):
            out = list(lines)
            out[index] = new_line
            return "\n".join(out) + "\n"

        def set_field(index, field_index, value):
            out = list(lines)
            fields = out[index].split("\t")
            fields[field_index] = value
            out[index] = "\t".join(fields)
            return "\n".join(out) + "\n"

        def remove_line(index):
            out = list(lines)
            del out[index]
            return "\n".join(out) + "\n"

        cases = [
            ("empty", "", "malformed-table"),
            ("blank-line", "\n" + base_text, "malformed-table"),
            ("unknown-record", "BOGUS\tx\n" + base_text, "malformed-table"),
            ("crlf", base_text.replace("\n", "\r\n"), "malformed-table"),
            ("missing-script", remove_line(0), "malformed-table"),
            ("missing-flag", remove_line(1), "malformed-table"),
            ("missing-provisioned", remove_line(2), "malformed-table"),
            ("missing-stock", remove_line(3), "malformed-table"),
            ("missing-flag-octal", remove_line(4), "malformed-table"),
            ("missing-repl", remove_line(5), "malformed-table"),
            ("dup-script", base_text + lines[0] + "\n", "malformed-table"),
            ("dup-flag", base_text + lines[1] + "\n", "malformed-table"),
            ("dup-provisioned",
             base_text + lines[2] + "\n", "malformed-table"),
            ("dup-stock", base_text + lines[3] + "\n", "malformed-table"),
            ("dup-flag-octal",
             base_text + lines[4] + "\n", "malformed-table"),
            ("dup-repl-label", base_text + lines[5] + "\n",
             "malformed-table"),
            ("script-count",
             replace_line(0, "\t".join(lines[0].split("\t")[:1])),
             "malformed-table"),
            ("flag-extra-field", lines[1] + "\textra\n" +
             "\n".join(lines[2:]) + "\n", "malformed-table"),
            ("repl-count",
             replace_line(5, "\t".join(lines[5].split("\t")[:3])),
             "malformed-table"),
            ("script-relative", set_field(0, 1, "etc/smack_setup.sh"),
             "malformed-table"),
            ("script-traversal",
             set_field(0, 1, "/etc/../smack_setup.sh"),
             "malformed-table"),
            ("flag-relative", set_field(1, 1, "etc/smack_permissive"),
             "malformed-table"),
            ("flag-traversal",
             set_field(1, 1, "/etc/../smack_permissive"),
             "malformed-table"),
            ("script-root", set_field(0, 1, "/"), "malformed-table"),
            ("provisioned-2", set_field(2, 1, "2"), "malformed-table"),
            ("provisioned-empty", set_field(2, 1, ""), "malformed-table"),
            ("stock-short", set_field(3, 1, "abcd"), "malformed-table"),
            ("stock-nonhex", set_field(3, 1, "z" * 64),
             "malformed-table"),
            ("stock-uppercase", set_field(3, 1, "A" * 64),
             "malformed-table"),
            ("stock-empty-provisioned", set_field(3, 1, ""),
             "malformed-table"),
            ("flag-octal-empty", set_field(4, 1, ""), "malformed-table"),
            ("flag-octal-percent", set_field(4, 1, "%s"),
             "malformed-table"),
            ("flag-octal-9", set_field(4, 1, "\\999"),
             "malformed-table"),
            ("flag-octal-short", set_field(4, 1, "\\27"),
             "malformed-table"),
            ("flag-octal-partial", set_field(4, 1, "\\270\\"),
             "malformed-table"),
            ("flag-octal-text", set_field(4, 1, "abc"),
             "malformed-table"),
            ("repl-empty-label", set_field(5, 1, ""), "malformed-table"),
            ("repl-label-pipe", set_field(5, 1, "a|b"), "malformed-table"),
            ("repl-old-empty", set_field(5, 2, ""), "malformed-table"),
            ("repl-old-percent", set_field(5, 2, "%s"), "malformed-table"),
            ("repl-old-8", set_field(5, 2, "\\08"), "malformed-table"),
            ("repl-new-empty", set_field(5, 3, ""), "malformed-table"),
            ("repl-new-9", set_field(5, 3, "\\999"), "malformed-table"),
        ]
        for name, text, want_error in cases:
            with self.subTest(case=name):
                path = self.tmp / ("bad_%s.tsv" % name)
                path.write_text(text, encoding="utf-8")
                res = self.run_apply(path, root, "--apply")
                self.assertEqual(res.returncode, 1, name)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields.get("status"), "FAIL", name)
                self.assertEqual(fields.get("error"), want_error, name)
                self.assertEqual(script.read_bytes(), STOCK.encode(), name)
                self.assertFalse(flag.exists(), name)
                self.assertEqual(
                    sorted(p.name for p in script.parent.iterdir()),
                    ["smack_setup.sh"], name)

        missing = self.tmp / "does-not-exist.tsv"
        res = self.run_apply(missing, root, "--apply")
        self.assertEqual(res.returncode, 1)
        self.assertEqual(parse_kv(res.stdout)["error"], "malformed-table")

    def test_all_six_smack_xattrs_preserved(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates(replacements=[REPL_A]),
                                 "xattr.tsv")
        fakebin = self.tmp / "xattrbin"
        log = self.tmp / "xattr.log"
        self.write_exec(fakebin / "getfattr", FAKE_GETFATTR)
        self.write_exec(fakebin / "setfattr", FAKE_SETFATTR)
        res = self.run_apply(
            table, root, "--apply",
            env={"PATH": str(fakebin) + os.pathsep +
                 os.environ.get("PATH", ""),
                 "FAKE_XATTR_LOG": str(log)})
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(res.stdout)["status"], "applied")
        self.assertEqual(script.read_bytes(),
                         expected_patched(STOCK, [REPL_A]))
        self.assertEqual(log.read_text(encoding="utf-8").splitlines(),
                         list(EXPECTED_XATTR_LOG))
        self.assertEqual(flag.read_bytes(), b"fixture-flag\n")
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_permissive", "smack_setup.sh"])

    def test_xattr_setfattr_failure_fails_closed(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates(replacements=[REPL_A]),
                                 "xattrfail.tsv")
        fakebin = self.tmp / "xattrfailbin"
        log = self.tmp / "xattrfail.log"
        self.write_exec(fakebin / "getfattr", FAKE_GETFATTR)
        self.write_exec(fakebin / "setfattr", FAKE_SETFATTR_FAIL_MMAP)
        res = self.run_apply(
            table, root, "--apply",
            env={"PATH": str(fakebin) + os.pathsep +
                 os.environ.get("PATH", ""),
                 "FAKE_XATTR_LOG": str(log)})
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "metadata-error")
        self.assertIn("SMACK64MMAP", fields.get("detail", ""))
        self.assertEqual(script.read_bytes(), STOCK.encode())
        self.assertFalse(flag.exists())
        self.assertEqual(sorted(p.name for p in script.parent.iterdir()),
                         ["smack_setup.sh"])

    def test_no_predictable_temp_symlink_clobber(self):
        root, script, flag = self.place_root()
        table = self.build_table(make_gates(replacements=[REPL_A]),
                                 "symlink.tsv")
        victim = self.tmp / "victim"
        victim.write_bytes(b"VICTIM-SENTINEL")
        sandbox = self.tmp / "tmpsandbox"
        sandbox.mkdir()
        pidfile = self.tmp / "wrap.pid"
        readyfile = self.tmp / "wrap.ready"
        wrapper = self.write_exec(
            self.tmp / "wrap.sh",
            "#!/bin/sh\n"
            "pidfile=$1\nreadyfile=$2\nshift 2\n"
            "echo $$ > \"$pidfile\"\n"
            "while [ ! -e \"$readyfile\" ]; do sleep 0.01 2>/dev/null || sleep 1; done\n"
            "exec sh \"$@\"\n")
        env = os.environ.copy()
        env["TMPDIR"] = str(sandbox)
        proc = subprocess.Popen(
            ["sh", str(wrapper), str(pidfile), str(readyfile),
             str(APPLY_SMACK), "--table", str(table), "--fs-root", str(root),
             "--apply"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=env)
        deadline = time.time() + 5
        while not pidfile.exists():
            if proc.poll() is not None or time.time() > deadline:
                self.fail("wrapper did not publish pid")
            time.sleep(0.01)
        pid = pidfile.read_text(encoding="utf-8").strip()
        links = [
            sandbox / "sigless-smack",
            sandbox / ("sigless-smack.%s" % pid),
            sandbox / (".smack_setup.sh.sigless.%s" % pid),
            script.parent / (".smack_setup.sh.sigless.%s" % pid),
            script.parent / (".smack_permissive.sigless.%s" % pid),
        ]
        for link in links:
            os.symlink(victim, link)
        readyfile.write_text("go", encoding="utf-8")
        out, err = proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, 0, out + err)
        self.assertEqual(parse_kv(out)["status"], "applied")
        self.assertEqual(victim.read_bytes(), b"VICTIM-SENTINEL")
        for link in links:
            self.assertTrue(link.is_symlink())
        self.assertEqual(script.read_bytes(),
                         expected_patched(STOCK, [REPL_A]))
        self.assertEqual(flag.read_bytes(), b"fixture-flag\n")
        expected_script_dir = {"smack_setup.sh", "smack_permissive"} | {
            l.name for l in links if l.parent == script.parent}
        self.assertEqual(set(p.name for p in script.parent.iterdir()),
                         expected_script_dir)
        self.assertEqual(set(p.name for p in sandbox.iterdir()),
                         {l.name for l in links if l.parent == sandbox})

    def test_fixture_gates_smoke(self):
        self.assertTrue(FIXTURE_GATES.is_file(),
                        "missing fixture gates %s" % FIXTURE_GATES)
        self.assertEqual(sha256(FIXTURE_SCRIPT.encode("utf-8")),
                         FIXTURE_STOCK_SHA)
        out = self.tmp / "fixture_smack.tsv"
        res = subprocess.run(
            [sys.executable, str(BUILD_SMACK), "--gates", str(FIXTURE_GATES),
             "--out", str(out)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        root, script, flag = self.place_root(script_text=FIXTURE_SCRIPT,
                                             mode=0o755)
        dry = self.run_apply(out, root, "--dry-run")
        self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
        self.assertEqual(parse_kv(dry.stdout)["status"], "would-apply")
        self.assertFalse(flag.exists())

        applied = self.run_apply(out, root, "--apply")
        self.assertEqual(applied.returncode, 0, applied.stdout + applied.stderr)
        fields = parse_kv(applied.stdout)
        self.assertEqual(fields["status"], "applied")
        self.assertEqual(fields["sha256"], FIXTURE_STOCK_SHA)
        self.assertEqual(script.read_bytes(),
                         FIXTURE_PATCHED_SCRIPT.encode("utf-8"))
        self.assertEqual(flag.read_bytes(),
                         FIXTURE_FLAG_TEXT.encode("utf-8"))
        self.assertEqual(stat.S_IMODE(flag.stat().st_mode), 0o644)
        self.assertEqual(stat.S_IMODE(script.stat().st_mode), 0o755)

        again = self.run_apply(out, root, "--apply")
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertEqual(parse_kv(again.stdout)["status"],
                         "already-permissive")


if __name__ == "__main__":
    unittest.main()
