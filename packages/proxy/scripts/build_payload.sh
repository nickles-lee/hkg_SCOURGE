#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# Stage the schema-2 proxy payload.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
OUT=${1:-"$ROOT/out/usb"}
bash "$ROOT/scripts/build_rust.sh"
rm -rf "$OUT"
mkdir -p "$OUT/payload/bin" "$OUT/payload/systemd"
cp "$ROOT/build/scourge-proxy" "$OUT/payload/bin/scourge-proxy"
cp "$ROOT/artifacts/systemd/scourge-proxy.service" "$OUT/payload/systemd/scourge-proxy.service"
chmod 755 "$OUT/payload/bin/scourge-proxy"
chmod 644 "$OUT/payload/systemd/scourge-proxy.service"
echo "staged proxy payload under $OUT"
