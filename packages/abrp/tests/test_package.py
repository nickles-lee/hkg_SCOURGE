#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Package-contract checks for the schema-2 abrp runtime package."""
from __future__ import annotations
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    manifest = json.loads((ROOT / "manifest.json").read_text())
    assert manifest["schema"] == 2
    assert manifest["id"] == "abrp"
    assert manifest["version"] == "0.2.0"
    requires = {(item["name"], item["version"]) for item in manifest["relations"]["requires"]}
    assert ("scourge.power-telemetry", 1) in requires
    assert ("scourge.proxy", 1) in requires
    unit = (ROOT / "artifacts/systemd/abrp-forwarder.service").read_text()
    assert "scourge-proxy.service" in unit
    assert "power-telemetryd.service" in unit
    config = json.loads((ROOT / "artifacts/config.example.json").read_text())
    assert config["proxy_addr"] == "127.0.0.1:18080"
    print("PASS: abrp package contract")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
