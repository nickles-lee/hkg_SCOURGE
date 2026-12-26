#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Offline host tests for the POSIX-sh sigless applier and TSV table.

Synthetic binaries and fixture TSV tables only: no OEM bytes, no root, no
car.  Exercises stock -> patched, already-patched, dry-run read-only,
unknown/drift/wrong-expect stops, mode preservation, spaces in paths,
multi-entry dispatch, malformed fail-closed gates, committed-table parsing
and TSV generator parity.
"""
from __future__ import annotations

import copy
import hashlib
import json
import os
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
APPLY = ROOT / "scripts" / "apply_patch.sh"
GEN = ROOT / "scripts" / "build_patch_table.py"
TABLE_JSON = ROOT / "patch_table.json"
TABLE_TSV = ROOT / "patch_table.tsv"

SIZE = 256
OFF_ONE = 32
OFF_TWO = 128
STOCK_ONE = bytes.fromhex("4157be1000000041")
PATCH_ONE = bytes.fromhex("b801000000c3")
STOCK_TWO = bytes.fromhex("0a0b0c0d0e0f1011")
PATCH_TWO = bytes.fromhex("31c0c3")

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


def patch_octal(hex_str: str) -> str:
    return "".join("\\%03o" % b for b in bytes.fromhex(hex_str))


def default_patches():
    return [
        {"name": "FUNC_ONE", "offset": OFF_ONE,
         "expect_hex": STOCK_ONE.hex(), "patch_hex": PATCH_ONE.hex(),
         "patch_octal": patch_octal(PATCH_ONE.hex())},
        {"name": "FUNC_TWO", "offset": OFF_TWO,
         "expect_hex": STOCK_TWO.hex(), "patch_hex": PATCH_TWO.hex(),
         "patch_octal": patch_octal(PATCH_TWO.hex())},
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


def tsv_lines(entries, kind="synthetic", label="Synthetic",
              path="/app/bin/Synthetic"):
    lines = ["\t".join(("KIND", kind, label, path))]
    for entry in entries:
        lines.append("\t".join((
            "ENTRY", kind, entry["stock_sha256"], entry["patched_sha256"],
            str(entry["size"]), ",".join(entry.get("firmware", [])),
            entry.get("validation", ""))))
        for patch in entry["patches"]:
            lines.append("\t".join((
                "PATCH", kind, entry["stock_sha256"], patch["name"],
                str(patch["offset"]), patch["expect_hex"],
                patch["patch_hex"], patch["patch_octal"])))
    return "\n".join(lines) + "\n"


def parse_kv(text: str) -> dict:
    fields = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key] = value
    return fields


class ShellApplierTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.stock = make_stock()
        self.patched = make_patched(self.stock)
        self.entry = make_entry(self.stock, self.patched)

    def write_tsv(self, text: str, name="table.tsv") -> Path:
        path = self.tmp / name
        path.write_text(text, encoding="utf-8")
        return path

    def place_binary(self, data=None, rel="app/bin/Synthetic") -> Path:
        target = self.tmp / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(self.stock if data is None else data)
        return target

    def run_sh(self, *args, env=None):
        full_env = os.environ.copy()
        if env:
            full_env.update(env)
        return subprocess.run(
            ["sh", str(APPLY), *[str(a) for a in args]],
            capture_output=True, text=True, env=full_env)

    def write_exec(self, path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        path.chmod(0o755)
        return path

    def test_dry_run_does_not_follow_old_predictable_temp_symlink(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        sandbox = self.tmp / "tmpsandbox"
        sandbox.mkdir()
        victim = self.tmp / "victim-file"
        victim.write_bytes(b"VICTIM-SENTINEL")
        pidfile = self.tmp / "wrapper.pid"
        readyfile = self.tmp / "wrapper.ready"
        wrapper = self.write_exec(
            self.tmp / "wrapper.sh",
            "#!/bin/sh\n"
            "pidfile=$1\n"
            "readyfile=$2\n"
            "shift 2\n"
            "echo $$ > \"$pidfile\"\n"
            "while [ ! -e \"$readyfile\" ]; do sleep 0.01 2>/dev/null || sleep 1; done\n"
            "exec sh \"$@\"\n")
        env = os.environ.copy()
        env["TMPDIR"] = str(sandbox)
        proc = subprocess.Popen(
            ["sh", str(wrapper), str(pidfile), str(readyfile),
             str(APPLY), "--table", str(table), "--kind", "synthetic",
             "--binary", str(target), "--dry-run"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=env)
        deadline = time.time() + 5
        while not pidfile.exists():
            if proc.poll() is not None or time.time() > deadline:
                self.fail("wrapper did not publish its pid")
            time.sleep(0.01)
        pid = pidfile.read_text(encoding="utf-8").strip()
        old_path = sandbox / (".%s.sigless.%s" % (target.name, pid))
        os.symlink(victim, old_path)
        readyfile.write_text("go", encoding="utf-8")
        out, err = proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, 0, out + err)
        self.assertEqual(parse_kv(out)["status"], "would-patch")
        self.assertEqual(victim.read_bytes(), b"VICTIM-SENTINEL")
        self.assertTrue(old_path.is_symlink())
        self.assertEqual(target.read_bytes(), self.stock)
        self.assertEqual(sorted(p.name for p in sandbox.iterdir()),
                         [old_path.name])
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_owner_and_mode_preserved(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        os.chmod(target, 0o640)
        before = target.stat()
        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        after = target.stat()
        self.assertEqual(after.st_uid, before.st_uid)
        self.assertEqual(after.st_gid, before.st_gid)
        self.assertEqual(after.st_uid, os.getuid())
        self.assertEqual(stat.S_IMODE(after.st_mode), 0o640)
        self.assertNotEqual(after.st_ino, before.st_ino)
        self.assertEqual(target.read_bytes(), self.patched)

    def test_temp_fallback_without_mktemp_and_cleanup(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        drytmp = self.tmp / "fallbacktmp"
        drytmp.mkdir()
        bindir = self.tmp / "minbin"
        bindir.mkdir()
        needed = ["sh", "cp", "dd", "od", "tr", "sha256sum", "stat",
                  "rm", "true"]
        for cmd in needed:
            src = shutil.which(cmd)
            self.assertIsNotNone(src, "host missing %s" % cmd)
            os.symlink(src, bindir / cmd)
        # getfattr must be discoverable; dry-run never calls it for capture.
        self.write_exec(bindir / "getfattr", "#!/bin/sh\nexit 1\n")
        # Ensure mktemp is not in the restricted PATH.
        self.assertFalse((bindir / "mktemp").exists())
        res = self.run_sh(
            "--table", table, "--kind", "synthetic",
            "--binary", target, "--dry-run",
            env={"PATH": str(bindir), "TMPDIR": str(drytmp)})
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(res.stdout)["status"], "would-patch")
        self.assertEqual(target.read_bytes(), self.stock)
        self.assertEqual(list(drytmp.iterdir()), [])

    def test_missing_getfattr_fails_closed_both_modes(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        bindir = self.tmp / "nofattr-minbin"
        bindir.mkdir()
        for cmd in ("sh", "od", "tr", "stat", "sha256sum", "rm", "true"):
            src = shutil.which(cmd)
            self.assertIsNotNone(src, "host missing %s" % cmd)
            os.symlink(src, bindir / cmd)
        self.assertFalse((bindir / "getfattr").exists())
        drytmp = self.tmp / "nofattr-tmp"
        drytmp.mkdir()
        env = {"PATH": str(bindir), "TMPDIR": str(drytmp)}
        for mode in ("--dry-run", "--apply"):
            with self.subTest(mode=mode):
                res = self.run_sh(
                    "--table", table, "--kind", "synthetic",
                    "--binary", target, mode, env=env)
                self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields["status"], "FAIL")
                self.assertEqual(fields["error"], "metadata-error")
                self.assertIn("getfattr unavailable", fields.get("detail", ""))
                self.assertIn("SMACK", fields.get("detail", ""))
                self.assertEqual(target.read_bytes(), self.stock)
                self.assertEqual(
                    sorted(p.name for p in target.parent.iterdir()),
                    ["Synthetic"])
        self.assertEqual(list(drytmp.iterdir()), [])

    def test_all_six_smack_xattrs_preserved(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        fakebin = self.tmp / "fakebin"
        log = self.tmp / "xattrs.log"
        self.write_exec(fakebin / "getfattr", FAKE_GETFATTR)
        self.write_exec(fakebin / "setfattr", FAKE_SETFATTR)
        res = self.run_sh(
            "--table", table, "--kind", "synthetic",
            "--binary", target, "--apply",
            env={"PATH": str(fakebin) + os.pathsep + os.environ.get("PATH", ""),
                 "FAKE_XATTR_LOG": str(log)})
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(res.stdout)["status"], "patched")
        self.assertEqual(target.read_bytes(), self.patched)
        self.assertEqual(log.read_text(encoding="utf-8").splitlines(),
                         list(EXPECTED_XATTR_LOG))
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_xattr_setfattr_unavailable_fails_closed(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        fakebin = self.tmp / "nofattrbin"
        self.write_exec(fakebin / "getfattr", FAKE_GETFATTR)
        needed = ["sh", "mktemp", "cp", "dd", "od", "tr", "sha256sum",
                  "stat", "chown", "chmod", "mv", "sync", "rm", "true"]
        for cmd in needed:
            src = shutil.which(cmd)
            self.assertIsNotNone(src, "host missing %s" % cmd)
            os.symlink(src, fakebin / cmd)
        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply",
                          env={"PATH": str(fakebin)})
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "metadata-error")
        self.assertIn("setfattr", fields.get("detail", ""))
        self.assertEqual(target.read_bytes(), self.stock)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_xattr_setfattr_failure_fails_closed(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        fakebin = self.tmp / "failingxattrbin"
        log = self.tmp / "xattr-fail.log"
        self.write_exec(fakebin / "getfattr", FAKE_GETFATTR)
        self.write_exec(fakebin / "setfattr", FAKE_SETFATTR_FAIL_MMAP)
        res = self.run_sh(
            "--table", table, "--kind", "synthetic",
            "--binary", target, "--apply",
            env={"PATH": str(fakebin) + os.pathsep + os.environ.get("PATH", ""),
                 "FAKE_XATTR_LOG": str(log)})
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "metadata-error")
        self.assertIn("SMACK64MMAP", fields.get("detail", ""))
        self.assertEqual(target.read_bytes(), self.stock)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_real_security_xattr_preserved_if_permitted(self):
        if not shutil.which("getfattr") or not shutil.which("setfattr"):
            self.skipTest("getfattr/setfattr unavailable")
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        attempt = subprocess.run(
            ["setfattr", "-n", "security.SMACK64", "-v", "ScourgeTest",
             str(target)], capture_output=True, text=True)
        if attempt.returncode != 0:
            self.skipTest("security.SMACK64 xattrs not permitted on this host")
        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(target.read_bytes(), self.patched)
        got = subprocess.run(
            ["getfattr", "-n", "security.SMACK64", "--only-values",
             str(target)], capture_output=True, text=True)
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertEqual(got.stdout.rstrip("\n"), "ScourgeTest")
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_stock_to_patched_already_and_mode_preserved(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary(
            rel="dir with space/App Synthetic")
        os.chmod(target, 0o751)
        before = target.stat()

        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["action"], "apply")
        self.assertEqual(fields["kind"], "synthetic")
        self.assertEqual(fields["path"], str(target))
        self.assertEqual(fields["sha256"], self.entry["stock_sha256"])
        self.assertEqual(fields["patched_sha256"],
                         self.entry["patched_sha256"])
        self.assertEqual(fields["patched_sites"], "2")
        self.assertEqual(fields["already_patched_sites"], "0")
        self.assertEqual(fields["patches"], "2")
        self.assertEqual(fields["firmware"],
                         "NE_E.SYNTH.S5W_L.001.001.000001")
        self.assertEqual(target.read_bytes(), self.patched)
        self.assertEqual(sha256(target.read_bytes()),
                         self.entry["patched_sha256"])

        after = target.stat()
        self.assertEqual(stat.S_IMODE(after.st_mode), 0o751)
        self.assertEqual(after.st_uid, before.st_uid)
        self.assertEqual(after.st_gid, before.st_gid)
        self.assertNotEqual(after.st_ino, before.st_ino)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["App Synthetic"])

        res2 = self.run_sh("--table", table, "--kind", "synthetic",
                           "--binary", target, "--apply")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "already-patched")
        self.assertEqual(fields2["action"], "apply")
        self.assertEqual(target.read_bytes(), self.patched)
        again = target.stat()
        self.assertEqual(again.st_ino, after.st_ino)
        self.assertEqual(stat.S_IMODE(again.st_mode), 0o751)

        res3 = self.run_sh("--table", table, "--kind", "synthetic",
                           "--binary", target)
        self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
        self.assertEqual(parse_kv(res3.stdout)["status"],
                         "already-patched")
        self.assertEqual(parse_kv(res3.stdout)["action"], "dry-run")

    def test_dry_run_and_default_write_nothing(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        os.chmod(target, 0o640)
        before = target.stat()
        original = target.read_bytes()
        drytmp = self.tmp / "drytmp"
        drytmp.mkdir()
        env = {"TMPDIR": str(drytmp)}

        for extra in ((), ("--dry-run",)):
            res = self.run_sh("--table", table, "--kind", "synthetic",
                              "--binary", target, *extra, env=env)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            fields = parse_kv(res.stdout)
            self.assertEqual(fields["status"], "would-patch")
            self.assertEqual(fields["action"], "dry-run")
            after = target.stat()
            self.assertEqual(target.read_bytes(), original)
            self.assertEqual(after.st_ino, before.st_ino)
            self.assertEqual(after.st_mtime_ns, before.st_mtime_ns)
            self.assertEqual(stat.S_IMODE(after.st_mode), 0o640)
            self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                             ["Synthetic"])
            self.assertEqual(list(drytmp.iterdir()), [])

        bad = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply", "--dry-run",
                          env=env)
        self.assertEqual(bad.returncode, 2)
        self.assertEqual(target.read_bytes(), original)

    def test_unknown_hash_stop(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        mutated = bytearray(self.stock)
        mutated[5] ^= 0xFF
        mutated = bytes(mutated)
        target = self.place_binary(mutated)

        res = self.run_sh("--table", table, "--kind", "synthetic",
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
        patches = default_patches()
        patches[1]["expect_hex"] = "ffffffffffffffff"
        entry = make_entry(self.stock, self.patched, patches=patches)
        table = self.write_tsv(tsv_lines([entry]))
        target = self.place_binary()
        original = target.read_bytes()

        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unexpected-bytes")
        self.assertIn("FUNC_TWO", fields["detail"])
        self.assertEqual(target.read_bytes(), original)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_partial_patch_site_idempotency(self):
        partial = bytearray(self.stock)
        partial[OFF_ONE:OFF_ONE + len(PATCH_ONE)] = PATCH_ONE
        partial = bytes(partial)
        entry = make_entry(partial, self.patched)
        table = self.write_tsv(tsv_lines([entry]))
        target = self.place_binary(partial)

        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["already_patched_sites"], "1")
        self.assertEqual(fields["patched_sites"], "1")
        self.assertEqual(target.read_bytes(), self.patched)

        bad_partial = bytearray(partial)
        bad_partial[OFF_TWO + len(PATCH_TWO)] ^= 0xFF
        bad_partial = bytes(bad_partial)
        bad_entry = make_entry(bad_partial, self.patched)
        bad_table = self.write_tsv(tsv_lines([bad_entry]), "badpart.tsv")
        bad_target = self.place_binary(bad_partial, "app/bin/Bad")

        res2 = self.run_sh("--table", bad_table, "--kind", "synthetic",
                           "--binary", bad_target, "--apply")
        self.assertEqual(res2.returncode, 1)
        self.assertEqual(parse_kv(res2.stdout)["error"], "unexpected-bytes")
        self.assertEqual(bad_target.read_bytes(), bad_partial)

    def test_multiple_entries_and_fs_root_with_spaces(self):
        stock_b = bytearray(self.stock)
        stock_b[200] = 0x7F
        stock_b = bytes(stock_b)
        patched_b = make_patched(stock_b)
        entry_b = make_entry(stock_b, patched_b)
        table = self.write_tsv(tsv_lines([self.entry, entry_b]))

        root = self.tmp / "root with spaces"
        target_a = root / "app" / "bin" / "Synthetic"
        target_a.parent.mkdir(parents=True)
        target_a.write_bytes(self.stock)

        res = self.run_sh("--table", table, "--kind", "synthetic",
                          "--fs-root", root, "--apply")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "patched")
        self.assertEqual(fields["path"], str(target_a))
        self.assertEqual(target_a.read_bytes(), self.patched)

        target_b = self.place_binary(stock_b, "app/bin/B")
        res_b = self.run_sh("--table", table, "--kind", "synthetic",
                            "--binary", target_b, "--apply")
        self.assertEqual(res_b.returncode, 0, res_b.stdout + res_b.stderr)
        self.assertEqual(parse_kv(res_b.stdout)["status"], "patched")
        self.assertEqual(target_b.read_bytes(), patched_b)
        self.assertNotEqual(patched_b, self.patched)

        mutated = bytearray(self.stock)
        mutated[6] ^= 0xFF
        target_c = self.place_binary(bytes(mutated), "app/bin/C")
        res_c = self.run_sh("--table", table, "--kind", "synthetic",
                            "--binary", target_c, "--apply")
        self.assertEqual(res_c.returncode, 1)
        self.assertEqual(parse_kv(res_c.stdout)["error"], "unknown-binary")
        self.assertEqual(target_c.read_bytes(), bytes(mutated))

    def test_unknown_kind_and_missing_binary_fail_closed(self):
        table = self.write_tsv(tsv_lines([self.entry]))
        target = self.place_binary()
        original = target.read_bytes()

        res = self.run_sh("--table", table, "--kind", "nope",
                          "--binary", target, "--apply")
        self.assertEqual(res.returncode, 1)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-kind")
        self.assertEqual(target.read_bytes(), original)

        missing = self.tmp / "missing-binary"
        res2 = self.run_sh("--table", table, "--kind", "synthetic",
                           "--binary", missing, "--apply")
        self.assertEqual(res2.returncode, 1)
        fields2 = parse_kv(res2.stdout)
        self.assertEqual(fields2["status"], "FAIL")
        self.assertEqual(fields2["error"], "read-error")
        self.assertFalse(missing.exists())

    def test_malformed_tsv_tables_fail_closed(self):
        base = tsv_lines([self.entry])
        base_lines = base.splitlines()

        def mutate_line(index, field_index, value):
            lines = list(base_lines)
            fields = lines[index].split("\t")
            fields[field_index] = value
            lines[index] = "\t".join(fields)
            return "\n".join(lines) + "\n"

        def replace_entry_field(field_index, value):
            return mutate_line(1, field_index, value)

        def patch_field(field_index, value):
            return mutate_line(2, field_index, value)

        kind_line = base_lines[0]
        entry_line = base_lines[1]
        patch_line = base_lines[2]

        custom_patches = default_patches()
        custom_patches[0]["expect_hex"] = STOCK_ONE.hex()
        custom_patches[0]["patch_hex"] = "00" * 10
        custom_patches[0]["patch_octal"] = patch_octal("00" * 10)
        long_patch_entry = make_entry(self.stock, self.patched,
                                      patches=custom_patches)

        slow_patches = default_patches()
        slow_patches[0]["offset"] = 252
        past_end_entry = make_entry(self.stock, self.patched,
                                    patches=slow_patches)

        cases = [
            ("empty-file", "", "malformed-table"),
            ("blank-line", "\n" + base, "malformed-table"),
            ("unknown-record", "HEADER\tx\n" + base, "malformed-table"),
            ("crlf", base.replace("\n", "\r\n"), "malformed-table"),
            ("kind-count",
             "\n".join(["\t".join(kind_line.split("\t")[:3])] +
                       base_lines[1:]) + "\n", "malformed-table"),
            ("kind-bad-name",
             mutate_line(0, 1, "bad kind"), "malformed-table"),
            ("kind-relative-path",
             mutate_line(0, 3, "app/bin/Synthetic"), "malformed-table"),
            ("kind-traversal-path",
             mutate_line(0, 3, "/app/../bin/Synthetic"), "malformed-table"),
            ("duplicate-kind",
             "\n".join(base_lines + [kind_line]) + "\n", "malformed-table"),
            ("entry-count",
             "\n".join([kind_line,
                        "\t".join(entry_line.split("\t")[:6])] +
                       base_lines[2:]) + "\n", "malformed-table"),
            ("entry-unknown-kind",
             replace_entry_field(1, "ghost"), "malformed-table"),
            ("entry-bad-stock",
             replace_entry_field(2, "abcd"), "malformed-entry"),
            ("entry-bad-patched",
             replace_entry_field(3, "zz" * 32), "malformed-entry"),
            ("entry-zero-size",
             replace_entry_field(4, "0"), "malformed-entry"),
            ("entry-bad-size",
             replace_entry_field(4, "256x"), "malformed-entry"),
            ("duplicate-entry",
             tsv_lines([self.entry, self.entry]), "malformed-entry"),
            ("entry-no-patch",
             kind_line + "\n" + entry_line + "\n", "malformed-entry"),
            ("patch-count",
             "\n".join(base_lines[:2] +
                       ["\t".join(patch_line.split("\t")[:7])] +
                       base_lines[3:]) + "\n", "malformed-table"),
            ("patch-unknown-kind",
             patch_field(1, "ghost"), "malformed-table"),
            ("patch-unknown-stock",
             patch_field(2, "0" * 64), "malformed-entry"),
            ("patch-bad-stock",
             patch_field(2, "abcd"), "malformed-entry"),
            ("patch-empty-name",
             patch_field(3, ""), "malformed-entry"),
            ("patch-negative-offset",
             patch_field(4, "-1"), "malformed-offset"),
            ("patch-bad-offset",
             patch_field(4, "12x"), "malformed-offset"),
            ("patch-past-end",
             patch_field(4, "252"), "malformed-offset"),
            ("patch-bad-expect",
             patch_field(5, "zz"), "malformed-entry"),
            ("patch-bad-hex",
             patch_field(6, "abc"), "malformed-entry"),
            ("patch-bad-octal-format",
             patch_field(7, "%s"), "malformed-entry"),
            ("patch-octal-mismatch",
             patch_field(7, "\\000" * 6), "malformed-entry"),
            ("patch-octal-length",
             patch_field(7, "\\270"), "malformed-entry"),
            ("patch-longer-than-expect",
             tsv_lines([long_patch_entry]), "malformed-offset"),
            ("patch-offset-exceeds-size",
             tsv_lines([past_end_entry]), "malformed-offset"),
        ]

        target = self.place_binary()
        original = target.read_bytes()
        for name, text, want_error in cases:
            with self.subTest(case=name):
                path = self.write_tsv(text, "bad_%s.tsv" % name)
                res = self.run_sh("--table", path, "--kind", "synthetic",
                                  "--binary", target, "--apply")
                self.assertEqual(res.returncode, 1, name)
                fields = parse_kv(res.stdout)
                self.assertEqual(fields.get("status"), "FAIL", name)
                self.assertEqual(fields.get("error"), want_error, name)
                self.assertEqual(target.read_bytes(), original, name)
                self.assertEqual(
                    sorted(p.name for p in target.parent.iterdir()),
                    ["Synthetic"], name)

    def test_committed_table_parses_and_unknown_stops(self):
        self.assertTrue(TABLE_TSV.is_file(), "missing patch_table.tsv")
        target = self.place_binary()
        res = self.run_sh("--table", TABLE_TSV, "--kind", "launcher",
                          "--binary", target, "--dry-run")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        fields = parse_kv(res.stdout)
        self.assertEqual(fields["status"], "FAIL")
        self.assertEqual(fields["error"], "unknown-binary")
        self.assertEqual(fields["kind"], "launcher")
        self.assertEqual(fields["path"], str(target))
        self.assertEqual(fields["sha256"], sha256(self.stock))
        self.assertEqual(fields["size"], str(SIZE))
        self.assertIn("docs/10", fields["hint"])

        res2 = self.run_sh("--table", TABLE_TSV, "--kind", "launcher",
                           "--binary", target, "--apply")
        self.assertEqual(res2.returncode, 1)
        self.assertEqual(target.read_bytes(), self.stock)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()),
                         ["Synthetic"])

    def test_generator_tsv_parity_and_format(self):
        committed_json = TABLE_JSON.read_bytes()
        committed_tsv = TABLE_TSV.read_bytes()
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            out1 = tmp / "one.json"
            res1 = subprocess.run(
                [sys.executable, str(GEN), "--out", str(out1)],
                capture_output=True, text=True, cwd=td)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            self.assertEqual(out1.read_bytes(), committed_json)
            self.assertEqual(out1.with_suffix(".tsv").read_bytes(),
                             committed_tsv)

            out2 = tmp / "two.json"
            tsv2 = tmp / "two.tsv"
            res2 = subprocess.run(
                [sys.executable, str(GEN), "--out", str(out2),
                 "--tsv", str(tsv2)],
                capture_output=True, text=True, cwd=td)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertEqual(out2.read_bytes(), committed_json)
            self.assertEqual(tsv2.read_bytes(), committed_tsv)

        text = committed_tsv.decode("utf-8")
        self.assertTrue(text.endswith("\n"))
        self.assertNotIn("\r", text)
        kinds = []
        entries = []
        patches = []
        for line in text.splitlines():
            fields = line.split("\t")
            self.assertEqual(fields[0] in ("KIND", "ENTRY", "PATCH"), True)
            if fields[0] == "KIND":
                self.assertEqual(len(fields), 4)
                kinds.append(fields[1])
            elif fields[0] == "ENTRY":
                self.assertEqual(len(fields), 7)
                entries.append(fields)
            else:
                self.assertEqual(len(fields), 8)
                patches.append(fields)
        self.assertEqual(kinds,
                         ["launcher", "appupgrade", "scomo", "dmclient"])
        self.assertEqual(len(entries), 4)
        self.assertEqual(len(patches), 11)
        for row in patches:
            self.assertEqual(row[7], patch_octal(row[6]))
        self.assertIn(
            "PATCH\tlauncher\t"
            "c8d6d56bc254ad0731e81f40bd83aa9b3be6b49bcbd8efb291157a06c4a84268\t"
            "FUN_00115b50\t88912\t4157be1000000041\tb801000000c3\t"
            "\\270\\001\\000\\000\\000\\303",
            text)


if __name__ == "__main__":
    unittest.main()
