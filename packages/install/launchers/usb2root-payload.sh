#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: Gen5W_L — usb2root helper (issue #20; usb2root is reference-only per
# docs/13 — this file only calls the SCOURGE bootstrap contract, no
# third-party code is copied).
#
# Source this file from usb2root's poc.sh payload() and call scourge_start:
#     . /mnt/usb/launchers/usb2root-payload.sh
#     payload() { scourge_start /mnt/usb; }
# or execute it directly:
#     sh launchers/usb2root-payload.sh /mnt/usb [--action verify]
# With no argument it scans the usual mount points for a stick carrying
# payload/install/scourge-bootstrap.sh.  WIP — offline/host + VM fixture
# validation only; NOT car-validated.  The real /rw_data/om/boot.sh trigger is
# undocumented (Phase 0 hardware question, docs/40 §10).
scourge_start() {
    if [ $# -gt 0 ]; then
        ss_stick=$1
        shift
    else
        ss_stick=${SCOURGE_STICK_DIR:-}
    fi
    if [ -z "$ss_stick" ]; then
        for ss_d in /media/usb/* /media/* /mnt/* /run/media/*; do
            if [ -f "$ss_d/payload/install/scourge-bootstrap.sh" ]; then
                ss_stick=$ss_d
                break
            fi
        done
    fi
    if [ -z "$ss_stick" ] || [ ! -f "$ss_stick/payload/install/scourge-bootstrap.sh" ]; then
        echo "usb2root-payload: SCOURGE stick not found" >&2
        return 1
    fi
    SCOURGE_PAYLOAD_DIR="$ss_stick/payload"
    export SCOURGE_PAYLOAD_DIR
    /bin/sh "$ss_stick/payload/install/scourge-bootstrap.sh" "$@"
}
case $0 in
    *usb2root-payload.sh) scourge_start "$@" ;;
esac
