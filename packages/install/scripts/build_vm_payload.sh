#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: build host tooling for the tools/vm foreign-* scenarios (issue #20);
# not run on the unit.
#
# build_vm_payload.sh — assemble out/vm for the tools/vm foreign-install probe:
#   out/vm/install/    copy of the out/usb stick tree (the probe finds
#                      install/README.txt and
#                      install/payload/install/scourge-bootstrap.sh under its
#                      /media/payload mount)
#   out/vm/fixtures/   synthetic fixture binaries + patch table matching them
#                      (bin/<kind>.bin maps to the KIND row path in
#                      patch_table.tsv); the probe builds its disposable
#                      /tmp/foreign-fixture root from these
# The VM stick's payload/sigless/patch_table.tsv (and .json) is REPLACED with
# the fixture table matching fixtures/bin, so the stick is self-consistent for
# direct/host runs; manifest.md5 is regenerated afterwards. (The tools/vm
# foreign-install probe additionally overrides SCOURGE_PATCH_TABLE with its own
# fixture table, which scourge-bootstrap.sh honors.)  Everything here is TEST-ONLY — never a car
# artifact.  The VM lane is deterministic: install/payload/bin always carries
# the TEST-ONLY fixture manager stubs from tests/fixtures/manager-bin (review
# finding E) for post-install package-management emulation, and
# payload/sigless/smack_table.tsv is regenerated from the fixture gates so
# the shell DeSMACK applier (apply_smack.sh) dispatches against fixture
# state — the bootstrap never invokes manager apply-builtin (third review:
# no Park/vehicle-state dependency).  Recorded in install/FIXTURES.txt.
set -u

PKG_DIR=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
ROOT=$(CDPATH= cd -- "$PKG_DIR/../.." && pwd)
OUT_DIR=${SCOURGE_OUT_DIR:-$PKG_DIR/out}
USB=${SCOURGE_USB_DIR:-$OUT_DIR/usb}
VM=${SCOURGE_VM_DIR:-$OUT_DIR/vm}
FIXTURES=$PKG_DIR/tests/fixtures
SIGFIX=$FIXTURES/sigless

[ -f "$SIGFIX/patch_table.tsv" ] || { printf 'build_vm_payload: fixture table missing at %s (run gen_fixtures.py)\n' "$SIGFIX/patch_table.tsv" >&2; exit 1; }
[ -f "$SIGFIX/update_gates.json" ] || { printf 'build_vm_payload: fixture gates missing at %s (run gen_fixtures.py)\n' "$SIGFIX/update_gates.json" >&2; exit 1; }
[ -d "$SIGFIX/bin" ] || { printf 'build_vm_payload: fixture binaries missing at %s/bin\n' "$SIGFIX" >&2; exit 1; }
for b in scourge-pkg scourged scourge-launch scourge-term; do
    [ -f "$FIXTURES/manager-bin/$b" ] || { printf 'build_vm_payload: fixture manager bin missing at %s/manager-bin/%s\n' "$FIXTURES" "$b" >&2; exit 1; }
done

# 1. ensure the usb stick exists (the VM lane tolerates synthetic inputs)
if [ ! -f "$USB/manifest.md5" ]; then
    printf 'build_vm_payload: building %s first (SCOURGE_ALLOW_SYNTHETIC defaults to 1 for the VM lane)\n' "$USB" >&2
    SCOURGE_ALLOW_SYNTHETIC=${SCOURGE_ALLOW_SYNTHETIC:-1} \
    SCOURGE_OUT_DIR="$OUT_DIR" \
        sh "$PKG_DIR/scripts/build_payload.sh" || exit 1
fi

# 2. fresh vm tree: install/ = copy of the usb stick
rm -rf "$VM"
mkdir -p "$VM" || exit 1
cp -a "$USB" "$VM/install" || { printf 'build_vm_payload: cannot copy %s\n' "$USB" >&2; exit 1; }

# 3. fixtures for the probe
mkdir -p "$VM/fixtures"
cp -a "$SIGFIX/bin" "$VM/fixtures/bin"
cp -f "$SIGFIX/patch_table.tsv" "$VM/fixtures/patch_table.tsv"
[ ! -f "$SIGFIX/patch_table.json" ] || cp -f "$SIGFIX/patch_table.json" "$VM/fixtures/patch_table.json"
cp -f "$SIGFIX/update_gates.json" "$VM/fixtures/update_gates.json"
cp -f "$FIXTURES/gen_fixtures.py" "$VM/fixtures/gen_fixtures.py"

# 4. VM stick sigless table + gates := fixture tables (match fixtures/bin);
#    keep whichever applier the stick already carries (real or fixture)
cp -f "$SIGFIX/patch_table.tsv" "$VM/install/payload/sigless/patch_table.tsv"
[ ! -f "$SIGFIX/patch_table.json" ] || \
    cp -f "$SIGFIX/patch_table.json" "$VM/install/payload/sigless/patch_table.json"
cp -f "$SIGFIX/update_gates.json" "$VM/install/payload/update_gates.json"
if [ ! -f "$VM/install/payload/sigless/apply_patch.sh" ]; then
    cp -f "$SIGFIX/scripts/apply_patch.sh" "$VM/install/payload/sigless/apply_patch.sh"
    chmod 0755 "$VM/install/payload/sigless/apply_patch.sh" 2>/dev/null || true
fi

# 4b. VM lane determinism (review finding E): ALWAYS install the TEST-ONLY
#     fixture manager stubs into install/payload/bin so VM scenarios (e.g.
#     foreign-desmack) exercise the fixture manager verify/apply contract
#     regardless of what the usb build carried.  Real manager behavior remains
#     covered by the manager/sigfree suites; build_payload.sh is unchanged.
mkdir -p "$VM/install/payload/bin"
for b in scourge-pkg scourged scourge-launch scourge-term; do
    cp -f "$FIXTURES/manager-bin/$b" "$VM/install/payload/bin/$b" \
        || { printf 'build_vm_payload: cannot install fixture manager bin %s\n' "$b" >&2; exit 1; }
    chmod 0755 "$VM/install/payload/bin/$b" 2>/dev/null || true
done

# 4c. DeSMACK shell applier + table (third review): ensure apply_smack.sh is
#     present and regenerate smack_table.tsv from the FIXTURE gates so the
#     VM stick's DeSMACK dispatches against fixture state via the shell
#     applier — never manager apply-builtin.
SMACK_BUILD=${SCOURGE_SMACK_BUILD:-$ROOT/packages/sigless/scripts/build_smack_table.py}
SMACK_SH=${SCOURGE_SMACK_APPLIER:-$ROOT/packages/sigless/scripts/apply_smack.sh}
[ -f "$SMACK_BUILD" ] || { printf 'build_vm_payload: smack table generator missing at %s\n' "$SMACK_BUILD" >&2; exit 1; }
[ -f "$SMACK_SH" ] || { printf 'build_vm_payload: smack applier missing at %s\n' "$SMACK_SH" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { printf 'build_vm_payload: python3 required on the build host\n' >&2; exit 1; }
SMACK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/scourge-vm-smack.XXXXXX" 2>/dev/null) \
    || { printf 'build_vm_payload: cannot create temp dir\n' >&2; exit 1; }
if ! python3 "$SMACK_BUILD" --gates "$SIGFIX/update_gates.json" --out "$SMACK_TMP/smack_table.tsv" >/dev/null 2>&1 \
    || [ ! -f "$SMACK_TMP/smack_table.tsv" ]; then
    printf 'build_vm_payload: smack table generation from fixture gates failed\n' >&2
    rm -rf "$SMACK_TMP"
    exit 1
fi
cp -f "$SMACK_SH" "$VM/install/payload/sigless/apply_smack.sh" \
    || { printf 'build_vm_payload: cannot copy apply_smack.sh\n' >&2; rm -rf "$SMACK_TMP"; exit 1; }
chmod 0755 "$VM/install/payload/sigless/apply_smack.sh" 2>/dev/null || true
cp -f "$SMACK_TMP/smack_table.tsv" "$VM/install/payload/sigless/smack_table.tsv" \
    || { printf 'build_vm_payload: cannot install smack_table.tsv\n' >&2; rm -rf "$SMACK_TMP"; exit 1; }
cp -f "$SMACK_TMP/smack_table.tsv" "$VM/fixtures/smack_table.tsv" \
    || { printf 'build_vm_payload: cannot copy fixtures/smack_table.tsv\n' >&2; rm -rf "$SMACK_TMP"; exit 1; }
rm -rf "$SMACK_TMP"

# 5. regenerate the manifest (payload changed)
( cd "$VM/install" && find payload -type f -print | LC_ALL=C sort | \
    while IFS= read -r f; do md5sum "$f"; done ) > "$VM/install/manifest.md5" \
    || { printf 'build_vm_payload: cannot write manifest\n' >&2; exit 1; }

# 6. TEST-ONLY markers
{
    echo "SYNTHETIC FIXTURES PRESENT — VM TEST PAYLOAD, NEVER A CAR ARTIFACT"
    echo
    echo "payload/sigless/patch_table.tsv (.json), payload/update_gates.json"
    echo "and payload/sigless/smack_table.tsv were replaced/regenerated from"
    echo "the fixture tables matching ../fixtures/bin (smack_table.tsv is"
    echo "regenerated from the fixture gates with build_smack_table.py);"
    echo "payload/bin/ always carries the TEST-ONLY fixture manager stubs from"
    echo "tests/fixtures/manager-bin (scourge-pkg, scourged, scourge-launch,"
    echo "scourge-term) for package-management emulation only — DeSMACK runs"
    echo "through the shell applier apply_smack.sh, never manager apply-builtin;"
    echo "manifest.md5 was regenerated."
    echo "Network binaries are real only when the usb build had real inputs;"
    echo "otherwise they are tests/fixtures stubs (see build log)."
    [ ! -f "$VM/install/FIXTURES.txt" ] || { echo; echo "---- usb build FIXTURES.txt ----"; cat "$VM/install/FIXTURES.txt"; }
} > "$VM/install/FIXTURES.txt"

cat > "$VM/README.txt" <<EOF
out/vm layout (issue #20 VM lane) — TEST-ONLY, never a car artifact
=====================================================================
install/            copy of the out/usb stick tree; the tools/vm
                    foreign-install probe mounts this at /media/payload and
                    finds install/README.txt +
                    install/payload/install/scourge-bootstrap.sh
install/FIXTURES.txt  TEST-ONLY marker listing synthetic substitutions
                     (payload/bin carries the fixture manager stubs for
                     package-management emulation; DeSMACK uses the shell
                     applier payload/sigless/apply_smack.sh +
                     smack_table.tsv regenerated from the fixture gates)
fixtures/           synthetic fixture inputs for the probe:
  bin/<kind>.bin      synthetic "stock" binaries (launcher, appupgrade,
                      scomo, dmclient) + unknown.bin (matches no entry)
  patch_table.tsv     fixture table matching bin/ (KIND rows carry the
                      target path, e.g. launcher -> /app/bin/AppLauncher)
  patch_table.json    same data in schema-2 JSON (host tooling)
  smack_table.tsv     DeSMACK table regenerated from the fixture gates
                      (build_smack_table.py; drives apply_smack.sh)
  gen_fixtures.py     deterministic generator (host python3) for all of the
                      above; regenerate with:
                      python3 gen_fixtures.py --out <dir>
The probe builds a disposable fixture root (e.g. /tmp/foreign-fixture) by
copying fixtures/bin/<kind>.bin to the KIND row path, then runs the real
bootstrap from install/payload/install/scourge-bootstrap.sh with
SCOURGE_FS_ROOT pointed at that root.  Fixture-state VM scenario only;
not a car test.
EOF

cat > "$VM/fixtures/README.txt" <<EOF
fixtures/ — synthetic binaries + matching patch table (TEST-ONLY)
==================================================================
bin/<kind>.bin maps to the target path in the KIND row of patch_table.tsv:
  launcher.bin    -> /app/bin/AppLauncher
  appupgrade.bin  -> /app/bin/AppUpgrade
  scomo.bin       -> /app/bin/AppScomoDM
  dmclient.bin    -> /app/bin/AppDMClient
  unknown.bin     -> matches no table entry (hash-gate stop tests)
Regenerate everything deterministically (host python3):
  python3 gen_fixtures.py --out <this dir>
EOF

printf 'build_vm_payload: wrote %s\n' "$VM"
( cd "$VM" && find . -type f -print | LC_ALL=C sort )
