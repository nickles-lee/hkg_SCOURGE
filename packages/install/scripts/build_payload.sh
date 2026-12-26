#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: build host tooling (assembles the stick tree; not run on the unit).
#
# build_payload.sh — assemble the out/usb stick tree per
# packages/install/CONTRACT.md.  Fails clearly when a required input is
# absent.  SCOURGE_ALLOW_SYNTHETIC=1 substitutes the clearly-marked TEST-ONLY
# fixtures under tests/fixtures/ for missing binary inputs (host/VM test
# builds only, never a car artifact) and records them in FIXTURES.txt.
#
# Input overrides (all optional):
#   SCOURGE_OUT_DIR          output root (default packages/install/out)
#   SCOURGE_MANAGER_BIN_DIR  dir with scourge-pkg/scourged/scourge-launch/
#                            scourge-term (default packages/manager/out/bin)
#   SCOURGE_MANAGER_UNIT_DIR dir with scourged.service + scourge-term.service
#                            (default packages/manager/release/systemd)
#   SCOURGE_SIGLESS_DIR      packages/sigless layout: scripts/apply_patch.sh,
#                            scripts/apply_patch.py, scripts/apply_smack.sh,
#                            scripts/build_smack_table.py, patch_table.tsv,
#                            patch_table.json (default packages/sigless;
#                            apply_smack.sh / build_smack_table.py fall back
#                            to the real packages/sigless when a fixture dir
#                            lacks them)
#   SCOURGE_SMACK_APPLIER    explicit apply_smack.sh override
#   SCOURGE_SMACK_BUILD      explicit build_smack_table.py override (host py3)
#   SCOURGE_LOADER_ROOT      rootfs-style tree with etc/initial_root/... and
#                            etc/systemd/system/initial-root-failsafe.service
#                            (default payload/rootfs)
#   SCOURGE_NETWORK_DIR      dir with bin/wifi_daemon, bin/dropbearmulti,
#                            systemd/wifi-daemon.service (defaults:
#                            packages/wifi/src/wifi_daemon,
#                            packages/wifi/bin/dropbearmulti,
#                            packages/wifi/artifacts/systemd/wifi-daemon.service)
#   SCOURGE_UPDATE_GATES     update_gates.json to include (MANDATORY input;
#                            resolution: this env, else config/update_gates.json,
#                            else fixture gates when SCOURGE_ALLOW_SYNTHETIC=1,
#                            else python3 tools/gen_update_gates.py --out tmp)
#   SCOURGE_ALLOW_SYNTHETIC  1 = allow TEST-ONLY fixture substitutes
set -u

PKG_DIR=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
ROOT=$(CDPATH= cd -- "$PKG_DIR/../.." && pwd)
OUT_DIR=${SCOURGE_OUT_DIR:-$PKG_DIR/out}
USB=${SCOURGE_USB_DIR:-$OUT_DIR/usb}
FIXTURES=$PKG_DIR/tests/fixtures
ALLOW_SYNTHETIC=${SCOURGE_ALLOW_SYNTHETIC:-0}

MANAGER_BIN_DIR=${SCOURGE_MANAGER_BIN_DIR:-$ROOT/packages/manager/out/bin}
MANAGER_UNIT_DIR=${SCOURGE_MANAGER_UNIT_DIR:-$ROOT/packages/manager/release/systemd}
SIGLESS_DIR=${SCOURGE_SIGLESS_DIR:-$ROOT/packages/sigless}
LOADER_ROOT=${SCOURGE_LOADER_ROOT:-$ROOT/payload/rootfs}
NETWORK_DIR=${SCOURGE_NETWORK_DIR:-}
UPDATE_GATES=${SCOURGE_UPDATE_GATES:-}

MISSING=0
SYNTHETIC=
note_synthetic() {
    SYNTHETIC="${SYNTHETIC}$1
"
    printf 'build_payload: synthetic fixture in use: %s\n' "$1" >&2
}
missing() {
    printf 'build_payload: MISSING required input: %s\n' "$1" >&2
    MISSING=1
}
RESOLVED=
resolve() { # $1 real path, $2 fixture path (may be empty), $3 description
    RESOLVED=
    if [ -f "$1" ]; then
        RESOLVED=$1
        return 0
    fi
    if [ "$ALLOW_SYNTHETIC" = 1 ] && [ -n "${2:-}" ] && [ -f "$2" ]; then
        note_synthetic "$3"
        RESOLVED=$2
        return 0
    fi
    missing "$3 (expected: $1)"
    return 0
}

# ---------- phase 1: resolve every input ----------
resolve "$PKG_DIR/scripts/scourge-bootstrap.sh" "" "install script scourge-bootstrap.sh"; BOOTSTRAP_SRC=$RESOLVED
resolve "$PKG_DIR/scripts/install-network.sh" "" "install script install-network.sh"; NETWORK_SRC=$RESOLVED
resolve "$PKG_DIR/launchers/run_stuff.sh" "" "wrapper run_stuff.sh"; RUNSTUFF_SRC=$RESOLVED
resolve "$PKG_DIR/launchers/payload.sh" "" "wrapper payload.sh"; PAYLOADSH_SRC=$RESOLVED
resolve "$PKG_DIR/launchers/usb2root-payload.sh" "" "wrapper usb2root-payload.sh"; USB2ROOT_SRC=$RESOLVED

MB_PKG=; MB_DAEMON=; MB_LAUNCH=; MB_TERM=
for b in scourge-pkg scourged scourge-launch scourge-term; do
    resolve "$MANAGER_BIN_DIR/$b" "$FIXTURES/manager-bin/$b" "manager bin $b"
    eval "MB_$b=$RESOLVED" 2>/dev/null || true
    case $b in
        scourge-pkg)    MB_PKG=$RESOLVED ;;
        scourged)       MB_DAEMON=$RESOLVED ;;
        scourge-launch) MB_LAUNCH=$RESOLVED ;;
        scourge-term)   MB_TERM=$RESOLVED ;;
    esac
done
resolve "$MANAGER_UNIT_DIR/scourged.service" "" "manager unit scourged.service"; MU_SCOURGED=$RESOLVED
resolve "$MANAGER_UNIT_DIR/scourge-term.service" "" "manager unit scourge-term.service"; MU_TERM=$RESOLVED

SIG_SH_REAL=$SIGLESS_DIR/scripts/apply_patch.sh
[ -f "$SIG_SH_REAL" ] || SIG_SH_REAL=$SIGLESS_DIR/apply_patch.sh
resolve "$SIG_SH_REAL" "$FIXTURES/sigless/scripts/apply_patch.sh" "on-unit applier apply_patch.sh"; SIG_SH=$RESOLVED
SIG_PY_REAL=$SIGLESS_DIR/scripts/apply_patch.py
[ -f "$SIG_PY_REAL" ] || SIG_PY_REAL=$SIGLESS_DIR/apply_patch.py
if [ -f "$SIG_PY_REAL" ]; then SIG_PY=$SIG_PY_REAL; else SIG_PY=; fi
resolve "$SIGLESS_DIR/patch_table.tsv" "$FIXTURES/sigless/patch_table.tsv" "patch table patch_table.tsv"; SIG_TSV=$RESOLVED
if [ -f "$SIGLESS_DIR/patch_table.json" ]; then
    SIG_JSON=$SIGLESS_DIR/patch_table.json
elif [ "$ALLOW_SYNTHETIC" = 1 ] && [ -f "$FIXTURES/sigless/patch_table.json" ]; then
    note_synthetic "patch table patch_table.json"
    SIG_JSON=$FIXTURES/sigless/patch_table.json
else
    SIG_JSON=
fi

# DeSMACK shell applier + table generator (third review: the bootstrap no
# longer invokes manager apply-builtin — no Park/vehicle-state dependency).
# Resolution: explicit env override -> SCOURGE_SIGLESS_DIR scripts -> the real
# packages/sigless scripts -> (applier only) fixture copy when synthetic.
SIG_SMACK_SH=${SCOURGE_SMACK_APPLIER:-}
if [ -z "$SIG_SMACK_SH" ]; then
    SIG_SMACK_SH=$SIGLESS_DIR/scripts/apply_smack.sh
    [ -f "$SIG_SMACK_SH" ] || SIG_SMACK_SH=$ROOT/packages/sigless/scripts/apply_smack.sh
fi
resolve "$SIG_SMACK_SH" "$FIXTURES/sigless/scripts/apply_smack.sh" "on-unit smack applier apply_smack.sh"; SIG_SMACK_SH=$RESOLVED
SIG_SMACK_BUILD=${SCOURGE_SMACK_BUILD:-}
if [ -z "$SIG_SMACK_BUILD" ]; then
    SIG_SMACK_BUILD=$SIGLESS_DIR/scripts/build_smack_table.py
    [ -f "$SIG_SMACK_BUILD" ] || SIG_SMACK_BUILD=$ROOT/packages/sigless/scripts/build_smack_table.py
fi
if [ ! -f "$SIG_SMACK_BUILD" ]; then
    missing "smack table generator build_smack_table.py (expected under SCOURGE_SIGLESS_DIR/scripts or packages/sigless/scripts; or set SCOURGE_SMACK_BUILD)"
    SIG_SMACK_BUILD=
fi

resolve "$LOADER_ROOT/etc/initial_root/run_stuff_loader.sh" "" "loader run_stuff_loader.sh"; LD_LOADER=$RESOLVED
resolve "$LOADER_ROOT/etc/initial_root/updater_guard.sh" "" "loader updater_guard.sh"; LD_GUARD=$RESOLVED
resolve "$LOADER_ROOT/etc/systemd/system/initial-root-failsafe.service" "" "loader initial-root-failsafe.service"; LD_UNIT=$RESOLVED

NW_DAEMON_REAL=
NW_DROP_REAL=
NW_UNIT_REAL=
if [ -n "$NETWORK_DIR" ]; then
    NW_DAEMON_REAL=$NETWORK_DIR/bin/wifi_daemon
    NW_DROP_REAL=$NETWORK_DIR/bin/dropbearmulti
    NW_UNIT_REAL=$NETWORK_DIR/systemd/wifi-daemon.service
fi
[ -n "$NW_DAEMON_REAL" ] || NW_DAEMON_REAL=$ROOT/packages/wifi/src/wifi_daemon
[ -n "$NW_DROP_REAL" ] || NW_DROP_REAL=$ROOT/packages/wifi/bin/dropbearmulti
if [ -z "$NW_UNIT_REAL" ] || [ ! -f "$NW_UNIT_REAL" ]; then
    NW_UNIT_REAL=$ROOT/packages/wifi/artifacts/systemd/wifi-daemon.service
fi
resolve "$NW_DAEMON_REAL" "$FIXTURES/network/bin/wifi_daemon" "network bin wifi_daemon"; NW_DAEMON=$RESOLVED
resolve "$NW_DROP_REAL" "$FIXTURES/network/bin/dropbearmulti" "network bin dropbearmulti"; NW_DROP=$RESOLVED
resolve "$NW_UNIT_REAL" "" "network unit wifi-daemon.service"; NW_UNIT=$RESOLVED

# update_gates.json is MANDATORY: scourged.service sets
# Environment=SCOURGE_GATES=/app/share/scourge/update_gates.json and scourged
# serve refuses to start without it. Resolution order:
#   1. SCOURGE_UPDATE_GATES (explicit file)
#   2. config/update_gates.json (repo-generated real gates)
#   3. SCOURGE_ALLOW_SYNTHETIC=1 -> TEST-ONLY fixture gates
#   4. python3 tools/gen_update_gates.py --out <tmp> (offline binary-stub
#      table; SMACK facet is record-at-build without --stock-tar)
#   5. fail clearly
GATES_SRC=
GATES_TMP_DIR=
if [ -n "$UPDATE_GATES" ]; then
    resolve "$UPDATE_GATES" "" "update gates file (SCOURGE_UPDATE_GATES)"
    GATES_SRC=$RESOLVED
elif [ -f "$ROOT/config/update_gates.json" ]; then
    GATES_SRC=$ROOT/config/update_gates.json
elif [ "$ALLOW_SYNTHETIC" = 1 ] && [ -f "$FIXTURES/sigless/update_gates.json" ]; then
    note_synthetic "update gates update_gates.json"
    GATES_SRC=$FIXTURES/sigless/update_gates.json
else
    GATES_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/scourge-gates.XXXXXX" 2>/dev/null) || GATES_TMP_DIR=
    if [ -n "$GATES_TMP_DIR" ] && command -v python3 >/dev/null 2>&1 && \
       python3 "$ROOT/tools/gen_update_gates.py" --out "$GATES_TMP_DIR/update_gates.json" >/dev/null 2>&1 && \
       [ -f "$GATES_TMP_DIR/update_gates.json" ]; then
        GATES_SRC=$GATES_TMP_DIR/update_gates.json
        printf 'build_payload: generated offline gates via tools/gen_update_gates.py (SMACK facet record-at-build without --stock-tar)\n' >&2
    else
        missing "update gates (set SCOURGE_UPDATE_GATES, add config/update_gates.json, use SCOURGE_ALLOW_SYNTHETIC=1, or make python3 tools/gen_update_gates.py work)"
    fi
fi

# Generate smack_table.tsv from the resolved gates with the host generator
# (python3 is build-host only; the unit runs the POSIX sh applier with this
# table).  Required on every stick: the bootstrap's DeSMACK preflight/apply
# reads payload/sigless/smack_table.tsv.
SIG_SMACK_TSV=
SMACK_TMP_DIR=
if [ -n "$SIG_SMACK_BUILD" ] && [ -n "$GATES_SRC" ]; then
    if command -v python3 >/dev/null 2>&1; then
        SMACK_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/scourge-smack.XXXXXX" 2>/dev/null) || SMACK_TMP_DIR=
        if [ -n "$SMACK_TMP_DIR" ] && \
           python3 "$SIG_SMACK_BUILD" --gates "$GATES_SRC" --out "$SMACK_TMP_DIR/smack_table.tsv" >/dev/null 2>&1 && \
           [ -f "$SMACK_TMP_DIR/smack_table.tsv" ]; then
            SIG_SMACK_TSV=$SMACK_TMP_DIR/smack_table.tsv
        else
            missing "smack table generation failed (python3 $SIG_SMACK_BUILD --gates $GATES_SRC --out ...)"
        fi
    else
        missing "python3 on the build host (required to run build_smack_table.py)"
    fi
fi

# syntax gate on everything that will be executed from the stick
for s in "$BOOTSTRAP_SRC" "$NETWORK_SRC" "$RUNSTUFF_SRC" "$PAYLOADSH_SRC" \
         "$USB2ROOT_SRC" "$SIG_SH" "$SIG_SMACK_SH"; do
    [ -n "$s" ] || continue
    sh -n "$s" 2>/dev/null || { printf 'build_payload: syntax error in %s\n' "$s" >&2; MISSING=1; }
done

if [ "$MISSING" != 0 ]; then
    [ -z "$GATES_TMP_DIR" ] || rm -rf "$GATES_TMP_DIR"
    [ -z "$SMACK_TMP_DIR" ] || rm -rf "$SMACK_TMP_DIR"
    printf 'build_payload: aborting — required inputs missing.\n' >&2
    printf 'build_payload: for host/VM fixture builds set SCOURGE_ALLOW_SYNTHETIC=1\n' >&2
    printf 'build_payload: or point SCOURGE_MANAGER_BIN_DIR / SCOURGE_SIGLESS_DIR / SCOURGE_NETWORK_DIR at real inputs.\n' >&2
    exit 1
fi

# ---------- phase 2: assemble ----------
rm -rf "$USB"
mkdir -p "$USB/payload/install" "$USB/payload/bin" "$USB/payload/systemd" \
    "$USB/payload/sigless" "$USB/payload/loader" \
    "$USB/payload/network/bin" "$USB/payload/network/systemd" "$USB/launchers" \
    || { printf 'build_payload: cannot create %s\n' "$USB" >&2; exit 1; }

cp -f "$BOOTSTRAP_SRC" "$USB/payload/install/scourge-bootstrap.sh"
cp -f "$NETWORK_SRC" "$USB/payload/install/install-network.sh"
cp -f "$MB_PKG" "$USB/payload/bin/scourge-pkg"
cp -f "$MB_DAEMON" "$USB/payload/bin/scourged"
cp -f "$MB_LAUNCH" "$USB/payload/bin/scourge-launch"
cp -f "$MB_TERM" "$USB/payload/bin/scourge-term"
cp -f "$MU_SCOURGED" "$USB/payload/systemd/scourged.service"
cp -f "$MU_TERM" "$USB/payload/systemd/scourge-term.service"
cp -f "$SIG_SH" "$USB/payload/sigless/apply_patch.sh"
[ -z "$SIG_PY" ] || cp -f "$SIG_PY" "$USB/payload/sigless/apply_patch.py"
cp -f "$SIG_TSV" "$USB/payload/sigless/patch_table.tsv"
[ -z "$SIG_JSON" ] || cp -f "$SIG_JSON" "$USB/payload/sigless/patch_table.json"
cp -f "$SIG_SMACK_SH" "$USB/payload/sigless/apply_smack.sh" \
    || { printf 'build_payload: cannot copy apply_smack.sh\n' >&2; exit 1; }
cp -f "$SIG_SMACK_TSV" "$USB/payload/sigless/smack_table.tsv" \
    || { printf 'build_payload: cannot copy smack_table.tsv\n' >&2; exit 1; }
cp -f "$LD_LOADER" "$USB/payload/loader/run_stuff_loader.sh"
cp -f "$LD_GUARD" "$USB/payload/loader/updater_guard.sh"
cp -f "$LD_UNIT" "$USB/payload/loader/initial-root-failsafe.service"
cp -f "$NW_DAEMON" "$USB/payload/network/bin/wifi_daemon"
cp -f "$NW_DROP" "$USB/payload/network/bin/dropbearmulti"
cp -f "$NW_UNIT" "$USB/payload/network/systemd/wifi-daemon.service"
cp -f "$GATES_SRC" "$USB/payload/update_gates.json" \
    || { printf 'build_payload: cannot copy update_gates.json\n' >&2; exit 1; }
[ -z "$GATES_TMP_DIR" ] || rm -rf "$GATES_TMP_DIR"
[ -z "$SMACK_TMP_DIR" ] || rm -rf "$SMACK_TMP_DIR"
cp -f "$RUNSTUFF_SRC" "$USB/run_stuff.sh"
cp -f "$PAYLOADSH_SRC" "$USB/payload.sh"
cp -f "$USB2ROOT_SRC" "$USB/launchers/usb2root-payload.sh"
chmod 0755 "$USB/run_stuff.sh" "$USB/payload.sh" \
    "$USB/launchers/usb2root-payload.sh" \
    "$USB/payload/install/scourge-bootstrap.sh" \
    "$USB/payload/install/install-network.sh" \
    "$USB/payload/sigless/apply_patch.sh" \
    "$USB/payload/sigless/apply_smack.sh" \
    "$USB/payload/bin/scourge-pkg" "$USB/payload/bin/scourged" \
    "$USB/payload/bin/scourge-launch" "$USB/payload/bin/scourge-term" \
    "$USB/payload/loader/run_stuff_loader.sh" \
    "$USB/payload/loader/updater_guard.sh" \
    "$USB/payload/network/bin/wifi_daemon" \
    "$USB/payload/network/bin/dropbearmulti" 2>/dev/null || true

cat > "$USB/README.txt" <<EOF
SCOURGE cross-jailbreak installer stick (issue #20) — WIP
============================================================
Status: offline/host + VM fixture validation only.  NOT car-validated.
Nothing on this stick is a supported install; the car-validated path remains
the stage-1 build-5 runbook (docs/03-docs/05).

Entry points (pick the one for the jailbreak on the car):
  run_stuff.sh                  native SCOURGE USB automount / failsafe loader
  payload.sh                    SINON payload runner (root-level payload.sh)
  launchers/usb2root-payload.sh usb2root helper: source from poc.sh payload()
                                and call scourge_start <stick-dir>
  payload/install/scourge-bootstrap.sh
                                direct: sh .../scourge-bootstrap.sh --help

The bootstrap verifies manifest.md5 (md5 of every file under payload/)
before touching the target, detects the platform, preflights the Tier B
hash gates, then installs the Tier C minimal set.  Tier B runs through the
POSIX sh appliers payload/sigless/apply_patch.sh (patch_table.tsv) and
payload/sigless/apply_smack.sh (smack_table.tsv, generated from
update_gates.json at build time) — no python3 on the unit and no manager
invocation for DeSMACK.  Result lines are written
to run_stuff_result.txt on the stick (or \$SCOURGE_RESULT_FILE / --result).

SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
SPDX-License-Identifier: AGPL-3.0-only
EOF

if [ -n "$SYNTHETIC" ]; then
    {
        echo "SYNTHETIC FIXTURES PRESENT — TEST-ONLY STICK, NEVER A CAR ARTIFACT"
        echo
        echo "The following inputs were substituted with tests/fixtures stubs:"
        printf '%s' "$SYNTHETIC"
    } > "$USB/FIXTURES.txt"
fi

( cd "$USB" && find payload -type f -print | LC_ALL=C sort | \
    while IFS= read -r f; do md5sum "$f"; done ) > "$USB/manifest.md5" \
    || { printf 'build_payload: cannot write manifest\n' >&2; exit 1; }

printf 'build_payload: wrote %s\n' "$USB"
( cd "$USB" && find . -type f -print | LC_ALL=C sort )
