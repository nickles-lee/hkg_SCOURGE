#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
#
# Bring up the wifi CarPlay AP at boot without stopping wifi-daemon.
# The daemon also owns usb0/dropbear; its normal stop removes 10.55.0.2 and
# kills SSH. This script only asks the daemon to enter CarPlay mode and waits
# for the AP. It seeds /run/wifi/active so a later daemon restart within the
# same boot does not fall back to "WLAN off".

set -u

STATE=/rw_data/wifi/carplay
LOG=$STATE/boot.log
API=127.0.0.1:8093

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ap: $*" >> "$LOG"; }
die() { log "FAIL: $*"; exit 1; }

mkdir -p "$STATE" 2>/dev/null || true

# 1. The daemon's local HTTP API is the supported runtime switch. socat is the
# only HTTP client present on the unit (no curl/wget).
i=0
while [ "$i" -lt 120 ]; do
  out=$(printf 'POST /carplay/start HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n' \
          | socat - TCP:"$API" 2>/dev/null | head -1)
  case "$out" in
    HTTP/1.*" 200 "*) log "POST /carplay/start accepted"; break ;;
  esac
  i=$((i + 1))
  sleep 1
done
[ "$i" -lt 120 ] || die "wifi-daemon API did not accept /carplay/start"

# 2. This-boot intent. /run is tmpfs and is cleared by a reboot; the daemon
# forces WLAN off when this file is absent. Keep CarPlay selected for the rest
# of this boot.
mkdir -p /run/wifi || die "cannot create /run/wifi"
printf 'carplay' > /run/wifi/active || die "cannot write this-boot intent"
chmod 600 /run/wifi/active

# 3. Wait for the AP to be real: address, AP mode, and an IPv6 link-local.
# 0x4301 needs the link-local; the kernel normally adds it when wlan0 comes up.
i=0
while [ "$i" -lt 180 ]; do
  if ip -4 addr show dev wlan0 2>/dev/null | grep -q '10\.42\.0\.1/24' &&
     iw dev wlan0 info 2>/dev/null | grep -q 'type AP'; then
    break
  fi
  i=$((i + 1))
  sleep 1
done
[ "$i" -lt 180 ] || die "wlan0 did not become the 10.42.0.1 AP"

i=0
while [ "$i" -lt 30 ]; do
  ip -6 addr show dev wlan0 2>/dev/null | grep -q 'fe80:' && break
  i=$((i + 1))
  sleep 1
done
ip -6 addr show dev wlan0 2>/dev/null | grep -q 'fe80:' ||
  log "warning: no fe80:: on wlan0 yet; iap2bt will retry the link-local"

# X30: iPhone CarPlay iAP2 uses IPv6 link-local, while the AP6 chain accepts
# only multicast, DHCPv6 and ICMP. Accept IPv6 input on wlan0 after the daemon
# has rebuilt its chains; position 1 keeps it ahead of them.
if ! ip6tables -C INPUT -i wlan0 -j ACCEPT >/dev/null 2>&1; then
  ip6tables -I INPUT 1 -i wlan0 -j ACCEPT >/dev/null 2>&1 ||
    log "warning: could not add wlan0 IPv6 input accept rule"
fi
log "AP ready: $(iw dev wlan0 info 2>/dev/null | awk '/ssid/{print $2}') $(ip -4 addr show dev wlan0 2>/dev/null | awk '/inet /{print $2}')"
exit 0
