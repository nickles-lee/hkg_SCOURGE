# `packages/install` — implementation contract (WIP, issue #20)

Status: **WIP / offline + VM only; not car-validated.** This file is the
coordination contract for the cross-jailbreak installer work described in
`docs/40-foreign-jailbreak-install.md`. It records exact paths and interfaces
so the installer, patch table and VM scenarios stay in sync. Nothing here is
a car instruction.

## Layout

```
packages/install/
  README.md                         usage + status (no car claim)
  CONTRACT.md                       this file
  minimal-set.json                  components + tiers
  scripts/
    scourge-bootstrap.sh            single idempotent entry point (POSIX sh)
    install-network.sh              headless networking component
    build_payload.sh                assemble out/usb stick tree
    build_vm_payload.sh             assemble out/vm payload for tools/vm
  tests/
    test_bootstrap.sh               host fixture tests (POSIX sh)
    fixtures/                       synthetic binaries/tables (no OEM bytes)
  out/                              gitignored build output
packages/sigless/
  README.md
  patch_table.json                  schema 2 multi-version patch table
  scripts/apply_patch.py            hash-dispatched binary applier (stdlib python3)
  scripts/apply_patch.sh            POSIX-sh binary applier (on-unit)
  scripts/apply_smack.sh            POSIX-sh DeSMACK applier (on-unit; no Park dependency)
  scripts/build_patch_table.py      generator from payload/patch_validators.py
  scripts/build_smack_table.py      generator from update_gates.json smack_permissive
  tests/test_apply_patch.py         host tests
  tests/test_apply_smack.py         DeSMACK applier tests
tools/vm/scenarios/
  foreign-sinon.json
  foreign-eris.json
  foreign-usb2root.json
  foreign-ndg.json
  foreign-native.json
  foreign-unknown.json
  foreign-ndg-overlay.json
  foreign-desmack.json
tools/vm/probes/foreign-install.sh  parameterised by FOREIGN_PLATFORM
tools/vm/tests/test_foreign_install.py
```

## Stick layout (`build_payload.sh` → `out/usb/`)

```
run_stuff.sh                        native SCOURGE wrapper -> payload/install/scourge-bootstrap.sh
payload.sh                          SINON/ERIS wrapper -> payload/install/scourge-bootstrap.sh
launchers/usb2root-payload.sh       helper with scourge_start() for usb2root poc.sh payload()
README.txt
manifest.md5                        md5 of every file under payload/
payload/
  install/
    scourge-bootstrap.sh
    install-network.sh
  bin/                              manager binaries (scourge-pkg, scourged, scourge-launch, scourge-term)
  systemd/                          scourged.service, scourge-term.service
  sigless/apply_patch.sh           on-unit binary applier (POSIX sh; vendor rootfs has no python3)
  sigless/apply_patch.py           host/tooling applier (stdlib python3)
  sigless/patch_table.json         authoritative schema-2 table
  sigless/patch_table.tsv          generated shell-friendly table (same data)
  sigless/apply_smack.sh           on-unit DeSMACK applier (POSIX sh; no manager/Park dependency)
  sigless/smack_table.tsv          generated from update_gates.json smack_permissive
  loader/run_stuff_loader.sh
  loader/updater_guard.sh
  loader/initial-root-failsafe.service
  network/bin/wifi_daemon
  network/bin/dropbearmulti
  network/systemd/wifi-daemon.service
  update_gates.json                 generated gates (required; manager unit reads it at /app/share/scourge/update_gates.json)
```

`run_stuff.sh` / `payload.sh` are tiny wrappers: derive `STICK_DIR` from
`$0`/`USB_DIR`, set `SCOURGE_PAYLOAD_DIR="$STICK_DIR/payload"`, and `exec
/bin/sh "$STICK_DIR/payload/install/scourge-bootstrap.sh" "$@"`. The
bootstrap verifies `manifest.md5` before touching the target:
`STICK_DIR="$(dirname "$PAYLOAD_DIR")"`, `(cd "$STICK_DIR" && md5sum -c
manifest.md5)`; a missing manifest is a stop. If the manifest is absent but
`$PAYLOAD_DIR/manifest.md5` exists, verify there instead.

## `scourge-bootstrap.sh` interface

CLI: `scourge-bootstrap.sh [--action install|verify|uninstall]
[--scope minimal|additive] [--platform auto|native|sinon|eris|usb2root|ndg|unknown]
[--payload DIR] [--result FILE] [--dry-run] [--help]`

Defaults/env:

| Variable | Default | Meaning |
|---|---|---|
| `SCOURGE_FS_ROOT` | `/` | target filesystem root for binaries/passwd/etc. |
| `SCOURGE_RW_BASE` | `$SCOURGE_FS_ROOT/rw_data` | writable state base (`/rw_data` on car) |
| `SCOURGE_ROOT` | `$SCOURGE_RW_BASE/scourge` | manager state root |
| `SCOURGE_BIN_DIR` | `$SCOURGE_FS_ROOT/app/share/scourge/bin` | manager binaries |
| `SCOURGE_ETC_DIR` | `$SCOURGE_FS_ROOT/etc/systemd/system` | units + enables |
| `SCOURGE_INIT_ROOT_DIR` | `$SCOURGE_FS_ROOT/etc/initial_root` | loader fallback |
| `SCOURGE_PAYLOAD_DIR` | `$(dirname "$0")/..` | payload root |
| `SCOURGE_RESULT_FILE` | `$USB_DIR/run_stuff_result.txt` or `$STICK_DIR/run_stuff_result.txt` | result file |
| `SCOURGE_PATCH_TABLE` | `$PAYLOAD_DIR/sigless/patch_table.tsv` | schema-2 table (shell TSV for the on-unit applier) |
| `SCOURGE_NO_SYSTEMD` | unset | `1` = never call systemctl |
| `SCOURGE_NO_REMOUNT` | unset | `1` = never remount (fixture roots) |
| `SCOURGE_DRY_RUN` | unset | `1` = same as `--dry-run` |

### Platform detection (order)

1. `--platform`/`SCOURGE_PLATFORM` override (validated).
2. `native`: `$FS/etc/initial_root/run_stuff_loader.sh` or
   `$FS/etc/systemd/system/initial-root-failsafe.service` exists.
3. `sinon`: `$FS/etc/systemd/system/sinon.service` or
   `$FS/app/share/sinon/sinon` exists (from SINON installer source).
4. `eris`: `$FS/etc/systemd/system/eris.service` or
   `$FS/app/share/eris/eris` exists (from ERIS installer source; shares the
   root-level `payload.sh` entry contract with SINON, with `# ERIS SMACK
   OVERRIDE` + `bringup-switch` treated as permissive verify-only).
5. `usb2root`: `$RW_BASE/om/boot.sh` or `$RW_BASE/om` exists (usb2root's
   bootstrap copies `poc.sh` to `/rw_data/om/boot.sh`).
6. NDG markers (coexistence only): `$FS/tmp/.ndg_car.conf`,
   `$FS/tmp/.ndg_settings.conf`, or `NDG_LAUNCHER` env. If **only** NDG
   markers are present → platform `ndg`, write `status=FAIL`,
   `error=ndg-coexistence-only`, exit 1, **write nothing**. If an underlying
   jailbreak is detected and NDG markers are also present, set
   `coexistence=ndg`, skip the networking component (wlan0/wpa_supplicant/SSH
   conflict), emit `warning=ndg-wifi-conflict`, continue the rest.
6. Otherwise `unknown`: write `status=FAIL`, `error=unknown-platform`, exit 1,
   write nothing.

### Gate tiers (`--scope`)

- `additive`: Tier C only (manager, loader, networking). Tier B components
  recorded `skipped-by-scope`.
- `minimal` (default): Tier C + Tier B. Tier B is preflighted **before any
  write**; any unknown hash stops with `status=FAIL`, `error=tier-b-unknown-binary`,
  naming kind, path, sha256 and the docs/10 derivation hint.
- Tier B = `packages/sigless/scripts/apply_patch.sh` + `patch_table.tsv` over
  the four updater/launcher binaries (`launcher`, `appupgrade`, `scomo`,
  `dmclient`), plus DeSMACK via `packages/sigless/scripts/apply_smack.sh` +
  generated `smack_table.tsv` (from `update_gates.json` `smack_permissive`).
  Preflight covers both sigless and DeSMACK read-only before any target write
  (no target state dir created; no manager invocation; no Park/vehicle.json
  requirement or `SCOURGE_ASSUME_PARKED` bypass). If SMACK is already
  permissive via SINON or ERIS (`$FS/etc/smack_setup.sh` contains
  `# SINON SMACK OVERRIDE` / `# ERIS SMACK OVERRIDE` and `bringup-switch`),
  DeSMACK is verify-only (`desmack=sinon-permissive-verify-only` /
  `eris-permissive-verify-only`, `sigfree=verify-only`) and no SMACK write
  happens. Otherwise `apply_smack.sh --table "$PAYLOAD_DIR/sigless/smack_table.tsv"
  --fs-root "$FS_ROOT"` validates provisioned stock hash/anchors/flag content
  read-only, and `--apply` performs the replacements + creates
  `/etc/smack_permissive` (flag-state valid anchors are verify-only:
  `desmack=already-permissive`). The manager binaries are installed for
  post-install package management; the bootstrap does not call manager
  `apply-builtin sigfree` (whose Park gate has no vehicle-state provider on a
  fresh foreign root).

### Actions

- `install`: verify manifest → detect → preflight Tier B → remount rw if
  needed (skip when `SCOURGE_NO_REMOUNT=1` or `FS_ROOT != /`) → install Tier C
  (manager bins/units/gates, run_stuff loader + unit + enable symlink,
  networking unless NDG conflict) → apply Tier B → write receipt
  `$SCOURGE_ROOT/receipts/bootstrap.json` → restore prior ro state → write
  result. `--dry-run` performs manifest/detect/preflight and writes only the
  result (nothing on target).
- `verify`: read-only; verify installed files match payload hashes and report
  per-component lines (`manager=OK`, `run_stuff_loader=OK`,
  `networking=OK|skipped-ndg-conflict|FAIL`, `sigless=OK|...`, `sigfree=...`);
  missing/mismatched installed artifacts fail (no false success; no
  `networking=absent` OK). `update_gates.json` is checked against the payload.
- `uninstall`: remove Tier C files/units/symlinks created by install (manager
  bins, units, loader, network unit + bins; preserve `/rw_data/wifi` user
  config); leave Tier B patches in place and record `patches=kept-protected`.
  Idempotent; status OK.

### Result lines (always explicit)

```
status=OK|FAIL
action=install|verify|uninstall|dry-run
platform=native|sinon|eris|usb2root|ndg|unknown
scope=minimal|additive
coexistence=none|ndg
tier_c=OK|FAIL
manager=OK|FAIL|skipped
networking=OK|skipped-ndg-conflict|skipped-by-scope|FAIL
run_stuff_loader=OK|FAIL|skipped
sigless=OK|FAIL|skipped-by-scope
sigfree=OK|verify-only|skipped-by-scope|FAIL
desmack=OK|already-permissive|sinon-permissive-verify-only|eris-permissive-verify-only|skipped-by-scope|FAIL
warnings=...
error=...
```

## `packages/sigless`

`patch_table.json` schema 2:

```json
{
  "schema": 2,
  "generated_by": "packages/sigless/scripts/build_patch_table.py",
  "kinds": {
    "launcher": {
      "label": "AppLauncher",
      "path": "/app/bin/AppLauncher",
      "entries": [
        {
          "stock_sha256": "<64 hex>",
          "patched_sha256": "<64 hex>",
          "size": 407720,
          "firmware": ["NE_E.EUR.S5W_L.001.001.260128"],
          "validation": "car-validated build-5 chain (docs/17); applier offline-only",
          "patches": [
            {"name": "FUN_00115b50", "offset": 88912,
             "expect_hex": "4157be1000000041", "patch_hex": "b801000000c3"}
          ]
        }
      ]
    }
  }
}
```

`apply_patch.py --table FILE --kind KIND [--binary PATH] [--fs-root DIR]
[--apply|--dry-run] [--json]`:

- read-only by default; `--apply` writes.
- dispatch by `(kind, sha256(binary))`.
- already matches `patched_sha256` → `status=already-patched`, exit 0.
- matches `stock_sha256` → verify each `expect_hex` (or already `patch_hex`),
  compute patched sha and require `patched_sha256`; `--apply` writes a new
  inode in the same directory, preserves mode/uid/gid and best-effort SMACK
  xattrs, renames over target, fsyncs.
- no match → `status=FAIL`, `error=unknown-binary`, print kind, path, sha256,
  size and docs/10 hint; exit 1.
- malformed table/entry/patch offset → fail closed, exit 1.

`build_patch_table.py --out FILE [--tsv FILE]` generates the JSON table from
`payload/patch_validators.py` (KINDS) and `config/firmware_locks.env`; the
committed `patch_table.json` and `patch_table.tsv` must match its output
(parity test). The TSV is the on-unit format:

```
KIND\t<kind>\t<label>\t<path>
ENTRY\t<kind>\t<stock_sha256>\t<patched_sha256>\t<size>\t<firmware_csv>\t<validation>
PATCH\t<kind>\t<stock_sha256>\t<name>\t<offset>\t<expect_hex>\t<patch_hex>\t<patch_octal>
```

`apply_patch.sh --table FILE --kind KIND [--binary PATH] [--fs-root DIR]
[--apply|--dry-run]` is the **on-unit** applier (POSIX sh + sha256sum/od/dd/
cp/mv/getfattr/setfattr, same semantics as `apply_patch.py`: read-only default,
already-patched exit 0, stock hash verify expect/patch windows, patched sha
verify, new-inode + rename preserving mode/owner/SMACK, unknown hash exit 1
with kind/path/sha256/size/docs/10 hint, malformed table fail closed). The
vendor rootfs has no `python3`; the bootstrap must call `apply_patch.sh`.
`apply_patch.py` stays for host tooling/tests.

## VM scenarios (`tools/vm`)

- Register `foreign-sinon`, `foreign-eris`, `foreign-usb2root`, `foreign-ndg`,
  `foreign-native`, `foreign-unknown`, `foreign-ndg-overlay` and
  `foreign-desmack` in `SCENARIO_NAMES` (`tools/vm/harness/config.py`) and
  dispatch them to `probes/foreign-install.sh` with
  `export FOREIGN_PLATFORM=<name>`.
- Each scenario JSON: `requires: ["payload"]`, unique checks, valid contract,
  honest description ("fixture-state VM scenario, not a car test; NDG-only and
  unknown expect detect-and-refuse"). The VM lane uses the TEST-ONLY fixture
  manager stubs for `payload/bin`, but the non-permissive DeSMACK apply path
  (`foreign-desmack`) is the on-unit shell applier driven by fixture gates +
  generated `smack_table.tsv` (no manager apply-builtin/Park dependency).
- Probe mounts the payload stick (`/media/payload`, finds `install/README.txt`
  or `install/payload/install/scourge-bootstrap.sh`), builds a disposable
  fixture root under `/tmp/foreign-fixture` with synthetic binaries matching
  the fixture patch table, runs the real bootstrap, and emits
  `HARNESS_CHECK <check> PASS` for every declared check (and `HARNESS_FAIL`
  on failure). It must not claim car validation or policy claims.

Host test commands (run from repo root):

```sh
sh packages/install/tests/test_bootstrap.sh
python3 -m unittest packages/sigless/tests/test_apply_patch.py packages/sigless/tests/test_apply_smack.py
(cd tools/vm && python3 -m unittest tests.test_foreign_install -q)
```
