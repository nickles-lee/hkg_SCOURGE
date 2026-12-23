# packages/install — cross-jailbreak installer (issue #20)

**Status: WIP — offline/host + VM fixture validation only. NOT car-validated.**
Nothing here is a supported install and nothing here claims car validation.
The supported car-validated path remains the stage-1 build-5 runbook
(docs/03–docs/05); this package does not change that. Per AGENTS.md rules 7/10,
every claim here is limited to what the host tests and VM fixtures actually
prove. Phase 5 (pin-policy codification in AGENTS.md / policy_check.py) is
deferred: until it lands, the universal pin rule stands and no tier-relaxed
behavior merges to main.

Implements `packages/install/CONTRACT.md` (authoritative interface) per the
plan in `docs/40-foreign-jailbreak-install.md`. Platform contract facts come
from the Phase 0 desk research in `docs/PLATFORM-CONTRACTS.md`.

## What it does

Brings the SCOURGE minimal set (see `minimal-set.json`) to a Gen5W_L car that
is already rooted by a foreign jailbreak, so the car can afterwards be managed
with `scourge-pkg` like a native SCOURGE car:

- **Tier C (additive, no firmware pin):** package manager binaries + units,
  the run_stuff failsafe loader (standing root door / recovery path), and
  headless networking (wifi_daemon + dropbear SSH + car account).
- **Tier B (patches system code, hash-gated):** sigless ELF patches over the
  four updater/launcher binaries (`launcher`, `appupgrade`, `scomo`,
  `dmclient`) via the POSIX-sh on-unit applier, plus DeSMACK handling.
  The vendor rootfs has **no python3**, so Tier B runs through
  `payload/sigless/apply_patch.sh` + `patch_table.tsv` (manifest verify is
  md5sum-only as well). `apply_patch.py` / `patch_table.json` ride along
  for host tooling only.
- **NDG is coexistence-only** (owner decision 2026-12-22): detect-and-refuse
  when NDG is the only launcher; skip networking with a warning when NDG runs
  on top of an underlying jailbreak.

## Platform detection (order per CONTRACT.md)

| Platform | Markers | Entry point on the stick | Source |
|---|---|---|---|
| `native` | `/etc/initial_root/run_stuff_loader.sh` or `/etc/systemd/system/initial-root-failsafe.service` | `run_stuff.sh` (USB automount / failsafe loader) | existing SCOURGE failsafe (docs/06) |
| `sinon` | `/etc/systemd/system/sinon.service` or `/app/share/sinon/sinon` | `payload.sh` (SINON runs root-level `payload.sh` as root) | SINON — gitlab.com/lu.cy/sinon (GPL-3.0-only), docs/40 §2.1, docs/PLATFORM-CONTRACTS.md |
| `eris` | `/etc/systemd/system/eris.service` or `/app/share/eris/eris` | `payload.sh` (ERIS runs root-level `payload.sh` as `/bin/sh <mount>/payload.sh` with the mount as cwd — same entry contract as SINON) | ERIS — gitlab.com/lu.cy/eris (GPL-3.0-only), legacy update-path sister project of SINON built on the usb2root exploit |
| `usb2root` | `/rw_data/om/boot.sh` or `/rw_data/om` | `launchers/usb2root-payload.sh` — source from poc.sh `payload()`, call `scourge_start <stick>` | usb2root — github.com/CloudPapi/gen5w-s5w_l-usb2root (no license, reference-only per docs/13), docs/40 §2.2 |
| `ndg` | `/tmp/.ndg_car.conf`, `/tmp/.ndg_settings.conf`, or `NDG_LAUNCHER` env | none — coexistence only | NDG — github.com/cohaolain/ndg (GPL-3.0-or-later), docs/40 §2.3 |
| `unknown` | none of the above | — | refuse: `error=unknown-platform`, no target writes |

NDG-only states refuse the install (`status=FAIL`,
`error=ndg-coexistence-only`, exit 1, no target writes). Underlying jailbreak
+ NDG markers → `coexistence=ndg`, networking skipped
(`networking=skipped-ndg-conflict`), `warnings=ndg-wifi-conflict`, the rest
installs.

Interpretation notes (where this README extends the contract text):

- The NDG-only / unknown-platform refusal applies to `install` (and
  `--dry-run`). `verify` is read-only and `uninstall` is cleanup of our own
  files, so both still run on undetectable platforms (the `platform=` line
  reports what was detected).
- After a successful install the failsafe files we installed are themselves
  `native` markers, so re-detection reports `platform=native` on later runs.
  The install receipt (`$SCOURGE_ROOT/receipts/bootstrap.json`) preserves the
  originally detected platform.

## Tier model

| Tier | Meaning | Gate |
|---|---|---|
| A | firmware image builds | full pin set in `config/firmware_locks.env` (unchanged) |
| B | patches system code (sigless patches, DeSMACK) | target sha256 must match a `packages/sigless` patch-table entry; **unknown hash = stop before any target write** (`error=tier-b-unknown-binary` naming kind/path/sha256 + docs/10 derivation hint) |
| C | additive (manager, loader, networking) | no firmware pin; package-owned paths only |

`--scope minimal` (default) = Tier C + Tier B, with Tier B preflighted
read-only **before any target write**. `--scope additive` = Tier C only;
Tier B components report `skipped-by-scope`.

DeSMACK: SMACK state is detected from the actual files — SINON state
requires BOTH `# SINON SMACK OVERRIDE` and `bringup-switch` in
`/etc/smack_setup.sh`; ERIS state requires `# ERIS SMACK OVERRIDE` +
`bringup-switch` (same override shape, different marker); flag state
requires the `/etc/smack_permissive`
file AND the full `/etc/smack_permissive` anchor path in `smack_setup.sh`
(a bare `smack_permissive` substring, e.g. in a comment, does not count).
For the SINON state DeSMACK is verify-only
(`desmack=sinon-permissive-verify-only`, `sigfree=verify-only`); for the
ERIS state likewise (`desmack=eris-permissive-verify-only`,
`sigfree=verify-only`) — the smack applier is never run and
`smack_setup.sh` is never written for either. For every
other state the bootstrap uses the hash-dispatched POSIX-sh DeSMACK
applier `payload/sigless/apply_smack.sh` with the generated table
`payload/sigless/smack_table.tsv` (built from `update_gates.json` at
stick build time by `packages/sigless/scripts/build_smack_table.py`):
read-only by default (`sh apply_smack.sh --table FILE --fs-root DIR`),
`--apply` to write. key=value output
`status=already-permissive|would-apply|applied|FAIL` (exit 0 for the
first three, 1 on FAIL with `error=` unknown-smack / unknown-flag /
desmack-unprovisioned / malformed-table / read-error / write-error). The
install runs `--apply`: `already-permissive` →
`desmack=already-permissive`, `sigfree=verify-only`; `applied` →
`desmack=OK`, `sigfree=OK`. The Tier B preflight runs the applier
read-only for every non-SINON/ERIS state and requires exit 0 with status
`already-permissive|would-apply|applied`; applier FAILs map to
`error=desmack-preflight-<error>` (e.g. `-unknown-smack`,
`-unknown-flag`, `-unprovisioned`) with detail — all before any target
write. **No manager invocation for DeSMACK** (third review): no Park gate,
no vehicle.json, no `SCOURGE_ASSUME_PARKED` — safe on a fresh foreign
root. Real manager binaries are still installed (Tier C) for post-install
package management.

## Layout

Repo:

```
packages/install/
  CONTRACT.md                 authoritative interface (do not edit here)
  README.md                   this file
  minimal-set.json            components + tiers
  docs/PLATFORM-CONTRACTS.md  Phase 0 desk research (other workstream)
  scripts/
    scourge-bootstrap.sh      single idempotent entry point (POSIX sh)
    install-network.sh        headless networking component (POSIX sh)
    build_payload.sh          assemble out/usb stick tree
    build_vm_payload.sh       assemble out/vm payload for tools/vm
  launchers/
    run_stuff.sh              native wrapper -> payload/install/scourge-bootstrap.sh
    payload.sh                SINON/ERIS wrapper -> payload/install/scourge-bootstrap.sh
    usb2root-payload.sh       scourge_start() helper for usb2root poc.sh
  tests/
    test_bootstrap.sh         host fixture tests (POSIX sh)
    fixtures/                 synthetic binaries/tables/stubs (TEST-ONLY)
  out/                        gitignored build output
```

Stick (`build_payload.sh` → `out/usb/`), per CONTRACT.md:

```
run_stuff.sh  payload.sh  launchers/usb2root-payload.sh  README.txt
manifest.md5                      md5 of every file under payload/
payload/
  install/{scourge-bootstrap.sh, install-network.sh}
  bin/{scourge-pkg, scourged, scourge-launch, scourge-term}
  systemd/{scourged.service, scourge-term.service}
  sigless/{apply_patch.sh, apply_patch.py, patch_table.tsv, patch_table.json,
          apply_smack.sh, smack_table.tsv}
  loader/{run_stuff_loader.sh, updater_guard.sh, initial-root-failsafe.service}
  network/bin/{wifi_daemon, dropbearmulti}
  network/systemd/wifi-daemon.service
  update_gates.json               MANDATORY manager gates (resolution chain in Build)
FIXTURES.txt                      only when synthetic fixtures were substituted
```

VM payload (`build_vm_payload.sh` → `out/vm/`), for the tools/vm
`foreign-*` scenarios:

```
out/vm/
  install/            copy of the out/usb stick tree; the probe mounts this at
                      /media/payload and finds install/README.txt +
                      install/payload/install/scourge-bootstrap.sh +
                      install/payload/sigless/apply_patch.sh
  install/FIXTURES.txt  TEST-ONLY marker (always written for the VM lane)
  fixtures/
    bin/<kind>.bin    synthetic stock binaries + unknown.bin; <kind> maps to
                      the KIND row target path in patch_table.tsv
    patch_table.tsv   fixture table matching bin/ (installed into
                      install/payload/sigless/ so probe binaries dispatch)
    patch_table.json  same data, schema-2 JSON (host tooling)
    smack_table.tsv   DeSMACK table regenerated from the fixture gates
    update_gates.json fixture schema-1 manager gates matching bin/
    gen_fixtures.py   deterministic generator (host python3)
    README.txt
  README.txt
```

The VM stick's `payload/sigless/patch_table.tsv`,
`payload/update_gates.json` and `payload/sigless/smack_table.tsv` are
replaced/regenerated from the fixture tables matching `fixtures/bin`
(smack_table.tsv is regenerated from the fixture gates with
`build_smack_table.py`), `payload/bin/` always carries the TEST-ONLY
fixture manager stubs from `tests/fixtures/manager-bin` (review finding E —
deterministic VM lane; package-management emulation only — DeSMACK runs
through the shell applier, never manager apply-builtin), and `manifest.md5`
is regenerated, so the stick is self-consistent for direct/host runs (the
tools/vm probe additionally overrides `SCOURGE_PATCH_TABLE` with its own
fixture table, which the bootstrap honors). Everything under `out/vm/` is
TEST-ONLY, never a car artifact; real manager behavior remains covered by
the manager/sigfree suites. All substitutions are recorded in
`install/FIXTURES.txt`.

## Build

```sh
# real stick (requires built manager binaries + packages/sigless with
# apply_patch.sh + patch_table.tsv + apply_smack.sh + build_smack_table.py;
# fails clearly listing missing inputs):
sh packages/install/scripts/build_payload.sh

# host/VM fixture stick (synthetic substitutes, recorded in FIXTURES.txt):
SCOURGE_ALLOW_SYNTHETIC=1 sh packages/install/scripts/build_payload.sh

# targeted overrides (each optional):
SCOURGE_MANAGER_BIN_DIR=... SCOURGE_MANAGER_UNIT_DIR=... \
SCOURGE_SIGLESS_DIR=... SCOURGE_LOADER_ROOT=... SCOURGE_NETWORK_DIR=... \
SCOURGE_UPDATE_GATES=... SCOURGE_OUT_DIR=... \
SCOURGE_SMACK_APPLIER=... SCOURGE_SMACK_BUILD=... \
  sh packages/install/scripts/build_payload.sh

# VM lane payload:
sh packages/install/scripts/build_vm_payload.sh
```

`update_gates.json` is MANDATORY on every stick: `scourged.service` sets
`Environment=SCOURGE_GATES=/app/share/scourge/update_gates.json` and scourged
serve refuses to start without it. `build_payload.sh` resolves it in order:
`SCOURGE_UPDATE_GATES` file → `config/update_gates.json` → TEST-ONLY fixture
gates (`tests/fixtures/sigless/update_gates.json`) when
`SCOURGE_ALLOW_SYNTHETIC=1` → `python3 tools/gen_update_gates.py --out <tmp>`
(offline binary-stub table; without `--stock-tar` the SMACK facet is
record-at-build, `provisioned: false`) → clear failure listing the remedies.
The bootstrap fails before any target write (`error=gates-missing`) when the
payload lacks it, installs it to `/app/share/scourge/update_gates.json`, and
`verify` requires the installed copy to match the payload.

`smack_table.tsv` is generated from the resolved gates on every build:
`build_payload.sh` resolves `apply_smack.sh` + `build_smack_table.py`
(explicit `SCOURGE_SMACK_APPLIER`/`SCOURGE_SMACK_BUILD` override →
`SCOURGE_SIGLESS_DIR/scripts/` → the real `packages/sigless/scripts/` →
clear failure) and runs `python3 build_smack_table.py --gates <gates> --out
<tmp>` (host python3 only; the unit runs the POSIX sh applier with the
generated table). The VM lane regenerates the table from the fixture gates.

## Usage (on the target)

Entry points: `run_stuff.sh` (native automount), `payload.sh` (SINON/ERIS
payload runner — both run root-level `payload.sh` as
`/bin/sh <mount>/payload.sh` with the mount as cwd),
`launchers/usb2root-payload.sh` (usb2root `scourge_start`), or directly:

```sh
sh payload/install/scourge-bootstrap.sh [--action install|verify|uninstall]
    [--scope minimal|additive] [--platform auto|native|sinon|eris|usb2root|ndg|unknown]
    [--payload DIR] [--result FILE] [--dry-run] [--help]
```

Environment (defaults per CONTRACT.md): `SCOURGE_FS_ROOT` (/),
`SCOURGE_RW_BASE` (`$FS_ROOT/rw_data`), `SCOURGE_ROOT`
(`$RW_BASE/scourge`), `SCOURGE_BIN_DIR`, `SCOURGE_ETC_DIR`,
`SCOURGE_INIT_ROOT_DIR`, `SCOURGE_PAYLOAD_DIR`, `SCOURGE_RESULT_FILE`,
`SCOURGE_PATCH_TABLE` (`$PAYLOAD_DIR/sigless/patch_table.tsv`),
`SCOURGE_SMACK_TABLE` (`$PAYLOAD_DIR/sigless/smack_table.tsv`),
`SCOURGE_PLATFORM`, `SCOURGE_NO_SYSTEMD`, `SCOURGE_NO_REMOUNT`,
`SCOURGE_DRY_RUN`, `SCOURGE_SYSTEMCTL` (test hook), `USB_DIR`,
`NDG_LAUNCHER`.

Flow (`install`): verify manifest → detect platform → require payload
`update_gates.json` (`error=gates-missing` before any write) → preflight
Tier B read-only (four sigless kinds PLUS DeSMACK coverage: the read-only
shell smack applier against `smack_table.tsv` for every non-SINON/ERIS state —
`error=desmack-preflight-*` before any target write, purely read-only) →
remount rw if needed (skipped when `SCOURGE_NO_REMOUNT=1` or
`SCOURGE_FS_ROOT!=/`; restored ro via trap) → **DeSMACK first** (shell
applier `--apply`; `already-permissive` → verify-only, `applied` →
`desmack=OK`/`sigfree=OK`, FAIL → `error=desmack-apply`) → apply the
sigless patches → install Tier C (manager bins/units/gates, loader,
networking) → write receipt `$SCOURGE_ROOT/receipts/bootstrap.json` →
restore ro → write result. The DeSMACK → sigless → Tier C order (review
finding A) means a DeSMACK failure leaves no sigless/Tier C writes behind.
No manager invocation for DeSMACK (third review): no Park gate, no
vehicle.json, no manager state dir. (CONTRACT.md's ordering note is
reconciled by the coordinator.) `--dry-run` stops after preflight and
writes only the result (the read-only smack applier writes nothing).
A second `install` on an already-installed root reports `action=noop`
only when Tier C matches the payload, all four sigless kinds are patched,
and — for non-SINON/ERIS SMACK states — the read-only shell applier reports
`already-permissive`; the receipt is never trusted for DeSMACK, so a
deleted flag or reverted `smack_setup.sh` makes the install repair
instead of noop.

Result lines (always explicit): `status`, `action`, `platform`, `scope`,
`coexistence`, `tier_c`, `manager`, `networking`, `run_stuff_loader`,
`sigless`, `sigfree`, `desmack`, `warnings`, `error` (+ detail lines such as
`kind=`/`path=`/`sha256=`/`hint=` on Tier B stops, `patches=kept-protected`
on uninstall). Vocabulary extensions used here beyond the contract table,
all covered by the test suite: `action=noop` (idempotent re-install),
`action=dry-run` component lines report `skipped` (dry-run writes nothing;
`sigless=OK` there means *preflight passed*),
`desmack=pending`/`sigfree=pending` (dry-run on a non-permissive target),
`sigless=kept`/`sigfree=kept`/`desmack=kept` (uninstall leaves Tier B in
place). Verify never accepts missing networking files as OK: unless
`coexistence=ndg` (then `networking=skipped-ndg-conflict`), wifi_daemon,
dropbearmulti and wifi-daemon.service must be present and match the payload,
else `networking=FAIL` and `status=FAIL`. Verify also never trusts the
receipt for DeSMACK and never accepts shallow substrings: the SINON/ERIS
state requires the override marker AND `bringup-switch` in the actual
`smack_setup.sh`; every other state requires the read-only shell smack
applier to report `already-permissive` (→ `desmack=already-permissive`,
`sigfree=verify-only`), otherwise `desmack=FAIL`/`sigfree=FAIL` and
`status=FAIL`. The applier's
status words are accepted in all spellings (`already-patched`/`patched`/
`applied` = patched; `would-patch`/`would-apply` = stock) so either sigless
applier generation works.

`uninstall` remounts rw first (restored via the EXIT trap), then removes
only files byte-identical to the payload (proof of ownership); modified files
are kept with a `kept-modified-*` warning. Enable symlinks and the dropbear
applet symlinks are removed only when the unit/binary they point at was
actually removed by us; a `systemctl daemon-reload` failure sets
`status=FAIL`. It preserves `/rw_data/wifi` user config, manager
state/receipts, the car account entries, and all Tier B patches
(`patches=kept-protected`).

## Tests

```sh
sh packages/install/tests/test_bootstrap.sh     # host fixture checks
```

POSIX sh, no root, no network, no OEM bytes. Covers: detection
(native/sinon/eris/usb2root/ndg/unknown/override/env-marker), dry-run writes
nothing, minimal install on sinon + eris + native (all SMACK-permissive markers and
the shell smack applier apply path with no manager invocation and no
vehicle.json), idempotent
re-install (`action=noop`), verify, uninstall (Tier C removed, Tier B + user
config kept), unknown-binary stop before any target write, additive scope
despite unknown binary, NDG coexistence networking skip, manifest
mismatch/missing stops, network installer idempotency + account no-dup +
stick-root imports, `build_vm_payload` layout + end-to-end install from the
VM payload, synthetic-build FIXTURES.txt warning, fixture generator parity
(including `update_gates.json`), mandatory-gates layout/install/verify/
uninstall checks, DeSMACK preflight stops (unprovisioned gates; generator
fallback record-at-build; unknown flag content), verify-must-FAIL after deleting smack_permissive
or network files), noop-repair tests (deleted flag / reverted smack_setup.sh
re-install as action=install, not noop), tampered-smack_setup preflight
rejection with no target writes + verify FAIL (bare `smack_permissive`
comment substring), fixture stock smack_setup.sh sha256 parity with the
gates `stock_sha256`, uninstall keeps DeSMACK (flag + anchor survive),
kept-modified uninstall symlink preservation, enablement-failure aborts,
VM-lane non-permissive DeSMACK e2e (`foreign-desmack` scenario), and
integration with the real `packages/sigless` appliers (apply_patch.py/.sh,
apply_smack.sh) when present. All shell scripts also pass `sh -n`.

## Validation evidence (WIP)

- Host fixture suite: `sh packages/install/tests/test_bootstrap.sh` (322
  checks) and the sigless suites (44 tests, 1 host-permission skip for real
  `security.SMACK64`) pass.
- VM lab (vendor-kernel research profile, fixture-state synthetic roots —
  not a car test, no policy claim): `tools/vm` scenarios `foreign-sinon`,
  `foreign-eris`, `foreign-usb2root`, `foreign-native`, `foreign-ndg`,
  `foreign-unknown`, `foreign-ndg-overlay`, `foreign-desmack` all PASS
  (2026-12-23; run IDs 1798041428654124290, 1798041437045466699,
  1798041445436434956, 1798041453907444943, 1798041462422415720,
  1798041469828199519, 1798041477277384178, 1798041485387399083). They
  exercise the real bootstrap and shell appliers against synthetic
  post-jailbreak states; real SINON/ERIS/usb2root runtime behavior remains
  unproven. DeSMACK is the real on-unit shell applier
  (`apply_smack.sh` + generated `smack_table.tsv`) against fixture gates;
  manager binaries in the VM payload are fixture stubs (the bootstrap does
  not call manager `apply-builtin sigfree`).

## Known gaps / Phase 0 hardware questions (not proven in vitro)

- Write-access matrix per platform (docs/40 §4) is unconfirmed on hardware:
  whether `/etc/systemd/system` and `/app` writes persist across reboot and
  SINON updates; real remount semantics; SINON payload-runner timing.
- ERIS runtime behavior is unproven (Phase 0 car check needed): ERIS
  service/remount/persistence semantics, payload-runner timing, and whether
  the `# ERIS SMACK OVERRIDE` + `bringup-switch` override actually yields
  permissive SMACK on hardware. Detection and the verify-only DeSMACK path
  are contract-level only (markers + entry contract from the ERIS source,
  gitlab.com/lu.cy/eris, GPL-3.0-only).
- usb2root's `/rw_data/om/boot.sh` boot trigger is undocumented; the helper
  only calls the bootstrap contract.
- SMACK state after usb2root is unknown; sigfree's DeSMACK post-boot effect
  is still unmeasured even on native SCOURGE (docs/08 gate 6).
- `update_gates.json` is mandatory (review finding: scourged.service needs
  it). Gates and the sigless table derive from the same
  `payload/patch_validators.py` source, so their stock/patched hashes agree
  (the fixture gates match the fixture binaries the same way). On a
  non-permissive target the bootstrap runs the shell DeSMACK applier
  (`apply_smack.sh --apply` with `smack_table.tsv`) FIRST, then applies
  the sigless patches, then installs Tier C — a DeSMACK failure leaves no
  sigless/Tier C writes behind. No manager invocation for DeSMACK (third
  review: the real manager's apply-builtin enforces the Park gate, which
  fails on a fresh foreign root). The real `apply_smack.sh` /
  `build_smack_table.py` integration is exercised by the host suite when
  the packages/sigless files are present. Gates generated without
  `--stock-tar` are record-at-build (`provisioned: false`), so
  non-permissive installs honestly stop at the DeSMACK preflight until the
  owner provisions them.
- Enablement is fail-closed: `systemctl daemon-reload`/`enable` failures
  (or wants-symlink creation failures with `SCOURGE_NO_SYSTEMD=1`) abort the
  install instead of reporting success. `install-network.sh` applies the
  SMACK exec floor label `_` to wifi_daemon/dropbearmulti when smackfs is
  active (mirroring `packages/wifi`), failing on chsmack/label errors, and
  treats account-backup copy failures as fatal.
- `payload/loader/updater_guard.sh` is the legacy size-gated stub re-applier
  (build-5 pins); it no-ops on foreign binaries whose size does not match,
  but it is not the hash-dispatched mechanism — sigless is.
- The car account uses the shared product-default credential from
  `packages/wifi` (AGENTS.md: intended default, not a secret); override with
  `SCOURGE_CAR_HASH`. Account entries are left in passwd/shadow on uninstall
  (removal could lock out existing sessions).
- `verify` is file-based for Tier C and read-only-shell-applier-based for
  DeSMACK (non-SINON states); no manager protocol dependency remains.
- NDG coexistence on a real car (Phase 7) is untested; conflict detection
  covers wlan0/wpa_supplicant/SSH only.
- Tier B requires `sha256sum`, `od`, `dd`, `getfattr`, `setfattr`, `stat`,
  `cp`, `mv` on the target (the sigless on-unit applier's documented toolset;
  `getfattr` missing fails closed); the bootstrap itself needs only POSIX sh +
  `md5sum` + `cmp` + `grep`/`sed`/`tr` (no `awk`: busybox `awk -v` aborts on
  the vendor 260128 rootfs, found by the VM lane). The DeSMACK shell
  applier's on-unit toolset is documented in packages/sigless (POSIX sh +
  sha256sum/grep/printf plus mode/owner/xattr preservation tools).

## Provenance

First-party AGPL-3.0-only code; SPDX headers on every new .sh/.py file.
No OEM bytes, no third-party code: interop with SINON/ERIS/usb2root/NDG is at the
contract level only (file names, entry points, env vars) per docs/40 §8 and
docs/13. Fixtures under `tests/fixtures/` are deterministic synthetic data
generated by `tests/fixtures/gen_fixtures.py` (parity-checked in the test
suite). The fixture SMACK facet: stock `smack_setup.sh` is exactly 79 bytes
(`#!/bin/sh`, `# synthetic smack_setup.sh fixture (no OEM bytes)`,
`onlycap=Privileged`, each newline-terminated; sha256
`c7e4b88899233c454b741d48bf2f9fb384d99fe7a4f3b1cf63bca309a1c47a28` = the
fixture gates `smack_permissive.stock_sha256`), flag text
`scourge-fixture-flag`, and the applied anchor replaces the
`onlycap=Privileged` line with
`if [ -f /etc/smack_permissive ]; then :; fi`. The fixture manager stub
(`tests/fixtures/manager-bin/scourge-pkg`) is a generic logging stub only:
the bootstrap never invokes the manager for DeSMACK (third review), so the
stub exists purely as an installable payload bin and to prove via its call
log that no manager invocation happened. DeSMACK in tests runs through the
real `packages/sigless/scripts/apply_smack.sh` with the `smack_table.tsv`
generated from the fixture gates by the real `build_smack_table.py`.
