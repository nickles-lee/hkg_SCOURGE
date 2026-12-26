#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
#
# Prepare the car side of the validated wireless-CarPlay bridge:
#   patched /tmp/vbtd (cave transport) + libcpaac shim over the stock
#   framework + AppProjection restart + /run/iap2bt FIFOs + iap2bt.conf.
# The AP itself is owned by wifi-daemon (scourge-carplay-ap.service); this
# script must never stop that daemon.

set -u

STATE=/rw_data/wifi/carplay
LOG=$STATE/boot.log
FW=/app/lib/libCarPlayAppFramework.so
SHIM_DIR=/rw_data/om/a
SHIM_REAL=$SHIM_DIR/libCarPlayAppFramework.real.so
R=/run/iap2bt

PATCHED_SHA=7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc
IAP2BT_SHA=387f7d90efb1f297a77999482ca348fafafb8cf7777303158444e5c850f47535
CPAAC_SHA=6b4454ed4b41cd4086c00cc7479112ef711435eda49c37b31d4c2cdda45328a2
FW_SHA=e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] bridge: $*" >> "$LOG"; }
die() { log "FAIL: $*"; exit 1; }
sha() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
get_cfg() { sed -n "s/^$1=//p" /rw_data/wifi/config.conf 2>/dev/null | head -1; }

mkdir -p "$STATE" 2>/dev/null || true

# 0. Artifacts and identity. The patched vbtd is generated at install time
# from the owner's stock and pinned here; never patch at boot.
[ "$(sha "$STATE/iap2bt")" = "$IAP2BT_SHA" ] || die "iap2bt hash mismatch"
[ "$(sha "$STATE/libcpaac.so")" = "$CPAAC_SHA" ] || die "libcpaac hash mismatch"
[ "$(sha "$STATE/vbtd-51.patched")" = "$PATCHED_SHA" ] || die "patched vbtd hash mismatch"

# 1. The first-party broker/MFi units are a different (superseded) path. Keep
# them out of the way if an older install left them enabled.
systemctl stop carplay-broker.service scourge-carplay-auth.service 2>/dev/null || true

# 2. Patched vbtd as a real file at /tmp/vbtd. The stock
# setup_bt_patchram.sh selects vbtd-63 on PCB 11/12 and vbtd-51 otherwise,
# both through /app/bin/vbtd -> /tmp/vbtd. Installing the cave-patched image
# here makes the service run it regardless of the stock selection; never bind
# over /app/bin/vbtd-51. The stock exec label is read from the image being
# replaced (App::bluetooth is only a fallback), so the label is not hard-coded.
if [ "$(sha /tmp/vbtd)" != "$PATCHED_SHA" ]; then
  # Read the stock exec label from the image the service would have run
  # (vbtd-63 on PCB 11/12, else vbtd-51); App::bluetooth is only the fallback.
  exec_label=$(getfattr -n security.SMACK64EXEC --only-values /tmp/vbtd 2>/dev/null | tr -d '\0\n' || true)
  [ -n "$exec_label" ] || exec_label=App::bluetooth
  cp "$STATE/vbtd-51.patched" /tmp/vbtd.new || die "copy patched vbtd failed"
  chmod 755 /tmp/vbtd.new
  chsmack -e "$exec_label" /tmp/vbtd.new 2>/dev/null || true
  chsmack -a '_' /tmp/vbtd.new 2>/dev/null || true
  mv -f /tmp/vbtd.new /tmp/vbtd || die "install /tmp/vbtd failed"
  log "installed patched /tmp/vbtd (exec label ${exec_label:-?})"
fi
p=$(pidof vbtd 2>/dev/null | awk '{print $1}')
if [ -z "$p" ] || [ "$(sha "/proc/$p/exe")" != "$PATCHED_SHA" ]; then
  systemctl restart vbtd 2>>"$LOG" || die "vbtd restart failed"
  i=0
  while [ "$i" -lt 60 ]; do
    p=$(pidof vbtd 2>/dev/null | awk '{print $1}')
    [ -n "$p" ] && [ "$(sha "/proc/$p/exe")" = "$PATCHED_SHA" ] && break
    sleep 0.5
    i=$((i + 1))
  done
  [ -n "$p" ] && [ "$(sha "/proc/$p/exe")" = "$PATCHED_SHA" ] ||
    die "vbtd is not running the patched image"
fi
log "vbtd pid $p image $PATCHED_SHA"

# 3. Runtime FIFOs and state. They are tmpfs, recreated every boot. The shim
# writes cpaac.pk/cpaac.ids into /run/iap2bt, so this must exist before the
# AppProjection restart below.
mkdir -p "$R" || die "cannot create $R"
chmod 777 "$R"
chsmack -a '*' "$R" 2>/dev/null || true
for f in rx tx cptun.up cptun.down; do
  [ -p "$R/$f" ] || mkfifo "$R/$f" || die "mkfifo $f failed"
  chmod 666 "$R/$f"
  chsmack -a '*' "$R/$f" 2>/dev/null || true
done
: > "$R/state" || die "cannot create state"
chmod 666 "$R/state"
chsmack -a '*' "$R/state" 2>/dev/null || true
# Now Playing metadata/artwork/pid relay between iap2bt and libcpaac.so.
# Both processes run as root; keep the tmpfs files world-readable/writable so
# the shim can read them regardless of SMACK process labels.
for f in nowplaying.meta nowplaying.art nowplaying.pid; do
  : > "$R/$f" || die "cannot create $f"
  chmod 666 "$R/$f"
  chsmack -a '*' "$R/$f" 2>/dev/null || true
done

# 3b. Receiver identity for /info. The shim reads this file when it loads;
# cpaac.pk alone is not enough. deviceID is the wlan0 MAC (the receiver id),
# bluetoothID is the adapter MAC; srcvers/features match the validated path.
dev=$(tr 'a-f' 'A-F' < /sys/class/net/wlan0/address 2>/dev/null)
bt=$(sed -n 's/.*"Device Address"[^"]*"\([0-9A-Fa-f:]*\)".*/\1/p' /app/data/vbt/VBTConfig.json 2>/dev/null | head -1 | tr 'a-f' 'A-F')
[ -n "$bt" ] || bt=$(get_cfg carplay_btaddr | tr 'a-f' 'A-F')
[ -n "$dev" ] || die "cannot read the wlan0 MAC for deviceID"
printf 'deviceID=%s\nbluetoothID=%s\nsourceVersion=950.7.1\nenabledFeatures=iAPChannel\nextendedFeatures=vocoderInfo,enhancedRequestCarUI\n' \
  "$dev" "$bt" > "$R/cpaac.ids" || die "cannot write cpaac.ids"
chmod 644 "$R/cpaac.ids"
chsmack -a '*' "$R/cpaac.ids" 2>/dev/null || true
log "receiver IDs: deviceID=$dev bluetoothID=${bt:-?} sourceVersion=950.7.1"

# 3c. Optional shim diagnostics. The upstream 2026-12-08 refactor made WAV
# capture and PCM spectral checks opt-in because they add CPU and flash/IO
# churn. Our switch is a persistent file in the state directory; /run stays
# tmpfs. Absent = off, which is the production default.
rm -f "$R/cpaac.diag"
if [ -f "$STATE/diag" ]; then
  : > "$R/cpaac.diag" || die "cannot create cpaac.diag"
  chmod 644 "$R/cpaac.diag"
  chsmack -a '*' "$R/cpaac.diag" 2>/dev/null || true
  log "shim diagnostics ON (cpaac.diag; remove $STATE/diag to disable)"
fi

# 4. Shader-style interposition: copy the genuine framework once, then bind
# the shim over the path AppProjection loads. Rebind is a no-op if already
# mounted. The shim supplies pk/pi/srcvers and the iAP2 tunnel.
# AppProjection must load the shim after cpaac.ids exists, so always restart
# it once per bridge run (boot or explicit unit restart). This also covers a
# previous failed run that left the shim bound without the ids.
need_restart=1
if ! grep -q " $FW " /proc/mounts 2>/dev/null; then
  [ "$(sha "$FW")" = "$FW_SHA" ] || die "$FW is not the stock framework"
  mkdir -p "$SHIM_DIR" || die "cannot create $SHIM_DIR"
  if [ "$(sha "$SHIM_REAL")" != "$FW_SHA" ]; then
    cp "$FW" "$SHIM_REAL.new" || die "copy framework failed"
    [ "$(sha "$SHIM_REAL.new")" = "$FW_SHA" ] || die "framework copy hash mismatch"
    mv -f "$SHIM_REAL.new" "$SHIM_REAL" || die "install framework copy failed"
  fi
  cp "$STATE/libcpaac.so" "$SHIM_DIR/libcpaac.so.new" || die "copy shim failed"
  [ "$(sha "$SHIM_DIR/libcpaac.so.new")" = "$CPAAC_SHA" ] || die "shim copy hash mismatch"
  mv -f "$SHIM_DIR/libcpaac.so.new" "$SHIM_DIR/libcpaac.so" || die "install shim failed"
  chmod 755 "$SHIM_DIR" "$SHIM_REAL" "$SHIM_DIR/libcpaac.so"
  chsmack -a '_' "$SHIM_DIR" "$SHIM_REAL" "$SHIM_DIR/libcpaac.so" 2>/dev/null || true
  mount --bind "$SHIM_DIR/libcpaac.so" "$FW" || die "bind shim over framework failed"
  need_restart=1
else
  # Already bound in this boot. If the shim has not produced its identity,
  # AppProjection started before the bind and must be restarted.
  [ -s "$R/cpaac.pk" ] || need_restart=1
fi

if [ "$need_restart" = 1 ] || ! pidof AppProjection >/dev/null 2>&1; then
  old=$(pidof AppProjection 2>/dev/null)
  [ -n "$old" ] && kill $old 2>/dev/null
  i=0
  while [ "$i" -lt 80 ]; do
    pidof AppProjection >/dev/null 2>&1 && break
    sleep 0.5
    i=$((i + 1))
  done
  pidof AppProjection >/dev/null 2>&1 || die "AppProjection did not restart"
  log "AppProjection restarted with the shim, pid $(pidof AppProjection)"
fi

# 5. Wait for the shim identity and the receiver listener. The shim writes
# these from inside AppProjection; iap2bt must start after they exist.
i=0
while [ "$i" -lt 120 ]; do
  [ -s "$R/cpaac.pk" ] && [ -s "$R/cpaac.ids" ] && break
  sleep 0.5
  i=$((i + 1))
done
[ -s "$R/cpaac.pk" ] || die "shim public key not written"
[ -s "$R/cpaac.ids" ] || die "shim identity not written"

port7000() {
  awk 'NR > 1 && $2 ~ /:1B58$/ { found = 1 } END { exit !found }' \
    /proc/net/tcp /proc/net/tcp6 2>/dev/null
}
i=0
while [ "$i" -lt 120 ]; do
  port7000 && break
  sleep 0.5
  i=$((i + 1))
done
port7000 || die "nothing is listening on port 7000"
log "shim identity ready; port 7000 is listening"

# 6. iap2bt.conf. Read the live AP credentials from the daemon's config; the
# receiver identity comes from the shim. Fall back to BT+1 only if the shim
# id file is incomplete.
SSID=$(get_cfg carplay_ssid)
PSK=$(get_cfg carplay_psk)
CH=$(get_cfg carplay_channel)
NAME=$(get_cfg carplay_name)
DEV=$(sed -n 's/^deviceID=//p' "$R/cpaac.ids" 2>/dev/null | head -1)
SRC=$(sed -n 's/^sourceVersion=//p' "$R/cpaac.ids" 2>/dev/null | head -1)
if [ -z "$DEV" ]; then
  BT=$(get_cfg carplay_btaddr)
  case "$BT" in
    *:*)
      last=${BT##*:}
      prefix=${BT%:*}
      n=$((0x$last + 1))
      DEV=$(printf '%s:%02X' "$prefix" "$n")
      ;;
  esac
fi
[ -n "$SSID" ] && [ -n "$PSK" ] || die "wifi carplay_ssid/carplay_psk missing"
[ -n "$DEV" ] || die "receiver device id unavailable"

{
  printf 'ssid=%s\n' "$SSID"
  printf 'passphrase=%s\n' "$PSK"
  printf 'channel=%s\n' "${CH:-149}"
  printf 'wifi_iface=wlan0\n'
  printf 'airplay_ports=7000\n'
  printf 'fifo=%s/rx\n' "$R"
  printf 'state_file=%s/state\n' "$R"
  printf 'device_id=%s\n' "$DEV"
  printf 'source_version=%s\n' "${SRC:-950.7.1}"
  printf 'shim_identity=%s/cpaac.pk\n' "$R"
  # The phone may have connected Bluetooth before ListenSPP registered the
  # iAP2 SDP record, and iOS then waits for a CarPlay toggle to reopen SPP.
  # Let iap2bt initiate ConnectSPP from the car after BT connects, with a
  # later backstop if vbtd's Device object appears late.
  printf 'connect_after_bt=3\n'
  printf 'connect_early=30\n'
} > "$STATE/iap2bt.conf" || die "cannot write iap2bt.conf"
chmod 600 "$STATE/iap2bt.conf"
log "iap2bt.conf ready: ssid=$SSID channel=${CH:-149} device_id=$DEV srcvers=${SRC:-950.7.1}"

exit 0
