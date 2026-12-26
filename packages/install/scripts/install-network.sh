#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: Gen5W_L head units — headless networking component (issue #20).
#
# install-network.sh — installs the headless networking slice of the SCOURGE
# minimal set: wifi_daemon + dropbearmulti + wifi-daemon.service into the
# writable state base and the systemd unit directory, plus the car account in
# the passwd/shadow templates (packages/wifi account pattern, with backup
# records).  Optional wifi.txt / authorized_keys import from the stick root.
# Does NOT touch QML/AppHomeScreen.  Invoked by scourge-bootstrap.sh (Tier C)
# or standalone.
#
# Status: WIP — offline/host + VM fixture validation only.  NOT car-validated.
set -u

FS_ROOT=${SCOURGE_FS_ROOT:-/}
RW_BASE=${SCOURGE_RW_BASE:-${FS_ROOT%/}/rw_data}
ETC_DIR=${SCOURGE_ETC_DIR:-${FS_ROOT%/}/etc/systemd/system}
SELF_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
PAYLOAD_DIR=${SCOURGE_PAYLOAD_DIR:-$(CDPATH= cd -- "$SELF_DIR/.." && pwd)}
STICK_DIR=${SCOURGE_STICK_DIR:-$(CDPATH= cd -- "$PAYLOAD_DIR/.." && pwd)}
NO_SYSTEMD=${SCOURGE_NO_SYSTEMD:-0}
NO_REMOUNT=${SCOURGE_NO_REMOUNT:-0}
DRY_RUN=${SCOURGE_DRY_RUN:-0}
SYSTEMCTL=${SCOURGE_SYSTEMCTL:-systemctl}
RW_DIR=$RW_BASE/wifi
# Shared product-default credential, same as packages/wifi/scripts/run_stuff.sh
# (AGENTS.md: the car SSH credential is an intended default, not a secret).
# Override with SCOURGE_CAR_HASH for a different credential.
CAR_HASH=${SCOURGE_CAR_HASH:-'$6$ioniq5$/BDNqdHDOkg.wPr3W8PkQx0vbdQWmJBPkU9/.pwGNtL.v/IyXbR20nEEY/CYImn04cI8NlGDKK6A6kPA5noPZ.'}
LOG=${SCOURGE_NETWORK_LOG:-$STICK_DIR/install-network.log}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null || true; }
fail() {
    echo "status=FAIL"
    echo "error=$1"
    [ -z "${2:-}" ] || echo "detail=$2"
    log "FAIL: $1 ${2:-}"
    exit 1
}
fs_path() { printf '%s%s' "${FS_ROOT%/}" "$1"; }

# SMACK exec floor label on installed binaries when smackfs is active; mirrors
# packages/wifi/scripts/run_stuff.sh set_exec_label. Skipped when smackfs is
# not mounted (fixture roots). A failed label gate aborts instead of silently
# reporting a successful install.
set_exec_label() {
    binary=$1
    if grep -q ' smackfs ' /proc/mounts 2>/dev/null; then
        command -v chsmack >/dev/null 2>&1 || fail "chsmack missing"
        chsmack -e _ "$binary" >> "$LOG" 2>&1 || fail "exec label failed: $binary"
        actual=$(getfattr -n security.SMACK64EXEC --only-values "$binary" 2>/dev/null || true)
        if [ -z "$actual" ]; then
            log "WARNING: cannot read back SMACK64EXEC for $binary; trusting chsmack"
        elif [ "$actual" != _ ]; then
            fail "exec label readback failed: $binary"
        fi
    fi
}

RO_WAS=0
restore_ro() {
    if [ "$RO_WAS" = 1 ]; then
        mount -o remount,ro / >> "$LOG" 2>&1 || true
        RO_WAS=0
    fi
}
trap restore_ro EXIT

if [ "$DRY_RUN" = 1 ]; then
    echo "status=OK"
    echo "action=dry-run"
    echo "note=dry-run: no writes performed"
    exit 0
fi

# Remount rw only when writing to the real root (fixture roots skip this).
if [ "$NO_REMOUNT" != 1 ] && [ "$FS_ROOT" = / ]; then
    if grep -q ' / .* ro[, ]' /proc/mounts 2>/dev/null; then
        RO_WAS=1
        mount -o remount,rw / >> "$LOG" 2>&1 || fail remount-rw "cannot remount / rw"
    fi
fi

NET=$PAYLOAD_DIR/network
[ -f "$NET/bin/wifi_daemon" ] || fail network-payload-missing "network/bin/wifi_daemon absent"
[ -f "$NET/bin/dropbearmulti" ] || fail network-payload-missing "network/bin/dropbearmulti absent"
[ -f "$NET/systemd/wifi-daemon.service" ] || fail network-payload-missing "network/systemd/wifi-daemon.service absent"

mkdir -p "$RW_DIR/bin" "$RW_DIR/ssh" "$RW_DIR/home/.ssh" \
    "$RW_DIR/backup/accounts" "$ETC_DIR" || fail install-dirs "cannot create directories"

cp -f "$NET/bin/wifi_daemon" "$RW_DIR/wifi_daemon" || fail copy-wifi-daemon
chmod 0755 "$RW_DIR/wifi_daemon" 2>/dev/null || true
set_exec_label "$RW_DIR/wifi_daemon"
cp -f "$NET/bin/dropbearmulti" "$RW_DIR/bin/dropbearmulti" || fail copy-dropbearmulti
chmod 0755 "$RW_DIR/bin/dropbearmulti" 2>/dev/null || true
set_exec_label "$RW_DIR/bin/dropbearmulti"
ln -sfn dropbearmulti "$RW_DIR/bin/dropbear" 2>/dev/null || true
ln -sfn dropbearmulti "$RW_DIR/bin/dropbearkey" 2>/dev/null || true
cp -f "$NET/systemd/wifi-daemon.service" "$ETC_DIR/wifi-daemon.service" \
    || fail copy-wifi-unit

# ---- car account (packages/wifi pattern): passwd templates + shadow ----
# Only files that already exist are modified; every addition is recorded under
# $RW_DIR/backup/accounts/ (one-time .pre-scourge copy + the added entry).
PASSWD_ENTRY='car:x:0:0:Car User:/rw_data/wifi/home:/bin/sh'
add_car_passwd() {
    f=$1
    [ -f "$f" ] || return 0
    if grep -q '^car:' "$f" 2>/dev/null; then
        log "car account already present in $f"
        return 0
    fi
    base=$(basename "$f")
    if [ ! -f "$RW_DIR/backup/accounts/$base.pre-scourge" ]; then
        cp -f "$f" "$RW_DIR/backup/accounts/$base.pre-scourge" || \
            fail account-backup "cannot back up $f"
    fi
    echo "$PASSWD_ENTRY" >> "$f" || fail account-passwd "cannot add car account to $f"
    printf '%s\n' "$PASSWD_ENTRY" > "$RW_DIR/backup/accounts/$base" \
        || fail account-record "cannot record account ownership for $f"
    chmod 600 "$RW_DIR/backup/accounts/$base" 2>/dev/null || true
    log "added car account to $f"
}
add_car_shadow() {
    f=$1
    [ -f "$f" ] || return 0
    if grep -q '^car:' "$f" 2>/dev/null; then
        log "car shadow already present in $f"
        return 0
    fi
    base=$(basename "$f")
    entry="car:$CAR_HASH:19000:0:99999:7:::"
    if [ ! -f "$RW_DIR/backup/accounts/$base.pre-scourge" ]; then
        cp -f "$f" "$RW_DIR/backup/accounts/$base.pre-scourge" || \
            fail account-backup "cannot back up $f"
    fi
    echo "$entry" >> "$f" || fail account-shadow "cannot add car shadow to $f"
    printf '%s\n' "$entry" > "$RW_DIR/backup/accounts/$base" \
        || fail account-record "cannot record shadow ownership for $f"
    chmod 600 "$RW_DIR/backup/accounts/$base" 2>/dev/null || true
    log "added car shadow to $f"
}
add_car_passwd "$(fs_path /etc/passwd)"
add_car_passwd "$(fs_path /etc/passwd.legacy)"
add_car_passwd "$(fs_path /etc/passwd.secure)"
add_car_shadow "$(fs_path /etc/shadow)"
add_car_shadow "$(fs_path /etc/shadow.Global)"

# ---- optional stick-root imports ----
wifi_txt=absent
if [ -f "$STICK_DIR/wifi.txt" ]; then
    if cp -f "$STICK_DIR/wifi.txt" "$RW_DIR/wifi.txt" 2>/dev/null; then
        chmod 600 "$RW_DIR/wifi.txt" 2>/dev/null || true
        wifi_txt=imported
        if [ -x "$RW_DIR/wifi_daemon" ]; then
            "$RW_DIR/wifi_daemon" --import-file "$RW_DIR/wifi.txt" >> "$LOG" 2>&1 \
                || log "WARNING: wifi.txt daemon import failed; file kept for later import"
        fi
    else
        log "WARNING: wifi.txt copy failed"
    fi
fi
auth_keys=absent
if [ -f "$STICK_DIR/authorized_keys" ]; then
    if cp -f "$STICK_DIR/authorized_keys" "$RW_DIR/ssh/authorized_keys" 2>/dev/null; then
        chmod 600 "$RW_DIR/ssh/authorized_keys" 2>/dev/null || true
        cp -f "$STICK_DIR/authorized_keys" "$RW_DIR/home/.ssh/authorized_keys" 2>/dev/null || true
        chmod 600 "$RW_DIR/home/.ssh/authorized_keys" 2>/dev/null || true
        auth_keys=imported
    else
        log "WARNING: authorized_keys copy failed"
    fi
fi

# ---- enable the unit ----
if [ "$NO_SYSTEMD" = 1 ]; then
    mkdir -p "$ETC_DIR/multi-user.target.wants" || fail enable-dir "cannot create wants dir"
    ln -sfn "../wifi-daemon.service" \
        "$ETC_DIR/multi-user.target.wants/wifi-daemon.service" || \
        fail enable-unit "cannot enable wifi-daemon.service"
else
    "$SYSTEMCTL" daemon-reload >> "$LOG" 2>&1 || \
        fail enable-daemon-reload "systemctl daemon-reload failed"
    "$SYSTEMCTL" enable wifi-daemon.service >> "$LOG" 2>&1 || \
        fail enable-unit "systemctl enable wifi-daemon.service failed"
fi

restore_ro
trap - EXIT
echo "status=OK"
echo "component=networking"
echo "wifi_daemon=OK"
echo "dropbearmulti=OK"
echo "unit=OK"
echo "accounts=OK"
echo "wifi_txt=$wifi_txt"
echo "authorized_keys=$auth_keys"
exit 0
