# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only

from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

VM = Path(__file__).resolve().parents[1]
if str(VM) not in sys.path:
    sys.path.insert(0, str(VM))

from harness.config import (SCENARIO_NAMES, load_profile, load_scenario,
                            scenario_command)
from harness.scenarios import validate_scenario

FOREIGN_SCENARIOS = {
    "foreign-sinon": "sinon",
    "foreign-usb2root": "usb2root",
    "foreign-ndg": "ndg",
    "foreign-native": "native",
    "foreign-unknown": "unknown",
    "foreign-ndg-overlay": "ndg-overlay",
    "foreign-desmack": "desmack",
    "foreign-eris": "eris",
}
PROBE = VM / "probes" / "foreign-install.sh"


class ForeignInstallScenarioTests(unittest.TestCase):
    def test_scenarios_are_registered_and_validate(self) -> None:
        declared_checks: list[str] = []
        for name, platform in FOREIGN_SCENARIOS.items():
            self.assertIn(name, SCENARIO_NAMES)
            scenario = load_scenario(name)
            self.assertEqual(scenario["name"], name)
            self.assertEqual(scenario["requires"], ["payload"])
            self.assertEqual(scenario["blockers"], {})
            self.assertTrue(scenario["checks"])
            self.assertEqual(validate_scenario(name, scenario, VM), [])
            description = scenario["description"].lower()
            self.assertIn("fixture-state", description)
            self.assertIn("not a car test", description)
            self.assertIn("no policy claim", description)
            self.assertNotIn("car-validated", description)
            self.assertNotIn("smack policy", description)
            if platform == "ndg":
                self.assertTrue(any("refuse" in check for check in scenario["checks"]))
            declared_checks.extend(scenario["checks"])
        self.assertEqual(len(declared_checks), len(set(declared_checks)))

    def test_scenario_commands_export_platform_and_embed_probe(self) -> None:
        probe_text = PROBE.read_text()
        for name, platform in FOREIGN_SCENARIOS.items():
            scenario = load_scenario(name)
            for profile_name in ("research", "conformance"):
                command = scenario_command(scenario, load_profile(profile_name))
                self.assertEqual(
                    command,
                    f"export FOREIGN_PLATFORM={platform}\n" + probe_text,
                )
                self.assertIn(f"FOREIGN_PLATFORM={platform}", command)
                syntax = subprocess.run(
                    ["bash", "-n"], input=command, text=True, capture_output=True)
                self.assertEqual(syntax.returncode, 0, syntax.stderr)

    def test_probe_emits_positive_and_failure_markers_for_declared_checks(self) -> None:
        script = PROBE.read_text()
        declared = set()
        for name in FOREIGN_SCENARIOS:
            declared.update(load_scenario(name)["checks"])
        for check in sorted(declared):
            self.assertIn(f"HARNESS_CHECK {check} PASS", script)
        emitted = set(re.findall(r"echo 'HARNESS_CHECK ([\w-]+) PASS'", script))
        self.assertEqual(emitted, declared)
        self.assertIn("HARNESS_FAIL", script)
        self.assertIn("HARNESS_BLOCKED foreign payload stick missing", script)

    def test_probe_runs_real_bootstrap_with_fixture_env(self) -> None:
        script = PROBE.read_text()
        for expected in (
            "/media/payload",
            "install/payload/install/scourge-bootstrap.sh",
            "install/README.txt",
            "/tmp/foreign-fixture",
            "SCOURGE_FS_ROOT=",
            "SCOURGE_RW_BASE=",
            "SCOURGE_BIN_DIR=",
            "SCOURGE_ETC_DIR=",
            "SCOURGE_INIT_ROOT_DIR=",
            "SCOURGE_NO_SYSTEMD=1",
            "SCOURGE_NO_REMOUNT=1",
            "SCOURGE_PATCH_TABLE=",
            "SCOURGE_RESULT_FILE=",
            "patch_table.tsv",
            "smack_table.tsv",
            "update_gates.json",
            "SCOURGE_FIXTURE_CALL_LOG=",
            "receipts/bootstrap.json",
            "POST_PLAT=native",
            '"schema": 2',
            r"KIND\t",
            r"ENTRY\t",
            r"PATCH\t",
            r"\114\103\110\122\120\101\124\061",
            "action=noop",
            "unknown-platform",
            "skipped-ndg-conflict",
            "ndg-wifi-conflict",
            "onlycap=Privileged",
            "scourge-fixture-flag",
            "desmack=pending",
            "desmack=OK",
            "sigfree=OK",
            "# ERIS SMACK OVERRIDE",
            "eris-permissive-verify-only",
            "rw/wifi/wifi_daemon",
            "rw/wifi/bin/dropbearmulti",
            "--action",
            "--dry-run",
            "install",
            "verify",
            "uninstall",
        ):
            self.assertIn(expected, script, expected)

    def test_probe_makes_no_validation_or_policy_claim(self) -> None:
        for name in FOREIGN_SCENARIOS:
            command = scenario_command(load_scenario(name), load_profile("research"))
            text = command.lower()
            self.assertNotIn("car-validated", text)
            self.assertNotIn("smack policy", text)


if __name__ == "__main__":
    unittest.main()
