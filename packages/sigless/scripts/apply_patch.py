#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Hash-dispatched applier for schema-2 sigless patch tables (WIP/offline-only).

Read-only by default (``--dry-run`` is equivalent); ``--apply`` writes.  The
target binary is dispatched by ``(kind, sha256(binary))`` against
``patch_table.json``:

  * sha256 already equals an entry's ``patched_sha256`` -> status
    ``already-patched``, exit 0, no write.
  * sha256 equals an entry's ``stock_sha256`` -> verify every patch window
    (already-patched site or exact stock bytes), compute the resulting
    sha256 and require the entry's ``patched_sha256`` before any write.
    ``--apply`` writes a new inode in the same directory, preserves
    mode/uid/gid and best-effort SMACK xattrs, renames over the target and
    fsyncs.
  * no match -> status=FAIL, error=unknown-binary, exit 1, with kind, path,
    sha256, size and the docs/10 Ghidra + REA derivation hint.

Any malformed table, entry or offset is a fail-closed stop with no writes.
This applier is not car-validated: see packages/sigless/README.md.

Usage:
  apply_patch.py --table FILE --kind KIND [--binary PATH] [--fs-root DIR]
                 [--apply|--dry-run] [--json]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
HEX_RE = re.compile(r"^(?:[0-9a-fA-F]{2})+$")
SMACK_XATTR_NAMES = (
    "security.SMACK64",
    "security.SMACK64EXEC",
    "security.SMACK64MMAP",
    "security.SMACK64TRANSMUTE",
    "security.SMACK64IPIN",
    "security.SMACK64IPOUT",
)
DOCS10_HINT = (
    "derive a patch-table entry for this exact binary per docs/10 "
    "(Ghidra runbook + REA read-only reverse engineering, maintainer-only) "
    "and re-run; unknown binaries are refused by the hash gate (docs/09)"
)


class TableError(Exception):
    def __init__(self, error: str, detail: str):
        super().__init__(detail)
        self.error = error
        self.detail = detail


class TargetError(Exception):
    def __init__(self, error: str, detail: str):
        super().__init__(detail)
        self.error = error
        self.detail = detail


class ApplyError(Exception):
    def __init__(self, error: str, detail: str):
        super().__init__(detail)
        self.error = error
        self.detail = detail


def _is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _validate_patch(patch, kind: str, label: str, index: int, size: int):
    where = "%s entry %s patch %d" % (kind, label, index)
    if not isinstance(patch, dict):
        raise TableError("malformed-entry", "%s is not an object" % where)
    name = patch.get("name")
    if not isinstance(name, str) or not name:
        raise TableError("malformed-entry", "%s has invalid name" % where)
    offset = patch.get("offset")
    if not _is_int(offset) or offset < 0:
        raise TableError("malformed-offset",
                         "%s (%s) has invalid offset %r" %
                         (where, name, offset))
    expect_hex = patch.get("expect_hex")
    if not isinstance(expect_hex, str) or not HEX_RE.fullmatch(expect_hex):
        raise TableError("malformed-entry",
                         "%s (%s) has invalid expect_hex" % (where, name))
    patch_hex = patch.get("patch_hex")
    if not isinstance(patch_hex, str) or not HEX_RE.fullmatch(patch_hex):
        raise TableError("malformed-entry",
                         "%s (%s) has invalid patch_hex" % (where, name))
    expect = bytes.fromhex(expect_hex)
    patch_bytes = bytes.fromhex(patch_hex)
    if len(patch_bytes) > len(expect):
        raise TableError("malformed-offset",
                         "%s (%s): patch_hex (%d B) longer than expect_hex "
                         "(%d B)" % (where, name, len(patch_bytes),
                                     len(expect)))
    if offset + len(expect) > size:
        raise TableError("malformed-offset",
                         "%s (%s): offset %d + expect %d exceeds size %d" %
                         (where, name, offset, len(expect), size))
    if offset + len(patch_bytes) > size:
        raise TableError("malformed-offset",
                         "%s (%s): offset %d + patch %d exceeds size %d" %
                         (where, name, offset, len(patch_bytes), size))
    return {
        "name": name,
        "offset": offset,
        "expect": expect,
        "patch": patch_bytes,
    }


def _validate_entry(entry, kind: str, index: int):
    where = "%s entry %d" % (kind, index)
    if not isinstance(entry, dict):
        raise TableError("malformed-entry", "%s is not an object" % where)
    stock_sha = entry.get("stock_sha256")
    patched_sha = entry.get("patched_sha256")
    for field, value in (("stock_sha256", stock_sha),
                         ("patched_sha256", patched_sha)):
        if not isinstance(value, str) or not HEX64_RE.fullmatch(value):
            raise TableError("malformed-entry",
                             "%s has invalid %s" % (where, field))
    stock_sha = stock_sha.lower()
    patched_sha = patched_sha.lower()
    size = entry.get("size")
    if not _is_int(size) or size <= 0:
        raise TableError("malformed-entry",
                         "%s has invalid size %r" % (where, size))
    firmware = entry.get("firmware", [])
    if not isinstance(firmware, list) or any(
            not isinstance(fw, str) or not fw for fw in firmware):
        raise TableError("malformed-entry",
                         "%s has invalid firmware list" % where)
    validation = entry.get("validation", "")
    if not isinstance(validation, str):
        raise TableError("malformed-entry",
                         "%s has invalid validation field" % where)
    patches_raw = entry.get("patches")
    if not isinstance(patches_raw, list) or not patches_raw:
        raise TableError("malformed-entry",
                         "%s patches must be a non-empty list" % where)
    patches = [
        _validate_patch(p, kind, "entry %d" % index, i, size)
        for i, p in enumerate(patches_raw)
    ]
    return {
        "stock_sha256": stock_sha,
        "patched_sha256": patched_sha,
        "size": size,
        "firmware": list(firmware),
        "validation": validation,
        "patches": patches,
    }


def load_table(path: str):
    try:
        raw = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise TableError("malformed-table", "cannot read table %s: %s" %
                         (path, exc))
    try:
        table = json.loads(raw)
    except ValueError as exc:
        raise TableError("malformed-table", "invalid JSON: %s" % exc)
    if not isinstance(table, dict):
        raise TableError("malformed-table", "top level is not an object")
    schema = table.get("schema")
    if not _is_int(schema) or schema != 2:
        raise TableError("malformed-table",
                         "unsupported schema %r (want 2)" % (schema,))
    if "generated_by" in table and not isinstance(table["generated_by"], str):
        raise TableError("malformed-table", "generated_by is not a string")
    kinds_raw = table.get("kinds")
    if not isinstance(kinds_raw, dict) or not kinds_raw:
        raise TableError("malformed-table", "kinds must be a non-empty object")
    kinds = {}
    for kind, kind_raw in kinds_raw.items():
        if not isinstance(kind, str) or not kind:
            raise TableError("malformed-table", "kind name must be a string")
        if not isinstance(kind_raw, dict):
            raise TableError("malformed-table",
                             "kind %r is not an object" % kind)
        label = kind_raw.get("label")
        if not isinstance(label, str) or not label:
            raise TableError("malformed-table",
                             "kind %r has invalid label" % kind)
        kind_path = kind_raw.get("path")
        if (not isinstance(kind_path, str) or not kind_path.startswith("/")
                or "\x00" in kind_path
                or ".." in kind_path.split("/")):
            raise TableError("malformed-table",
                             "kind %r has invalid path %r" %
                             (kind, kind_path))
        entries_raw = kind_raw.get("entries")
        if not isinstance(entries_raw, list):
            raise TableError("malformed-table",
                             "kind %r entries must be a list" % kind)
        entries = []
        seen_stock = set()
        for i, entry in enumerate(entries_raw):
            validated = _validate_entry(entry, kind, i)
            if validated["stock_sha256"] in seen_stock:
                raise TableError("malformed-entry",
                                 "kind %r has duplicate stock_sha256" % kind)
            seen_stock.add(validated["stock_sha256"])
            entries.append(validated)
        kinds[kind] = {
            "label": label,
            "path": kind_path,
            "entries": entries,
        }
    return {"schema": schema, "kinds": kinds}


def _emit(result: dict, as_json: bool) -> None:
    if as_json:
        print(json.dumps(result, indent=2, sort_keys=False))
        return
    for key, value in result.items():
        if isinstance(value, list):
            value = ",".join(str(item) for item in value)
        text = str(value).replace("\r", " ").replace("\n", " ")
        print("%s=%s" % (key, text))


def _fail_result(as_json: bool, error: str, detail: str, **extra) -> int:
    result = {"status": "FAIL", "error": error}
    if detail:
        result["detail"] = detail
    result.update(extra)
    _emit(result, as_json)
    return 1


def _read_target(target: str):
    try:
        lst = os.lstat(target)
    except OSError as exc:
        raise TargetError("read-error", "cannot stat %s: %s" % (target, exc))
    if stat.S_ISLNK(lst.st_mode) or not stat.S_ISREG(lst.st_mode):
        raise TargetError("not-regular-file",
                          "%s is not a regular file" % target)
    try:
        st = os.stat(target)
        data = Path(target).read_bytes()
    except OSError as exc:
        raise TargetError("read-error", "cannot read %s: %s" % (target, exc))
    return data, st


def _collect_smack_xattrs(target: str):
    names = set(SMACK_XATTR_NAMES)
    try:
        for name in os.listxattr(target):
            if isinstance(name, bytes):
                name = name.decode("utf-8", "surrogateescape")
            names.add(name)
    except OSError:
        pass
    attrs = {}
    for name in sorted(names):
        if name == "security.SMACK64" or name.startswith("security.SMACK64"):
            try:
                attrs[name] = os.getxattr(target, name)
            except OSError:
                pass
    return attrs


def _atomic_write(target: str, data: bytes, st) -> None:
    directory = os.path.dirname(os.path.abspath(target)) or "."
    base = os.path.basename(target)
    attrs = _collect_smack_xattrs(target)
    fd = None
    tmp = None
    renamed = False
    try:
        fd, tmp = tempfile.mkstemp(prefix="." + base + ".scourge-",
                                   suffix=".tmp", dir=directory)
        with os.fdopen(fd, "wb") as handle:
            fd = None
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except OSError:
            tst = os.stat(tmp)
            if (tst.st_uid, tst.st_gid) != (st.st_uid, st.st_gid):
                raise
        os.chmod(tmp, stat.S_IMODE(st.st_mode))
        for name, value in attrs.items():
            try:
                os.setxattr(tmp, name, value)
            except OSError:
                pass
        with open(tmp, "rb") as handle:
            os.fsync(handle.fileno())
        os.replace(tmp, target)
        renamed = True
        tmp = None
        try:
            dfd = os.open(directory,
                          os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError:
            pass
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if not renamed and tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _resolve_target(kind_info: dict, binary_arg, fs_root_arg) -> str:
    if binary_arg:
        return binary_arg
    root = fs_root_arg if fs_root_arg else "/"
    rel = kind_info["path"].lstrip("/")
    return os.path.join(root, rel)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="Hash-dispatched applier for schema-2 sigless patch tables "
                    "(WIP/offline-only; read-only unless --apply).")
    ap.add_argument("--table", required=True, help="schema-2 patch table JSON")
    ap.add_argument("--kind", required=True, help="binary kind, e.g. launcher")
    ap.add_argument("--binary", help="target binary path")
    ap.add_argument("--fs-root",
                    help="target root; used with the table kind path when "
                         "--binary is omitted")
    mode_group = ap.add_mutually_exclusive_group()
    mode_group.add_argument("--apply", action="store_true",
                            help="write the patched binary atomically")
    mode_group.add_argument("--dry-run", action="store_true",
                            help="verify only (default; writes nothing)")
    ap.add_argument("--json", action="store_true",
                    help="emit a JSON result object")
    args = ap.parse_args(argv)
    apply_mode = bool(args.apply)

    try:
        table = load_table(args.table)
    except TableError as exc:
        return _fail_result(args.json, exc.error, exc.detail, kind=args.kind)

    kind_info = table["kinds"].get(args.kind)
    if kind_info is None:
        return _fail_result(args.json, "unknown-kind",
                            "kind %r is not in the table" % args.kind,
                            kind=args.kind)

    target = _resolve_target(kind_info, args.binary, args.fs_root)
    try:
        data, st = _read_target(target)
    except TargetError as exc:
        return _fail_result(args.json, exc.error, exc.detail,
                            kind=args.kind, path=target)

    sha = hashlib.sha256(data).hexdigest()
    size = len(data)

    # Already-patched dispatch first (whole-file hash).
    for entry in kind_info["entries"]:
        if sha == entry["patched_sha256"]:
            if size != entry["size"]:
                return _fail_result(
                    args.json, "malformed-entry",
                    "size %d disagrees with table size %d for patched hash" %
                    (size, entry["size"]),
                    kind=args.kind, path=target, sha256=sha, size=size)
            result = {
                "status": "already-patched",
                "kind": args.kind,
                "path": target,
                "sha256": sha,
                "size": size,
                "stock_sha256": entry["stock_sha256"],
                "patched_sha256": entry["patched_sha256"],
                "firmware": entry["firmware"],
                "validation": entry["validation"],
                "patches": len(entry["patches"]),
            }
            _emit(result, args.json)
            return 0

    entry = None
    for candidate in kind_info["entries"]:
        if sha == candidate["stock_sha256"]:
            entry = candidate
            break

    if entry is None:
        return _fail_result(
            args.json, "unknown-binary",
            "no patch-table entry matches kind %s sha256 %s" %
            (args.kind, sha),
            kind=args.kind, path=target, sha256=sha, size=size,
            hint=DOCS10_HINT)

    if size != entry["size"]:
        return _fail_result(
            args.json, "malformed-entry",
            "size %d disagrees with table size %d for stock hash" %
            (size, entry["size"]),
            kind=args.kind, path=target, sha256=sha, size=size)

    work = bytearray(data)
    patched_sites = 0
    already_sites = 0
    try:
        for patch in entry["patches"]:
            offset = patch["offset"]
            expect = patch["expect"]
            patch_bytes = patch["patch"]
            cur = bytes(work[offset:offset + len(expect)])
            already_bytes = patch_bytes + expect[len(patch_bytes):]
            if cur == already_bytes:
                already_sites += 1
                continue
            if cur != expect:
                raise ApplyError(
                    "unexpected-bytes",
                    "%s at offset %d: got %s, want %s (or already %s)" %
                    (patch["name"], offset, cur.hex(), expect.hex(),
                     already_bytes.hex()))
            work[offset:offset + len(patch_bytes)] = patch_bytes
            patched_sites += 1
    except ApplyError as exc:
        return _fail_result(args.json, exc.error, exc.detail,
                            kind=args.kind, path=target, sha256=sha, size=size)

    if len(work) != entry["size"]:
        return _fail_result(
            args.json, "size-changed",
            "patched result size %d != expected %d" %
            (len(work), entry["size"]),
            kind=args.kind, path=target, sha256=sha, size=size)

    new_sha = hashlib.sha256(bytes(work)).hexdigest()
    if new_sha != entry["patched_sha256"]:
        return _fail_result(
            args.json, "patched-sha256-mismatch",
            "patched sha256 %s != expected %s" %
            (new_sha, entry["patched_sha256"]),
            kind=args.kind, path=target, sha256=sha, size=size)

    status = "would-patch"
    if apply_mode:
        try:
            _atomic_write(target, bytes(work), st)
        except OSError as exc:
            return _fail_result(
                args.json, "write-error",
                "cannot replace %s: %s" % (target, exc),
                kind=args.kind, path=target, sha256=sha, size=size)
        status = "patched"

    result = {
        "status": status,
        "mode": "apply" if apply_mode else "dry-run",
        "kind": args.kind,
        "path": target,
        "sha256": sha,
        "size": size,
        "stock_sha256": entry["stock_sha256"],
        "patched_sha256": new_sha,
        "firmware": entry["firmware"],
        "validation": entry["validation"],
        "patches": len(entry["patches"]),
        "patched_sites": patched_sites,
        "already_patched_sites": already_sites,
    }
    _emit(result, args.json)
    return 0


if __name__ == "__main__":
    sys.exit(main())
