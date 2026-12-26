#!/bin/bash
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# Foreign-jailbreak installer fixture-state probe (VM lab only).
#
# Parameterised by FOREIGN_PLATFORM=sinon|usb2root|ndg|native|unknown|ndg-overlay|desmack|eris.  This runs the
# real payload bootstrap against a disposable synthetic fixture root under
# /tmp/foreign-fixture.  Synthetic binaries and a synthetic schema-2 patch
# table are created here; no OEM bytes, firmware data or policy claims are
# involved.  The fixture state stands in for a post-jailbreak state only; it
# does not prove real jailbreak runtime behaviour or any car result.
set -u
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

FIX=/tmp/foreign-fixture
PLATFORM=${FOREIGN_PLATFORM:-}
PAYLOAD=
STICK=
PAYLOAD_DIR=
BOOTSTRAP=

cleanup() {
    cd / 2>/dev/null || true
    umount /media/payload 2>/dev/null || true
    rm -rf "$FIX" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

unset SCOURGE_ROOT SCOURGE_PLATFORM SCOURGE_DRY_RUN SCOURGE_SCOPE \
    SCOURGE_FS_ROOT SCOURGE_RW_BASE SCOURGE_BIN_DIR SCOURGE_ETC_DIR \
    SCOURGE_INIT_ROOT_DIR SCOURGE_NO_SYSTEMD SCOURGE_NO_REMOUNT \
    SCOURGE_PATCH_TABLE SCOURGE_RESULT_FILE SCOURGE_PAYLOAD_DIR \
    NDG_LAUNCHER 2>/dev/null || true

case "$PLATFORM" in
    sinon) CP=foreign-sinon ;;
    usb2root) CP=foreign-usb2root ;;
    native) CP=foreign-native ;;
    ndg) CP=foreign-ndg ;;
    unknown) CP=foreign-unknown ;;
    ndg-overlay) CP=foreign-ndg-overlay ;;
    desmack) CP=foreign-desmack ;;
    eris) CP=foreign-eris ;;
    *)
        echo "HARNESS_FAIL foreign-install (unknown FOREIGN_PLATFORM: $PLATFORM)"
        exit 1
        ;;
esac

fail() {
    check=${1:-foreign-install}
    detail=${2:-failed}
    echo "HARNESS_FAIL $check ($detail)"
    for f in "$FIX"/result-*.txt "$FIX"/*.log \
             "$FIX"/unknown-gate/result-*.txt "$FIX"/unknown-gate/*.log; do
        [ -f "$f" ] || continue
        echo "--- $f (tail)"
        tail -n 25 "$f" 2>/dev/null || true
    done
    exit 1
}

pass_check() {
    case "$1" in
        foreign-sinon-detect) echo 'HARNESS_CHECK foreign-sinon-detect PASS' ;;
        foreign-sinon-dry-run) echo 'HARNESS_CHECK foreign-sinon-dry-run PASS' ;;
        foreign-sinon-install) echo 'HARNESS_CHECK foreign-sinon-install PASS' ;;
        foreign-sinon-smack-verify-only) echo 'HARNESS_CHECK foreign-sinon-smack-verify-only PASS' ;;
        foreign-sinon-tier-gate) echo 'HARNESS_CHECK foreign-sinon-tier-gate PASS' ;;
        foreign-sinon-verify) echo 'HARNESS_CHECK foreign-sinon-verify PASS' ;;
        foreign-sinon-idempotent) echo 'HARNESS_CHECK foreign-sinon-idempotent PASS' ;;
        foreign-sinon-uninstall) echo 'HARNESS_CHECK foreign-sinon-uninstall PASS' ;;
        foreign-usb2root-detect) echo 'HARNESS_CHECK foreign-usb2root-detect PASS' ;;
        foreign-usb2root-dry-run) echo 'HARNESS_CHECK foreign-usb2root-dry-run PASS' ;;
        foreign-usb2root-install) echo 'HARNESS_CHECK foreign-usb2root-install PASS' ;;
        foreign-usb2root-smack-anchors) echo 'HARNESS_CHECK foreign-usb2root-smack-anchors PASS' ;;
        foreign-usb2root-tier-gate) echo 'HARNESS_CHECK foreign-usb2root-tier-gate PASS' ;;
        foreign-usb2root-verify) echo 'HARNESS_CHECK foreign-usb2root-verify PASS' ;;
        foreign-usb2root-idempotent) echo 'HARNESS_CHECK foreign-usb2root-idempotent PASS' ;;
        foreign-usb2root-uninstall) echo 'HARNESS_CHECK foreign-usb2root-uninstall PASS' ;;
        foreign-native-detect) echo 'HARNESS_CHECK foreign-native-detect PASS' ;;
        foreign-native-dry-run) echo 'HARNESS_CHECK foreign-native-dry-run PASS' ;;
        foreign-native-install) echo 'HARNESS_CHECK foreign-native-install PASS' ;;
        foreign-native-loader-reinstall) echo 'HARNESS_CHECK foreign-native-loader-reinstall PASS' ;;
        foreign-native-tier-gate) echo 'HARNESS_CHECK foreign-native-tier-gate PASS' ;;
        foreign-native-verify) echo 'HARNESS_CHECK foreign-native-verify PASS' ;;
        foreign-native-idempotent) echo 'HARNESS_CHECK foreign-native-idempotent PASS' ;;
        foreign-native-uninstall) echo 'HARNESS_CHECK foreign-native-uninstall PASS' ;;
        foreign-ndg-detect) echo 'HARNESS_CHECK foreign-ndg-detect PASS' ;;
        foreign-ndg-refuse) echo 'HARNESS_CHECK foreign-ndg-refuse PASS' ;;
        foreign-ndg-no-writes) echo 'HARNESS_CHECK foreign-ndg-no-writes PASS' ;;
        foreign-unknown-detect) echo 'HARNESS_CHECK foreign-unknown-detect PASS' ;;
        foreign-unknown-refuse) echo 'HARNESS_CHECK foreign-unknown-refuse PASS' ;;
        foreign-unknown-no-writes) echo 'HARNESS_CHECK foreign-unknown-no-writes PASS' ;;
        foreign-ndg-overlay-detect) echo 'HARNESS_CHECK foreign-ndg-overlay-detect PASS' ;;
        foreign-ndg-overlay-install) echo 'HARNESS_CHECK foreign-ndg-overlay-install PASS' ;;
        foreign-ndg-overlay-net-skipped) echo 'HARNESS_CHECK foreign-ndg-overlay-net-skipped PASS' ;;
        foreign-ndg-overlay-verify) echo 'HARNESS_CHECK foreign-ndg-overlay-verify PASS' ;;
        foreign-ndg-overlay-uninstall) echo 'HARNESS_CHECK foreign-ndg-overlay-uninstall PASS' ;;
        foreign-desmack-detect) echo 'HARNESS_CHECK foreign-desmack-detect PASS' ;;
        foreign-desmack-install) echo 'HARNESS_CHECK foreign-desmack-install PASS' ;;
        foreign-desmack-apply) echo 'HARNESS_CHECK foreign-desmack-apply PASS' ;;
        foreign-desmack-verify) echo 'HARNESS_CHECK foreign-desmack-verify PASS' ;;
        foreign-desmack-idempotent) echo 'HARNESS_CHECK foreign-desmack-idempotent PASS' ;;
        foreign-desmack-uninstall) echo 'HARNESS_CHECK foreign-desmack-uninstall PASS' ;;
        foreign-eris-detect) echo 'HARNESS_CHECK foreign-eris-detect PASS' ;;
        foreign-eris-dry-run) echo 'HARNESS_CHECK foreign-eris-dry-run PASS' ;;
        foreign-eris-install) echo 'HARNESS_CHECK foreign-eris-install PASS' ;;
        foreign-eris-smack-verify-only) echo 'HARNESS_CHECK foreign-eris-smack-verify-only PASS' ;;
        foreign-eris-tier-gate) echo 'HARNESS_CHECK foreign-eris-tier-gate PASS' ;;
        foreign-eris-verify) echo 'HARNESS_CHECK foreign-eris-verify PASS' ;;
        foreign-eris-idempotent) echo 'HARNESS_CHECK foreign-eris-idempotent PASS' ;;
        foreign-eris-uninstall) echo 'HARNESS_CHECK foreign-eris-uninstall PASS' ;;
        *)
            echo "HARNESS_FAIL foreign-install (unknown check: $1)"
            exit 1
            ;;
    esac
}

sha_of() {
    sha256sum "$1" 2>/dev/null | cut -d' ' -f1
}

snapshot_tree() {
    for root in "$@"; do
        if [ ! -e "$root" ]; then
            echo "ABSENT $root"
            continue
        fi
        find "$root" -type d 2>/dev/null
        find "$root" -type f -exec sha256sum {} \; 2>/dev/null
        find "$root" -type l 2>/dev/null | while IFS= read -r link; do
            printf 'LINK %s -> %s\n' "$link" "$(readlink "$link" 2>/dev/null || echo '?')"
        done
    done | LC_ALL=C sort
}

res_has() {
    grep -Fqx "$2" "$1" 2>/dev/null
}

res_has_prefix() {
    grep -q "$2" "$1" 2>/dev/null
}

write_table() {
    cat > "$1" <<'JSON'
{
  "schema": 2,
  "generated_by": "tools/vm/probes/foreign-install.sh (synthetic VM fixture)",
  "kinds": {
    "launcher": {
      "label": "SyntheticLauncher",
      "path": "/app/bin/AppLauncher",
      "entries": [
        {
          "stock_sha256": "d3e7574b78a269437f923d92e0750d4c50b976021042a0d6e68eab1832db3632",
          "patched_sha256": "0001fbc0a7f2e1b8ba7fe1c4417e7749160b7717bd533380d5e891aaa27be695",
          "size": 64,
          "firmware": ["VM-SYNTHETIC-FIXTURE"],
          "validation": "synthetic fixture bytes for VM scenario only; not firmware data",
          "patches": [
            {"name": "SYNTH_LAUNCHER", "offset": 24, "expect_hex": "4c43485253544b31", "patch_hex": "4c43485250415431"}
          ]
        }
      ]
    },
    "appupgrade": {
      "label": "SyntheticAppupgrade",
      "path": "/app/bin/AppUpgrade",
      "entries": [
        {
          "stock_sha256": "91af8acea89ad0e0bc1e019d4b60c466201219873b29a6b4f2ca829a8351b9c0",
          "patched_sha256": "93d46e646b2921a5edb0983313e881d04f2d1217ab27383f62580b5b00d1df65",
          "size": 64,
          "firmware": ["VM-SYNTHETIC-FIXTURE"],
          "validation": "synthetic fixture bytes for VM scenario only; not firmware data",
          "patches": [
            {"name": "SYNTH_APPUPGRADE", "offset": 24, "expect_hex": "4150555053544b31", "patch_hex": "4150555050415431"}
          ]
        }
      ]
    },
    "scomo": {
      "label": "SyntheticScomo",
      "path": "/app/bin/AppScomoDM",
      "entries": [
        {
          "stock_sha256": "3dcbb24592d956ca5cc6d903e0e42bd80f4754b8cd147f923de0c02341bfba3e",
          "patched_sha256": "bc970e959362bc1fe75887b7d415023ae0c08b29d64a6d58d6d157f763204e1a",
          "size": 64,
          "firmware": ["VM-SYNTHETIC-FIXTURE"],
          "validation": "synthetic fixture bytes for VM scenario only; not firmware data",
          "patches": [
            {"name": "SYNTH_SCOMO", "offset": 24, "expect_hex": "53434d4f53544b31", "patch_hex": "53434d4f50415431"}
          ]
        }
      ]
    },
    "dmclient": {
      "label": "SyntheticDmclient",
      "path": "/app/bin/AppDMClient",
      "entries": [
        {
          "stock_sha256": "afbf872b9c0f477ef2b5f06429e72ca90579a3c7dca0b0f00677c0a85da1f1b6",
          "patched_sha256": "dc32d8198f8e43e2ea1007ed86c63b7b881e8b197e18a2a302f7a40bfc745883",
          "size": 64,
          "firmware": ["VM-SYNTHETIC-FIXTURE"],
          "validation": "synthetic fixture bytes for VM scenario only; not firmware data",
          "patches": [
            {"name": "SYNTH_DMCLIENT", "offset": 24, "expect_hex": "444d4353544b3031", "patch_hex": "444d435041543031"}
          ]
        }
      ]
    }
  }
}
JSON
    tsv=${1%.json}.tsv
    printf 'KIND\t%s\t%s\t%s\n' \
        launcher SyntheticLauncher /app/bin/AppLauncher > "$tsv"
    printf 'KIND\t%s\t%s\t%s\n' \
        appupgrade SyntheticAppupgrade /app/bin/AppUpgrade >> "$tsv"
    printf 'KIND\t%s\t%s\t%s\n' \
        scomo SyntheticScomo /app/bin/AppScomoDM >> "$tsv"
    printf 'KIND\t%s\t%s\t%s\n' \
        dmclient SyntheticDmclient /app/bin/AppDMClient >> "$tsv"
    printf 'ENTRY\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        launcher d3e7574b78a269437f923d92e0750d4c50b976021042a0d6e68eab1832db3632 \
        0001fbc0a7f2e1b8ba7fe1c4417e7749160b7717bd533380d5e891aaa27be695 \
        64 VM-SYNTHETIC-FIXTURE \
        'synthetic fixture bytes for VM scenario only; not firmware data' >> "$tsv"
    printf 'ENTRY\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        appupgrade 91af8acea89ad0e0bc1e019d4b60c466201219873b29a6b4f2ca829a8351b9c0 \
        93d46e646b2921a5edb0983313e881d04f2d1217ab27383f62580b5b00d1df65 \
        64 VM-SYNTHETIC-FIXTURE \
        'synthetic fixture bytes for VM scenario only; not firmware data' >> "$tsv"
    printf 'ENTRY\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        scomo 3dcbb24592d956ca5cc6d903e0e42bd80f4754b8cd147f923de0c02341bfba3e \
        bc970e959362bc1fe75887b7d415023ae0c08b29d64a6d58d6d157f763204e1a \
        64 VM-SYNTHETIC-FIXTURE \
        'synthetic fixture bytes for VM scenario only; not firmware data' >> "$tsv"
    printf 'ENTRY\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        dmclient afbf872b9c0f477ef2b5f06429e72ca90579a3c7dca0b0f00677c0a85da1f1b6 \
        dc32d8198f8e43e2ea1007ed86c63b7b881e8b197e18a2a302f7a40bfc745883 \
        64 VM-SYNTHETIC-FIXTURE \
        'synthetic fixture bytes for VM scenario only; not firmware data' >> "$tsv"
    printf 'PATCH\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        launcher d3e7574b78a269437f923d92e0750d4c50b976021042a0d6e68eab1832db3632 \
        SYNTH_LAUNCHER 24 4c43485253544b31 4c43485250415431 \
        '\114\103\110\122\120\101\124\061' >> "$tsv"
    printf 'PATCH\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        appupgrade 91af8acea89ad0e0bc1e019d4b60c466201219873b29a6b4f2ca829a8351b9c0 \
        SYNTH_APPUPGRADE 24 4150555053544b31 4150555050415431 \
        '\101\120\125\120\120\101\124\061' >> "$tsv"
    printf 'PATCH\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        scomo 3dcbb24592d956ca5cc6d903e0e42bd80f4754b8cd147f923de0c02341bfba3e \
        SYNTH_SCOMO 24 53434d4f53544b31 53434d4f50415431 \
        '\123\103\115\117\120\101\124\061' >> "$tsv"
    printf 'PATCH\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        dmclient afbf872b9c0f477ef2b5f06429e72ca90579a3c7dca0b0f00677c0a85da1f1b6 \
        SYNTH_DMCLIENT 24 444d4353544b3031 444d435041543031 \
        '\104\115\103\120\101\124\060\061' >> "$tsv"
}

write_script() {
    printf '%s' "$2" > "$1"
    chmod 0755 "$1"
}

write_smack_permissive_fixture() {
    fs=$1
    printf 'scourge-fixture-flag\n' > "$fs/etc/smack_permissive"
    chmod 0644 "$fs/etc/smack_permissive"
    cat > "$fs/etc/smack_setup.sh" <<'EOF'
#!/bin/sh
# synthetic smack_setup.sh fixture (no OEM bytes)
if [ -f /etc/smack_permissive ]; then :; fi
EOF
    chmod 0755 "$fs/etc/smack_setup.sh"
}

write_sinon_fixture_markers() {
    fx=$1
    mkdir -p "$fx/fs/app/share/sinon"
    write_script "$fx/fs/app/share/sinon/sinon" '#!/bin/sh
exit 0
'
    cat > "$fx/fs/etc/systemd/system/sinon.service" <<'EOF'
[Unit]
Description=SINON synthetic fixture
After=smack-setup.service

[Service]
ExecStart=/app/share/sinon/sinon
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
    cat > "$fx/fs/etc/smack_setup.sh" <<'EOF'
#!/bin/sh
# synthetic smack_setup.sh fixture (no OEM bytes)
# SINON SMACK OVERRIDE
# bringup-switch=1
exit 0
EOF
    chmod 0755 "$fx/fs/etc/smack_setup.sh"
}

setup_fixture() {
    fx=$1
    plat=$2
    rm -rf "$fx"
    mkdir -p "$fx/fs/app/bin" "$fx/fs/app/share" \
             "$fx/fs/etc/systemd/system" "$fx/fs/etc/initial_root" \
             "$fx/fs/tmp" "$fx/rw"
    write_script "$fx/fs/app/bin/AppLauncher" \
        'SYNTH-launcher-STOCK-...LCHRSTK1-launcher-SYNTHETIC-BINARY-PADDI'
    write_script "$fx/fs/app/bin/AppUpgrade" \
        'SYNTH-appupgrade-STOCK-.APUPSTK1-appupgrade-SYNTHETIC-BINARY-PAD'
    write_script "$fx/fs/app/bin/AppScomoDM" \
        'SYNTH-scomo-STOCK-......SCMOSTK1-scomo-SYNTHETIC-BINARY-PADDING-'
    write_script "$fx/fs/app/bin/AppDMClient" \
        'SYNTH-dmclient-STOCK-...DMCSTK01-dmclient-SYNTHETIC-BINARY-PADDI'
    write_table "$fx/patch_table.json"
    case "$plat" in
        sinon)
            write_sinon_fixture_markers "$fx"
            ;;
        unknown)
            :
            ;;
        ndg-overlay)
            write_sinon_fixture_markers "$fx"
            cat > "$fx/fs/tmp/.ndg_car.conf" <<'EOF'
CARTYPE=SYNTH
LAUNCHER=sinon
SINON=1
EOF
            ;;
        usb2root)
            mkdir -p "$fx/rw/om"
            write_script "$fx/rw/om/boot.sh" '#!/bin/sh
echo synthetic-usb2root-boot
'
            write_smack_permissive_fixture "$fx/fs"
            ;;
        desmack)
            mkdir -p "$fx/rw/om"
            write_script "$fx/rw/om/boot.sh" '#!/bin/sh
echo synthetic-usb2root-boot
'
            cat > "$fx/fs/etc/smack_setup.sh" <<'EOF'
#!/bin/sh
# synthetic smack_setup.sh fixture (no OEM bytes)
onlycap=Privileged
EOF
            chmod 0755 "$fx/fs/etc/smack_setup.sh"
            ;;
        eris)
            mkdir -p "$fx/fs/app/share/eris" \
                     "$fx/fs/etc/systemd/system/multi-user.target.wants"
            write_script "$fx/fs/app/share/eris/eris" '#!/bin/sh
exit 0
'
            cat > "$fx/fs/etc/systemd/system/eris.service" <<'EOF'
[Unit]
Description=ERIS synthetic fixture
After=smack-setup.service

[Service]
ExecStart=/app/share/eris/eris
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
            ln -sfn ../eris.service \
                "$fx/fs/etc/systemd/system/multi-user.target.wants/eris.service"
            cat > "$fx/fs/etc/smack_setup.sh" <<'EOF'
#!/bin/sh
# synthetic smack_setup.sh fixture (no OEM bytes)
# ERIS SMACK OVERRIDE
# bringup-switch=1
exit 0
EOF
            chmod 0755 "$fx/fs/etc/smack_setup.sh"
            ;;
        native)
            write_script "$fx/fs/etc/initial_root/run_stuff_loader.sh" '#!/bin/sh
echo synthetic-preexisting-loader
'
            cat > "$fx/fs/etc/systemd/system/initial-root-failsafe.service" <<'EOF'
[Unit]
Description=Preexisting synthetic failsafe unit

[Service]
ExecStart=/bin/sh /etc/initial_root/run_stuff_loader.sh

[Install]
WantedBy=multi-user.target
EOF
            write_smack_permissive_fixture "$fx/fs"
            ;;
        ndg)
            cat > "$fx/fs/tmp/.ndg_car.conf" <<'EOF'
CARTYPE=SYNTH
LAUNCHER=usb2root
EOF
            ;;
        *)
            echo "HARNESS_FAIL foreign-install (unknown fixture platform: $plat)"
            exit 1
            ;;
    esac
}

run_bs() {
    fx=$1
    res=$2
    log=$3
    action=$4
    shift 4
    rm -f "$res"
    SCOURGE_FS_ROOT="$fx/fs" \
    SCOURGE_RW_BASE="$fx/rw" \
    SCOURGE_BIN_DIR="$fx/fs/app/share/scourge/bin" \
    SCOURGE_ETC_DIR="$fx/fs/etc/systemd/system" \
    SCOURGE_INIT_ROOT_DIR="$fx/fs/etc/initial_root" \
    SCOURGE_NO_SYSTEMD=1 \
    SCOURGE_NO_REMOUNT=1 \
    SCOURGE_PATCH_TABLE="$fx/patch_table.tsv" \
    SCOURGE_RESULT_FILE="$res" \
    SCOURGE_FIXTURE_CALL_LOG="$fx/manager-calls.log" \
    SCOURGE_PAYLOAD_DIR="$PAYLOAD_DIR" \
    sh "$BOOTSTRAP" --action "$action" --payload "$PAYLOAD_DIR" --result "$res" "$@" \
        > "$log" 2>&1
}

assert_tier_b_stock() {
    fs=$1
    [ "$(sha_of "$fs/app/bin/AppLauncher")" = "d3e7574b78a269437f923d92e0750d4c50b976021042a0d6e68eab1832db3632" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppUpgrade")" = "91af8acea89ad0e0bc1e019d4b60c466201219873b29a6b4f2ca829a8351b9c0" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppScomoDM")" = "3dcbb24592d956ca5cc6d903e0e42bd80f4754b8cd147f923de0c02341bfba3e" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppDMClient")" = "afbf872b9c0f477ef2b5f06429e72ca90579a3c7dca0b0f00677c0a85da1f1b6" ] || return 1
    return 0
}

assert_tier_b_patched() {
    fs=$1
    [ "$(sha_of "$fs/app/bin/AppLauncher")" = "0001fbc0a7f2e1b8ba7fe1c4417e7749160b7717bd533380d5e891aaa27be695" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppUpgrade")" = "93d46e646b2921a5edb0983313e881d04f2d1217ab27383f62580b5b00d1df65" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppScomoDM")" = "bc970e959362bc1fe75887b7d415023ae0c08b29d64a6d58d6d157f763204e1a" ] || return 1
    [ "$(sha_of "$fs/app/bin/AppDMClient")" = "dc32d8198f8e43e2ea1007ed86c63b7b881e8b197e18a2a302f7a40bfc745883" ] || return 1
    return 0
}

assert_installed_tier_c() {
    fx=$1
    with_network=${2:-1}
    fs=$fx/fs
    bin=$fs/app/share/scourge/bin
    etc=$fs/etc/systemd/system
    init=$fs/etc/initial_root
    [ -x "$bin/scourge-pkg" ] || return 1
    for name in scourged scourge-launch scourge-term; do
        [ -f "$bin/$name" ] || return 1
    done
    for src in "$PAYLOAD_DIR"/bin/*; do
        [ -f "$src" ] || continue
        name=$(basename "$src")
        [ -f "$bin/$name" ] || return 1
        cmp -s "$src" "$bin/$name" || return 1
    done
    for name in scourged.service scourge-term.service; do
        [ -f "$etc/$name" ] || return 1
    done
    for src in "$PAYLOAD_DIR"/systemd/*.service; do
        [ -f "$src" ] || continue
        name=$(basename "$src")
        [ -f "$etc/$name" ] || return 1
        cmp -s "$src" "$etc/$name" || return 1
    done
    [ -f "$init/run_stuff_loader.sh" ] || return 1
    cmp -s "$PAYLOAD_DIR/loader/run_stuff_loader.sh" "$init/run_stuff_loader.sh" || return 1
    [ -f "$etc/initial-root-failsafe.service" ] || return 1
    cmp -s "$PAYLOAD_DIR/loader/initial-root-failsafe.service" "$etc/initial-root-failsafe.service" || return 1
    find "$etc" -type l -name 'initial-root-failsafe.service' 2>/dev/null | grep -q . || return 1
    if [ -f "$PAYLOAD_DIR/loader/updater_guard.sh" ]; then
        [ -f "$init/updater_guard.sh" ] || return 1
        cmp -s "$PAYLOAD_DIR/loader/updater_guard.sh" "$init/updater_guard.sh" || return 1
    fi
    if [ "$with_network" = 1 ]; then
        if [ -f "$PAYLOAD_DIR/network/bin/wifi_daemon" ]; then
            [ -f "$fx/rw/wifi/wifi_daemon" ] || return 1
            cmp -s "$PAYLOAD_DIR/network/bin/wifi_daemon" "$fx/rw/wifi/wifi_daemon" || return 1
        fi
        if [ -f "$PAYLOAD_DIR/network/bin/dropbearmulti" ]; then
            [ -f "$fx/rw/wifi/bin/dropbearmulti" ] || return 1
            cmp -s "$PAYLOAD_DIR/network/bin/dropbearmulti" "$fx/rw/wifi/bin/dropbearmulti" || return 1
            [ -L "$fx/rw/wifi/bin/dropbear" ] && [ -e "$fx/rw/wifi/bin/dropbear" ] || return 1
            [ -L "$fx/rw/wifi/bin/dropbearkey" ] && [ -e "$fx/rw/wifi/bin/dropbearkey" ] || return 1
        fi
        if [ -f "$PAYLOAD_DIR/network/systemd/wifi-daemon.service" ]; then
            [ -f "$etc/wifi-daemon.service" ] || return 1
            cmp -s "$PAYLOAD_DIR/network/systemd/wifi-daemon.service" "$etc/wifi-daemon.service" || return 1
        fi
    fi
    return 0
}

assert_tier_c_removed() {
    fx=$1
    plat=$2
    fs=$fx/fs
    bin=$fs/app/share/scourge/bin
    etc=$fs/etc/systemd/system
    init=$fs/etc/initial_root
    for name in scourge-pkg scourged scourge-launch scourge-term; do
        [ ! -e "$bin/$name" ] || return 1
    done
    for src in "$PAYLOAD_DIR"/bin/*; do
        [ -f "$src" ] || continue
        name=$(basename "$src")
        [ ! -e "$bin/$name" ] || return 1
    done
    for name in scourged.service scourge-term.service; do
        [ ! -e "$etc/$name" ] && [ ! -L "$etc/$name" ] || return 1
    done
    for src in "$PAYLOAD_DIR"/systemd/*.service; do
        [ -f "$src" ] || continue
        name=$(basename "$src")
        [ ! -e "$etc/$name" ] && [ ! -L "$etc/$name" ] || return 1
    done
    [ ! -e "$fx/rw/wifi/wifi_daemon" ] || return 1
    [ ! -e "$fx/rw/wifi/bin/dropbearmulti" ] || return 1
    [ ! -e "$fx/rw/wifi/bin/dropbear" ] && [ ! -L "$fx/rw/wifi/bin/dropbear" ] || return 1
    [ ! -e "$fx/rw/wifi/bin/dropbearkey" ] && [ ! -L "$fx/rw/wifi/bin/dropbearkey" ] || return 1
    [ ! -e "$etc/wifi-daemon.service" ] && [ ! -L "$etc/wifi-daemon.service" ] || return 1
    case "$plat" in
        sinon|usb2root|eris)
            [ ! -e "$init/run_stuff_loader.sh" ] || return 1
            [ ! -e "$etc/initial-root-failsafe.service" ] || return 1
            [ ! -L "$etc/multi-user.target.wants/initial-root-failsafe.service" ] || return 1
            ;;
    esac
    return 0
}

receipt_has_field() {
    file=$1
    key=$2
    val=$3
    [ -f "$file" ] && grep -Eq "\"$key\"[[:space:]]*:[[:space:]]*\"$val\"" "$file"
}

check_install_result() {
    res=$1
    plat=$2
    coexistence=${3:-none}
    networking=${4:-OK}
    res_has "$res" "status=OK" || return 1
    res_has "$res" "action=install" || return 1
    res_has "$res" "platform=$plat" || return 1
    res_has "$res" "scope=minimal" || return 1
    res_has "$res" "coexistence=$coexistence" || return 1
    res_has "$res" "tier_c=OK" || return 1
    res_has "$res" "manager=OK" || return 1
    res_has "$res" "run_stuff_loader=OK" || return 1
    res_has "$res" "networking=$networking" || return 1
    res_has "$res" "sigless=OK" || return 1
    grep -Eq '^sigfree=(OK|verify-only)$' "$res" || return 1
    grep -Eq '^desmack=(OK|already-permissive|sinon-permissive-verify-only|eris-permissive-verify-only)$' "$res" || return 1
    return 0
}

check_idempotent_result() {
    res=$1
    plat=$2
    coexistence=${3:-none}
    networking=${4:-OK}
    res_has "$res" "status=OK" || return 1
    res_has "$res" "action=noop" || return 1
    res_has "$res" "platform=$plat" || return 1
    res_has "$res" "scope=minimal" || return 1
    res_has "$res" "coexistence=$coexistence" || return 1
    res_has "$res" "tier_c=OK" || return 1
    res_has "$res" "manager=OK" || return 1
    res_has "$res" "run_stuff_loader=OK" || return 1
    res_has "$res" "networking=$networking" || return 1
    res_has "$res" "sigless=OK" || return 1
    grep -Eq '^sigfree=(OK|verify-only)$' "$res" || return 1
    grep -Eq '^desmack=(OK|already-permissive|sinon-permissive-verify-only|eris-permissive-verify-only)$' "$res" || return 1
    return 0
}

check_verify_result() {
    res=$1
    plat=$2
    networking=${3:-}
    res_has "$res" "status=OK" || return 1
    res_has "$res" "action=verify" || return 1
    res_has "$res" "platform=$plat" || return 1
    res_has "$res" "manager=OK" || return 1
    grep -Eq '^(run_stuff_loader|loader)=OK$' "$res" || return 1
    res_has "$res" "sigless=OK" || return 1
    grep -Eq '^sigfree=' "$res" || return 1
    if [ -n "$networking" ]; then
        res_has "$res" "networking=$networking" || return 1
    fi
    return 0
}

run_tier_gate_negative() {
    plat=$1
    check=$2
    ug="$FIX/unknown-gate"
    setup_fixture "$ug" "$plat"
    printf 'X' >> "$ug/fs/app/bin/AppLauncher"
    before=$(snapshot_tree "$ug/fs" "$ug/rw")
    res="$ug/result-tier-gate.txt"
    run_bs "$ug" "$res" "$ug/tier-gate.log" install
    rc=$?
    [ "$rc" -ne 0 ] || fail "$check" "unknown-hash install unexpectedly succeeded"
    [ -f "$res" ] || fail "$check" "unknown-hash result file missing"
    res_has "$res" "status=FAIL" || fail "$check" "unknown-hash result status not FAIL"
    res_has "$res" "error=tier-b-unknown-binary" || fail "$check" "unknown-hash error line missing"
    after=$(snapshot_tree "$ug/fs" "$ug/rw")
    [ "$before" = "$after" ] || fail "$check" "unknown-hash preflight wrote to target"
    unk_sha=$(sha_of "$ug/fs/app/bin/AppLauncher")
    if ! grep -qi "$unk_sha" "$res" "$ug/tier-gate.log" 2>/dev/null; then
        fail "$check" "unknown-hash output lacks binary sha256"
    fi
    if ! grep -q "docs/10" "$res" "$ug/tier-gate.log" 2>/dev/null; then
        fail "$check" "unknown-hash output lacks docs/10 derivation hint"
    fi
    pass_check "$check"
}

run_install_plateau() {
    plat=$1
    cp=$2
    setup_fixture "$FIX" "$plat"
    FS="$FIX/fs"
    RW="$FIX/rw"
    INITROOT="$FS/etc/initial_root"

    smack_script_sha=$(sha_of "$FS/etc/smack_setup.sh")
    smack_flag_sha=
    if [ -f "$FS/etc/smack_permissive" ]; then
        smack_flag_sha=$(sha_of "$FS/etc/smack_permissive")
    fi

    # dry-run: detect platform and preflight without writing target state
    before=$(snapshot_tree "$FS" "$RW")
    res="$FIX/result-dry-run.txt"
    if ! run_bs "$FIX" "$res" "$FIX/dry-run.log" install --dry-run; then
        fail "$cp-dry-run" "dry-run exited nonzero"
    fi
    [ -f "$res" ] || fail "$cp-dry-run" "dry-run result file missing"
    res_has "$res" "status=OK" || fail "$cp-dry-run" "dry-run status not OK"
    res_has "$res" "action=dry-run" || fail "$cp-dry-run" "dry-run action line missing"
    res_has "$res" "platform=$plat" || fail "$cp-detect" "dry-run platform mismatch"
    pass_check "$cp-detect"
    after=$(snapshot_tree "$FS" "$RW")
    [ "$before" = "$after" ] || fail "$cp-dry-run" "dry-run wrote to target"
    pass_check "$cp-dry-run"

    # install: Tier C + Tier B patching
    assert_tier_b_stock "$FS" || fail "$cp-install" "fixture stock bytes do not match embedded table"
    res="$FIX/result-install.txt"
    if ! run_bs "$FIX" "$res" "$FIX/install.log" install; then
        fail "$cp-install" "install exited nonzero"
    fi
    check_install_result "$res" "$plat" || fail "$cp-install" "install result lines do not match contract"
    assert_installed_tier_c "$FIX" || fail "$cp-install" "Tier C files were not installed correctly"
    assert_tier_b_patched "$FS" || fail "$cp-install" "Tier B synthetic binaries were not patched"
    receipt="$RW/scourge/receipts/bootstrap.json"
    [ -f "$receipt" ] || fail "$cp-install" "bootstrap receipt missing"
    receipt_has_field "$receipt" platform "$plat" || fail "$cp-install" "bootstrap receipt did not preserve platform=$plat"
    pass_check "$cp-install"
    POST_PLAT=$plat
    if [ -f "$INITROOT/run_stuff_loader.sh" ] || \
       [ -f "$FS/etc/systemd/system/initial-root-failsafe.service" ]; then
        POST_PLAT=native
    fi

    case "$plat" in
        sinon)
            [ -f "$FS/etc/smack_setup.sh" ] || fail "$cp-smack-verify-only" "smack_setup.sh missing"
            [ "$(sha_of "$FS/etc/smack_setup.sh")" = "$smack_script_sha" ] || fail "$cp-smack-verify-only" "smack_setup.sh was modified"
            grep -q 'SINON SMACK OVERRIDE' "$FS/etc/smack_setup.sh" || fail "$cp-smack-verify-only" "SINON override marker missing"
            [ ! -e "$FS/etc/smack_permissive" ] || fail "$cp-smack-verify-only" "smack_permissive unexpectedly created"
            grep -Eq '^desmack=(already-permissive|sinon-permissive-verify-only)$' "$res" || fail "$cp-smack-verify-only" "desmack not verify-only"
            pass_check "$cp-smack-verify-only"
            ;;
        eris)
            [ -f "$FS/etc/smack_setup.sh" ] || fail "$cp-smack-verify-only" "smack_setup.sh missing"
            [ "$(sha_of "$FS/etc/smack_setup.sh")" = "$smack_script_sha" ] || fail "$cp-smack-verify-only" "smack_setup.sh was modified"
            grep -q '# ERIS SMACK OVERRIDE' "$FS/etc/smack_setup.sh" || fail "$cp-smack-verify-only" "ERIS override marker missing"
            [ ! -e "$FS/etc/smack_permissive" ] || fail "$cp-smack-verify-only" "smack_permissive unexpectedly created"
            res_has "$res" "desmack=eris-permissive-verify-only" || fail "$cp-smack-verify-only" "desmack not ERIS verify-only"
            res_has "$res" "sigfree=verify-only" || fail "$cp-smack-verify-only" "sigfree not verify-only"
            pass_check "$cp-smack-verify-only"
            ;;
        usb2root)
            [ -f "$FS/etc/smack_setup.sh" ] || fail "$cp-smack-anchors" "smack_setup.sh missing"
            [ "$(sha_of "$FS/etc/smack_setup.sh")" = "$smack_script_sha" ] || fail "$cp-smack-anchors" "smack_setup.sh was modified"
            [ -f "$FS/etc/smack_permissive" ] || fail "$cp-smack-anchors" "smack_permissive missing"
            [ "$(sha_of "$FS/etc/smack_permissive")" = "$smack_flag_sha" ] || fail "$cp-smack-anchors" "smack_permissive was modified"
            grep -q '/etc/smack_permissive' "$FS/etc/smack_setup.sh" || fail "$cp-smack-anchors" "SMACK anchors missing"
            grep -Eq '^desmack=(already-permissive|sinon-permissive-verify-only)$' "$res" || fail "$cp-smack-anchors" "desmack not verify-only"
            pass_check "$cp-smack-anchors"
            ;;
        native)
            [ -f "$INITROOT/run_stuff_loader.sh" ] || fail "$cp-loader-reinstall" "run_stuff_loader.sh missing"
            cmp -s "$PAYLOAD_DIR/loader/run_stuff_loader.sh" "$INITROOT/run_stuff_loader.sh" || fail "$cp-loader-reinstall" "run_stuff_loader.sh not replaced by payload"
            [ -f "$FS/etc/systemd/system/initial-root-failsafe.service" ] || fail "$cp-loader-reinstall" "failsafe unit missing"
            cmp -s "$PAYLOAD_DIR/loader/initial-root-failsafe.service" "$FS/etc/systemd/system/initial-root-failsafe.service" || fail "$cp-loader-reinstall" "failsafe unit not replaced by payload"
            [ -L "$FS/etc/systemd/system/multi-user.target.wants/initial-root-failsafe.service" ] || fail "$cp-loader-reinstall" "failsafe enable symlink missing"
            pass_check "$cp-loader-reinstall"
            ;;
    esac

    run_tier_gate_negative "$plat" "$cp-tier-gate"

    # verify: read-only and per-component OK
    before=$(snapshot_tree "$FS" "$RW")
    res="$FIX/result-verify.txt"
    run_bs "$FIX" "$res" "$FIX/verify.log" verify
    rc=$?
    [ "$rc" -eq 0 ] || fail "$cp-verify" "verify exited nonzero"
    [ -f "$res" ] || fail "$cp-verify" "verify result file missing"
    check_verify_result "$res" "$POST_PLAT" || fail "$cp-verify" "verify result lines do not match contract"
    if [ "$plat" = eris ]; then
        res_has "$res" "desmack=eris-permissive-verify-only" \
            || fail "$cp-verify" "ERIS verify desmack line missing"
        res_has "$res" "sigfree=verify-only" \
            || fail "$cp-verify" "ERIS verify sigfree line missing"
    fi
    after=$(snapshot_tree "$FS" "$RW")
    [ "$before" = "$after" ] || fail "$cp-verify" "verify wrote to target"
    pass_check "$cp-verify"

    # idempotent reinstall
    fs_before=$(snapshot_tree "$FS")
    rw_before=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    res="$FIX/result-idempotent.txt"
    run_bs "$FIX" "$res" "$FIX/idempotent.log" install
    rc=$?
    [ "$rc" -eq 0 ] || fail "$cp-idempotent" "second install exited nonzero"
    [ -f "$res" ] || fail "$cp-idempotent" "second install result file missing"
    check_idempotent_result "$res" "$POST_PLAT" || fail "$cp-idempotent" "second install result lines do not match contract"
    assert_tier_b_patched "$FS" || fail "$cp-idempotent" "second install changed Tier B patches"
    fs_after=$(snapshot_tree "$FS")
    [ "$fs_before" = "$fs_after" ] || fail "$cp-idempotent" "second install changed target files"
    rw_after=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    [ "$rw_before" = "$rw_after" ] || fail "$cp-idempotent" "second install changed rw layout"
    res2="$FIX/result-verify-post-idempotent.txt"
    run_bs "$FIX" "$res2" "$FIX/verify2.log" verify
    rc=$?
    [ "$rc" -eq 0 ] || fail "$cp-idempotent" "verify after second install exited nonzero"
    check_verify_result "$res2" "$POST_PLAT" || fail "$cp-idempotent" "verify after second install result lines do not match contract"
    pass_check "$cp-idempotent"

    # uninstall: remove Tier C, preserve Tier B patches and wifi config
    mkdir -p "$RW/wifi"
    printf 'owner-wifi-keep\n' > "$RW/wifi/user.conf"
    sentinel_sha=$(sha_of "$RW/wifi/user.conf")
    res="$FIX/result-uninstall.txt"
    run_bs "$FIX" "$res" "$FIX/uninstall.log" uninstall
    rc=$?
    [ "$rc" -eq 0 ] || fail "$cp-uninstall" "uninstall exited nonzero"
    [ -f "$res" ] || fail "$cp-uninstall" "uninstall result file missing"
    res_has "$res" "status=OK" || fail "$cp-uninstall" "uninstall status not OK"
    res_has "$res" "action=uninstall" || fail "$cp-uninstall" "uninstall action line missing"
    res_has "$res" "platform=$POST_PLAT" || fail "$cp-uninstall" "uninstall platform mismatch"
    res_has "$res" "patches=kept-protected" || fail "$cp-uninstall" "uninstall did not record patches=kept-protected"
    assert_tier_c_removed "$FIX" "$plat" || fail "$cp-uninstall" "Tier C files were not removed"
    assert_tier_b_patched "$FS" || fail "$cp-uninstall" "Tier B patches were not kept"
    [ -f "$RW/wifi/user.conf" ] || fail "$cp-uninstall" "wifi user config was removed"
    [ "$(sha_of "$RW/wifi/user.conf")" = "$sentinel_sha" ] || fail "$cp-uninstall" "wifi user config was changed"
    res2="$FIX/result-uninstall-again.txt"
    run_bs "$FIX" "$res2" "$FIX/uninstall2.log" uninstall
    rc=$?
    [ "$rc" -eq 0 ] || fail "$cp-uninstall" "second uninstall exited nonzero"
    res_has "$res2" "status=OK" || fail "$cp-uninstall" "second uninstall status not OK"
    res_has "$res2" "patches=kept-protected" || fail "$cp-uninstall" "second uninstall lost kept-protected record"
    assert_tier_b_patched "$FS" || fail "$cp-uninstall" "second uninstall changed Tier B patches"
    pass_check "$cp-uninstall"
}

run_ndg_flow() {
    setup_fixture "$FIX" ndg
    FS="$FIX/fs"
    RW="$FIX/rw"
    before=$(snapshot_tree "$FS" "$RW")
    res="$FIX/result-ndg.txt"
    run_bs "$FIX" "$res" "$FIX/ndg.log" install
    rc=$?
    [ "$rc" -ne 0 ] || fail "foreign-ndg-refuse" "NDG-only install unexpectedly succeeded"
    [ -f "$res" ] || fail "foreign-ndg-refuse" "NDG result file missing"
    res_has "$res" "status=FAIL" || fail "foreign-ndg-refuse" "NDG status not FAIL"
    res_has "$res" "error=ndg-coexistence-only" || fail "foreign-ndg-refuse" "NDG error line missing"
    res_has "$res" "platform=ndg" || fail "foreign-ndg-detect" "NDG platform not detected"
    pass_check "foreign-ndg-detect"
    pass_check "foreign-ndg-refuse"
    after=$(snapshot_tree "$FS" "$RW")
    [ "$before" = "$after" ] || fail "foreign-ndg-no-writes" "NDG refusal wrote to target"
    pass_check "foreign-ndg-no-writes"
}

run_unknown_flow() {
    setup_fixture "$FIX" unknown
    FS="$FIX/fs"
    RW="$FIX/rw"
    before=$(snapshot_tree "$FS" "$RW")
    res="$FIX/result-unknown.txt"
    run_bs "$FIX" "$res" "$FIX/unknown.log" install
    rc=$?
    [ "$rc" -ne 0 ] || fail "foreign-unknown-refuse" "unknown-platform install unexpectedly succeeded"
    [ -f "$res" ] || fail "foreign-unknown-refuse" "unknown-platform result file missing"
    res_has "$res" "platform=unknown" || fail "foreign-unknown-detect" "unknown platform not detected"
    pass_check "foreign-unknown-detect"
    res_has "$res" "status=FAIL" || fail "foreign-unknown-refuse" "unknown-platform status not FAIL"
    res_has "$res" "error=unknown-platform" || fail "foreign-unknown-refuse" "unknown-platform error line missing"
    pass_check "foreign-unknown-refuse"
    after=$(snapshot_tree "$FS" "$RW")
    [ "$before" = "$after" ] || fail "foreign-unknown-no-writes" "unknown-platform refusal wrote to target"
    pass_check "foreign-unknown-no-writes"
}

run_ndg_overlay_flow() {
    setup_fixture "$FIX" ndg-overlay
    FS="$FIX/fs"
    RW="$FIX/rw"
    ETC="$FS/etc/systemd/system"
    INITROOT="$FS/etc/initial_root"

    inst="$FIX/result-overlay-install.txt"
    if ! run_bs "$FIX" "$inst" "$FIX/overlay-install.log" install; then
        fail "foreign-ndg-overlay-install" "overlay install exited nonzero"
    fi
    [ -f "$inst" ] || fail "foreign-ndg-overlay-install" "overlay install result missing"
    res_has "$inst" "platform=sinon" || fail "foreign-ndg-overlay-detect" "sinon platform not detected under NDG overlay"
    res_has "$inst" "coexistence=ndg" || fail "foreign-ndg-overlay-detect" "NDG coexistence not detected"
    pass_check "foreign-ndg-overlay-detect"

    check_install_result "$inst" sinon ndg skipped-ndg-conflict \
        || fail "foreign-ndg-overlay-install" "overlay install result lines do not match contract"
    assert_installed_tier_c "$FIX" 0 \
        || fail "foreign-ndg-overlay-install" "overlay Tier C manager/loader files not installed correctly"
    assert_tier_b_patched "$FS" || fail "foreign-ndg-overlay-install" "Tier B synthetic binaries were not patched"
    receipt="$RW/scourge/receipts/bootstrap.json"
    [ -f "$receipt" ] || fail "foreign-ndg-overlay-install" "overlay bootstrap receipt missing"
    receipt_has_field "$receipt" platform sinon \
        || fail "foreign-ndg-overlay-install" "overlay receipt did not preserve platform=sinon"
    receipt_has_field "$receipt" coexistence ndg \
        || fail "foreign-ndg-overlay-install" "overlay receipt did not preserve coexistence=ndg"

    POST_PLAT=sinon
    if [ -f "$INITROOT/run_stuff_loader.sh" ] || \
       [ -f "$ETC/initial-root-failsafe.service" ]; then
        POST_PLAT=native
    fi

    fs_before=$(snapshot_tree "$FS")
    rw_before=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    noop="$FIX/result-overlay-idempotent.txt"
    run_bs "$FIX" "$noop" "$FIX/overlay-idempotent.log" install
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-ndg-overlay-install" "second overlay install exited nonzero"
    [ -f "$noop" ] || fail "foreign-ndg-overlay-install" "second overlay install result missing"
    check_idempotent_result "$noop" "$POST_PLAT" ndg skipped-ndg-conflict \
        || fail "foreign-ndg-overlay-install" "second overlay install result lines do not match contract"
    assert_tier_b_patched "$FS" || fail "foreign-ndg-overlay-install" "second overlay install changed Tier B patches"
    fs_after=$(snapshot_tree "$FS")
    [ "$fs_before" = "$fs_after" ] || fail "foreign-ndg-overlay-install" "second overlay install changed target files"
    rw_after=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    [ "$rw_before" = "$rw_after" ] || fail "foreign-ndg-overlay-install" "second overlay install changed rw layout"
    pass_check "foreign-ndg-overlay-install"

    res_has "$inst" "networking=skipped-ndg-conflict" \
        || fail "foreign-ndg-overlay-net-skipped" "overlay install did not report networking skipped"
    grep -Eq '^warnings=.*ndg-wifi-conflict' "$inst" \
        || fail "foreign-ndg-overlay-net-skipped" "overlay install lacked ndg-wifi-conflict warning"
    [ ! -e "$RW/wifi/wifi_daemon" ] \
        || fail "foreign-ndg-overlay-net-skipped" "wifi_daemon installed despite NDG conflict"
    [ ! -e "$RW/wifi/bin/dropbearmulti" ] \
        || fail "foreign-ndg-overlay-net-skipped" "dropbearmulti installed despite NDG conflict"
    [ ! -e "$ETC/wifi-daemon.service" ] \
        || fail "foreign-ndg-overlay-net-skipped" "wifi-daemon.service installed despite NDG conflict"
    [ ! -e "$RW/wifi/bin/dropbear" ] && [ ! -L "$RW/wifi/bin/dropbear" ] \
        || fail "foreign-ndg-overlay-net-skipped" "dropbear symlink installed despite NDG conflict"
    [ ! -e "$RW/wifi/bin/dropbearkey" ] && [ ! -L "$RW/wifi/bin/dropbearkey" ] \
        || fail "foreign-ndg-overlay-net-skipped" "dropbearkey symlink installed despite NDG conflict"
    pass_check "foreign-ndg-overlay-net-skipped"

    vbefore=$(snapshot_tree "$FS" "$RW")
    vres="$FIX/result-overlay-verify.txt"
    run_bs "$FIX" "$vres" "$FIX/overlay-verify.log" verify
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-ndg-overlay-verify" "overlay verify exited nonzero"
    [ -f "$vres" ] || fail "foreign-ndg-overlay-verify" "overlay verify result missing"
    check_verify_result "$vres" "$POST_PLAT" skipped-ndg-conflict \
        || fail "foreign-ndg-overlay-verify" "overlay verify result lines do not match contract"
    res_has "$vres" "coexistence=ndg" \
        || fail "foreign-ndg-overlay-verify" "overlay verify did not report coexistence=ndg"
    vafter=$(snapshot_tree "$FS" "$RW")
    [ "$vbefore" = "$vafter" ] || fail "foreign-ndg-overlay-verify" "overlay verify wrote to target"
    pass_check "foreign-ndg-overlay-verify"

    ures="$FIX/result-overlay-uninstall.txt"
    run_bs "$FIX" "$ures" "$FIX/overlay-uninstall.log" uninstall
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-ndg-overlay-uninstall" "overlay uninstall exited nonzero"
    [ -f "$ures" ] || fail "foreign-ndg-overlay-uninstall" "overlay uninstall result missing"
    res_has "$ures" "status=OK" || fail "foreign-ndg-overlay-uninstall" "overlay uninstall status not OK"
    res_has "$ures" "action=uninstall" || fail "foreign-ndg-overlay-uninstall" "overlay uninstall action line missing"
    res_has "$ures" "platform=$POST_PLAT" || fail "foreign-ndg-overlay-uninstall" "overlay uninstall platform mismatch"
    res_has "$ures" "patches=kept-protected" || fail "foreign-ndg-overlay-uninstall" "overlay uninstall did not record kept-protected patches"
    assert_tier_c_removed "$FIX" "sinon" || fail "foreign-ndg-overlay-uninstall" "overlay Tier C files were not removed"
    assert_tier_b_patched "$FS" || fail "foreign-ndg-overlay-uninstall" "overlay uninstall did not keep Tier B patches"
    receipt_has_field "$receipt" platform sinon \
        || fail "foreign-ndg-overlay-uninstall" "overlay uninstall lost receipt platform=sinon"
    receipt_has_field "$receipt" coexistence ndg \
        || fail "foreign-ndg-overlay-uninstall" "overlay uninstall lost receipt coexistence=ndg"
    pass_check "foreign-ndg-overlay-uninstall"
}

run_desmack_flow() {
    setup_fixture "$FIX" desmack
    FS="$FIX/fs"
    RW="$FIX/rw"
    ETC="$FS/etc/systemd/system"
    INITROOT="$FS/etc/initial_root"

    # dry-run: detect usb2root and pending DeSMACK without target writes
    [ -f "$PAYLOAD_DIR/update_gates.json" ] \
        || fail "foreign-desmack-detect" "payload update_gates.json missing"
    [ -f "$PAYLOAD_DIR/sigless/smack_table.tsv" ] \
        || fail "foreign-desmack-detect" "payload sigless/smack_table.tsv missing"
    before=$(snapshot_tree "$FS" "$RW")
    dres="$FIX/result-desmack-dry-run.txt"
    if ! run_bs "$FIX" "$dres" "$FIX/desmack-dry-run.log" install --dry-run; then
        fail "foreign-desmack-detect" "desmack dry-run exited nonzero"
    fi
    [ -f "$dres" ] || fail "foreign-desmack-detect" "desmack dry-run result missing"
    res_has "$dres" "status=OK" || fail "foreign-desmack-detect" "desmack dry-run status not OK"
    res_has "$dres" "action=dry-run" || fail "foreign-desmack-detect" "desmack dry-run action missing"
    res_has "$dres" "platform=usb2root" || fail "foreign-desmack-detect" "desmack dry-run platform mismatch"
    res_has "$dres" "coexistence=none" || fail "foreign-desmack-detect" "desmack dry-run coexistence mismatch"
    res_has "$dres" "sigless=OK" || fail "foreign-desmack-detect" "desmack dry-run sigless not OK"
    res_has "$dres" "desmack=pending" || fail "foreign-desmack-detect" "desmack dry-run desmack not pending"
    res_has "$dres" "sigfree=pending" || fail "foreign-desmack-detect" "desmack dry-run sigfree not pending"
    after=$(snapshot_tree "$FS" "$RW")
    [ "$before" = "$after" ] || fail "foreign-desmack-detect" "desmack dry-run wrote to target"
    pass_check "foreign-desmack-detect"

    # install: on-unit shell DeSMACK applier with fixture gates + payload smack_table.tsv
    inst="$FIX/result-desmack-install.txt"
    if ! run_bs "$FIX" "$inst" "$FIX/desmack-install.log" install; then
        fail "foreign-desmack-install" "desmack install exited nonzero"
    fi
    [ -f "$inst" ] || fail "foreign-desmack-install" "desmack install result missing"
    check_install_result "$inst" usb2root || fail "foreign-desmack-install" "desmack install result lines do not match contract"
    res_has "$inst" "desmack=OK" || fail "foreign-desmack-install" "desmack install did not report desmack=OK"
    res_has "$inst" "sigfree=OK" || fail "foreign-desmack-install" "desmack install did not report sigfree=OK"
    assert_installed_tier_c "$FIX" || fail "foreign-desmack-install" "desmack Tier C files were not installed correctly"
    assert_tier_b_patched "$FS" || fail "foreign-desmack-install" "desmack Tier B synthetic binaries were not patched"
    receipt="$RW/scourge/receipts/bootstrap.json"
    [ -f "$receipt" ] || fail "foreign-desmack-install" "desmack bootstrap receipt missing"
    receipt_has_field "$receipt" platform usb2root || fail "foreign-desmack-install" "desmack receipt did not preserve platform=usb2root"
    pass_check "foreign-desmack-install"

    # DeSMACK apply assertions from the on-unit shell applier (fixture gates)
    [ -f "$FS/etc/smack_permissive" ] || fail "foreign-desmack-apply" "smack_permissive flag was not created"
    grep -qx 'scourge-fixture-flag' "$FS/etc/smack_permissive" \
        || fail "foreign-desmack-apply" "smack_permissive does not contain the fixture flag text"
    grep -q '/etc/smack_permissive' "$FS/etc/smack_setup.sh" \
        || fail "foreign-desmack-apply" "smack_setup.sh lacks the /etc/smack_permissive anchor"
    if grep -q '^onlycap=Privileged$' "$FS/etc/smack_setup.sh"; then
        fail "foreign-desmack-apply" "smack_setup.sh still contains stock onlycap=Privileged"
    fi
    pass_check "foreign-desmack-apply"

    POST_PLAT=usb2root
    if [ -f "$INITROOT/run_stuff_loader.sh" ] || \
       [ -f "$ETC/initial-root-failsafe.service" ]; then
        POST_PLAT=native
    fi

    # verify: read-only, manager/sigless/DeSMACK proven from actual files
    vbefore=$(snapshot_tree "$FS" "$RW")
    vres="$FIX/result-desmack-verify.txt"
    run_bs "$FIX" "$vres" "$FIX/desmack-verify.log" verify
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-desmack-verify" "desmack verify exited nonzero"
    [ -f "$vres" ] || fail "foreign-desmack-verify" "desmack verify result missing"
    check_verify_result "$vres" "$POST_PLAT" OK \
        || fail "foreign-desmack-verify" "desmack verify result lines do not match contract"
    if ! { res_has "$vres" "desmack=OK" && res_has "$vres" "sigfree=OK"; } && \
       ! { res_has "$vres" "desmack=already-permissive" && res_has "$vres" "sigfree=verify-only"; }; then
        fail "foreign-desmack-verify" "desmack verify did not report OK/OK or already-permissive/verify-only"
    fi
    vafter=$(snapshot_tree "$FS" "$RW")
    [ "$vbefore" = "$vafter" ] || fail "foreign-desmack-verify" "desmack verify wrote to target"
    pass_check "foreign-desmack-verify"

    # second install is a no-op with no target changes
    fs_before=$(snapshot_tree "$FS")
    rw_before=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    noop="$FIX/result-desmack-idempotent.txt"
    run_bs "$FIX" "$noop" "$FIX/desmack-idempotent.log" install
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-desmack-idempotent" "second desmack install exited nonzero"
    [ -f "$noop" ] || fail "foreign-desmack-idempotent" "second desmack install result missing"
    check_idempotent_result "$noop" "$POST_PLAT" \
        || fail "foreign-desmack-idempotent" "second desmack install result lines do not match contract"
    assert_tier_b_patched "$FS" || fail "foreign-desmack-idempotent" "second desmack install changed Tier B patches"
    grep -qx 'scourge-fixture-flag' "$FS/etc/smack_permissive" \
        || fail "foreign-desmack-idempotent" "second desmack install changed smack_permissive"
    fs_after=$(snapshot_tree "$FS")
    [ "$fs_before" = "$fs_after" ] || fail "foreign-desmack-idempotent" "second desmack install changed target files"
    rw_after=$(find "$RW" 2>/dev/null | LC_ALL=C sort)
    [ "$rw_before" = "$rw_after" ] || fail "foreign-desmack-idempotent" "second desmack install changed rw layout"
    pass_check "foreign-desmack-idempotent"

    # uninstall removes Tier C and keeps Tier B patches (including DeSMACK)
    ures="$FIX/result-desmack-uninstall.txt"
    run_bs "$FIX" "$ures" "$FIX/desmack-uninstall.log" uninstall
    rc=$?
    [ "$rc" -eq 0 ] || fail "foreign-desmack-uninstall" "desmack uninstall exited nonzero"
    [ -f "$ures" ] || fail "foreign-desmack-uninstall" "desmack uninstall result missing"
    res_has "$ures" "status=OK" || fail "foreign-desmack-uninstall" "desmack uninstall status not OK"
    res_has "$ures" "action=uninstall" || fail "foreign-desmack-uninstall" "desmack uninstall action line missing"
    res_has "$ures" "platform=$POST_PLAT" || fail "foreign-desmack-uninstall" "desmack uninstall platform mismatch"
    res_has "$ures" "patches=kept-protected" || fail "foreign-desmack-uninstall" "desmack uninstall did not record kept-protected patches"
    assert_tier_c_removed "$FIX" "usb2root" || fail "foreign-desmack-uninstall" "desmack Tier C files were not removed"
    assert_tier_b_patched "$FS" || fail "foreign-desmack-uninstall" "desmack uninstall did not keep Tier B binary patches"
    [ -f "$FS/etc/smack_permissive" ] || fail "foreign-desmack-uninstall" "desmack uninstall removed smack_permissive"
    grep -qx 'scourge-fixture-flag' "$FS/etc/smack_permissive" \
        || fail "foreign-desmack-uninstall" "desmack uninstall changed smack_permissive"
    grep -q '/etc/smack_permissive' "$FS/etc/smack_setup.sh" \
        || fail "foreign-desmack-uninstall" "desmack uninstall lost smack_setup anchor"
    receipt_has_field "$receipt" platform usb2root \
        || fail "foreign-desmack-uninstall" "desmack uninstall lost receipt platform=usb2root"
    pass_check "foreign-desmack-uninstall"
}

# --- mount the payload stick (scan USB block devices) ------------------------
modprobe ehci-pci 2>/dev/null || true
modprobe usb-storage 2>/dev/null || true
modprobe sd_mod 2>/dev/null || true
sleep 2

mkdir -p /media/payload
attempt=0
while [ "$attempt" -lt 20 ]; do
    for dev in /dev/sd?; do
        [ -b "$dev" ] || continue
        mount -o rw "$dev" /media/payload 2>/dev/null || continue
        if [ -f /media/payload/install/payload/install/scourge-bootstrap.sh ] || \
           [ -f /media/payload/install/README.txt ]; then
            PAYLOAD=/media/payload
            break 2
        fi
        umount /media/payload 2>/dev/null || true
    done
    sleep 0.5
    attempt=$((attempt + 1))
done
[ -n "$PAYLOAD" ] || { echo 'HARNESS_BLOCKED foreign payload stick missing'; exit 77; }

STICK="$PAYLOAD/install"
PAYLOAD_DIR="$STICK/payload"
BOOTSTRAP="$PAYLOAD_DIR/install/scourge-bootstrap.sh"
[ -f "$BOOTSTRAP" ] || fail "$CP-detect" "missing $BOOTSTRAP"

rm -rf "$FIX"
case "$PLATFORM" in
    ndg) run_ndg_flow ;;
    unknown) run_unknown_flow ;;
    ndg-overlay) run_ndg_overlay_flow ;;
    desmack) run_desmack_flow ;;
    eris) run_install_plateau "eris" "foreign-eris" ;;
    *) run_install_plateau "$PLATFORM" "$CP" ;;
esac
exit 0
