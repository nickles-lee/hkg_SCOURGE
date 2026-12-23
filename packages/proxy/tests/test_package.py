#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Package-contract checks for the schema-2 proxy runtime package."""
from __future__ import annotations
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    manifest = json.loads((ROOT / "manifest.json").read_text())
    assert manifest["schema"] == 2
    assert manifest["id"] == "proxy"
    assert manifest["lineage"] == "scourge.proxy"
    assert manifest["class"] == "runtime"
    assert manifest["scope"] == "package"
    provides = {(item["name"], item["version"]) for item in manifest["relations"]["provides"]}
    assert ("scourge.proxy", 1) in provides
    service = manifest["services"][0]
    assert service["unit"] == "scourge-proxy.service"
    listeners = {(item["protocol"], item["address"], item["port"], item["scope"])
                 for item in service["listen"]}
    assert listeners == {
        ("tcp", "127.0.0.1", 18080, "loopback"),
        ("tcp", "127.0.0.1", 18081, "loopback"),
    }
    unit = (ROOT / "artifacts/systemd/scourge-proxy.service").read_text()
    assert "ExecStart=/app/share/scourge/packages/proxy/bin/scourge-proxy" in unit
    assert "--listen 127.0.0.1:18080" in unit
    assert "--status-listen 127.0.0.1:18081" in unit
    destinations = {entry["destination"] for entry in manifest["files"]}
    assert "/app/share/scourge/packages/proxy/bin/scourge-proxy" in destinations
    assert "/etc/systemd/system/scourge-proxy.service" in destinations
    assert manifest["validation"]["level"] == "wip"
    print("PASS: proxy package contract")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
