#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: Gen5W_L head units rooted by SINON, ERIS, usb2root or the native
# SCOURGE failsafe; NDG states are detected for coexistence only (docs/40,
# issue #20). ERIS (gitlab.com/lu.cy/eris, GPL-3.0-only) is the legacy
# update-path sister project of SINON built on the usb2root exploit; its
# payload.sh entry contract and SMACK override shape match SINON's with the
# # ERIS SMACK OVERRIDE marker.
#
# scourge-bootstrap.sh — single idempotent entry point that installs the
# SCOURGE minimal set on a foreign-rooted Gen5W_L car.  Implements
# packages/install/CONTRACT.md.
#
# Status: WIP — offline/host + VM fixture validation only.  NOT car-validated.
# The vendor rootfs has no python3: Tier B runs through the POSIX sh appliers
# payload/sigless/apply_patch.sh (patch_table.tsv) and
# payload/sigless/apply_smack.sh (smack_table.tsv, generated from
# update_gates.json at build time), and the manifest verify uses md5sum only.
# DeSMACK never invokes the manager (no Park/vehicle-state dependency).
set -u

# ---------- resolved environment (CONTRACT.md defaults) ----------
FS_ROOT=${SCOURGE_FS_ROOT:-/}
RW_BASE=${SCOURGE_RW_BASE:-${FS_ROOT%/}/rw_data}
SCOURGE_ROOT=${SCOURGE_ROOT:-$RW_BASE/scourge}
BIN_DIR=${SCOURGE_BIN_DIR:-${FS_ROOT%/}/app/share/scourge/bin}
ETC_DIR=${SCOURGE_ETC_DIR:-${FS_ROOT%/}/etc/systemd/system}
INIT_ROOT_DIR=${SCOURGE_INIT_ROOT_DIR:-${FS_ROOT%/}/etc/initial_root}
SELF_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
PAYLOAD_DIR=${SCOURGE_PAYLOAD_DIR:-$(CDPATH= cd -- "$SELF_DIR/.." && pwd)}
STICK_DIR=$(CDPATH= cd -- "$PAYLOAD_DIR/.." && pwd)
PATCH_TABLE=${SCOURGE_PATCH_TABLE:-$PAYLOAD_DIR/sigless/patch_table.tsv}
APPLIER=$PAYLOAD_DIR/sigless/apply_patch.sh
SMACK_TABLE=${SCOURGE_SMACK_TABLE:-$PAYLOAD_DIR/sigless/smack_table.tsv}
SMACK_APPLIER=$PAYLOAD_DIR/sigless/apply_smack.sh
if [ -n "${SCOURGE_RESULT_FILE:-}" ]; then
    RESULT_FILE=$SCOURGE_RESULT_FILE
elif [ -n "${USB_DIR:-}" ]; then
    RESULT_FILE=$USB_DIR/run_stuff_result.txt
else
    RESULT_FILE=$STICK_DIR/run_stuff_result.txt
fi
NO_SYSTEMD=${SCOURGE_NO_SYSTEMD:-0}
NO_REMOUNT=${SCOURGE_NO_REMOUNT:-0}
DRY_RUN=${SCOURGE_DRY_RUN:-0}
SYSTEMCTL=${SCOURGE_SYSTEMCTL:-systemctl}
LOG=$STICK_DIR/scourge-bootstrap.log

usage() {
    cat <<EOF
usage: scourge-bootstrap.sh [--action install|verify|uninstall]
       [--scope minimal|additive]
       [--platform auto|native|sinon|eris|usb2root|ndg|unknown]
       [--payload DIR] [--result FILE] [--dry-run] [--help]
WIP issue #20 cross-jailbreak installer — offline/host + VM fixture
validation only; NOT car-validated.  See packages/install/CONTRACT.md.
Env: SCOURGE_FS_ROOT SCOURGE_RW_BASE SCOURGE_ROOT SCOURGE_BIN_DIR
     SCOURGE_ETC_DIR SCOURGE_INIT_ROOT_DIR SCOURGE_PAYLOAD_DIR
     SCOURGE_RESULT_FILE SCOURGE_PATCH_TABLE SCOURGE_SMACK_TABLE
     SCOURGE_PLATFORM
     SCOURGE_NO_SYSTEMD SCOURGE_NO_REMOUNT SCOURGE_DRY_RUN
     SCOURGE_SYSTEMCTL (test hook) USB_DIR NDG_LAUNCHER
EOF
}

# ---------- CLI ----------
ACTION=install
SCOPE=minimal
PLATFORM_OPT=${SCOURGE_PLATFORM:-auto}
PAYLOAD_OPT=
RESULT_OPT=
arg_err() { echo "scourge-bootstrap: $1" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case $1 in
        --action)   [ $# -ge 2 ] || arg_err "$1 needs a value"; ACTION=$2; shift 2 ;;
        --action=*) ACTION=${1#--action=}; shift ;;
        --scope)    [ $# -ge 2 ] || arg_err "$1 needs a value"; SCOPE=$2; shift 2 ;;
        --scope=*)  SCOPE=${1#--scope=}; shift ;;
        --platform) [ $# -ge 2 ] || arg_err "$1 needs a value"; PLATFORM_OPT=$2; shift 2 ;;
        --platform=*) PLATFORM_OPT=${1#--platform=}; shift ;;
        --payload)  [ $# -ge 2 ] || arg_err "$1 needs a value"; PAYLOAD_OPT=$2; shift 2 ;;
        --payload=*) PAYLOAD_OPT=${1#--payload=}; shift ;;
        --result)   [ $# -ge 2 ] || arg_err "$1 needs a value"; RESULT_OPT=$2; shift 2 ;;
        --result=*) RESULT_OPT=${1#--result=}; shift ;;
        --dry-run)  DRY_RUN=1; shift ;;
        --help|-h)  usage; exit 0 ;;
        *) echo "scourge-bootstrap: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
case $ACTION in install|verify|uninstall) ;; *) echo "scourge-bootstrap: bad --action: $ACTION" >&2; exit 2 ;; esac
case $SCOPE in minimal|additive) ;; *) echo "scourge-bootstrap: bad --scope: $SCOPE" >&2; exit 2 ;; esac
case $PLATFORM_OPT in auto|native|sinon|eris|usb2root|ndg|unknown) ;; *) echo "scourge-bootstrap: bad --platform: $PLATFORM_OPT" >&2; exit 2 ;; esac
if [ "$DRY_RUN" = 1 ]; then
    if [ "$ACTION" != install ]; then
        echo "scourge-bootstrap: --dry-run only applies to --action install" >&2
        exit 2
    fi
    ACTION=dry-run
fi
if [ -n "$PAYLOAD_OPT" ]; then
    PAYLOAD_DIR=$(CDPATH= cd -- "$PAYLOAD_OPT" && pwd)
    STICK_DIR=$(CDPATH= cd -- "$PAYLOAD_DIR/.." && pwd)
    PATCH_TABLE=${SCOURGE_PATCH_TABLE:-$PAYLOAD_DIR/sigless/patch_table.tsv}
    APPLIER=$PAYLOAD_DIR/sigless/apply_patch.sh
    SMACK_TABLE=${SCOURGE_SMACK_TABLE:-$PAYLOAD_DIR/sigless/smack_table.tsv}
    SMACK_APPLIER=$PAYLOAD_DIR/sigless/apply_smack.sh
    if [ -z "$RESULT_OPT" ] && [ -z "${SCOURGE_RESULT_FILE:-}" ] && [ -z "${USB_DIR:-}" ]; then
        RESULT_FILE=$STICK_DIR/run_stuff_result.txt
    fi
    LOG=$STICK_DIR/scourge-bootstrap.log
fi
if [ -n "$RESULT_OPT" ]; then
    RESULT_FILE=$RESULT_OPT
fi

# ---------- result state ----------
R_STATUS=
R_ACTION=$ACTION
R_PLATFORM=unknown
R_SCOPE=$SCOPE
R_COEXISTENCE=none
R_TIER_C=
R_MANAGER=
R_NETWORKING=
R_LOADER=
R_SIGLESS=
R_SIGFREE=
R_DESMACK=
R_WARNINGS=
R_ERROR=
R_ERROR_DETAIL=
R_EXTRA=
RESULT_WRITTEN=0

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null || true; }
add_warning() { R_WARNINGS="${R_WARNINGS:+$R_WARNINGS,}$1"; }

result_text() {
    printf 'status=%s\n' "$R_STATUS"
    printf 'action=%s\n' "$R_ACTION"
    printf 'platform=%s\n' "$R_PLATFORM"
    printf 'scope=%s\n' "$R_SCOPE"
    printf 'coexistence=%s\n' "$R_COEXISTENCE"
    [ -z "$R_TIER_C" ] || printf 'tier_c=%s\n' "$R_TIER_C"
    [ -z "$R_MANAGER" ] || printf 'manager=%s\n' "$R_MANAGER"
    [ -z "$R_NETWORKING" ] || printf 'networking=%s\n' "$R_NETWORKING"
    [ -z "$R_LOADER" ] || printf 'run_stuff_loader=%s\n' "$R_LOADER"
    [ -z "$R_SIGLESS" ] || printf 'sigless=%s\n' "$R_SIGLESS"
    [ -z "$R_SIGFREE" ] || printf 'sigfree=%s\n' "$R_SIGFREE"
    [ -z "$R_DESMACK" ] || printf 'desmack=%s\n' "$R_DESMACK"
    [ -z "$R_WARNINGS" ] || printf 'warnings=%s\n' "$R_WARNINGS"
    [ -z "$R_ERROR" ] || printf 'error=%s\n' "$R_ERROR"
    [ -z "$R_ERROR_DETAIL" ] || printf 'error_detail=%s\n' "$R_ERROR_DETAIL"
    [ -z "$R_EXTRA" ] || printf '%s\n' "$R_EXTRA"
}
emit_result() {
    RESULT_WRITTEN=1
    text=$(result_text)
    mkdir -p "$(dirname "$RESULT_FILE")" 2>/dev/null || true
    printf '%s\n' "$text" > "$RESULT_FILE" 2>/dev/null || true
    printf '%s\n' "$text"
}
finish() { emit_result; exit "${1:-0}"; }
die() { # $1 error code, $2 detail (optional)
    R_STATUS=FAIL
    R_ERROR=$1
    R_ERROR_DETAIL=${2:-}
    log "FAIL: $R_ERROR ${2:-}"
    finish 1
}

# ---------- remount handling (restore ro via trap) ----------
RO_WAS=0
restore_ro() {
    if [ "$RO_WAS" = 1 ]; then
        mount -o remount,ro / >> "$LOG" 2>&1 || true
        RO_WAS=0
    fi
}
on_exit() {
    rc=$?
    restore_ro
    if [ "$RESULT_WRITTEN" != 1 ]; then
        R_STATUS=${R_STATUS:-FAIL}
        [ -n "$R_ERROR" ] || R_ERROR="unexpected-exit-$rc"
        emit_result
    fi
}
trap on_exit EXIT

remount_rw() {
    if [ "$NO_REMOUNT" = 1 ] || [ "$FS_ROOT" != / ]; then
        return 0
    fi
    if grep -q ' / .* ro[, ]' /proc/mounts 2>/dev/null; then
        RO_WAS=1
        mount -o remount,rw / >> "$LOG" 2>&1 || die remount-rw "cannot remount / rw"
    fi
}

# ---------- helpers ----------
fs_path() { printf '%s%s' "${FS_ROOT%/}" "$1"; }
kind_path() {
    case $1 in
        launcher)   printf '/app/bin/AppLauncher\n' ;;
        appupgrade) printf '/app/bin/AppUpgrade\n' ;;
        scomo)      printf '/app/bin/AppScomoDM\n' ;;
        dmclient)   printf '/app/bin/AppDMClient\n' ;;
        *) return 1 ;;
    esac
}
KINDS="launcher appupgrade scomo dmclient"

# ---------- manifest ----------
verify_manifest() {
    command -v md5sum >/dev/null 2>&1 || die md5sum-missing "md5sum not available"
    if [ -f "$STICK_DIR/manifest.md5" ]; then
        M_DIR=$STICK_DIR
    elif [ -f "$PAYLOAD_DIR/manifest.md5" ]; then
        M_DIR=$PAYLOAD_DIR
    else
        die manifest-missing "no manifest.md5 at $STICK_DIR or $PAYLOAD_DIR"
    fi
    out=$(cd "$M_DIR" && md5sum -c manifest.md5 2>&1)
    rc=$?
    if [ $rc -ne 0 ]; then
        log "manifest verify failed:"
        log "$out"
        bad=$(printf '%s\n' "$out" | grep -i 'FAILED' | head -3 | tr '\n' ' ')
        die manifest-verify "md5 mismatch: $bad"
    fi
    log "manifest OK ($M_DIR/manifest.md5)"
}

# ---------- detection ----------
NDG_MARKERS=0
detect() {
    if [ "$PLATFORM_OPT" != auto ]; then
        R_PLATFORM=$PLATFORM_OPT
    elif [ -f "$(fs_path /etc/initial_root/run_stuff_loader.sh)" ] || \
         [ -f "$(fs_path /etc/systemd/system/initial-root-failsafe.service)" ]; then
        R_PLATFORM=native
    elif [ -f "$(fs_path /etc/systemd/system/sinon.service)" ] || \
         [ -f "$(fs_path /app/share/sinon/sinon)" ]; then
        R_PLATFORM=sinon
    elif [ -f "$(fs_path /etc/systemd/system/eris.service)" ] || \
         [ -f "$(fs_path /app/share/eris/eris)" ]; then
        R_PLATFORM=eris
    elif [ -e "$RW_BASE/om/boot.sh" ] || [ -e "$RW_BASE/om" ]; then
        R_PLATFORM=usb2root
    else
        R_PLATFORM=unknown
    fi
    if [ -f "$(fs_path /tmp/.ndg_car.conf)" ] || \
       [ -f "$(fs_path /tmp/.ndg_settings.conf)" ] || \
       [ -n "${NDG_LAUNCHER:-}" ]; then
        NDG_MARKERS=1
    fi
    if [ "$R_PLATFORM" = ndg ]; then
        NDG_MARKERS=1
    fi
    if [ "$NDG_MARKERS" = 1 ]; then
        R_COEXISTENCE=ndg
        if [ "$R_PLATFORM" = unknown ]; then
            R_PLATFORM=ndg
        fi
    fi
    log "detect: platform=$R_PLATFORM coexistence=$R_COEXISTENCE"
}

refuse_if_undetectable() {
    case $R_PLATFORM in
        ndg)
            die ndg-coexistence-only "NDG markers with no underlying jailbreak; coexistence only (docs/40 §2.3) — no target writes"
            ;;
        unknown)
            die unknown-platform "no native/SINON/ERIS/usb2root/NDG markers found — no target writes"
            ;;
    esac
}

# ---------- Tier B: sigless applier (POSIX sh + TSV; no python3) ----------
APPLIER_OUT=
APPLIER_RC=0
ap_kv() { printf '%s\n' "$APPLIER_OUT" | grep "^$1=" | head -1 | cut -d= -f2-; }

run_applier() { # $1 kind, $2 = apply|check
    a_bin=$(fs_path "$(kind_path "$1")")
    if [ "$2" = apply ]; then
        APPLIER_OUT=$(sh "$APPLIER" --table "$PATCH_TABLE" --kind "$1" \
            --binary "$a_bin" --fs-root "$FS_ROOT" --apply 2>&1)
    else
        APPLIER_OUT=$(sh "$APPLIER" --table "$PATCH_TABLE" --kind "$1" \
            --binary "$a_bin" --fs-root "$FS_ROOT" 2>&1)
    fi
    APPLIER_RC=$?
}

# ---------- DeSMACK shell applier (third review: no manager invocation) ------
# Hash-dispatched POSIX sh applier payload/sigless/apply_smack.sh with the
# generated table payload/sigless/smack_table.tsv (built from update_gates.json
# at stick-build time).  Interface: `sh apply_smack.sh --table FILE --fs-root
# DIR [--apply|--dry-run]`; read-only by default.  key=value output:
# status=already-permissive|would-apply|applied|FAIL, action=..., script=...,
# flag=..., sha256=..., error=..., detail=...; exit 0 for
# already-permissive/would-apply/applied, 1 on FAIL.  No Park gate, no
# vehicle.json, no manager state — safe on a fresh foreign root.
SMACK_OUT=
SMACK_RC=0
smack_kv() { printf '%s\n' "$SMACK_OUT" | grep "^$1=" | head -1 | cut -d= -f2-; }

run_smack() { # $1 = check|apply
    if [ "$1" = apply ]; then
        SMACK_OUT=$(sh "$SMACK_APPLIER" --table "$SMACK_TABLE" \
            --fs-root "$FS_ROOT" --apply 2>&1)
    else
        SMACK_OUT=$(sh "$SMACK_APPLIER" --table "$SMACK_TABLE" \
            --fs-root "$FS_ROOT" 2>&1)
    fi
    SMACK_RC=$?
}

smack_preflight_die() { # map an applier FAIL to desmack-preflight-*
    e=$(smack_kv error)
    case $e in
        desmack-*) e=${e#desmack-} ;;
        "")       e=failed ;;
    esac
    die "desmack-preflight-$e" "$(smack_kv detail)"
}

preflight_tier_b() {
    [ -f "$PATCH_TABLE" ] || die tier-b-table-missing "no patch table at $PATCH_TABLE"
    [ -f "$APPLIER" ] || die tier-b-applier-missing "no on-unit applier at $APPLIER"
    for k in $KINDS; do
        kbin=$(fs_path "$(kind_path "$k")")
        if [ ! -f "$kbin" ]; then
            R_STATUS=FAIL
            R_ERROR=tier-b-unknown-binary
            R_EXTRA="kind=$k
path=$kbin
detail=binary file missing
hint=derive a patch-table entry per docs/10 (Ghidra + REA, maintainer-only) and re-run"
            log "FAIL: tier-b-unknown-binary kind=$k path=$kbin (missing)"
            finish 1
        fi
        run_applier "$k" check
        if [ $APPLIER_RC -ne 0 ]; then
            if printf '%s\n' "$APPLIER_OUT" | grep -q '^error=unknown-binary'; then
                R_STATUS=FAIL
                R_ERROR=tier-b-unknown-binary
                R_EXTRA="kind=$k
path=$(ap_kv path)
sha256=$(ap_kv sha256)
size=$(ap_kv size)
hint=$(ap_kv hint)
detail=$(ap_kv detail)"
                log "FAIL: tier-b-unknown-binary kind=$k path=$(ap_kv path) sha256=$(ap_kv sha256)"
                finish 1
            fi
            die tier-b-preflight-failed "kind=$k: $(ap_kv error) $(ap_kv detail)"
        fi
        st=$(ap_kv status)
        case $st in
            already-patched|patched|applied) state=patched ;;
            would-patch|would-apply)         state=stock ;;
            *)                               state=unknown ;;
        esac
        eval "PF_$k=\$state"
        log "preflight $k: status=$st state=$state"
    done
    # DeSMACK preflight: cover DeSMACK before ANY target write (review
    # finding A, third review). For every non-SINON state the read-only shell
    # applier validates the target against the generated smack table:
    # provisioned stock hash, script anchors/replacements, flag content.
    # Accept exit 0 with status already-permissive|would-apply|applied; map
    # applier FAIL errors to desmack-preflight-* with detail.  Purely
    # read-only — no target writes, no manager state, no Park dependency.
    # SINON and ERIS roots are already permissive (verify-only): the applier
    # is never run for them and smack_setup.sh is never written.
    smack_permissive_state
    if [ "$SMACK_STATE" != sinon ] && [ "$SMACK_STATE" != eris ]; then
        [ -f "$SMACK_APPLIER" ] || \
            die desmack-preflight-missing "no on-unit smack applier at $SMACK_APPLIER"
        [ -f "$SMACK_TABLE" ] || \
            die desmack-preflight-missing "no smack table at $SMACK_TABLE"
        run_smack check
        if [ $SMACK_RC -ne 0 ]; then
            log "desmack preflight applier output:"
            log "$SMACK_OUT"
            smack_preflight_die
        fi
        st=$(smack_kv status)
        case $st in
            already-permissive|would-apply|applied) ;;
            *) die desmack-preflight-failed "unexpected smack applier status: ${st:-none} $(smack_kv detail)" ;;
        esac
        log "desmack preflight OK: status=$st script=$(smack_kv script) sha256=$(smack_kv sha256)"
    fi
}

apply_sigless() {
    for k in $KINDS; do
        run_applier "$k" apply
        if [ $APPLIER_RC -ne 0 ]; then
            die tier-b-apply-failed "kind=$k: $(ap_kv error) $(ap_kv detail)"
        fi
        log "tier-b $k: $(ap_kv status)"
    done
    R_SIGLESS=OK
}

SMACK_STATE=none
smack_permissive_state() {
    SMACK_STATE=none
    setup=$(fs_path /etc/smack_setup.sh)
    # SINON state requires BOTH the override marker and the bringup-switch
    # logic in the actual file (review finding B) — not just the marker.
    if [ -f "$setup" ] && grep -q '# SINON SMACK OVERRIDE' "$setup" 2>/dev/null && \
       grep -q 'bringup-switch' "$setup" 2>/dev/null; then
        SMACK_STATE=sinon
        return 0
    fi
    # ERIS state: same override shape as SINON with the ERIS marker
    # (# ERIS SMACK OVERRIDE + bringup-switch); checked independently.
    if [ -f "$setup" ] && grep -q '# ERIS SMACK OVERRIDE' "$setup" 2>/dev/null && \
       grep -q 'bringup-switch' "$setup" 2>/dev/null; then
        SMACK_STATE=eris
        return 0
    fi
    # Flag state requires the flag file AND the full /etc/smack_permissive
    # anchor path in smack_setup.sh — a bare 'smack_permissive' substring
    # (e.g. in a comment) does not count (review finding C).
    if [ -f "$(fs_path /etc/smack_permissive)" ] && [ -f "$setup" ] && \
       grep -q '/etc/smack_permissive' "$setup" 2>/dev/null; then
        SMACK_STATE=flag
        return 0
    fi
    return 0
}

# ---------- Tier C ----------
install_tier_c() {
    mkdir -p "$BIN_DIR" "$ETC_DIR" "$INIT_ROOT_DIR" "$SCOURGE_ROOT/receipts" \
        || die install-dirs "cannot create target directories"
    R_TIER_C=OK
    for b in scourge-pkg scourged scourge-launch scourge-term; do
        src=$PAYLOAD_DIR/bin/$b
        [ -f "$src" ] || die manager-payload-missing "payload/bin/$b absent"
        cp -f "$src" "$BIN_DIR/$b" || die copy-manager-bin "cannot install $b"
        chmod 0755 "$BIN_DIR/$b" 2>/dev/null || true
    done
    R_MANAGER=OK
    for u in scourged.service scourge-term.service; do
        src=$PAYLOAD_DIR/systemd/$u
        [ -f "$src" ] || die manager-unit-missing "payload/systemd/$u absent"
        cp -f "$src" "$ETC_DIR/$u" || die copy-manager-unit "cannot install $u"
    done
    cp -f "$PAYLOAD_DIR/update_gates.json" "$BIN_DIR/../update_gates.json" \
        || die copy-update-gates "cannot install update_gates.json"
    for f in run_stuff_loader.sh updater_guard.sh; do
        src=$PAYLOAD_DIR/loader/$f
        [ -f "$src" ] || die loader-payload-missing "payload/loader/$f absent"
        cp -f "$src" "$INIT_ROOT_DIR/$f" || die copy-loader "cannot install $f"
        chmod 0755 "$INIT_ROOT_DIR/$f" 2>/dev/null || true
    done
    src=$PAYLOAD_DIR/loader/initial-root-failsafe.service
    [ -f "$src" ] || die loader-unit-missing "payload/loader/initial-root-failsafe.service absent"
    cp -f "$src" "$ETC_DIR/initial-root-failsafe.service" || die copy-failsafe-unit
    R_LOADER=OK
    if [ "$R_COEXISTENCE" = ndg ]; then
        R_NETWORKING=skipped-ndg-conflict
        add_warning ndg-wifi-conflict
        log "networking skipped: NDG coexistence (wlan0/wpa_supplicant/SSH conflict)"
    else
        SCOURGE_FS_ROOT="$FS_ROOT" SCOURGE_RW_BASE="$RW_BASE" \
        SCOURGE_ETC_DIR="$ETC_DIR" SCOURGE_PAYLOAD_DIR="$PAYLOAD_DIR" \
        SCOURGE_STICK_DIR="$STICK_DIR" SCOURGE_NO_SYSTEMD="$NO_SYSTEMD" \
        SCOURGE_SYSTEMCTL="$SYSTEMCTL" SCOURGE_ROOT="$SCOURGE_ROOT" \
        SCOURGE_NO_REMOUNT="$NO_REMOUNT" \
            sh "$PAYLOAD_DIR/install/install-network.sh" >> "$LOG" 2>&1
        if [ $? -eq 0 ]; then
            R_NETWORKING=OK
        else
            R_NETWORKING=FAIL
            die network-install "install-network.sh failed; see $LOG"
        fi
    fi
    enable_units
}

enable_units() {
    if [ "$NO_SYSTEMD" = 1 ]; then
        mkdir -p "$ETC_DIR/multi-user.target.wants" || die enable-dir
        for u in scourged.service scourge-term.service initial-root-failsafe.service; do
            [ -f "$ETC_DIR/$u" ] || continue
            ln -sfn "../$u" "$ETC_DIR/multi-user.target.wants/$u" \
                || die enable-unit "cannot enable $u"
        done
    else
        "$SYSTEMCTL" daemon-reload >> "$LOG" 2>&1 || \
            die enable-daemon-reload "systemctl daemon-reload failed"
        for u in scourged.service scourge-term.service initial-root-failsafe.service; do
            [ -f "$ETC_DIR/$u" ] || continue
            "$SYSTEMCTL" enable "$u" >> "$LOG" 2>&1 || \
                die enable-unit "systemctl enable $u failed"
        done
    fi
}

write_receipt() {
    mkdir -p "$SCOURGE_ROOT/receipts" || die receipt-dir
    cat > "$SCOURGE_ROOT/receipts/bootstrap.json" <<EOF
{
  "schema": 1,
  "action": "install",
  "status": "OK",
  "platform": "$R_PLATFORM",
  "scope": "$R_SCOPE",
  "coexistence": "$R_COEXISTENCE",
  "validation": "WIP - offline/host+VM fixture validation only; not car-validated",
  "components": {
    "manager": "$R_MANAGER",
    "networking": "$R_NETWORKING",
    "run_stuff_loader": "$R_LOADER",
    "sigless": "$R_SIGLESS",
    "sigfree": "$R_SIGFREE",
    "desmack": "$R_DESMACK"
  },
  "tier_b": "sigless patches applied via payload/sigless/apply_patch.sh; kept on uninstall"
}
EOF
    [ -f "$SCOURGE_ROOT/receipts/bootstrap.json" ] || die receipt-write
}

# ---------- idempotency helpers ----------
tier_c_matches_payload() {
    for b in scourge-pkg scourged scourge-launch scourge-term; do
        { [ -f "$BIN_DIR/$b" ] && [ -f "$PAYLOAD_DIR/bin/$b" ] && \
          cmp -s "$BIN_DIR/$b" "$PAYLOAD_DIR/bin/$b"; } || return 1
    done
    for u in scourged.service scourge-term.service; do
        { [ -f "$ETC_DIR/$u" ] && [ -f "$PAYLOAD_DIR/systemd/$u" ] && \
          cmp -s "$ETC_DIR/$u" "$PAYLOAD_DIR/systemd/$u"; } || return 1
    done
    { [ -f "$BIN_DIR/../update_gates.json" ] && \
      cmp -s "$BIN_DIR/../update_gates.json" "$PAYLOAD_DIR/update_gates.json"; } || return 1
    for f in run_stuff_loader.sh updater_guard.sh; do
        { [ -f "$INIT_ROOT_DIR/$f" ] && [ -f "$PAYLOAD_DIR/loader/$f" ] && \
          cmp -s "$INIT_ROOT_DIR/$f" "$PAYLOAD_DIR/loader/$f"; } || return 1
    done
    { [ -f "$ETC_DIR/initial-root-failsafe.service" ] && \
      cmp -s "$ETC_DIR/initial-root-failsafe.service" \
             "$PAYLOAD_DIR/loader/initial-root-failsafe.service"; } || return 1
    if [ "$R_COEXISTENCE" != ndg ]; then
        { [ -f "$RW_BASE/wifi/wifi_daemon" ] && \
          cmp -s "$RW_BASE/wifi/wifi_daemon" "$PAYLOAD_DIR/network/bin/wifi_daemon"; } || return 1
        { [ -f "$RW_BASE/wifi/bin/dropbearmulti" ] && \
          cmp -s "$RW_BASE/wifi/bin/dropbearmulti" "$PAYLOAD_DIR/network/bin/dropbearmulti"; } || return 1
        { [ -f "$ETC_DIR/wifi-daemon.service" ] && \
          cmp -s "$ETC_DIR/wifi-daemon.service" "$PAYLOAD_DIR/network/systemd/wifi-daemon.service"; } || return 1
    fi
    return 0
}

tier_b_satisfied() {
    [ "$SCOPE" = additive ] && return 0
    for k in $KINDS; do
        eval "st=\$PF_$k"
        [ "$st" = patched ] || return 1
    done
    smack_permissive_state
    case $SMACK_STATE in
        sinon|eris)
            # smack_permissive_state already requires the override marker AND
            # bringup-switch in the actual file (review finding B).
            return 0
            ;;
        *)
            # flag or non-permissive: the read-only shell applier must report
            # already-permissive — never trust the receipt (review finding B,
            # third review).  A missing/tampered flag or script makes noop
            # false so the install repairs (or the preflight stops).
            [ -f "$SMACK_APPLIER" ] && [ -f "$SMACK_TABLE" ] || return 1
            run_smack check
            [ $SMACK_RC -eq 0 ] || return 1
            [ "$(smack_kv status)" = already-permissive ]
            ;;
    esac
}

# ---------- actions ----------
action_install() {
    verify_manifest
    detect
    refuse_if_undetectable
    [ -f "$STICK_DIR/FIXTURES.txt" ] && add_warning synthetic-fixtures-present
    # update_gates.json is mandatory on every install scope: scourged.service
    # sets Environment=SCOURGE_GATES=... and scourged serve refuses to start
    # without it. Fail before any target write.
    [ -f "$PAYLOAD_DIR/update_gates.json" ] || \
        die gates-missing "payload/update_gates.json absent; scourged.service requires SCOURGE_GATES"
    if [ "$SCOPE" = minimal ]; then
        preflight_tier_b
    else
        R_SIGLESS=skipped-by-scope
        R_SIGFREE=skipped-by-scope
        R_DESMACK=skipped-by-scope
    fi
    if [ "$ACTION" = dry-run ]; then
        R_STATUS=OK
        R_TIER_C=skipped
        R_MANAGER=skipped
        R_NETWORKING=skipped
        R_LOADER=skipped
        if [ "$SCOPE" = minimal ]; then
            R_SIGLESS=OK
            smack_permissive_state
            case $SMACK_STATE in
                sinon) R_DESMACK=sinon-permissive-verify-only; R_SIGFREE=verify-only ;;
                eris)  R_DESMACK=eris-permissive-verify-only; R_SIGFREE=verify-only ;;
                flag)  R_DESMACK=already-permissive; R_SIGFREE=verify-only ;;
                *)     R_DESMACK=pending; R_SIGFREE=pending ;;
            esac
        fi
        R_EXTRA="note=dry-run: manifest+detect+preflight only; no target writes"
        log "dry-run OK platform=$R_PLATFORM scope=$SCOPE"
        finish 0
    fi
    if [ -f "$SCOURGE_ROOT/receipts/bootstrap.json" ] && \
       tier_c_matches_payload && tier_b_satisfied; then
        R_STATUS=OK
        R_ACTION=noop
        R_TIER_C=OK
        R_MANAGER=OK
        R_LOADER=OK
        if [ "$R_COEXISTENCE" = ndg ]; then
            R_NETWORKING=skipped-ndg-conflict
        else
            R_NETWORKING=OK
        fi
        if [ "$SCOPE" = minimal ]; then
            R_SIGLESS=OK
            smack_permissive_state
            case $SMACK_STATE in
                sinon) R_DESMACK=sinon-permissive-verify-only; R_SIGFREE=verify-only ;;
                eris)  R_DESMACK=eris-permissive-verify-only; R_SIGFREE=verify-only ;;
                flag)  R_DESMACK=already-permissive; R_SIGFREE=verify-only ;;
                *)     R_DESMACK=OK; R_SIGFREE=OK ;;
            esac
        fi
        add_warning already-installed
        log "noop: minimal set already installed"
        finish 0
    fi
    remount_rw
    if [ "$SCOPE" = minimal ]; then
        # Review finding A order (kept in the third review): DeSMACK first via
        # the shell applier, then the sigless patches, then Tier C files — a
        # DeSMACK failure leaves no sigless/Tier C writes behind.  No manager
        # invocation: no Park gate, no vehicle.json, no SCOURGE_ASSUME_PARKED.
        smack_permissive_state
        if [ "$SMACK_STATE" = sinon ]; then
            R_DESMACK=sinon-permissive-verify-only
            R_SIGFREE=verify-only
            log "desmack: SINON override+bringup-switch present; verify-only"
        elif [ "$SMACK_STATE" = eris ]; then
            R_DESMACK=eris-permissive-verify-only
            R_SIGFREE=verify-only
            log "desmack: ERIS override+bringup-switch present; verify-only"
        else
            run_smack apply
            if [ $SMACK_RC -ne 0 ]; then
                log "desmack apply output:"
                log "$SMACK_OUT"
                die desmack-apply "error=$(smack_kv error) detail=$(smack_kv detail)"
            fi
            st=$(smack_kv status)
            case $st in
                already-permissive)
                    R_DESMACK=already-permissive
                    R_SIGFREE=verify-only
                    log "desmack: already permissive; verify-only"
                    ;;
                applied)
                    R_DESMACK=OK
                    R_SIGFREE=OK
                    log "desmack: applied via shell applier (script=$(smack_kv script) sha256=$(smack_kv sha256))"
                    ;;
                *)
                    die desmack-apply "unexpected smack applier status: ${st:-none} $(smack_kv detail)"
                    ;;
            esac
        fi
        apply_sigless
    fi
    install_tier_c
    write_receipt
    R_STATUS=OK
    restore_ro
    log "install OK platform=$R_PLATFORM scope=$SCOPE coexistence=$R_COEXISTENCE"
    finish 0
}

action_verify() {
    detect
    [ -f "$STICK_DIR/FIXTURES.txt" ] && add_warning synthetic-fixtures-present
    R_ACTION=verify
    R_MANAGER=OK
    for b in scourge-pkg scourged scourge-launch scourge-term; do
        if [ -f "$PAYLOAD_DIR/bin/$b" ]; then
            if [ ! -f "$BIN_DIR/$b" ] || ! cmp -s "$BIN_DIR/$b" "$PAYLOAD_DIR/bin/$b"; then
                R_MANAGER=FAIL
                add_warning "manager-$b-mismatch"
            fi
        fi
    done
    for u in scourged.service scourge-term.service; do
        if [ -f "$PAYLOAD_DIR/systemd/$u" ]; then
            if [ ! -f "$ETC_DIR/$u" ] || ! cmp -s "$ETC_DIR/$u" "$PAYLOAD_DIR/systemd/$u"; then
                R_MANAGER=FAIL
                add_warning "manager-unit-$u-mismatch"
            fi
        fi
    done
    # update_gates.json is mandatory: the installed copy must match the payload
    # (scourged.service reads SCOURGE_GATES from it).
    if [ -f "$PAYLOAD_DIR/update_gates.json" ]; then
        if [ ! -f "$BIN_DIR/../update_gates.json" ] || \
           ! cmp -s "$BIN_DIR/../update_gates.json" "$PAYLOAD_DIR/update_gates.json"; then
            R_MANAGER=FAIL
            add_warning manager-gates-mismatch
        fi
    else
        R_MANAGER=FAIL
        add_warning manager-gates-missing-from-payload
    fi
    R_LOADER=OK
    for f in run_stuff_loader.sh updater_guard.sh; do
        if [ -f "$PAYLOAD_DIR/loader/$f" ]; then
            if [ ! -f "$INIT_ROOT_DIR/$f" ] || ! cmp -s "$INIT_ROOT_DIR/$f" "$PAYLOAD_DIR/loader/$f"; then
                R_LOADER=FAIL
                add_warning "loader-$f-mismatch"
            fi
        fi
    done
    if [ ! -f "$ETC_DIR/initial-root-failsafe.service" ] || \
       ! cmp -s "$ETC_DIR/initial-root-failsafe.service" \
                "$PAYLOAD_DIR/loader/initial-root-failsafe.service" 2>/dev/null; then
        R_LOADER=FAIL
        add_warning loader-failsafe-unit-mismatch
    fi
    # Networking is Tier C: verify requires the files present AND matching the
    # payload unless NDG coexistence skipped the component at install time.
    # "absent" is never an OK verify result (review finding: no false success).
    if [ "$R_COEXISTENCE" = ndg ]; then
        R_NETWORKING=skipped-ndg-conflict
    else
        R_NETWORKING=OK
        if [ ! -f "$PAYLOAD_DIR/network/bin/wifi_daemon" ] || \
           [ ! -f "$RW_BASE/wifi/wifi_daemon" ] || \
           ! cmp -s "$RW_BASE/wifi/wifi_daemon" "$PAYLOAD_DIR/network/bin/wifi_daemon"; then
            R_NETWORKING=FAIL
            add_warning network-wifi-daemon-missing-or-mismatch
        fi
        if [ ! -f "$PAYLOAD_DIR/network/bin/dropbearmulti" ] || \
           [ ! -f "$RW_BASE/wifi/bin/dropbearmulti" ] || \
           ! cmp -s "$RW_BASE/wifi/bin/dropbearmulti" "$PAYLOAD_DIR/network/bin/dropbearmulti"; then
            R_NETWORKING=FAIL
            add_warning network-dropbearmulti-missing-or-mismatch
        fi
        if [ ! -f "$PAYLOAD_DIR/network/systemd/wifi-daemon.service" ] || \
           [ ! -f "$ETC_DIR/wifi-daemon.service" ] || \
           ! cmp -s "$ETC_DIR/wifi-daemon.service" "$PAYLOAD_DIR/network/systemd/wifi-daemon.service"; then
            R_NETWORKING=FAIL
            add_warning network-unit-missing-or-mismatch
        fi
    fi
    if [ "$SCOPE" = additive ]; then
        R_SIGLESS=skipped-by-scope
        R_SIGFREE=skipped-by-scope
        R_DESMACK=skipped-by-scope
    else
        verify_sigless
        verify_desmack
    fi
    R_TIER_C=OK
    { [ "$R_MANAGER" = OK ] && [ "$R_LOADER" = OK ] && [ "$R_NETWORKING" != FAIL ]; } \
        || R_TIER_C=FAIL
    if [ "$R_MANAGER" = OK ] && [ "$R_LOADER" = OK ] && \
       [ "$R_SIGLESS" != FAIL ] && [ "$R_SIGFREE" != FAIL ] && \
       [ "$R_DESMACK" != FAIL ]; then
        case $R_NETWORKING in
            OK|skipped-ndg-conflict) R_STATUS=OK ;;
            *) R_STATUS=FAIL ;;
        esac
    else
        R_STATUS=FAIL
    fi
    log "verify status=$R_STATUS"
    if [ "$R_STATUS" = OK ]; then finish 0; else finish 1; fi
}

verify_sigless() {
    if [ ! -f "$PATCH_TABLE" ] || [ ! -f "$APPLIER" ]; then
        R_SIGLESS=FAIL
        add_warning sigless-table-or-applier-missing
        return 0
    fi
    R_SIGLESS=OK
    for k in $KINDS; do
        kbin=$(fs_path "$(kind_path "$k")")
        if [ ! -f "$kbin" ]; then
            R_SIGLESS=FAIL
            add_warning "sigless-$k-missing"
            continue
        fi
        run_applier "$k" check
        if [ $APPLIER_RC -ne 0 ]; then
            R_SIGLESS=FAIL
            add_warning "sigless-$k-$(ap_kv error)"
            continue
        fi
        st=$(ap_kv status)
        case $st in
            already-patched|patched|applied) ;;
            *) R_SIGLESS=FAIL; add_warning "sigless-$k-not-applied-$st" ;;
        esac
    done
}

verify_desmack() {
    # Never trust the receipt and never accept shallow substrings (review
    # finding C, third review): the SINON/ERIS states require the override
    # marker AND bringup-switch in the actual file; every other state must
    # pass the read-only shell applier with status already-permissive.
    # No manager calls.
    smack_permissive_state
    case $SMACK_STATE in
        sinon)
            R_DESMACK=sinon-permissive-verify-only
            R_SIGFREE=verify-only
            return 0
            ;;
        eris)
            R_DESMACK=eris-permissive-verify-only
            R_SIGFREE=verify-only
            return 0
            ;;
    esac
    if [ ! -f "$SMACK_APPLIER" ] || [ ! -f "$SMACK_TABLE" ]; then
        R_DESMACK=FAIL
        R_SIGFREE=FAIL
        add_warning desmack-applier-or-table-missing
        return 0
    fi
    run_smack check
    log "verify smack applier output:"
    log "$SMACK_OUT"
    if [ $SMACK_RC -eq 0 ] && [ "$(smack_kv status)" = already-permissive ]; then
        R_DESMACK=already-permissive
        R_SIGFREE=verify-only
    else
        R_DESMACK=FAIL
        R_SIGFREE=FAIL
        add_warning desmack-not-permissive
        log "desmack verify failed: status=$(smack_kv status) error=$(smack_kv error) detail=$(smack_kv detail)"
    fi
}

REMOVE_RESULT=
remove_if_matches() { # $1 target, $2 payload source, $3 label
    # Sets REMOVE_RESULT=removed|kept|absent so callers only remove companion
    # symlinks for files actually removed by us (review finding).
    REMOVE_RESULT=
    if [ ! -e "$1" ]; then
        REMOVE_RESULT=absent
        return 0
    fi
    if [ ! -f "$2" ]; then
        REMOVE_RESULT=kept
        add_warning "kept-unverified-$3"
        return 0
    fi
    if cmp -s "$1" "$2"; then
        rm -f "$1" || { REMOVE_RESULT=kept; add_warning "remove-failed-$3"; return 1; }
        REMOVE_RESULT=removed
        log "uninstall: removed $1"
    else
        REMOVE_RESULT=kept
        add_warning "kept-modified-$3"
    fi
    return 0
}

action_uninstall() {
    detect
    R_ACTION=uninstall
    R_STATUS=OK
    fails=0
    # Deletions touch /app, /etc and /etc/initial_root: remount rw first
    # (no-op for fixture roots / SCOURGE_NO_REMOUNT=1); ro is restored via the
    # EXIT trap (review finding).
    remount_rw
    for b in scourge-pkg scourged scourge-launch scourge-term; do
        remove_if_matches "$BIN_DIR/$b" "$PAYLOAD_DIR/bin/$b" "manager-$b" || fails=1
    done
    remove_if_matches "$BIN_DIR/../update_gates.json" "$PAYLOAD_DIR/update_gates.json" update-gates || fails=1
    for u in scourged.service scourge-term.service initial-root-failsafe.service wifi-daemon.service; do
        case $u in
            initial-root-failsafe.service) src=$PAYLOAD_DIR/loader/$u ;;
            wifi-daemon.service)           src=$PAYLOAD_DIR/network/systemd/$u ;;
            *)                             src=$PAYLOAD_DIR/systemd/$u ;;
        esac
        remove_if_matches "$ETC_DIR/$u" "$src" "unit-$u" || fails=1
        # Only drop the enable symlink when we actually removed the unit file;
        # kept-modified / kept-unverified / pre-existing units keep theirs.
        if [ "$REMOVE_RESULT" = removed ]; then
            rm -f "$ETC_DIR/multi-user.target.wants/$u" 2>/dev/null || fails=1
        fi
    done
    for f in run_stuff_loader.sh updater_guard.sh; do
        remove_if_matches "$INIT_ROOT_DIR/$f" "$PAYLOAD_DIR/loader/$f" "loader-$f" || fails=1
    done
    remove_if_matches "$RW_BASE/wifi/wifi_daemon" "$PAYLOAD_DIR/network/bin/wifi_daemon" network-wifi-daemon || fails=1
    remove_if_matches "$RW_BASE/wifi/bin/dropbearmulti" "$PAYLOAD_DIR/network/bin/dropbearmulti" network-dropbearmulti || fails=1
    # Drop the dropbear applet symlinks only when they point at the
    # dropbearmulti we just removed; otherwise keep them.
    if [ "$REMOVE_RESULT" = removed ]; then
        for l in dropbear dropbearkey; do
            if [ "$(readlink "$RW_BASE/wifi/bin/$l" 2>/dev/null)" = dropbearmulti ]; then
                rm -f "$RW_BASE/wifi/bin/$l" 2>/dev/null || fails=1
            fi
        done
    fi
    if [ "$NO_SYSTEMD" != 1 ]; then
        "$SYSTEMCTL" daemon-reload >> "$LOG" 2>&1 || fails=1
    fi
    R_TIER_C=OK
    R_MANAGER=OK
    R_LOADER=OK
    if [ "$R_COEXISTENCE" = ndg ]; then
        R_NETWORKING=skipped-ndg-conflict
    else
        R_NETWORKING=OK
    fi
    R_SIGLESS=kept
    R_SIGFREE=kept
    R_DESMACK=kept
    R_EXTRA="patches=kept-protected
preserved=rw_data/wifi user config, manager state and receipts, car account entries"
    if [ "$fails" != 0 ]; then
        R_STATUS=FAIL
    fi
    log "uninstall done status=$R_STATUS"
    if [ "$R_STATUS" = OK ]; then finish 0; else finish 1; fi
}

# ---------- main ----------
case $ACTION in
    install|dry-run) action_install ;;
    verify)          action_verify ;;
    uninstall)       action_uninstall ;;
esac
