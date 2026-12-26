#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# Host fixture tests for the issue #20 cross-jailbreak installer
# (packages/install).  POSIX sh, no root, no network, no OEM bytes: all
# binaries/tables are the synthetic fixtures under tests/fixtures/.
# Run from the repo root:  sh packages/install/tests/test_bootstrap.sh
set -u

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
PKG=$(CDPATH= cd -- "$HERE/.." && pwd)
ROOT=$(CDPATH= cd -- "$PKG/../.." && pwd)
FIX=$HERE/fixtures
SIGFIX=$FIX/sigless
TMP=$(mktemp -d "${TMPDIR:-/tmp}/scourge-install-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/logs" "$TMP/results"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$((PASS + FAIL))" "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'not ok %d - %s\n' "$((PASS + FAIL))" "$1"; }
check() { # $1 description, rest: command
    desc=$1
    shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else not_ok "$desc"; fi
}
has_line() { grep -qxF "$2" "$1" 2>/dev/null; }
has_kv() { grep -qF "$2" "$1" 2>/dev/null; }
lacks() { ! grep -qF "$2" "$1" 2>/dev/null; }
has_re() { grep -qE "$2" "$1" 2>/dev/null; }
OUT=
out_has() { printf '%s\n' "$OUT" | grep -qF "$1"; }

# real DeSMACK shell applier + table generator (packages/sigless; the env
# overrides let a scratch mock stand in before the real files land)
SMACK_SH=${SCOURGE_SMACK_APPLIER:-$ROOT/packages/sigless/scripts/apply_smack.sh}
SMACK_BUILD=${SCOURGE_SMACK_BUILD:-$ROOT/packages/sigless/scripts/build_smack_table.py}
smack_state() { # $1 root -> status= line of the read-only smack applier
    sh "$SMACK_SH" --table "$USB/payload/sigless/smack_table.tsv" \
        --fs-root "$1" 2>/dev/null | grep '^status=' | head -1
}

# ---------- fixture root helpers ----------
make_root() {
    mkdir -p "$1/etc/systemd/system" "$1/etc/initial_root" "$1/app/bin" \
        "$1/app/share" "$1/tmp" "$1/rw_data"
}
place_bins() { # $1 root — synthetic stock binaries at the KIND row paths
    cp "$SIGFIX/bin/launcher.bin" "$1/app/bin/AppLauncher"
    cp "$SIGFIX/bin/appupgrade.bin" "$1/app/bin/AppUpgrade"
    cp "$SIGFIX/bin/scomo.bin" "$1/app/bin/AppScomoDM"
    cp "$SIGFIX/bin/dmclient.bin" "$1/app/bin/AppDMClient"
}
mark_sinon() { : > "$1/etc/systemd/system/sinon.service"; }
mark_eris() { : > "$1/etc/systemd/system/eris.service"; }
mark_eris_runtime() { mkdir -p "$1/app/share/eris"; : > "$1/app/share/eris/eris"; }
mark_native() { : > "$1/etc/initial_root/run_stuff_loader.sh"; }
mark_usb2root() { mkdir -p "$1/rw_data/om"; : > "$1/rw_data/om/boot.sh"; }
mark_ndg() { : > "$1/tmp/.ndg_car.conf"; }
smack_sinon() { printf '# SINON SMACK OVERRIDE\n# check_label_final writes bringup-switch=1\n' > "$1/etc/smack_setup.sh"; }
smack_eris() { printf '# ERIS SMACK OVERRIDE\n# check_label_final writes bringup-switch=1\n' > "$1/etc/smack_setup.sh"; }
smack_flag() {
    printf 'scourge-fixture-flag\n' > "$1/etc/smack_permissive"
    printf 'if [ -f /etc/smack_permissive ]; then :; fi\n' > "$1/etc/smack_setup.sh"
}
# exact stock fixture content (79 bytes) — sha256 must equal the gates
# smack_permissive.stock_sha256 (checked below); matches gen_fixtures.py
smack_plain() { printf '#!/bin/sh\n# synthetic smack_setup.sh fixture (no OEM bytes)\nonlycap=Privileged\n' > "$1/etc/smack_setup.sh"; }
passwd_fixture() {
    printf 'root:x:0:0:root:/root:/bin/sh\n' > "$1/etc/passwd"
    cp "$1/etc/passwd" "$1/etc/passwd.legacy"
    cp "$1/etc/passwd" "$1/etc/passwd.secure"
    printf 'root:!:19000:0:99999:7:::\n' > "$1/etc/shadow"
    cp "$1/etc/shadow" "$1/etc/shadow.Global"
}
snap() {
    ( cd "$1" && find . \( -type f -o -type l \) -print | LC_ALL=C sort | \
      while IFS= read -r f; do
          if [ -L "$f" ]; then
              printf 'L %s -> %s\n' "$f" "$(readlink "$f")"
          else
              md5sum "$f"
          fi
      done )
}
applier_state() { # $1 root, $2 kind, $3 target name → first line of applier output
    sh "$USB/payload/sigless/apply_patch.sh" \
        --table "$USB/payload/sigless/patch_table.tsv" --kind "$2" \
        --binary "$1/app/bin/$3" 2>/dev/null | head -1
}

# ---------- bootstrap runner ----------
USB=
T_ROOT=; T_RES=; T_LOG=; T_PAYLOAD=; T_CALLS=
run_boot() {
    env -u NDG_LAUNCHER -u SCOURGE_PLATFORM -u SCOURGE_DRY_RUN \
        SCOURGE_FS_ROOT="$T_ROOT" \
        SCOURGE_PAYLOAD_DIR="$T_PAYLOAD" \
        SCOURGE_NO_SYSTEMD=1 SCOURGE_NO_REMOUNT=1 \
        SCOURGE_SYSTEMCTL=true \
        SCOURGE_FIXTURE_CALL_LOG="${T_CALLS:-$TMP/logs/manager-calls.log}" \
        sh "$T_PAYLOAD/install/scourge-bootstrap.sh" --result "$T_RES" "$@" \
        > "$T_LOG" 2>&1
    RC=$?
}
run_boot_raw() { # without NO_SYSTEMD/NO_REMOUNT (manager env assertion test)
    env -u NDG_LAUNCHER -u SCOURGE_PLATFORM -u SCOURGE_DRY_RUN \
        SCOURGE_FS_ROOT="$T_ROOT" \
        SCOURGE_PAYLOAD_DIR="$T_PAYLOAD" \
        SCOURGE_SYSTEMCTL=true \
        SCOURGE_FIXTURE_CALL_LOG="${T_CALLS:-$TMP/logs/manager-calls.log}" \
        sh "$T_PAYLOAD/install/scourge-bootstrap.sh" --result "$T_RES" "$@" \
        > "$T_LOG" 2>&1
    RC=$?
}

# ---------- 1. syntax gate ----------
SH_FILES="$PKG/scripts/scourge-bootstrap.sh $PKG/scripts/install-network.sh \
$PKG/scripts/build_payload.sh $PKG/scripts/build_vm_payload.sh \
$PKG/launchers/run_stuff.sh $PKG/launchers/payload.sh \
$PKG/launchers/usb2root-payload.sh $HERE/test_bootstrap.sh \
$SIGFIX/scripts/apply_patch.sh \
$FIX/manager-bin/scourge-pkg $FIX/manager-bin/scourged \
$FIX/manager-bin/scourge-launch $FIX/manager-bin/scourge-term \
$FIX/network/bin/wifi_daemon $FIX/network/bin/dropbearmulti"
[ -f "$SMACK_SH" ] && SH_FILES="$SH_FILES $SMACK_SH"
syntax_fail=
for f in $SH_FILES; do
    sh -n "$f" 2>/dev/null || syntax_fail="$syntax_fail $f"
done
check "sh -n passes on all shell scripts" [ -z "$syntax_fail" ]

# ---------- 2. build the fixture stick ----------
env SCOURGE_OUT_DIR="$TMP/out" \
    SCOURGE_MANAGER_BIN_DIR="$FIX/manager-bin" \
    SCOURGE_SIGLESS_DIR="$SIGFIX" \
    SCOURGE_NETWORK_DIR="$FIX/network" \
    SCOURGE_UPDATE_GATES="$SIGFIX/update_gates.json" \
    sh "$PKG/scripts/build_payload.sh" > "$TMP/logs/build.log" 2>&1
RC=$?
check "build_payload assembles the fixture stick" [ $RC -eq 0 ]
USB=$TMP/out/usb
check "stick has run_stuff.sh" [ -f "$USB/run_stuff.sh" ]
check "stick has payload.sh" [ -f "$USB/payload.sh" ]
check "stick has launchers/usb2root-payload.sh" [ -f "$USB/launchers/usb2root-payload.sh" ]
check "stick has README.txt" [ -f "$USB/README.txt" ]
check "stick has manifest.md5" [ -f "$USB/manifest.md5" ]
check "stick has payload/install/scourge-bootstrap.sh" [ -f "$USB/payload/install/scourge-bootstrap.sh" ]
check "stick has payload/install/install-network.sh" [ -f "$USB/payload/install/install-network.sh" ]
check "stick has 4 manager bins" [ -f "$USB/payload/bin/scourge-pkg" ] && \
    check "stick has scourged" [ -f "$USB/payload/bin/scourged" ] && \
    check "stick has scourge-launch" [ -f "$USB/payload/bin/scourge-launch" ] && \
    check "stick has scourge-term" [ -f "$USB/payload/bin/scourge-term" ]
check "stick has manager units" [ -f "$USB/payload/systemd/scourged.service" ] && \
    check "stick has scourge-term.service" [ -f "$USB/payload/systemd/scourge-term.service" ]
check "stick has on-unit applier apply_patch.sh" [ -f "$USB/payload/sigless/apply_patch.sh" ]
check "stick has patch_table.tsv" [ -f "$USB/payload/sigless/patch_table.tsv" ]
check "stick has patch_table.json" [ -f "$USB/payload/sigless/patch_table.json" ]
check "stick has on-unit smack applier apply_smack.sh" [ -f "$USB/payload/sigless/apply_smack.sh" ]
check "stick has smack_table.tsv (generated from gates)" [ -f "$USB/payload/sigless/smack_table.tsv" ]
check "stick has update_gates.json (mandatory)" [ -f "$USB/payload/update_gates.json" ]
check "stick has loader files" [ -f "$USB/payload/loader/run_stuff_loader.sh" ] && \
    check "stick has updater_guard.sh" [ -f "$USB/payload/loader/updater_guard.sh" ] && \
    check "stick has failsafe unit" [ -f "$USB/payload/loader/initial-root-failsafe.service" ]
check "stick has network bins" [ -f "$USB/payload/network/bin/wifi_daemon" ] && \
    check "stick has dropbearmulti" [ -f "$USB/payload/network/bin/dropbearmulti" ]
check "stick has wifi-daemon.service" [ -f "$USB/payload/network/systemd/wifi-daemon.service" ]
manifest_ok() { ( cd "$USB" && md5sum -c manifest.md5 >/dev/null 2>&1 ); }
check "stick manifest verifies" manifest_ok

# ---------- 3. detection (additive dry-run: manifest + detect only) ----------
T_PAYLOAD=$USB/payload
R=$TMP/detect-native; make_root "$R"; mark_native "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-native.txt; T_LOG=$TMP/logs/detect-native.log
run_boot --scope additive --dry-run
check "detect native: rc 0" [ $RC -eq 0 ]
check "detect native: platform=native" has_line "$T_RES" "platform=native"
check "detect native: action=dry-run" has_line "$T_RES" "action=dry-run"

R=$TMP/detect-sinon; make_root "$R"; mark_sinon "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-sinon.txt; T_LOG=$TMP/logs/detect-sinon.log
run_boot --scope additive --dry-run
check "detect sinon: platform=sinon" has_line "$T_RES" "platform=sinon"

R=$TMP/detect-eris; make_root "$R"; mark_eris "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-eris.txt; T_LOG=$TMP/logs/detect-eris.log
run_boot --scope additive --dry-run
check "detect eris: platform=eris" has_line "$T_RES" "platform=eris"

R=$TMP/detect-erisrt; make_root "$R"; mark_eris_runtime "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-erisrt.txt; T_LOG=$TMP/logs/detect-erisrt.log
run_boot --scope additive --dry-run
check "detect eris runtime marker: platform=eris" has_line "$T_RES" "platform=eris"

R=$TMP/detect-usb2root; make_root "$R"; mark_usb2root "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-usb2root.txt; T_LOG=$TMP/logs/detect-usb2root.log
run_boot --scope additive --dry-run
check "detect usb2root: platform=usb2root" has_line "$T_RES" "platform=usb2root"

R=$TMP/detect-ndg; make_root "$R"; mark_ndg "$R"
snap "$R" > "$TMP/snap.ndg.before"
T_ROOT=$R; T_RES=$TMP/results/detect-ndg.txt; T_LOG=$TMP/logs/detect-ndg.log
run_boot --scope additive --dry-run
check "detect ndg-only: rc 1" [ $RC -eq 1 ]
check "detect ndg-only: status=FAIL" has_line "$T_RES" "status=FAIL"
check "detect ndg-only: error=ndg-coexistence-only" has_line "$T_RES" "error=ndg-coexistence-only"
check "detect ndg-only: platform=ndg" has_line "$T_RES" "platform=ndg"
snap "$R" > "$TMP/snap.ndg.after"
check "detect ndg-only: no target writes" diff -q "$TMP/snap.ndg.before" "$TMP/snap.ndg.after"

R=$TMP/detect-unknown; make_root "$R"
snap "$R" > "$TMP/snap.unk.before"
T_ROOT=$R; T_RES=$TMP/results/detect-unknown.txt; T_LOG=$TMP/logs/detect-unknown.log
run_boot --scope additive --dry-run
check "detect unknown: rc 1" [ $RC -eq 1 ]
check "detect unknown: error=unknown-platform" has_line "$T_RES" "error=unknown-platform"
snap "$R" > "$TMP/snap.unk.after"
check "detect unknown: no target writes" diff -q "$TMP/snap.unk.before" "$TMP/snap.unk.after"

R=$TMP/detect-override; make_root "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-override.txt; T_LOG=$TMP/logs/detect-override.log
run_boot --scope additive --dry-run --platform sinon
check "platform override: platform=sinon" has_line "$T_RES" "platform=sinon"

R=$TMP/detect-erisopt; make_root "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-erisopt.txt; T_LOG=$TMP/logs/detect-erisopt.log
run_boot --scope additive --dry-run --platform eris
check "platform override eris: platform=eris" has_line "$T_RES" "platform=eris"

R=$TMP/detect-ndgenv; make_root "$R"
T_ROOT=$R; T_RES=$TMP/results/detect-ndgenv.txt; T_LOG=$TMP/logs/detect-ndgenv.log
env -u SCOURGE_PLATFORM NDG_LAUNCHER=scourge \
    SCOURGE_FS_ROOT="$R" SCOURGE_PAYLOAD_DIR="$T_PAYLOAD" \
    SCOURGE_NO_SYSTEMD=1 SCOURGE_NO_REMOUNT=1 SCOURGE_SYSTEMCTL=true \
    sh "$T_PAYLOAD/install/scourge-bootstrap.sh" --result "$T_RES" \
    --scope additive --dry-run > "$T_LOG" 2>&1
RC=$?
check "NDG_LAUNCHER env marker: rc 1" [ $RC -eq 1 ]
check "NDG_LAUNCHER env marker: error=ndg-coexistence-only" has_line "$T_RES" "error=ndg-coexistence-only"

# ---------- 4. dry-run writes nothing (minimal scope, full preflight) ----------
R=$TMP/dryrun; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"; passwd_fixture "$R"
snap "$R" > "$TMP/snap.dry.before"
T_ROOT=$R; T_RES=$TMP/results/dryrun.txt; T_LOG=$TMP/logs/dryrun.log
run_boot --dry-run
check "dry-run: rc 0" [ $RC -eq 0 ]
check "dry-run: status=OK" has_line "$T_RES" "status=OK"
check "dry-run: action=dry-run" has_line "$T_RES" "action=dry-run"
check "dry-run: sigless=OK (preflight passed)" has_line "$T_RES" "sigless=OK"
check "dry-run: note line present" has_kv "$T_RES" "note=dry-run"
snap "$R" > "$TMP/snap.dry.after"
check "dry-run: no target writes" diff -q "$TMP/snap.dry.before" "$TMP/snap.dry.after"

# ---------- 5. install minimal on sinon + SINON SMACK override ----------
R=$TMP/install-sinon; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"; passwd_fixture "$R"
T_ROOT=$R; T_RES=$TMP/results/install-sinon.txt; T_LOG=$TMP/logs/install-sinon.log
run_boot
check "install sinon: rc 0" [ $RC -eq 0 ]
check "install sinon: status=OK" has_line "$T_RES" "status=OK"
check "install sinon: action=install" has_line "$T_RES" "action=install"
check "install sinon: platform=sinon" has_line "$T_RES" "platform=sinon"
check "install sinon: scope=minimal" has_line "$T_RES" "scope=minimal"
check "install sinon: coexistence=none" has_line "$T_RES" "coexistence=none"
check "install sinon: tier_c=OK" has_line "$T_RES" "tier_c=OK"
check "install sinon: manager=OK" has_line "$T_RES" "manager=OK"
check "install sinon: networking=OK" has_line "$T_RES" "networking=OK"
check "install sinon: run_stuff_loader=OK" has_line "$T_RES" "run_stuff_loader=OK"
check "install sinon: sigless=OK" has_line "$T_RES" "sigless=OK"
check "install sinon: sigfree=verify-only" has_line "$T_RES" "sigfree=verify-only"
check "install sinon: desmack=sinon-permissive-verify-only" has_line "$T_RES" "desmack=sinon-permissive-verify-only"
check "install sinon: manager bin installed" [ -f "$R/app/share/scourge/bin/scourge-pkg" ]
check "install sinon: manager unit installed" [ -f "$R/etc/systemd/system/scourged.service" ]
check "install sinon: failsafe unit installed" [ -f "$R/etc/systemd/system/initial-root-failsafe.service" ]
check "install sinon: wants symlink (failsafe)" [ -L "$R/etc/systemd/system/multi-user.target.wants/initial-root-failsafe.service" ]
check "install sinon: wants symlink (scourged)" [ -L "$R/etc/systemd/system/multi-user.target.wants/scourged.service" ]
check "install sinon: loader installed" [ -f "$R/etc/initial_root/run_stuff_loader.sh" ]
check "install sinon: updater_guard installed" [ -f "$R/etc/initial_root/updater_guard.sh" ]
check "install sinon: wifi_daemon installed" [ -f "$R/rw_data/wifi/wifi_daemon" ]
check "install sinon: dropbearmulti installed" [ -f "$R/rw_data/wifi/bin/dropbearmulti" ]
check "install sinon: wifi unit installed" [ -f "$R/etc/systemd/system/wifi-daemon.service" ]
check "install sinon: receipt written" [ -f "$R/rw_data/scourge/receipts/bootstrap.json" ]
check "install sinon: update_gates.json installed" [ -f "$R/app/share/scourge/update_gates.json" ]
check "install sinon: car account added once" [ "$(grep -c '^car:' "$R/etc/passwd")" = 1 ]
check "install sinon: car shadow added once" [ "$(grep -c '^car:' "$R/etc/shadow")" = 1 ]
check "install sinon: account backup record" [ -f "$R/rw_data/wifi/backup/accounts/passwd" ]
OUT=$(applier_state "$R" launcher AppLauncher)
check "install sinon: launcher patched" out_has "status=already-patched"
OUT=$(applier_state "$R" appupgrade AppUpgrade)
check "install sinon: appupgrade patched" out_has "status=already-patched"
OUT=$(applier_state "$R" scomo AppScomoDM)
check "install sinon: scomo patched" out_has "status=already-patched"
OUT=$(applier_state "$R" dmclient AppDMClient)
check "install sinon: dmclient patched" out_has "status=already-patched"

# default result file path (stick root) — run without --result
R2=$TMP/install-default-result; make_root "$R2"; mark_sinon "$R2"; smack_sinon "$R2"; place_bins "$R2"
rm -f "$USB/run_stuff_result.txt"
env -u NDG_LAUNCHER SCOURGE_FS_ROOT="$R2" SCOURGE_PAYLOAD_DIR="$USB/payload" \
    SCOURGE_NO_SYSTEMD=1 SCOURGE_NO_REMOUNT=1 SCOURGE_SYSTEMCTL=true \
    sh "$USB/payload/install/scourge-bootstrap.sh" > "$TMP/logs/default-result.log" 2>&1
RC=$?
check "default result path: rc 0" [ $RC -eq 0 ]
check "default result path: stick run_stuff_result.txt written" [ -f "$USB/run_stuff_result.txt" ]
check "default result path: status=OK" has_line "$USB/run_stuff_result.txt" "status=OK"
rm -f "$USB/run_stuff_result.txt"

# ---------- 5b. ERIS jailbreak: permissive SMACK override, full lifecycle ----------
# dry-run on an ERIS root writes nothing
R=$TMP/eris-dryrun; make_root "$R"; mark_eris "$R"; smack_eris "$R"; place_bins "$R"; passwd_fixture "$R"
snap "$R" > "$TMP/snap.erisdry.before"
T_ROOT=$R; T_RES=$TMP/results/eris-dryrun.txt; T_LOG=$TMP/logs/eris-dryrun.log
run_boot --dry-run
check "eris dry-run: rc 0" [ $RC -eq 0 ]
check "eris dry-run: platform=eris" has_line "$T_RES" "platform=eris"
check "eris dry-run: desmack=eris-permissive-verify-only" has_line "$T_RES" "desmack=eris-permissive-verify-only"
snap "$R" > "$TMP/snap.erisdry.after"
check "eris dry-run: no target writes" diff -q "$TMP/snap.erisdry.before" "$TMP/snap.erisdry.after"

# minimal install on ERIS: SMACK untouched, no flag, Tier B + Tier C installed
R=$TMP/install-eris; make_root "$R"; mark_eris "$R"; smack_eris "$R"; place_bins "$R"; passwd_fixture "$R"
cp "$R/etc/smack_setup.sh" "$TMP/eris-smack-orig"
T_ROOT=$R; T_RES=$TMP/results/install-eris.txt; T_LOG=$TMP/logs/install-eris.log
run_boot
check "install eris: rc 0" [ $RC -eq 0 ]
check "install eris: status=OK" has_line "$T_RES" "status=OK"
check "install eris: platform=eris" has_line "$T_RES" "platform=eris"
check "install eris: desmack=eris-permissive-verify-only" has_line "$T_RES" "desmack=eris-permissive-verify-only"
check "install eris: sigfree=verify-only" has_line "$T_RES" "sigfree=verify-only"
check "install eris: smack_setup.sh untouched" cmp -s "$R/etc/smack_setup.sh" "$TMP/eris-smack-orig"
check "install eris: no smack_permissive flag created" [ ! -e "$R/etc/smack_permissive" ]
check "install eris: sigless=OK" has_line "$T_RES" "sigless=OK"
check "install eris: manager bin installed" [ -f "$R/app/share/scourge/bin/scourge-pkg" ]
check "install eris: wifi_daemon installed" [ -f "$R/rw_data/wifi/wifi_daemon" ]
check "install eris: networking=OK" has_line "$T_RES" "networking=OK"
OUT=$(applier_state "$R" launcher AppLauncher)
check "install eris: launcher patched" out_has "status=already-patched"

# verify OK on the ERIS root
T_ROOT=$R; T_RES=$TMP/results/eris-verify.txt; T_LOG=$TMP/logs/eris-verify.log
run_boot --action verify
check "eris verify: rc 0" [ $RC -eq 0 ]
check "eris verify: status=OK" has_line "$T_RES" "status=OK"
check "eris verify: desmack=eris-permissive-verify-only" has_line "$T_RES" "desmack=eris-permissive-verify-only"

# idempotent second install -> noop
T_ROOT=$R; T_RES=$TMP/results/eris-noop.txt; T_LOG=$TMP/logs/eris-noop.log
run_boot
check "eris noop: rc 0" [ $RC -eq 0 ]
check "eris noop: action=noop" has_line "$T_RES" "action=noop"

# uninstall keeps Tier B (patches + ERIS smack override untouched)
T_ROOT=$R; T_RES=$TMP/results/eris-uninstall.txt; T_LOG=$TMP/logs/eris-uninstall.log
run_boot --action uninstall
check "eris uninstall: rc 0" [ $RC -eq 0 ]
check "eris uninstall: patches=kept-protected" has_kv "$T_RES" "patches=kept-protected"
check "eris uninstall: smack_setup.sh still untouched" cmp -s "$R/etc/smack_setup.sh" "$TMP/eris-smack-orig"
OUT=$(applier_state "$R" launcher AppLauncher)
check "eris uninstall: Tier B patch kept" out_has "status=already-patched"

# ERIS + NDG overlay: coexistence skips networking, SMACK still verify-only
R=$TMP/eris-ndg; make_root "$R"; mark_eris "$R"; mark_ndg "$R"; smack_eris "$R"; place_bins "$R"; passwd_fixture "$R"
T_ROOT=$R; T_RES=$TMP/results/eris-ndg.txt; T_LOG=$TMP/logs/eris-ndg.log
run_boot
check "eris+ndg: rc 0" [ $RC -eq 0 ]
check "eris+ndg: platform=eris" has_line "$T_RES" "platform=eris"
check "eris+ndg: coexistence=ndg" has_line "$T_RES" "coexistence=ndg"
check "eris+ndg: networking=skipped-ndg-conflict" has_line "$T_RES" "networking=skipped-ndg-conflict"
check "eris+ndg: warning ndg-wifi-conflict" has_kv "$T_RES" "ndg-wifi-conflict"
check "eris+ndg: desmack=eris-permissive-verify-only" has_line "$T_RES" "desmack=eris-permissive-verify-only"
check "eris+ndg: no wifi_daemon installed" [ ! -e "$R/rw_data/wifi/wifi_daemon" ]

# ---------- 6. install on native + smack_permissive flag with anchor ----------
R=$TMP/install-native; make_root "$R"; mark_native "$R"; smack_flag "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/install-native.txt; T_LOG=$TMP/logs/install-native.log
run_boot
check "install native+flag: rc 0" [ $RC -eq 0 ]
check "install native+flag: platform=native" has_line "$T_RES" "platform=native"
check "install native+flag: desmack=already-permissive" has_line "$T_RES" "desmack=already-permissive"
check "install native+flag: sigfree=verify-only" has_line "$T_RES" "sigfree=verify-only"
# verify on the flag-state root: read-only shell applier must prove the state
T_ROOT=$R; T_RES=$TMP/results/install-native-verify.txt; T_LOG=$TMP/logs/install-native-verify.log
run_boot --action verify
check "install native+flag verify: rc 0" [ $RC -eq 0 ]
check "install native+flag verify: status=OK" has_line "$T_RES" "status=OK"
check "install native+flag verify: desmack=already-permissive|OK" has_re "$T_RES" '^desmack=(already-permissive|OK)$'
check "install native+flag verify: sigfree=verify-only|OK" has_re "$T_RES" '^sigfree=(verify-only|OK)$'

# ---------- 7. non-permissive SMACK → shell smack applier (no manager) ----------
R=$TMP/install-desmack; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/install-desmack.txt; T_LOG=$TMP/logs/install-desmack.log
T_CALLS=$TMP/logs/calls-desmack.log
run_boot_raw
check "install desmack: rc 0" [ $RC -eq 0 ]
check "install desmack: desmack=OK" has_line "$T_RES" "desmack=OK"
check "install desmack: sigfree=OK" has_line "$T_RES" "sigfree=OK"
check "install desmack: no manager invocation (no call log)" [ ! -f "$T_CALLS" ]
check "install desmack: no vehicle.json created" [ ! -e "$R/rw_data/scourge/vehicle.json" ]
check "install desmack: flag created by shell applier" [ -f "$R/etc/smack_permissive" ]
check "install desmack: flag content correct" [ "$(cat "$R/etc/smack_permissive")" = "scourge-fixture-flag" ]
check "install desmack: anchor present in smack_setup.sh" \
    grep -qF '/etc/smack_permissive' "$R/etc/smack_setup.sh"
check "install desmack: onlycap line replaced" lacks "$R/etc/smack_setup.sh" 'onlycap=Privileged'
OUT=$(smack_state "$R")
check "install desmack: applier read-only reports already-permissive" out_has "status=already-permissive"

# noop after a successful non-permissive install
T_ROOT=$R; T_RES=$TMP/results/desmack-noop.txt; T_LOG=$TMP/logs/desmack-noop.log
run_boot
check "desmack noop: rc 0" [ $RC -eq 0 ]
check "desmack noop: action=noop" has_line "$T_RES" "action=noop"

# verify after non-permissive install: read-only applier proves the state
T_ROOT=$R; T_RES=$TMP/results/desmack-verify.txt; T_LOG=$TMP/logs/desmack-verify.log
run_boot --action verify
check "desmack verify: rc 0" [ $RC -eq 0 ]
check "desmack verify: status=OK" has_line "$T_RES" "status=OK"
check "desmack verify: desmack=already-permissive|OK" has_re "$T_RES" '^desmack=(already-permissive|OK)$'
check "desmack verify: sigfree=verify-only|OK" has_re "$T_RES" '^sigfree=(verify-only|OK)$'
check "desmack verify: no manager invocation" [ ! -f "$T_CALLS" ]

# review finding: deleting smack_permissive + network files must make verify FAIL
rm -f "$R/etc/smack_permissive" "$R/rw_data/wifi/wifi_daemon" \
    "$R/rw_data/wifi/bin/dropbearmulti" "$R/etc/systemd/system/wifi-daemon.service"
T_ROOT=$R; T_RES=$TMP/results/desmack-verify-fail.txt; T_LOG=$TMP/logs/desmack-verify-fail.log
run_boot --action verify
check "verify after deletion: rc 1" [ $RC -eq 1 ]
check "verify after deletion: status=FAIL" has_line "$T_RES" "status=FAIL"
check "verify after deletion: networking=FAIL" has_line "$T_RES" "networking=FAIL"
check "verify after deletion: desmack=FAIL" has_line "$T_RES" "desmack=FAIL"

# ---------- 7b. noop must not trust stale DeSMACK state (review finding B) ----------
T_CALLS=
# B1: delete the flag after a non-permissive install -> second install must
# repair (action=install, not noop), flag restored, verify OK.
R=$TMP/repair-flag; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/repair-flag-1.txt; T_LOG=$TMP/logs/repair-flag-1.log
run_boot
check "repair-flag install: rc 0" [ $RC -eq 0 ]
rm -f "$R/etc/smack_permissive"
T_ROOT=$R; T_RES=$TMP/results/repair-flag-2.txt; T_LOG=$TMP/logs/repair-flag-2.log
run_boot
check "repair-flag second install: rc 0" [ $RC -eq 0 ]
check "repair-flag second install: action=install (not noop)" has_line "$T_RES" "action=install"
check "repair-flag: flag restored" [ -f "$R/etc/smack_permissive" ]
check "repair-flag: flag content correct" [ "$(cat "$R/etc/smack_permissive")" = "scourge-fixture-flag" ]
T_ROOT=$R; T_RES=$TMP/results/repair-flag-3.txt; T_LOG=$TMP/logs/repair-flag-3.log
run_boot --action verify
check "repair-flag verify: rc 0" [ $RC -eq 0 ]
check "repair-flag verify: status=OK" has_line "$T_RES" "status=OK"

# B2: revert smack_setup.sh to stock (flag remains) -> install repairs the anchor
R=$TMP/repair-script; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/repair-script-1.txt; T_LOG=$TMP/logs/repair-script-1.log
run_boot
check "repair-script install: rc 0" [ $RC -eq 0 ]
smack_plain "$R"
T_ROOT=$R; T_RES=$TMP/results/repair-script-2.txt; T_LOG=$TMP/logs/repair-script-2.log
run_boot
check "repair-script second install: rc 0" [ $RC -eq 0 ]
check "repair-script second install: action=install (not noop)" has_line "$T_RES" "action=install"
check "repair-script: anchor restored" grep -qF '/etc/smack_permissive' "$R/etc/smack_setup.sh"
check "repair-script: onlycap line replaced" lacks "$R/etc/smack_setup.sh" 'onlycap=Privileged'
T_ROOT=$R; T_RES=$TMP/results/repair-script-3.txt; T_LOG=$TMP/logs/repair-script-3.log
run_boot --action verify
check "repair-script verify: rc 0" [ $RC -eq 0 ]
check "repair-script verify: status=OK" has_line "$T_RES" "status=OK"

# B3/C: tampered smack_setup.sh (bare 'smack_permissive' substring in a comment,
# no /etc/ anchor) -> preflight rejects with NO target writes; verify FAILs.
R=$TMP/tamper; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/tamper-1.txt; T_LOG=$TMP/logs/tamper-1.log
run_boot
check "tamper install: rc 0" [ $RC -eq 0 ]
printf '# smack_permissive mentioned only in a comment\n' > "$R/etc/smack_setup.sh"
snap "$R" > "$TMP/snap.tamper.before"
T_ROOT=$R; T_RES=$TMP/results/tamper-2.txt; T_LOG=$TMP/logs/tamper-2.log
run_boot
check "tamper install: rc 1" [ $RC -eq 1 ]
check "tamper install: error=desmack-preflight-unknown-smack" has_line "$T_RES" "error=desmack-preflight-unknown-smack"
snap "$R" > "$TMP/snap.tamper.after"
check "tamper install: no target writes" diff -q "$TMP/snap.tamper.before" "$TMP/snap.tamper.after"
T_ROOT=$R; T_RES=$TMP/results/tamper-verify.txt; T_LOG=$TMP/logs/tamper-verify.log
run_boot --action verify
check "tamper verify: rc 1" [ $RC -eq 1 ]
check "tamper verify: status=FAIL" has_line "$T_RES" "status=FAIL"
check "tamper verify: desmack=FAIL" has_line "$T_RES" "desmack=FAIL"
check "tamper verify: sigfree=FAIL" has_line "$T_RES" "sigfree=FAIL"

# fixture stock smack_setup.sh sha256 must match the gates stock_sha256
GATES_STOCK_SHA=$(awk '/"smack_permissive"/ { f=1 } f && /"stock_sha256"/ { gsub(/[" ,]/, "", $2); print $2; exit }' "$SIGFIX/update_gates.json")
R=$TMP/smacksha; make_root "$R"; smack_plain "$R"
check "smack_plain fixture sha256 matches gates stock_sha256" \
    [ "$(sha256sum "$R/etc/smack_setup.sh" | cut -d' ' -f1)" = "$GATES_STOCK_SHA" ]

# ---------- 8. idempotent second install → action=noop ----------
R=$TMP/install-sinon  # reuse the root from test 5 (already installed)
T_ROOT=$R; T_RES=$TMP/results/noop.txt; T_LOG=$TMP/logs/noop.log
run_boot
check "second install: rc 0" [ $RC -eq 0 ]
check "second install: action=noop" has_line "$T_RES" "action=noop"
check "second install: status=OK" has_line "$T_RES" "status=OK"
check "second install: no duplicate car account" [ "$(grep -c '^car:' "$R/etc/passwd")" = 1 ]

# ---------- 9. verify after install ----------
T_ROOT=$R; T_RES=$TMP/results/verify.txt; T_LOG=$TMP/logs/verify.log
run_boot --action verify
check "verify: rc 0" [ $RC -eq 0 ]
check "verify: status=OK" has_line "$T_RES" "status=OK"
check "verify: action=verify" has_line "$T_RES" "action=verify"
check "verify: manager=OK" has_line "$T_RES" "manager=OK"
check "verify: run_stuff_loader=OK" has_line "$T_RES" "run_stuff_loader=OK"
check "verify: networking=OK" has_line "$T_RES" "networking=OK"
check "verify: sigless=OK" has_line "$T_RES" "sigless=OK"

# ---------- 10. uninstall removes Tier C, keeps Tier B ----------
printf 'user-config\n' > "$R/rw_data/wifi/wifi.txt"
T_ROOT=$R; T_RES=$TMP/results/uninstall.txt; T_LOG=$TMP/logs/uninstall.log
run_boot --action uninstall
check "uninstall: rc 0" [ $RC -eq 0 ]
check "uninstall: status=OK" has_line "$T_RES" "status=OK"
check "uninstall: action=uninstall" has_line "$T_RES" "action=uninstall"
check "uninstall: patches=kept-protected" has_kv "$T_RES" "patches=kept-protected"
check "uninstall: manager bin removed" [ ! -e "$R/app/share/scourge/bin/scourge-pkg" ]
check "uninstall: update_gates.json removed" [ ! -e "$R/app/share/scourge/update_gates.json" ]
check "uninstall: manager unit removed" [ ! -e "$R/etc/systemd/system/scourged.service" ]
check "uninstall: failsafe unit removed" [ ! -e "$R/etc/systemd/system/initial-root-failsafe.service" ]
check "uninstall: wants symlink removed" [ ! -e "$R/etc/systemd/system/multi-user.target.wants/scourged.service" ]
check "uninstall: loader removed" [ ! -e "$R/etc/initial_root/run_stuff_loader.sh" ]
check "uninstall: wifi_daemon removed" [ ! -e "$R/rw_data/wifi/wifi_daemon" ]
check "uninstall: dropbearmulti removed" [ ! -e "$R/rw_data/wifi/bin/dropbearmulti" ]
check "uninstall: wifi unit removed" [ ! -e "$R/etc/systemd/system/wifi-daemon.service" ]
check "uninstall: user wifi.txt preserved" [ -f "$R/rw_data/wifi/wifi.txt" ]
check "uninstall: receipt preserved" [ -f "$R/rw_data/scourge/receipts/bootstrap.json" ]
OUT=$(applier_state "$R" launcher AppLauncher)
check "uninstall: Tier B patch kept" out_has "status=already-patched"
T_ROOT=$R; T_RES=$TMP/results/uninstall2.txt; T_LOG=$TMP/logs/uninstall2.log
run_boot --action uninstall
check "uninstall idempotent: rc 0" [ $RC -eq 0 ]
check "uninstall idempotent: status=OK" has_line "$T_RES" "status=OK"

# ---------- 10b. uninstall keeps symlinks for kept-modified units ----------
R=$TMP/kept-mod; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/kept-mod-install.txt; T_LOG=$TMP/logs/kept-mod-install.log
run_boot
check "kept-mod install: rc 0" [ $RC -eq 0 ]
printf 'x' >> "$R/etc/systemd/system/scourged.service"   # user modification
T_ROOT=$R; T_RES=$TMP/results/kept-mod-uninstall.txt; T_LOG=$TMP/logs/kept-mod-uninstall.log
run_boot --action uninstall
check "kept-mod uninstall: rc 0" [ $RC -eq 0 ]
check "kept-mod uninstall: status=OK" has_line "$T_RES" "status=OK"
check "kept-mod uninstall: modified unit kept" [ -f "$R/etc/systemd/system/scourged.service" ]
check "kept-mod uninstall: kept-modified warning" \
    has_kv "$T_RES" "kept-modified-unit-scourged.service"
check "kept-mod uninstall: wants symlink preserved for kept unit" \
    [ -L "$R/etc/systemd/system/multi-user.target.wants/scourged.service" ]
check "kept-mod uninstall: removed unit's symlink gone" \
    [ ! -e "$R/etc/systemd/system/multi-user.target.wants/scourge-term.service" ]

# ---------- 10c. enablement failure is fatal (review finding 6) ----------
R=$TMP/enable-fail; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/enable-fail.txt; T_LOG=$TMP/logs/enable-fail.log
env -u NDG_LAUNCHER SCOURGE_FS_ROOT="$R" SCOURGE_PAYLOAD_DIR="$USB/payload" \
    SCOURGE_SYSTEMCTL=false \
    sh "$USB/payload/install/scourge-bootstrap.sh" --result "$T_RES" \
    > "$T_LOG" 2>&1
RC=$?
check "enable failure: rc 1" [ $RC -eq 1 ]
check "enable failure: status=FAIL" has_line "$T_RES" "status=FAIL"
check "enable failure: install aborted (network-install)" \
    has_kv "$T_RES" "error=network-install"
check "enable failure: root cause enable-daemon-reload in stick log" \
    grep -qF 'error=enable-daemon-reload' "$USB/scourge-bootstrap.log"

# ---------- 10d. uninstall keeps DeSMACK (flag + anchor survive) ----------
R=$TMP/uninst-desmack; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"; passwd_fixture "$R"
T_ROOT=$R; T_RES=$TMP/results/uninst-desmack-install.txt; T_LOG=$TMP/logs/uninst-desmack-install.log
run_boot
check "uninstall-desmack install: rc 0" [ $RC -eq 0 ]
T_ROOT=$R; T_RES=$TMP/results/uninst-desmack.txt; T_LOG=$TMP/logs/uninst-desmack.log
run_boot --action uninstall
check "uninstall-desmack: rc 0" [ $RC -eq 0 ]
check "uninstall-desmack: desmack=kept" has_line "$T_RES" "desmack=kept"
check "uninstall-desmack: flag kept" [ -f "$R/etc/smack_permissive" ]
check "uninstall-desmack: anchor kept" grep -qF '/etc/smack_permissive' "$R/etc/smack_setup.sh"

# ---------- 11. unknown binary stops Tier B before any target write ----------
R=$TMP/unknown-bin; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"
cp "$SIGFIX/bin/unknown.bin" "$R/app/bin/AppLauncher"
UNKNOWN_SHA=$(sha256sum "$SIGFIX/bin/unknown.bin" | cut -d' ' -f1)
snap "$R" > "$TMP/snap.ub.before"
T_ROOT=$R; T_RES=$TMP/results/unknown-bin.txt; T_LOG=$TMP/logs/unknown-bin.log
run_boot
check "unknown binary: rc 1" [ $RC -eq 1 ]
check "unknown binary: status=FAIL" has_line "$T_RES" "status=FAIL"
check "unknown binary: error=tier-b-unknown-binary" has_line "$T_RES" "error=tier-b-unknown-binary"
check "unknown binary: names kind" has_line "$T_RES" "kind=launcher"
check "unknown binary: names path" has_kv "$T_RES" "path=$R/app/bin/AppLauncher"
check "unknown binary: names sha256" has_line "$T_RES" "sha256=$UNKNOWN_SHA"
check "unknown binary: docs/10 hint present" has_kv "$T_RES" "hint="
snap "$R" > "$TMP/snap.ub.after"
check "unknown binary: no target writes" diff -q "$TMP/snap.ub.before" "$TMP/snap.ub.after"

# ---------- 12. additive scope installs Tier C despite unknown binary ----------
R=$TMP/additive-unknown; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"
cp "$SIGFIX/bin/unknown.bin" "$R/app/bin/AppLauncher"
T_ROOT=$R; T_RES=$TMP/results/additive.txt; T_LOG=$TMP/logs/additive.log
run_boot --scope additive
check "additive+unknown: rc 0" [ $RC -eq 0 ]
check "additive+unknown: status=OK" has_line "$T_RES" "status=OK"
check "additive+unknown: scope=additive" has_line "$T_RES" "scope=additive"
check "additive+unknown: sigless=skipped-by-scope" has_line "$T_RES" "sigless=skipped-by-scope"
check "additive+unknown: sigfree=skipped-by-scope" has_line "$T_RES" "sigfree=skipped-by-scope"
check "additive+unknown: desmack=skipped-by-scope" has_line "$T_RES" "desmack=skipped-by-scope"
check "additive+unknown: manager=OK" has_line "$T_RES" "manager=OK"
check "additive+unknown: manager bin installed" [ -f "$R/app/share/scourge/bin/scourge-pkg" ]
check "additive+unknown: unknown binary untouched" \
    cmp -s "$R/app/bin/AppLauncher" "$SIGFIX/bin/unknown.bin"

# ---------- 13. underlying jailbreak + NDG → coexistence ----------
R=$TMP/ndg-coexist; make_root "$R"; mark_sinon "$R"; mark_ndg "$R"; smack_sinon "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/ndg-coexist.txt; T_LOG=$TMP/logs/ndg-coexist.log
run_boot
check "ndg coexistence: rc 0" [ $RC -eq 0 ]
check "ndg coexistence: status=OK" has_line "$T_RES" "status=OK"
check "ndg coexistence: coexistence=ndg" has_line "$T_RES" "coexistence=ndg"
check "ndg coexistence: networking=skipped-ndg-conflict" has_line "$T_RES" "networking=skipped-ndg-conflict"
check "ndg coexistence: warning=ndg-wifi-conflict" has_kv "$T_RES" "ndg-wifi-conflict"
check "ndg coexistence: no wifi_daemon installed" [ ! -e "$R/rw_data/wifi/wifi_daemon" ]
check "ndg coexistence: manager installed" [ -f "$R/app/share/scourge/bin/scourge-pkg" ]

# ---------- 14. manifest mismatch / missing ----------
cp -a "$USB" "$TMP/usb-bad"
printf 'x' >> "$TMP/usb-bad/payload/bin/scourged"
R=$TMP/manifest-bad; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"; place_bins "$R"
snap "$R" > "$TMP/snap.mb.before"
T_ROOT=$R; T_RES=$TMP/results/manifest-bad.txt; T_LOG=$TMP/logs/manifest-bad.log
T_PAYLOAD=$TMP/usb-bad/payload
run_boot
check "manifest mismatch: rc 1" [ $RC -eq 1 ]
check "manifest mismatch: error=manifest-verify" has_line "$T_RES" "error=manifest-verify"
snap "$R" > "$TMP/snap.mb.after"
check "manifest mismatch: no target writes" diff -q "$TMP/snap.mb.before" "$TMP/snap.mb.after"

cp -a "$USB" "$TMP/usb-noman"
rm -f "$TMP/usb-noman/manifest.md5"
R=$TMP/manifest-missing; make_root "$R"; mark_sinon "$R"; place_bins "$R"
T_ROOT=$R; T_RES=$TMP/results/manifest-missing.txt; T_LOG=$TMP/logs/manifest-missing.log
T_PAYLOAD=$TMP/usb-noman/payload
run_boot
check "manifest missing: rc 1" [ $RC -eq 1 ]
check "manifest missing: error=manifest-missing" has_line "$T_RES" "error=manifest-missing"
T_PAYLOAD=$USB/payload

# ---------- 14b. DeSMACK preflight: unprovisioned gates stop before writes ----------
cp -a "$USB" "$TMP/usb-unprov"
sed -i 's/"provisioned": true/"provisioned": false/' "$TMP/usb-unprov/payload/update_gates.json"
# regenerate smack_table.tsv from the modified gates so the shell applier
# sees PROVISIONED=false (the table is generated from gates at build time)
if [ -f "$SMACK_BUILD" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$SMACK_BUILD" --gates "$TMP/usb-unprov/payload/update_gates.json" \
        --out "$TMP/usb-unprov/payload/sigless/smack_table.tsv" >/dev/null 2>&1
fi
( cd "$TMP/usb-unprov" && find payload -type f -print | LC_ALL=C sort | \
    while IFS= read -r f; do md5sum "$f"; done ) > "$TMP/usb-unprov/manifest.md5"
R=$TMP/unprov; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
snap "$R" > "$TMP/snap.unprov.before"
T_ROOT=$R; T_RES=$TMP/results/unprov.txt; T_LOG=$TMP/logs/unprov.log
T_PAYLOAD=$TMP/usb-unprov/payload
run_boot
check "unprovisioned gates: rc 1" [ $RC -eq 1 ]
check "unprovisioned gates: error=desmack-preflight-unprovisioned" \
    has_line "$T_RES" "error=desmack-preflight-unprovisioned"
snap "$R" > "$TMP/snap.unprov.after"
check "unprovisioned gates: no target writes" \
    diff -q "$TMP/snap.unprov.before" "$TMP/snap.unprov.after"
T_PAYLOAD=$USB/payload

# ---------- 14d. unknown flag content stops preflight before writes ----------
R=$TMP/badflag; make_root "$R"; mark_sinon "$R"; smack_flag "$R"; place_bins "$R"
printf 'wrong-flag-content\n' > "$R/etc/smack_permissive"
snap "$R" > "$TMP/snap.badflag.before"
T_ROOT=$R; T_RES=$TMP/results/badflag.txt; T_LOG=$TMP/logs/badflag.log
run_boot
check "unknown flag content: rc 1" [ $RC -eq 1 ]
check "unknown flag content: error=desmack-preflight-unknown-flag" \
    has_line "$T_RES" "error=desmack-preflight-unknown-flag"
snap "$R" > "$TMP/snap.badflag.after"
check "unknown flag content: no target writes" \
    diff -q "$TMP/snap.badflag.before" "$TMP/snap.badflag.after"

# ---------- 14c. gates generator fallback (tools/gen_update_gates.py) ----------
if command -v python3 >/dev/null 2>&1; then
    env SCOURGE_OUT_DIR="$TMP/gatesfallback" \
        SCOURGE_MANAGER_BIN_DIR="$FIX/manager-bin" \
        SCOURGE_SIGLESS_DIR="$SIGFIX" \
        SCOURGE_NETWORK_DIR="$FIX/network" \
        sh "$PKG/scripts/build_payload.sh" > "$TMP/logs/build-gatesfb.log" 2>&1
    RC=$?
    check "gates fallback build: rc 0" [ $RC -eq 0 ]
    check "gates fallback: payload/update_gates.json present" \
        [ -f "$TMP/gatesfallback/usb/payload/update_gates.json" ]
    check "gates fallback: valid schema-1 JSON" \
        python3 -c "import json,sys; d=json.load(open('$TMP/gatesfallback/usb/payload/update_gates.json')); sys.exit(0 if d.get('schema')==1 else 1)"
    # generated gates are record-at-build (provisioned false) without a stock
    # tar: a non-permissive install must stop at the DeSMACK preflight
    R=$TMP/gatesfb-root; make_root "$R"; mark_sinon "$R"; smack_plain "$R"; place_bins "$R"
    T_ROOT=$R; T_RES=$TMP/results/gatesfb.txt; T_LOG=$TMP/logs/gatesfb.log
    T_PAYLOAD=$TMP/gatesfallback/usb/payload
    run_boot
    check "gates fallback: non-permissive install stops unprovisioned" \
        has_line "$T_RES" "error=desmack-preflight-unprovisioned"
    T_PAYLOAD=$USB/payload
else
    ok "gates generator fallback (skipped: no python3 on host)"
fi

# ---------- 15. install-network.sh standalone: idempotent, no dup accounts ----------
R=$TMP/net-standalone; make_root "$R"; passwd_fixture "$R"
net_run() {
    env -u NDG_LAUNCHER SCOURGE_FS_ROOT="$R" \
        SCOURGE_PAYLOAD_DIR="$USB/payload" SCOURGE_STICK_DIR="$USB" \
        SCOURGE_NO_SYSTEMD=1 SCOURGE_NO_REMOUNT=1 SCOURGE_SYSTEMCTL=true \
        sh "$USB/payload/install/install-network.sh" > "$TMP/logs/net-$1.log" 2>&1
    RC=$?
}
net_run 1
check "network standalone run 1: rc 0" [ $RC -eq 0 ]
check "network standalone run 1: status=OK" has_line "$TMP/logs/net-1.log" "status=OK"
net_run 2
check "network standalone run 2: rc 0" [ $RC -eq 0 ]
check "network standalone run 2: status=OK" has_line "$TMP/logs/net-2.log" "status=OK"
check "network: passwd car count 1" [ "$(grep -c '^car:' "$R/etc/passwd")" = 1 ]
check "network: passwd.legacy car count 1" [ "$(grep -c '^car:' "$R/etc/passwd.legacy")" = 1 ]
check "network: passwd.secure car count 1" [ "$(grep -c '^car:' "$R/etc/passwd.secure")" = 1 ]
check "network: shadow car count 1" [ "$(grep -c '^car:' "$R/etc/shadow")" = 1 ]
check "network: shadow.Global car count 1" [ "$(grep -c '^car:' "$R/etc/shadow.Global")" = 1 ]
check "network: backup record passwd" [ -f "$R/rw_data/wifi/backup/accounts/passwd" ]
check "network: pre-scourge copy" [ -f "$R/rw_data/wifi/backup/accounts/passwd.pre-scourge" ]
check "network: wifi_daemon installed" [ -f "$R/rw_data/wifi/wifi_daemon" ]
check "network: unit wants symlink" [ -L "$R/etc/systemd/system/multi-user.target.wants/wifi-daemon.service" ]

# ---------- 16. install-network.sh stick-root imports ----------
cp -a "$USB" "$TMP/usb-import"
printf 'ssid=testnet psk=testpass\n' > "$TMP/usb-import/wifi.txt"
printf 'ssh-ed25519 AAAAfixturekey test@fixture\n' > "$TMP/usb-import/authorized_keys"
R=$TMP/net-import; make_root "$R"; passwd_fixture "$R"
env -u NDG_LAUNCHER SCOURGE_FS_ROOT="$R" \
    SCOURGE_PAYLOAD_DIR="$TMP/usb-import/payload" SCOURGE_STICK_DIR="$TMP/usb-import" \
    SCOURGE_NO_SYSTEMD=1 SCOURGE_NO_REMOUNT=1 SCOURGE_SYSTEMCTL=true \
    sh "$TMP/usb-import/payload/install/install-network.sh" > "$TMP/logs/net-import.log" 2>&1
RC=$?
check "network import: rc 0" [ $RC -eq 0 ]
check "network import: wifi_txt=imported" has_line "$TMP/logs/net-import.log" "wifi_txt=imported"
check "network import: authorized_keys=imported" has_line "$TMP/logs/net-import.log" "authorized_keys=imported"
check "network import: wifi.txt copied" [ -f "$R/rw_data/wifi/wifi.txt" ]
check "network import: authorized_keys copied" [ -f "$R/rw_data/wifi/ssh/authorized_keys" ]
check "network import: home authorized_keys copied" [ -f "$R/rw_data/wifi/home/.ssh/authorized_keys" ]

# ---------- 17. build_vm_payload layout + end-to-end from the VM payload ----------
env SCOURGE_OUT_DIR="$TMP/vmout" \
    SCOURGE_MANAGER_BIN_DIR="$FIX/manager-bin" \
    SCOURGE_SIGLESS_DIR="$SIGFIX" \
    SCOURGE_NETWORK_DIR="$FIX/network" \
    sh "$PKG/scripts/build_vm_payload.sh" > "$TMP/logs/build-vm.log" 2>&1
RC=$?
check "build_vm_payload: rc 0" [ $RC -eq 0 ]
VM=$TMP/vmout/vm
check "vm: install/payload/install/scourge-bootstrap.sh" [ -f "$VM/install/payload/install/scourge-bootstrap.sh" ]
check "vm: install/payload/sigless/apply_patch.sh" [ -f "$VM/install/payload/sigless/apply_patch.sh" ]
check "vm: install/README.txt" [ -f "$VM/install/README.txt" ]
check "vm: install/FIXTURES.txt" [ -f "$VM/install/FIXTURES.txt" ]
check "vm: fixtures/patch_table.tsv" [ -f "$VM/fixtures/patch_table.tsv" ]
check "vm: fixtures/bin/launcher.bin" [ -f "$VM/fixtures/bin/launcher.bin" ]
check "vm: fixtures/bin/unknown.bin" [ -f "$VM/fixtures/bin/unknown.bin" ]
check "vm: install/payload/update_gates.json" [ -f "$VM/install/payload/update_gates.json" ]
check "vm: fixtures/update_gates.json" [ -f "$VM/fixtures/update_gates.json" ]
check "vm: install/payload/sigless/apply_smack.sh" [ -f "$VM/install/payload/sigless/apply_smack.sh" ]
check "vm: install/payload/sigless/smack_table.tsv" [ -f "$VM/install/payload/sigless/smack_table.tsv" ]
check "vm: fixtures/smack_table.tsv" [ -f "$VM/fixtures/smack_table.tsv" ]
check "vm: README.txt" [ -f "$VM/README.txt" ]
vm_manifest_ok() { ( cd "$VM/install" && md5sum -c manifest.md5 >/dev/null 2>&1 ); }
check "vm: install manifest verifies" vm_manifest_ok
R=$TMP/vm-e2e; make_root "$R"; mark_sinon "$R"; smack_sinon "$R"
cp "$VM/fixtures/bin/launcher.bin" "$R/app/bin/AppLauncher"
cp "$VM/fixtures/bin/appupgrade.bin" "$R/app/bin/AppUpgrade"
cp "$VM/fixtures/bin/scomo.bin" "$R/app/bin/AppScomoDM"
cp "$VM/fixtures/bin/dmclient.bin" "$R/app/bin/AppDMClient"
T_ROOT=$R; T_RES=$TMP/results/vm-e2e.txt; T_LOG=$TMP/logs/vm-e2e.log
T_PAYLOAD=$VM/install/payload
run_boot
check "vm e2e: rc 0" [ $RC -eq 0 ]
check "vm e2e: status=OK" has_line "$T_RES" "status=OK"
check "vm e2e: sigless=OK" has_line "$T_RES" "sigless=OK"

# VM-lane non-permissive DeSMACK e2e (foreign-desmack scenario): the shell
# applier + fixture smack table drive DeSMACK with no manager Park state.
R=$TMP/vm-desmack; make_root "$R"; mark_sinon "$R"; smack_plain "$R"
cp "$VM/fixtures/bin/launcher.bin" "$R/app/bin/AppLauncher"
cp "$VM/fixtures/bin/appupgrade.bin" "$R/app/bin/AppUpgrade"
cp "$VM/fixtures/bin/scomo.bin" "$R/app/bin/AppScomoDM"
cp "$VM/fixtures/bin/dmclient.bin" "$R/app/bin/AppDMClient"
T_ROOT=$R; T_RES=$TMP/results/vm-desmack.txt; T_LOG=$TMP/logs/vm-desmack.log
T_PAYLOAD=$VM/install/payload
run_boot
check "vm desmack e2e: rc 0" [ $RC -eq 0 ]
check "vm desmack e2e: desmack=OK" has_line "$T_RES" "desmack=OK"
check "vm desmack e2e: flag created" [ -f "$R/etc/smack_permissive" ]
check "vm desmack e2e: sigless=OK" has_line "$T_RES" "sigless=OK"
T_PAYLOAD=$USB/payload

# ---------- 18. ALLOW_SYNTHETIC build → FIXTURES.txt + bootstrap warning ----------
env SCOURGE_OUT_DIR="$TMP/synth" SCOURGE_ALLOW_SYNTHETIC=1 \
    sh "$PKG/scripts/build_payload.sh" > "$TMP/logs/build-synth.log" 2>&1
RC=$?
check "synthetic build: rc 0" [ $RC -eq 0 ]
check "synthetic build: FIXTURES.txt written" [ -f "$TMP/synth/usb/FIXTURES.txt" ]
check "synthetic build: fixture gates included" [ -f "$TMP/synth/usb/payload/update_gates.json" ]
R=$TMP/synth-warn; make_root "$R"; mark_sinon "$R"
T_ROOT=$R; T_RES=$TMP/results/synth-warn.txt; T_LOG=$TMP/logs/synth-warn.log
T_PAYLOAD=$TMP/synth/usb/payload
run_boot --scope additive --dry-run
check "synthetic stick: warning recorded" has_kv "$T_RES" "synthetic-fixtures-present"
T_PAYLOAD=$USB/payload

# ---------- 19. fixture generator parity (host python3, optional) ----------
if command -v python3 >/dev/null 2>&1; then
    python3 "$FIX/gen_fixtures.py" --out "$TMP/gencheck" > /dev/null 2>&1
    RC=$?
    check "fixture generator runs" [ $RC -eq 0 ]
    check "fixture parity: bin/" diff -r "$TMP/gencheck/bin" "$SIGFIX/bin"
    check "fixture parity: patch_table.tsv" diff -q "$TMP/gencheck/patch_table.tsv" "$SIGFIX/patch_table.tsv"
    check "fixture parity: patch_table.json" diff -q "$TMP/gencheck/patch_table.json" "$SIGFIX/patch_table.json"
    check "fixture parity: update_gates.json" diff -q "$TMP/gencheck/update_gates.json" "$SIGFIX/update_gates.json"
else
    ok "fixture generator parity (skipped: no python3 on host)"
fi

# ---------- 20. real sigless appliers vs fixture tables (when landed) ----------
if [ -f "$ROOT/packages/sigless/scripts/apply_patch.py" ] && command -v python3 >/dev/null 2>&1; then
    OUT=$(python3 "$ROOT/packages/sigless/scripts/apply_patch.py" \
        --table "$SIGFIX/patch_table.json" --kind launcher \
        --binary "$SIGFIX/bin/launcher.bin" 2>&1)
    RC=$?
    check "real apply_patch.py: fixture stock dispatches" [ $RC -eq 0 ]
    check "real apply_patch.py: status would-patch" out_has "status=would-patch"
    OUT=$(python3 "$ROOT/packages/sigless/scripts/apply_patch.py" \
        --table "$SIGFIX/patch_table.json" --kind launcher \
        --binary "$SIGFIX/bin/unknown.bin" 2>&1)
    RC=$?
    check "real apply_patch.py: unknown binary rc 1" [ $RC -eq 1 ]
    check "real apply_patch.py: error=unknown-binary" out_has "error=unknown-binary"
else
    ok "real apply_patch.py integration (skipped: not available)"
fi
if [ -f "$ROOT/packages/sigless/scripts/apply_patch.sh" ]; then
    OUT=$(sh "$ROOT/packages/sigless/scripts/apply_patch.sh" \
        --table "$SIGFIX/patch_table.tsv" --kind launcher \
        --binary "$SIGFIX/bin/launcher.bin" 2>&1)
    RC=$?
    check "real apply_patch.sh: fixture stock dispatches" [ $RC -eq 0 ]
    OUT=$(sh "$ROOT/packages/sigless/scripts/apply_patch.sh" \
        --table "$SIGFIX/patch_table.tsv" --kind launcher \
        --binary "$SIGFIX/bin/unknown.bin" 2>&1)
    RC=$?
    check "real apply_patch.sh: unknown binary rc 1" [ $RC -eq 1 ]
    check "real apply_patch.sh: error=unknown-binary" out_has "error=unknown-binary"
else
    ok "real apply_patch.sh integration (skipped: not landed yet)"
fi

# ---------- 20b. real smack applier vs fixture smack table (when landed) ----------
if [ -f "$SMACK_SH" ] && [ -f "$USB/payload/sigless/smack_table.tsv" ]; then
    R=$TMP/smack-real; make_root "$R"; smack_plain "$R"
    OUT=$(sh "$SMACK_SH" --table "$USB/payload/sigless/smack_table.tsv" --fs-root "$R" 2>&1)
    RC=$?
    check "real apply_smack.sh: stock root rc 0" [ $RC -eq 0 ]
    check "real apply_smack.sh: status would-apply" out_has "status=would-apply"
    OUT=$(sh "$SMACK_SH" --table "$USB/payload/sigless/smack_table.tsv" --fs-root "$R" --apply 2>&1)
    RC=$?
    check "real apply_smack.sh: apply rc 0" [ $RC -eq 0 ]
    check "real apply_smack.sh: status applied" out_has "status=applied"
    check "real apply_smack.sh: flag created" [ -f "$R/etc/smack_permissive" ]
    OUT=$(sh "$SMACK_SH" --table "$USB/payload/sigless/smack_table.tsv" --fs-root "$R" 2>&1)
    RC=$?
    check "real apply_smack.sh: re-check rc 0" [ $RC -eq 0 ]
    check "real apply_smack.sh: status already-permissive" out_has "status=already-permissive"
    printf 'tampered\n' > "$R/etc/smack_setup.sh"
    OUT=$(sh "$SMACK_SH" --table "$USB/payload/sigless/smack_table.tsv" --fs-root "$R" 2>&1)
    RC=$?
    check "real apply_smack.sh: tampered script rc 1" [ $RC -eq 1 ]
    check "real apply_smack.sh: error unknown-smack" out_has "error=unknown-smack"
else
    ok "real apply_smack.sh integration (skipped: not landed yet)"
fi

# ---------- summary ----------
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
