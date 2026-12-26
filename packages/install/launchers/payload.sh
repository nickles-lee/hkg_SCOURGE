#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: Gen5W_L — SINON/ERIS payload-runner entry (root-level payload.sh
# contract, see packages/install/docs/PLATFORM-CONTRACTS.md: SINON and ERIS
# (gitlab.com/lu.cy/eris, GPL-3.0-only legacy update-path sister project of
# SINON, built on the usb2root exploit) both run
# /bin/sh <mount>/payload.sh with the mount as working directory).
# Stick-root wrapper for the issue #20 cross-jailbreak installer: derives
# STICK_DIR from $0 (falling back to USB_DIR), points the bootstrap at this
# stick's payload and execs it.  WIP — offline/host + VM fixture validation
# only; NOT car-validated.
STICK_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
if [ ! -d "$STICK_DIR/payload" ] && [ -n "${USB_DIR:-}" ]; then
    STICK_DIR=$USB_DIR
fi
SCOURGE_PAYLOAD_DIR="$STICK_DIR/payload"
export SCOURGE_PAYLOAD_DIR
exec /bin/sh "$STICK_DIR/payload/install/scourge-bootstrap.sh" "$@"
