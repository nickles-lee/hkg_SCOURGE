# `packages/sigless` — hash-dispatched sigless patch table (schema 2)

**Status: WIP / offline-only. Not car-validated.** The binary patches in the
committed tables are the historical build-5 chain entries (docs/17); the
tables, generator and appliers in this package are host-tested only. A VM PASS
or this host test suite is not car validation, and nothing here should be
presented as a car-validated installer path. See docs/40 §5 and
`packages/install/CONTRACT.md` for the cross-jailbreak plan.

The vendor head-unit rootfs has **no python3**, so the on-unit installer uses
the POSIX-sh appliers (`scripts/apply_patch.sh` with `patch_table.tsv` for the
sigless binary stubs, and `scripts/apply_smack.sh` with the generated
`smack_table.tsv` for DeSMACK). The JSON table and Python applier remain for
host-side tooling and tests. The patch tables are emitted from the same
source pins by one generator, and both appliers implement the same
hash-dispatch contract. DeSMACK does **not** call `scourge-pkg apply-builtin
sigfree` (whose manager Park gate has no vehicle-state provider on a fresh
foreign root); no Park bypass or faked vehicle state is involved.

## Files

| Path | Role |
|---|---|
| `patch_table.json` | Schema-2 multi-version table: kind + stock/patched hashes, size, offsets and patch windows |
| `patch_table.tsv` | Shell-friendly rendering of the same table for the vendor rootfs (generated, parity-tested) |
| `scripts/build_patch_table.py` | Deterministic generator from `payload/patch_validators.py` `KINDS` + `config/firmware_locks.env`; emits JSON and TSV |
| `scripts/apply_patch.py` | Stdlib-only Python 3 hash-dispatched applier (read-only by default) |
| `scripts/apply_patch.sh` | POSIX-sh hash-dispatched applier for the TSV table — on-unit path (no python3, busybox tools) |
| `scripts/build_smack_table.py` | Host Python 3 generator for the DeSMACK TSV from schema-1 `update_gates.json` `smack_permissive` |
| `scripts/apply_smack.sh` | POSIX-sh DeSMACK applier (`smack_table.tsv`) — on-unit path, no python/awk, no manager/Park dependency |
| `tests/test_apply_patch.py` | Python applier + JSON/TSV parity host tests (synthetic binaries/tables) |
| `tests/test_apply_patch_sh.py` | Shell applier + TSV parity host tests (synthetic binaries/tables) |
| `tests/test_apply_smack.py` | DeSMACK generator/applier host tests + synthetic fixture-gates smoke |

`smack_table.tsv` is generated at build time from the build's schema-1
`update_gates.json` (`smack_permissive` facet) into the payload's
`sigless/smack_table.tsv`; it is not committed as a production table because
the real stock sha256/gates are build inputs. `build_smack_table.py` emits it
deterministically and fails closed on malformed gates.

The tables carry patch metadata only (offsets, short expected/patch byte
windows, and sha256 pins already recorded in `payload/patch_validators.py`) —
no OEM binaries or firmware artifacts.

## Usage

### On-unit path (POSIX sh, no python3)

Dry-run / verify (read-only; the default when neither `--apply` nor
`--dry-run` is passed):

```sh
sh packages/sigless/scripts/apply_patch.sh \
  --table packages/sigless/patch_table.tsv \
  --kind launcher \
  --binary /path/to/own-fixture/AppLauncher \
  --dry-run
```

Apply (writes only on explicit `--apply`):

```sh
sh packages/sigless/scripts/apply_patch.sh \
  --table packages/sigless/patch_table.tsv \
  --kind launcher \
  --fs-root /tmp/fixture-root \
  --apply
```

### Host-side Python applier

```sh
python3 packages/sigless/scripts/apply_patch.py \
  --table packages/sigless/patch_table.json \
  --kind launcher \
  --binary /path/to/own-fixture/AppLauncher \
  --dry-run

python3 packages/sigless/scripts/apply_patch.py \
  --table packages/sigless/patch_table.json \
  --kind launcher \
  --fs-root /tmp/fixture-root \
  --apply
```

Both appliers take `--table FILE --kind KIND [--binary PATH] [--fs-root DIR]
[--apply|--dry-run]`. `--fs-root DIR` resolves the table's kind path (e.g.
`/app/bin/AppLauncher`) under `DIR` when `--binary` is omitted (default root
`/`). `--apply` and `--dry-run` are mutually exclusive. The Python applier
additionally supports `--json`; the shell applier emits `key=value` lines
including `status=...`, `error=...`, `action=apply|dry-run`, `kind=...`,
`path=...`, `sha256=...`, `size=...`, `patched_sha256=...` and the docs/10
hint on unknown binaries.

### On-unit DeSMACK path (POSIX sh, no python/awk, no Park dependency)

Generate `smack_table.tsv` on the host from the build's schema-1 gates JSON:

```sh
python3 packages/sigless/scripts/build_smack_table.py \
  --gates update_gates.json \
  --out packages/sigless/smack_table.tsv
```

Verify (read-only) and apply on-unit:

```sh
sh packages/sigless/scripts/apply_smack.sh \
  --table packages/sigless/smack_table.tsv \
  --fs-root /tmp/fixture-root \
  --dry-run

sh packages/sigless/scripts/apply_smack.sh \
  --table packages/sigless/smack_table.tsv \
  --fs-root /tmp/fixture-root \
  --apply
```

`apply_smack.sh` requires `getfattr` and `setfattr` (fail closed
`metadata-error` if missing), uses safe `mktemp` temps (umask-077 + noclobber
fallback) and never calls Python, awk or the manager Park gate. It reads the
script/flag paths under `--fs-root`, requires the script to be a regular file,
and dispatches on the exact old/new line blocks plus the pinned stock sha256:
stock -> `would-apply` / `applied` (replace each old block with new, verify
all new present and old absent, preserve mode/owner and all six
`security.SMACK64*` xattrs fail-closed, atomic `mv` + `sync`; create the flag
atomically with exact `flag_text`, mode `0644`, if missing); patched script
with matching flag -> `already-permissive`; patched script with missing flag
-> `would-apply` / `applied` (creates the flag). An unknown script state,
duplicate/missing block, different existing flag content or unprovisioned
table stops with `status=FAIL` (`error=unknown-smack` / `unknown-flag` /
`unprovisioned`) and writes nothing. Output is `key=value`: `status`,
`action=apply|dry-run`, `script`, `flag`, `sha256`, plus `error`/`detail`/hint
on failures.

### Regenerate the committed tables

```sh
python3 packages/sigless/scripts/build_patch_table.py \
  --out packages/sigless/patch_table.json \
  --tsv packages/sigless/patch_table.tsv
```

`--tsv` defaults to the `.tsv` path alongside `--out`. The generator refuses
to emit on any disagreement between `payload/patch_validators.py` and
`config/firmware_locks.env`; both committed outputs must byte-match its
output.

### Run the host tests from the repo root

```sh
python3 -m unittest packages/sigless/tests/test_apply_patch.py
python3 -m unittest packages/sigless/tests/test_apply_patch_sh.py
python3 -m unittest packages/sigless/tests/test_apply_smack.py
```

## Applier behavior

Both appliers share the same contract:

1. Load and validate the table fail-closed (schema 2 / TSV record layout,
   kind/entry/patch fields, hex windows, bounds, duplicates). Any malformed
   table, entry or offset exits 1 with `status=FAIL` and `error=malformed-*`;
   nothing is written.
2. Dispatch by `(kind, sha256(binary))`:
   - Already matches an entry's `patched_sha256` -> `status=already-patched`,
     exit 0, no write (idempotent).
   - Matches an entry's `stock_sha256` -> each patch site must match
     `expect_hex`, or already equal `patch_hex` plus the untouched stock
     suffix (partial-site idempotency). The resulting bytes must hash to the
     entry's `patched_sha256` before any write.
   - No match -> `status=FAIL`, `error=unknown-binary`, exit 1; prints kind,
     path, sha256, size and the docs/10 Ghidra + REA derivation hint. This
     refusal is the ELF-hash rule (docs/09) and is never worked around.
3. With `--apply`, success writes a new inode in the target's directory and
   renames over the target; the run is read-only without `--apply`, and
   failures leave the original binary untouched.
   - Python: `tempfile.mkstemp` in the target directory, preserves
     mode/uid/gid and best-effort `security.SMACK64*` xattrs via
     `os.getxattr`/`os.setxattr`, fsyncs the file, renames over the target
     and fsyncs the directory.
   - POSIX sh: creates a fresh temp file with `mktemp` (fallback umask-077
     + `set -C` noclobber; never follows an existing symlink) in the target
     directory for `--apply`, or `${TMPDIR:-/tmp}/sigless.XXXXXX` for
     dry-run; copies with `cp -p`, preserves owner before mode (`chown`
     then `chmod`; failures are fatal), and preserves every
     `security.SMACK64*` xattr (`SMACK64`, `SMACK64EXEC`, `SMACK64MMAP`,
     `SMACK64TRANSMUTE`, `SMACK64IPIN`, `SMACK64IPOUT`) via
     `getfattr`/`setfattr`. `getfattr` is required in both dry-run and
     `--apply`: if it is unavailable the script fails closed with
     `metadata-error` instead of skipping SMACK label reads; if an xattr is
     present and `setfattr` is unavailable or fails, the run also fails
     closed. Patch bytes are written with `dd ... conv=notrunc`, the
     patched sha256 is verified, `mv` renames over the target and `sync`s.
     Dry-run verifies on a private temp copy and removes it, leaving the
     target untouched; temp files are cleaned up on all paths.
   The new-inode + rename pattern avoids ETXTBSY on a running binary (the
   caller owns any respawn/reboot decision).

On `--apply` the appliers report `status=patched`; in dry-run they report
`status=would-patch`. Any failure is `status=FAIL` with `error=...`, exit 1.

## Table formats

### JSON schema 2

```json
{
  "schema": 2,
  "generated_by": "packages/sigless/scripts/build_patch_table.py",
  "kinds": {
    "launcher": {
      "label": "AppLauncher",
      "path": "/app/bin/AppLauncher",
      "entries": [
        {
          "stock_sha256": "<64 hex>",
          "patched_sha256": "<64 hex>",
          "size": 407720,
          "firmware": ["NE_E.EUR.S5W_L.001.001.260128"],
          "validation": "car-validated build-5 chain (docs/17); applier offline-only",
          "patches": [
            {"name": "FUN_00115b50", "offset": 88912,
             "expect_hex": "4157be1000000041", "patch_hex": "b801000000c3"}
          ]
        }
      ]
    }
  }
}
```

### TSV (`patch_table.tsv`)

Literal tab-separated records, no header (one record per line, trailing
newline):

```text
KIND	<kind>	<label>	<path>
ENTRY	<kind>	<stock_sha256>	<patched_sha256>	<size>	<firmware_csv>	<validation>
PATCH	<kind>	<stock_sha256>	<name>	<offset>	<expect_hex>	<patch_hex>	<patch_octal>
```

`<firmware_csv>` is comma-joined `firmware` values. `<patch_octal>` is the
patch bytes as shell `printf` octal escapes (`\ooo` per byte), e.g.
`\270\001\000\000\000\303`. The shell applier parses tabs without
word-splitting labels/validation/paths (spaces are preserved) and validates
every field, offset, octal escape and duplicate before touching the target.

- `kinds` is keyed by binary kind; the current 260128 table has `launcher`
  (`AppLauncher`), `appupgrade` (`AppUpgrade`), `scomo` (`AppScomoDM`) and
  `dmclient` (`AppDMClient`).
- `entries` is a list so multiple firmware versions can live under one kind;
  dispatch is by whole-file stock/patched sha256, not filename or version.
- `patches[]` entries carry `offset`, the stock `expect_hex` window and the
  `patch_hex` stub bytes (short stub overwrites the prefix of the expect
  window). The four updater/verifier binaries use the false-on-error stub
  `31 C0 C3`; `AppLauncher` uses true-on-success `B8 01 00 00 00 C3`.
- `firmware` and `validation` record provenance honestly per entry; do not
  upgrade a validation label without evidence.

### DeSMACK table TSV (`smack_table.tsv`)

Generated from `update_gates.json`'s `smack_permissive` facet by
`scripts/build_smack_table.py --gates FILE --out FILE`, deterministic literal
tabs, no header:

```text
SCRIPT	<path>
FLAG	<path>
PROVISIONED	1|0
STOCK_SHA256	<64hex or empty>
FLAG_OCTAL	<octal escapes of flag_text bytes>
REPL	<label>	<old_octal>	<new_octal>
```

Every text payload (`flag_text`, replacement `old`/`new`) is UTF-8 encoded and
emitted as three-digit octal escapes (`\ooo` per byte) so shell
`printf "$oct"` reproduces exact multi-line, tab and UTF-8 content. A
`provisioned: false` / null stock hash still generates
`PROVISIONED\t0` and an empty `STOCK_SHA256`; the on-unit applier refuses
unprovisioned tables (`error=unprovisioned`). Malformed gates JSON/fields
fail closed in the generator.

## Derivation path (maintainer-only)

Deriving a new entry or a new firmware's offsets is maintainer-only work on
the owner's own lawfully-acquired firmware:

1. Follow `docs/10-ghidra-patch-derivation.md` (anchor-based narrowing,
   decompile confirmation, stock-window/offset checks) and use REA read-only
   for symbols/xrefs when helpful. Ghidra is porting-only and **never a build
   dependency**.
2. Record the binary size and whole-file stock/patched sha256 pins, offsets,
   expected windows and stub bytes; update the source pins
   (`payload/patch_validators.py` and a new `config/firmware_locks.env`
   section, per docs/09) and regenerate both `patch_table.json` and
   `patch_table.tsv`. The generator refuses to emit on any disagreement
   between the Python table and the lock file. For SMACK, rebuild
   `update_gates.json` with the owner's stock `smack_setup.sh` hash/replacements
   and regenerate `smack_table.tsv` with `build_smack_table.py`.
3. Keep the new entry's `validation` status accurate (offline / VM / car per
   rule 10). Unknown binaries must stop with the unknown-binary message until
   an entry is derived; never best-effort a patch.

No third-party code, OEM binaries, credentials or personal paths in this
package. Phase 5 pin-policy codification is deferred; this package uses the
existing hash-gate rules as-is.
