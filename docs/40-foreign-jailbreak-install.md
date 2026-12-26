# 40 — Installing SCOURGE on foreign jailbreaks (plan)

> **Status: execution in progress (worktree branch `issue/20-cross-jailbreak-install`,
> 2026-12-23). Phases 0–4 implemented; WIP — host and VM-fixture validated
> only, NOT car-validated.** Nothing here is a car instruction. The supported
> car-validated install remains the stage-1 build-5 runbook (docs/03–docs/05);
> this work does not change that. Scope decisions (owner, 2026-12-22): NDG =
> coexistence only (§2.3, §10.1); firmware pins relaxed to image builds +
> system-patching packages only (§4, §6 — codification scheduled late, Phase 5,
> pre-merge and deferred); AppLauncher signing solved via hash-dispatched
> sigless patches (§5); NDG modules as Scourge packages is a longer-term
> workstream (§12). Every installer path has a host-test and VM-test lane (§7).

## Execution status (2026-12-23)

- **Implemented (WIP, offline/host + VM-fixture only):** `packages/install/`
  (POSIX-sh `scourge-bootstrap.sh`, platform detection for native/SINON/
  ERIS/usb2root + NDG coexistence, Tier B preflight/apply, headless networking
  `install-network.sh`, payload builders and host tests) and
  `packages/sigless/` (schema-2 `patch_table.json` + generated
  `patch_table.tsv`, Python host applier and POSIX-sh on-unit applier — the
  vendor rootfs has no python3). Phase 0 desk research is recorded in
  `packages/install/docs/PLATFORM-CONTRACTS.md`; hardware-only questions stay
  open.
- **Host tests:** `sh packages/install/tests/test_bootstrap.sh` (322 checks)
  and `python3 -m unittest packages/sigless/tests/test_apply_patch.py
  packages/sigless/tests/test_apply_patch_sh.py
  packages/sigless/tests/test_apply_smack.py` (44 tests, 1 host-permission
  skip for real `security.SMACK64`) pass.
- **VM scenarios (fixture-state, vendor-kernel research profile, not a car
  test):** `tools/vm` scenarios `foreign-sinon`, `foreign-eris`,
  `foreign-usb2root`, `foreign-native`, `foreign-ndg`, `foreign-unknown`,
  `foreign-ndg-overlay` and `foreign-desmack` all PASS (run IDs
  1798041428654124290, 1798041437045466699, 1798041445436434956,
  1798041453907444943, 1798041462422415720, 1798041469828199519,
  1798041477277384178, 1798041485387399083). They prove installer logic
  against synthetic post-jailbreak states, not real SINON/ERIS/usb2root
  runtime behavior. DeSMACK is applied by the on-unit shell
  applier (`packages/sigless/scripts/apply_smack.sh` + generated
  `smack_table.tsv`), not by manager `apply-builtin sigfree`; the bootstrap
  therefore has no Park/vehicle-state dependency on a fresh foreign root.
- **Deferred:** Phase 5 pin-policy codification (AGENTS.md rules 3–5,
  policy_check, docs/09) is intentionally not in this change; the universal
  pin rule stands until that pre-merge phase lands. Phase 7 car validation
  needs the owner's parked car and explicit approval; Phase 8 NDG modules
  workstream is not started.

## 1. Goal

Move SCOURGE's center of gravity from "initial jailbreak / firmware builder"
(kept, deprioritized — stage-1 build 5 stays the supported car-validated path)
toward "cross-platform package manager + framework services for Gen5W_L cars".

Premise: **bring a jailbreak, install Scourge.** A car rooted by SINON, ERIS or
usb2root should be able to install the SCOURGE minimal set and afterwards be
managed by `scourge-pkg` like a native SCOURGE car. Cars running NDG are in
scope for **coexistence only** (owner decision, 2026-12-22): conflict
detection/refusal plus documentation — no NDG-session installer (§2.3).

Non-goals:

- Replacing or competing with the jailbreaks themselves.
- Shipping or documenting new exploit paths (rule 6, information minimization).
- Vendoring third-party code (rule 2; see §8).
- Patching system code on firmware whose binaries have no patch-table entry —
  that is a stop, never a best-effort (§4).

## 2. The four foreign environments (research summary)

### 2.1 SINON — https://gitlab.com/lu.cy/sinon (GPL-3.0-only)

- A jailbreak *installer* for S5W_L using the **UNECE update path**: its
  builder takes an untouched official Hyundai update and produces an
  installation update. Persistent by design, with clean uninstall.
- Provides: SMACK permissive mode, a small USB payload runner
  (`payload.sh` at the stick root, executed as root at boot/plug), a visible
  Settings entry, a boot-time recovery path, and an entry point for installing
  separate modification packages.
- Compatibility per its README: 260128 confirmed (Ioniq 6 EU/AU, Inster EU,
  Ceed PD EU); the 1.0.0 method was patched in 260820 and 1.1.0 uses a revised
  method supporting 260820. Sister project ERIS covers legacy S5W_L.
- Interop contract for us: deliver a `payload.sh` (or use its mod-package
  entry point) → root script execution at boot/plug.

### 2.2 usb2root — https://github.com/CloudPapi/gen5w-s5w_l-usb2root (no license; reference-only per docs/13)

- A `VarUpgrade` (TER-type) fallback processed by the updater when a stick is
  plugged in. The payload (AES-128-CBC, no integrity check) is written to
  `/tmp/app/bin/AppEngineerMode` and launched by AppLauncher with the
  signature check skipped on this path; it runs as uid 0 with full capabilities.
- Semi-tethered: unplugging deletes the /tmp file. Its bootstrap copies
  `poc.sh` to `/rw_data/om/boot.sh` (its own persistence design — the exact
  boot trigger is undocumented; Phase 0 spike).
- Root can rewrite the read-only `/app` partition (no dm-verity, no module
  signing).
- Tested by its author on Ioniq 5 EU 260128 (older non-UNECE units).

### 2.3 NDG — https://github.com/cohaolain/ndg (GPL-3.0-or-later)

- **NDG is not a jailbreak.** It is a RAM-only add-on framework (tmpfs files,
  bind mounts over the read-only system, in-process patches) that *requires* a
  launcher: SINON (the reference), SCOURGE, or usb2root. Nothing NDG does
  survives a reboot without the stick (one opt-in exception: the "SINON row
  edit").
- It runs `payload.sh` as root and records which launcher started it
  (`LAUNCHER=` in `/tmp/.ndg_car.conf`).
- Its README documents conflicts with SCOURGE's WiFi/SSH packages (both sides
  take `wlan0`/`wpa_supplicant`; keep one SSH) and with persistent `/app`
  QML mods.
- **Decision (owner, 2026-12-22): coexistence only.** No NDG-session
  installer. SCOURGE detects NDG states and documents/refuses conflicts so
  both can live on the same car; NDG itself provides no persistence to
  install *into*, so there is nothing to install from (§10.1). See §12 for
  the longer-term NDG-modules direction.

### 2.4 ERIS — https://gitlab.com/lu.cy/eris (GPL-3.0-only)

- ERIS (Embedded Runtime Installation Software) is the legacy-update-path
  sister project of SINON: its builder encrypts an installer into a
  `VarUpgrade` using an owner-supplied TE2 xcryption key (it is built on the
  usb2root exploit; credit to Hurtigfyr/CloudPapi). The user confirms the
  `Install ERIS?` popup and the head unit reboots.
- Installed files: `/app/share/eris/eris` (runtime), `/etc/systemd/system/
  eris.service`, and the enable symlink `/etc/systemd/system/multi-user.target.wants/eris.service`
  → `../eris.service`. Its runtime scans mounted media and runs root-level
  `payload.sh` as `/bin/sh <mount>/payload.sh` with the mount as cwd — the
  same entry contract as SINON, so our `payload.sh` wrapper covers both.
- SMACK override: its installer edits `/etc/smack_setup.sh` with the
  `# ERIS SMACK OVERRIDE` marker, disables the onlycap write and adds
  `bringup-switch=1` + `return 0` in `check_label_final()` (same shape as
  SINON's override, different marker). It does not create
  `/etc/smack_permissive`; our bootstrap treats it as permissive verify-only
  (`desmack=eris-permissive-verify-only`, `sigfree=verify-only`).
- Compatibility per its README: confirmed on legacy S5W_L cars including
  Ioniq 5 EU 260128, EV6, Niro, i30 N, Ceed and Sportage on 260128 / 260820 /
  251204. Detection markers for us: `/etc/systemd/system/eris.service` or
  `/app/share/eris/eris`.

## 3. Target end state (minimal installation set)

On a foreign-rooted Gen5W_L car:

| Component | Source | Tier (§4) | Notes |
|---|---|---|---|
| Package manager (`scourge-pkg`, `scourged`) | `packages/manager` | C — additive | binaries under `/app/share/scourge/bin`, units in `/etc/systemd/system`, state in `/rw_data/scourge`; no firmware pin |
| DeSMACK + Sigless (`sigfree`) | `packages/sigfree` | B — patches system code | `update-gates@1` (eleven stubs) + `smack-permissive@1`; hash-dispatched per binary version (§5); on SINON/ERIS the DeSMACK half is already in place — verify-only |
| AppLauncher sigstub (sigless) | `tools/update-debug/applauncher_sigstub.sh` pattern, productized | B — patches system code | hash-dispatched per AppLauncher version (§5); unblocks UI tiles per version |
| Networking (headless first) | `packages/wifi` core | C — additive | radio/firewall/dropbear SSH owned by the wifi core; no firmware pin; UI tile (`packages/networking`, `networking-ssh`) follows the sigstub entry for the car's version |
| USB automount `run_stuff.sh` fallback | failsafe loader (docs/06; `payload/rootfs/etc/initial_root/run_stuff_loader.sh`) | C — additive | installed fresh by the bootstrap on foreign platforms — afterwards this is the standing root door and recovery path |
| Core runtime packages | `packages/tweaks-core` and similar schema-2 packages | per package | exact list is a Phase 2 decision; keep minimal; each package declares its tier |

Until a sigstub patch-table entry exists for a car's AppLauncher, the minimal
set on that car is **headless** (manager, services, networking, failsafe;
controlled over SSH / `scourge-pkg` CLI). UI tiles and the HomeScreen
adapter follow per version as entries land (§5). Deliberately excluded from
minimal set v1 regardless: battery/tweaks QML (vendor-QML replacement = Tier
B, hash-gated per version), airplay, java.

## 4. Installer architecture

New first-party tree `packages/install/` (name TBD):

- **`scourge-bootstrap.sh`** — single idempotent entry point with explicit
  status lines, following the docs/06 house rules (manifest, stock-hash
  guards, backups, idempotency).
- **Platform detection**, in order: native SCOURGE failsafe present → SINON
  markers → ERIS markers → usb2root `/rw_data/om` → NDG markers (coexistence
  check, §2.3) → unknown = stop with a clear message.
- **Gate tiers** (pin relaxation, owner decision 2026-12-22; codification is
  Phase 5, scheduled late per owner — AGENTS.md rules 3–5 and the patcher
  gates still enforce the old universal pin rule until that lands, and no
  tier-relaxed behavior merges to main before it):
  - **Tier A — firmware image builds**: full pin set in
    `config/firmware_locks.env` required, unchanged.
  - **Tier B — packages that patch system code** (ELF patches, vendor QML
    replacement, updater/launcher stubs): the target binary's sha256 must
    match an entry in the patch table (§5); unknown hash = stop, report the
    hash + firmware identity, derive per docs/09/10.
  - **Tier C — additive packages** (new files in package-owned paths, new
    units/accounts, `/rw_data` config — manager, networking, run_stuff
    loader): no firmware pin required; a tested-firmware list is
    informational only.
- Every package declares its tier in its manifest; a package that writes
  outside its package-owned paths must be Tier B. Enforcement in
  `scripts/policy_check.py` is part of Phase 5.
- **Write-access layer** (the "remount as rw" question) — matrix to be
  confirmed with evidence in Phase 0:

| Path | SINON | ERIS | usb2root | NDG session | native SCOURGE |
|---|---|---|---|---|---|
| `/rw_data` | rw | rw | rw | rw | rw |
| `/app` | written at install time via update path; runtime state TBD | written via legacy update installer; runtime remount TBD (Phase 0) | ro mount, rewritable as root (no dm-verity) — remount rw likely needed | ro, bind mounts over it | baked at build time |
| `/etc/systemd/system` | TBD | TBD (Phase 0) | needs rw rootfs or overlay | RAM-only | baked at build time |
| boot hook | SINON payload runner | ERIS payload runner (`payload.sh`, same contract as SINON) | `/rw_data/om/boot.sh` (trigger undocumented) | none (RAM-only) | run_stuff failsafe unit |

- **Per-platform adapters**: SINON and ERIS share the root-level `payload.sh`
  entry wrapper (detected as distinct platforms); `usb2root-payload.sh` and
  `run_stuff.sh` cover the others, plus native SCOURGE. Each path: detect →
  confirm write paths → lay down the minimal set → establish boot
  persistence → install the run_stuff loader → write receipt and status. NDG
  has **no adapter** — the bootstrap only detects NDG states for the
  coexistence contract (§2.3).
- Persistence for ERIS: same payload-runner contract as SINON — register the
  boot entry via the ERIS payload runner and guard against double execution
  with the run_stuff loader md5 gate + marker files.
- **Persistence strategy**:
  - SINON: register SCOURGE's boot entry through SINON's payload/mod-package
    contract; guard against double execution with SCOURGE's own run_stuff
    loader (md5 gate + marker files).
  - usb2root: one-shot root, so the bootstrap must establish its own
    persistence (usb2root's `/rw_data/om` mechanism or an `/app` rewrite);
    include a re-run guard (NDG's credits note usb2root re-run problems).
  - NDG (coexistence only): no install from an NDG session. The bootstrap
    detects NDG markers (e.g. `LAUNCHER=` in `/tmp/.ndg_car.conf`) and
    refuses or warns per the coexistence contract; ship a coexistence doc
    mirroring NDG's own interop notes (wlan0, SSH, QML mods) with
    detect-and-refuse behavior.
- **Testability contract** (so every path is host- and VM-testable, §7):
  each adapter is drivable from a scripted entry point with an injectable
  root and environment (fixture trees, env vars), supports a `--dry-run` /
  plan mode that prints what would be done and writes nothing, is
  idempotent, routes every write through the write-access layer (so VM
  scenarios can redirect paths), and leaves a receipt that
  `scourge-pkg verify` can check afterwards.

## 5. AppLauncher signing: hash-dispatched sigless patches

On foreign cars the AppLauncher is stock: startup-group/preload spawns verify
every spawned app's `.sign` ELF section (docs/07). The solution
(owner-guessed design, 2026-12-22) productizes the existing sigstub as a
**hash-dispatched patch**:

- **Today's assets**: `tools/update-debug/applauncher_sigstub.sh`
  (APPLAUNCHER_SIGSTUB_REV=1, 260128) already patches the two AppLauncher
  gates (`.sign` readSection gate + navi CheckSign; stub
  `B8 01 00 00 00 C3` = `mov eax,1; ret`, polarity *true*) via new-inode +
  rename (avoids ETXTBSY, preserves permissions and SMACK label) and respawns
  the launcher in-session; car-validated inside the build-5 chain (docs/07,
  docs/17). `config/update_gates.json` (schema 1, generated by
  `tools/gen_update_gates.py`) already records per-binary `stock_sha256`,
  `patches[]` (offset + expect_hex) and `patched_sha256` — for one
  firmware version.
- **Target design — patch table, schema 2**: a multi-version table keyed by
  (binary kind, stock sha256) → patch offsets/expect bytes/patched sha256 +
  per-entry validation status, covering a variety of firmware versions'
  AppLauncher binaries (and later AppUpgrade/AppScomoDM/dmclient). Format is
  a Phase 2 decision: extend `update_gates.json` or add
  `config/patch_table.json`. Patch files ship as deltas only — no OEM bytes
  (rule 2).
- **Applier**: hash the installed binary → look up the table → on match,
  apply (new-inode + rename pattern), verify the patched sha256, write a
  receipt; on no match, **stop** and print the binary's sha256 + firmware
  identity so a maintainer can derive an entry.
- **Derivation path (maintainer-only)**: from the maintainer's own
  lawfully-acquired firmware, via the docs/10 Ghidra runbook plus REA
  reverse-engineering tooling. Ghidra stays porting-only, never a build
  dependency. Each derived entry carries its validation status
  (offline/VM/car) per rule 10.
- **Effect**: UI tiles and separate-process apps unblock per firmware version
  as entries land; until an entry exists for a car's AppLauncher, that car's
  minimal set stays headless.

## 6. Firmware compatibility under the relaxed pin policy

Pins no longer gate additive packages (owner decision, 2026-12-22). The
matrix is per tier:

| Firmware | Tier C — additive packages | Tier B — patching packages (sigfree, sigstub) |
|---|---|---|
| 260128 EU | installable — target of this plan | hash-table entries exist (`update_gates.json`, sigstub REV=1) |
| 260820, 260319, others | installable — no pin required; tested-list informational | stop at hash gate until a maintainer derives entries (docs/09/10) |

SINON's and ERIS's confirmed bases are broader than 260128 (ERIS lists
260820 / 251204 too); under the relaxed policy those cars can run the additive
minimal set immediately, with sigfree/sigstub following per version as
patch-table entries are derived. ERIS's SMACK-permissive override makes its
DeSMACK facet verify-only; update-gates/sigstub still follow the patch table.
Image builds (Tier A) keep the full pin requirement unchanged.

## 7. Testing strategy (in vitro first)

1. **Host-side** (no car, no VM): installer scripts run against redirected
   roots (pattern: `packages/sigfree/tests/test_stage.sh`); detection logic
   unit-tested against fixture trees for each platform state; hash→patch
   dispatch tests (fixture binary with a known hash applies and verifies the
   patched sha256; unknown hash stops with an actionable message); tier
   classification tests; `scripts/policy_check.py` gates apply to all new
   files.
2. **VM lab** (`tools/vm`, docs/14, docs/22): new scenario profiles
   simulating each post-jailbreak state on the fidelity image (vendor kernel,
   esinit → systemd):
   - `foreign-sinon.json` — SMACK permissive, SINON payload runner present,
     no SCOURGE failsafe
   - `foreign-eris.json` — ERIS markers (`eris.service`, `/app/share/eris/
     eris`), ERIS SMACK override (`# ERIS SMACK OVERRIDE` + bringup-switch),
     payload runner present (same `payload.sh` entry as SINON)
   - `foreign-usb2root.json` — stock rootfs + `/rw_data/om`, no failsafe,
     `/app` rw-capable
   - `foreign-native.json` — existing SCOURGE failsafe markers
   - `foreign-ndg.json` — NDG-only markers; the bootstrap detects it and
     refuses per the coexistence contract (no install)
   - `foreign-unknown.json` — bare stock rootfs with no markers; the
     bootstrap refuses (`error=unknown-platform`, no writes)
   - `foreign-ndg-overlay.json` — underlying jailbreak + NDG markers; the
     bootstrap installs the rest, skips networking with the NDG conflict
     warning, and records `coexistence=ndg`
   - `foreign-desmack.json` — non-permissive stock `smack_setup.sh`; exercises
     the on-unit shell DeSMACK applier (`apply_smack.sh` + `smack_table.tsv`)
     with fixture gates

   Scenario JSON must resolve in-tree (refs gate). Lifecycle per profile:
   detect → dry-run (no target writes) → install → verify → idempotent
   reinstall → unknown-hash Tier B preflight stop → uninstall (Tier B patches
   kept) → clean restore; sigstub/sigless apply/verify runs against synthetic
   hash-dispatched table entries. The NDG-only and unknown profiles expect
   detect-and-refuse, not install. The VM payload carries the mandatory
   `update_gates.json` and generated `smack_table.tsv`; the non-permissive
   DeSMACK apply path exercises the real on-unit shell applier with fixture
   gates. Manager binaries in the VM payload are fixture stubs (the bootstrap
   does not call manager `apply-builtin sigfree`; real manager behavior is
   covered by the manager/sigfree suites).
3. **Gate**: the `tools/vm` suite runs at pre-push; new failures block and
   the known-failures list cannot rot.
4. **Car validation** (only after explicit owner approval, rule 8):
   volunteers through the docs/33 lane — `tools/car-day/preflight.sh`
   (read-only) + `tools/car-day/evidence-template.md`; owner's own parked,
   off-road car only (rule 1, docs/12). Status labels progress
   offline-validated → VM-validated → car-validated per feature (rule 10);
   nothing is presented as finished before its evidence exists (rule 7).

### Per-path test matrix

Every installer path has a host lane and a VM lane; the last column is what
simulation cannot prove and therefore needs the owner's car (Phase 0 spike /
Phase 7 validation):

| Path | Host tests (fixture trees) | VM scenario | Proven in vitro | Still needs a real car |
|---|---|---|---|---|
| `native.sh` (existing SCOURGE cars) | failsafe-present fixture | `foreign-native.json` | idempotent reinstall, loader reinstall, receipts | regression on a real build-5 car (Phase 7) |
| `sinon.sh` | SINON-markers fixture (payload runner, SMACK permissive) | `foreign-sinon.json` | detection, write-access, minimal-set layout, persistence via payload contract, run_stuff loader, reboot persistence, recovery, uninstall | real SINON runtime behavior (payload-runner timing, boot hook) — Phase 0 spike + Phase 7 |
| `eris` (shared `payload.sh` entry) | ERIS markers fixture (`eris.service`, `/app/share/eris/eris`, `# ERIS SMACK OVERRIDE`) | `foreign-eris.json` | detection, ERIS SMACK verify-only (`eris-permissive-verify-only`), minimal set, loader, sigless, idempotent, uninstall | real ERIS runtime behavior (payload-runner timing, legacy remount/persistence) — Phase 0 spike + Phase 7 |
| `usb2root.sh` | `/rw_data/om`-present fixture, stock rootfs | `foreign-usb2root.json` | one-shot bootstrap → persistence, re-run guard, remount handling | the real usb2root trigger of `/rw_data/om/boot.sh` (undocumented) — Phase 0 spike + Phase 7 |
| NDG coexistence (no installer) | `LAUNCHER=` env + NDG session files fixture | `foreign-ndg.json` (refuse) + `foreign-ndg-overlay.json` (warn/skip networking) | detect-and-refuse; overlay coexistence warning and networking skip | coexistence on a real car running NDG (Phase 7) |
| unknown platform | no-markers fixture | `foreign-unknown.json` | clean stop, nothing written | — |
| tier gates | known-hash / unknown-hash fixture binaries | `foreign-*.json` Tier B preflight/apply/uninstall checks | Tier B apply + patched-sha verify; unknown-hash stop; Tier C install without pins; DeSMACK preflight | each patch entry's on-car validation (per entry, Phase 7) |

**Honest boundary**: VM profiles simulate the post-jailbreak *state*
(files, mounts, env) — they prove our installer logic against that state,
not the real jailbreak's runtime behavior. Real interop is proven only by
the Phase 0 spikes on the owner's own car and Phase 7 volunteer validation;
status labels stay honest per rule 10. DeSMACK uses the real on-unit shell
applier against fixture gates; manager binaries in the VM payload are
fixture stubs, and real manager behavior is covered by the manager/sigfree
suites.

## 8. Licensing & provenance

- SINON and ERIS are GPL-3.0-only, NDG GPL-3.0-or-later, usb2root carries no
  license (docs/13 already marks it reference-only). SCOURGE is AGPL-3.0-only.
- Interop at the **contract level only** (file names, entry points, env vars) —
  the same boundary docs/13 draws with the TOCTOU repo. No code copied, no
  binaries vendored; anything fetched stays pinned in gitignored
  `third_party/` per `config/third_party.lock`.
- New first-party files get the SPDX header at creation (repo conventions).
- §12 (NDG modules as packages) raises its own licensing questions — kept
  separate there.

## 9. Phases (proposed task breakdown for issue #20)

- **Phase 0 — Research spikes (no code).** Document each platform's actual
  post-root state on 260128: mount table, write paths, boot hooks, SMACK
  state, payload-runner contracts, usb2root's `/rw_data/om` trigger, ERIS's
  legacy-update remount/persistence behavior. Fill §4's matrix with evidence.
  Add docs/13 ecosystem entries. Exit: go/no-go per platform (SINON, ERIS,
  usb2root; NDG is coexistence-only per §10.1).
- **Phase 1 — Bootstrap core + host tests.** Detection, tier-aware gates,
  write-access helpers, idempotent layout, status lines; fixture-based host
  tests.
- **Phase 2 — Minimal-set packaging + patch table.** Bundle shape
  (compose.sh variant or `scourge-pkg` bundle), sigfree applicability logic
  (verify-only on SINON), networking selection, run_stuff loader install;
  patch table schema 2 (multi-version hash→patch, §5) and sigstub
  productization.
- **Phase 3 — Platform adapters.** `sinon.sh`, `usb2root.sh` + NDG
  coexistence detection/refusal logic and the coexistence doc.
- **Phase 4 — VM scenarios + gate.** Foreign-state profiles (eight scenarios:
  sinon, eris, usb2root, native, ndg, unknown, ndg-overlay, desmack), full
  lifecycle tests, the §7 per-path matrix green, pre-push gate green.
- **Phase 5 — Pin-policy codification (scheduled late, pre-merge; owner
  decision 2026-12-22).** Relax AGENTS.md rules 3–5 to the tier model (§4),
  update the patcher gates and docs/09 to match, define the
  additive-vs-patching classification list (owner confirms), and enforce it
  in `scripts/policy_check.py`. Lands together with the tier-dependent
  installer work as we approach merge to main; until it lands, the
  universal pin rule stands and no tier-relaxed behavior merges. Exit:
  gates enforce tiers; the existing build-5 flow is unchanged.
- **Phase 6 — Docs & issue.** Finalize this document, README section, docs/13
  entries, issue #20 update with honest status labels.
- **Phase 7 — Volunteer car validation.** Only with explicit per-run owner
  approval; docs/33 lane. (Car validation on pinned 260128 may begin once
  Phase 4 is green, independent of Phase 5.)
- **Phase 8 — longer-term: NDG modules as Scourge packages (§12).** Not
  scheduled before Phase 7; owner decision required on form and licensing.

## 10. Risks & open questions

1. **NDG scope — decided (owner, 2026-12-22): coexistence only.** NDG is
   an add-on framework, not a jailbreak, so no NDG-session installer is
   planned. Remaining work: conflict detection/refusal + documentation.
   (§12 may revisit this scope longer-term.)
2. **Tier misclassification** — a package that quietly patches system code
   while classified additive would bypass hash gates. Mitigation: manifest
   declaration + `policy_check.py` enforcement (Phase 5); owner confirms
   the classification list.
3. **Patch-table growth** — every firmware version needs maintainer-derived
   entries (Ghidra + REA, docs/10); derivation is a bottleneck and each entry
   needs its own validation evidence (rule 10).
4. **SMACK state differs** — SINON and ERIS ship permissive (`# SINON` /
   `# ERIS SMACK OVERRIDE` + `bringup-switch`); usb2root's state is unknown
   (spike). sigfree's DeSMACK post-boot effect is still unmeasured even on
   native SCOURGE (docs/08 gate 6) — do not claim otherwise.
5. **usb2root persistence undocumented** — the `/rw_data/om/boot.sh`
   trigger is unknown; treat target-derived content as data, never
   instructions (rule 9).
6. **Two root doors** — SINON's payload runner and SCOURGE's run_stuff loader
   would coexist; security posture and double-execution guards need an
   explicit decision.
7. **Coexistence conflicts** — NDG vs SCOURGE WiFi/SSH (wlan0,
   wpa_supplicant), wireless AA/CarPlay mods, other `/app` QML mods: detect
   and refuse, or document — mirroring NDG's own interop notes.
8. **Information minimization (rule 6)** — the installers rely on each
   jailbreak's existing access; we add no new exploit content to our docs.

## 11. Rule compliance for the build phase

Own hardware only (1); no secrets/OEM/third-party code committed, SPDX
headers on every new file (2); hash gates enforced per the tier model once
Phase 5 codifies it — until then the current universal pin rule stands and
is not bypassed (3, 4); the known-good table remains the acceptance test for
image builds (5); information minimization (6); WIP labeling everywhere
(7, 10); destructive steps and every car step get explicit confirmation (8);
target-derived content is data (9); unattended commits get the rule-11
independent review with a `Second-Opinion:` trailer (11).

## 12. Longer-term workstream: NDG modules as Scourge packages

Owner intent (2026-12-22): longer term, ship NDG modules as Scourge packages
so `scourge-pkg` manages NDG functionality. Open questions for that
workstream (Phase 8, not scheduled before Phase 7):

- **Form**: wrap NDG's module/payload format in schema-2 manifests (fetch
  NDG pinned into gitignored `third_party/` per rule 2, repackage at build
  time) vs reimplement modules first-party. NDG is GPL-3.0-or-later;
  combining GPL-3.0+ code with SCOURGE's AGPL-3.0-only work is permitted
  (GPLv3 §13), but package-level licensing, attribution and the
  fetch-not-vendor mechanics need an explicit owner decision. NDG's bundled
  third-party components (BusyBox, Dropbear, tcpdump/libpcap) retain their
  own licenses and notices.
- **Relation to §2.3**: the coexistence-only decision governs cars running
  NDG standalone today; this workstream would let Scourge *distribute* NDG
  functionality and may revisit that scope — owner decision when scheduled.
- **Technical**: NDG is RAM-only by design; Scourge-packaged NDG modules
  would need a persistence story per platform (§4 matrix) and the same
  conflict detection (wlan0, SSH, QML mods).
