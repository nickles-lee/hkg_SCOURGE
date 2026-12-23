#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Regenerate or verify the schema-2 proxy manifest."""
from __future__ import annotations
import argparse
import hashlib
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PAYLOAD = ROOT / "out/usb/payload"
MANIFEST = ROOT / "manifest.json"

FILES = [
    ("bin/scourge-proxy",
     "/app/share/scourge/packages/proxy/bin/scourge-proxy", 0o755),
    ("systemd/scourge-proxy.service",
     "/etc/systemd/system/scourge-proxy.service", 0o644),
]


def digest(path: Path) -> tuple[str, int]:
    data = path.read_bytes()
    return hashlib.sha256(data).hexdigest(), len(data)


def build_manifest() -> dict:
    subprocess.run(["sh", str(ROOT / "scripts/build_payload.sh")], check=True,
                   stdout=subprocess.DEVNULL)
    staged = {p.relative_to(PAYLOAD).as_posix()
              for p in PAYLOAD.rglob("*") if p.is_file()}
    expected = {p for p, _, _ in FILES}
    if staged != expected:
        raise SystemExit("unexpected staged files: "
                         f"missing={sorted(expected - staged)} extra={sorted(staged - expected)}")
    payload, files = [], []
    for payload_path, destination, mode in FILES:
        sha, size = digest(PAYLOAD / payload_path)
        payload.append({"path": payload_path, "sha256": sha, "size": size})
        files.append({
            "payload": payload_path, "destination": destination,
            "sha256": sha, "size": size, "mode": mode, "uid": 0, "gid": 0,
            "prior": {"kind": "absent"},
        })
    return {
        "schema": 2,
        "id": "proxy",
        "version": "0.1.0",
        "lineage": "scourge.proxy",
        "display_name": "SCOURGE Egress Proxy",
        "description": "Loopback HTTP CONNECT and SOCKS5 egress proxy bound to approved car interfaces.",
        "class": "runtime",
        "scope": "package",
        "firmware": ["NE_E.EUR.S5W_L.001.001.260128"],
        "arch": ["x86_64"],
        "manager_min": "0.8.0",
        "protected": False,
        "removable": True,
        "requires_reboot": False,
        "default_install": False,
        "payload": payload,
        "files": files,
        "operations": [],
        "services": [{
            "unit": "scourge-proxy.service",
            "enable": True,
            "start": "try",
            "listen": [
                {
                    "protocol": "tcp", "address": "127.0.0.1",
                    "port": 18080, "scope": "loopback",
                },
                {
                    "protocol": "tcp", "address": "127.0.0.1",
                    "port": 18081, "scope": "loopback",
                },
            ],
        }],
        "permissions": {"micom": []},
        "data": [],
        "relations": {
            "provides": [{"name": "scourge.proxy", "version": 1}],
            "requires": [],
            "conflicts": [],
            "replaces": [],
        },
        "system_changes": [],
        "adopt": [],
        "ui": {"tiles": [], "contributions": []},
        "validation": {
            "level": "wip",
            "facets": [
                "host unit and isolated-netns interface-egress tests",
                "manager plan/apply (offline)",
                "vendor-kernel and parked-car validation pending",
            ],
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--write", action="store_true")
    args = ap.parse_args()
    generated = build_manifest()
    if args.write:
        MANIFEST.write_text(json.dumps(generated, indent=2) + "\n")
        print(f"wrote {MANIFEST}")
        return 0
    if not MANIFEST.is_file():
        raise SystemExit(f"committed manifest missing: {MANIFEST}")
    if json.loads(MANIFEST.read_text()) != generated:
        raise SystemExit("proxy manifest does not match the built payload")
    print("proxy manifest is reproducible from the built payload")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
