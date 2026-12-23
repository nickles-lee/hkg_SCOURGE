# Foreign platform contracts — Phase 0 desk research

**Status: Phase 0 desk research only. No hardware/car verification yet.**
Sources were read from the public projects (SINON: gitlab.com/lu.cy/sinon,
GPL-3.0-only; ERIS: gitlab.com/lu.cy/eris, GPL-3.0-only; NDG:
github.com/cohaolain/ndg, GPL-3.0-or-later; usb2root:
github.com/CloudPapi/gen5w-s5w_l-usb2root, no license) in a local read-only
checkout outside this repo. No code or binaries from those projects are
vendored or copied; only the contract-level facts below are recorded (same
boundary as `docs/13`). Anything marked **needs car** is not established and
must be checked on the owner's own parked vehicle before an installer claims
it.

## SINON (UNECE update-path jailbreak)

Contract facts from its installer/runtime source:

- Installed files: `/app/share/sinon/sinon` (runtime, mode 0755),
  `/etc/systemd/system/sinon.service`, and the enable symlink
  `/etc/systemd/system/multi-user.target.wants/sinon.service` →
  `../sinon.service`.
- `sinon.service`: `After=smack-setup.service`, `ExecStart=/app/share/sinon/sinon`,
  `Restart=on-failure`, `WantedBy=multi-user.target`.
- Runtime scans mounted media every 500 ms; for a mounted media containing
  root-level `payload.sh` it runs `/bin/sh <mount>/payload.sh` with the mount
  as working directory, stdin/stdout/stderr null, in its own process group.
  It writes `SINON.log` on the stick. A root-level `.force-payload` marker
  forces a re-run. `recover.sh` is preferred during a 30 s recovery window
  keyed by `/var/volatile/.sinon-recovery-checked`.
- SMACK override: its installer edits `/etc/smack_setup.sh` by adding
  `# SINON SMACK OVERRIDE` markers, commenting out the `onlycap=Privileged`
  write, and making `check_label_final()` write `bringup-switch=1` and
  return 0. It does **not** create `/etc/smack_permissive`.
- Detection markers used by our installer: `/etc/systemd/system/sinon.service`
  or `/app/share/sinon/sinon`.
- Interop: a root-level `payload.sh` is the SINON entry point. Our stick ships
  `payload.sh` as a thin wrapper that execs
  `payload/install/scourge-bootstrap.sh`.

**Needs car (Phase 0 spike):** whether `/etc/systemd/system` and `/app` writes
from a root `payload.sh` survive reboot and SINON reinstall/update; real
mount table and remount needs; timing of the payload runner; whether SINON's
SMACK override is active for a payload run and after reboot.

## ERIS (legacy update-path jailbreak)

Contract facts from its installer/runtime source:

- ERIS (Embedded Runtime Installation Software) is the legacy-update-path
  sister project of SINON and is built on the public usb2root exploit
  (credit to Hurtigfyr/CloudPapi). Its builder encrypts the installer into a
  `VarUpgrade` using an owner-supplied TE2 xcryption key; the user confirms
  the `Install ERIS?` popup and the unit reboots.
- Installed files: `/app/share/eris/eris` (runtime, mode 0755),
  `/etc/systemd/system/eris.service`, and the enable symlink
  `/etc/systemd/system/multi-user.target.wants/eris.service` →
  `../eris.service`.
- `eris.service`: `After=smack-setup.service`, `ExecStart=/app/share/eris/eris`,
  `Restart=on-failure`, `WantedBy=multi-user.target`.
- Runtime scans mounted media every 500 ms and runs root-level `payload.sh`
  as `/bin/sh <mount>/payload.sh` with the mount as working directory (same
  entry contract as SINON). It writes `ERIS.log` on the stick; `.force-payload`
  forces a re-run and `recover.sh` is preferred during a 30 s recovery window
  keyed by `/var/volatile/.eris-recovery-checked`.
- SMACK override: its installer edits `/etc/smack_setup.sh` with the
  `# ERIS SMACK OVERRIDE` marker, disables the onlycap write and inserts
  `bringup-switch=1` + `return 0` in `check_label_final()` (same shape as
  SINON, different marker). It does **not** create `/etc/smack_permissive`.
- Detection markers used by our installer: `/etc/systemd/system/eris.service`
  or `/app/share/eris/eris`.
- Interop: our existing root-level `payload.sh` wrapper covers SINON and
  ERIS; the bootstrap detects ERIS separately (`platform=eris`) and treats
  its SMACK override as permissive verify-only
  (`desmack=eris-permissive-verify-only`, `sigfree=verify-only`).

**Needs car (Phase 0 spike):** whether `/etc/systemd/system` and `/app` writes
from a root `payload.sh` survive reboot and an ERIS reinstall/update; real
remount behaviour on legacy cars; timing of the payload runner; whether ERIS's
SMACK override is active for a payload run and after reboot.

## usb2root (non-UNECE `VarUpgrade`/TER path)

Contract facts from its `poc.sh`/`encrypt_ter.py` and README:

- `poc.sh` bootstraps when invoked as `/tmp/app/bin/AppEngineerMode`: it
  creates `/rw_data/om`, copies itself to `/rw_data/om/boot.sh`, chmods +x,
  and starts `setsid sh /rw_data/om/boot.sh run` detached.
- `poc.sh` exposes an optional `apply_file` helper: `mount -o remount,rw /`
  then `cp` to `${ROOT}$dst`, `chsmack -a _` when available, remount ro; if
  that fails it falls back to a bind mount. It is not called by default.
- `encrypt_ter.py` builds `VarUpgrade`: AES-128-CBC over the payload with a
  TER trailer; the updater writes the payload to `/tmp/app/bin/AppEngineerMode`
  and AppLauncher starts it as uid 0 with the signature check skipped on that
  path.
- Root can rewrite the read-only `/app` partition (no dm-verity, no module
  signing per its README).
- Detection markers used by our installer: `/rw_data/om/boot.sh` or the
  `/rw_data/om` directory.
- Persistence: `poc.sh` itself does not install a boot service; persistence is
  the owner payload's responsibility (for example the `apply_file` pattern,
  or installing a systemd unit/enable symlink under `/etc/systemd/system` and
  the run_stuff loader). Our stick ships `launchers/usb2root-payload.sh` with
  a `scourge_start()` helper to paste into `poc.sh`'s `payload()` and build
  with usb2root's `encrypt_ter.py`.

**Needs car (Phase 0 spike):** what actually re-runs `/rw_data/om/boot.sh` on
boot (poc.sh only launches it once detached), whether `/etc` and `/app` writes
survive reboot, remount rw semantics, and the SMACK state after usb2root
(our sigless preflight expects the stock 260128 binaries; an unknown hash is a
stop).

## NDG (RAM-only add-on framework; coexistence only)

Contract facts from its launcher scripts and `payload.sh`:

- NDG is not a jailbreak: it requires a launcher (SINON, SCOURGE, or
  usb2root) and runs `payload.sh` as root. It is RAM-only (tmpfs/bind mounts,
  in-process patches); nothing survives a reboot without the stick (the one
  opt-in persistent tweak is the SINON Settings row edit).
- NDG writes `/tmp/.ndg_car.conf` (`CARTYPE`, `OPTCANDB`, `ECO`, `CARSRC`,
  `INSTER`, `PVV`, `GUI`, `FW`, `WIFI_HW`, `PCB`, `BTCHIP`, `SINON`,
  `LAUNCHER`) and `/tmp/.ndg_settings.conf`. The SCOURGE and usb2root
  launchers set `NDG_LAUNCHER=scourge|usb2root`; SINON does not set it and
  NDG detects SINON by `/etc/systemd/system/sinon.service` or
  `/app/share/sinon/sinon`.
- NDG stick files: `payload.sh`, `ndg-build.conf`, `ndg-settings.conf`.
- Conflicts documented by NDG: WiFi/SSH packages (both sides own
  `wlan0`/`wpa_supplicant`; keep one SSH), patched vendor binaries (its AA
  hooks check exact bytes and refuse on a patched one), replaced
  HomeScreen/Settings QML, and other wireless projection mods.

**Owner decision (2026-12-22): coexistence only.** The installer has no NDG
adapter. It detects NDG markers: NDG markers with no underlying jailbreak →
platform `ndg`, refuse (`status=FAIL`, `error=ndg-coexistence-only`, no
writes). Underlying jailbreak plus NDG markers → `coexistence=ndg`, skip the
networking component, emit `warning=ndg-wifi-conflict`, continue the rest.

## Phase 0 remaining hardware questions

All of these stay open until an owner-approved, parked, off-road car check
(docs/12): actual `/proc/mounts` and remount behaviour on 260128 for each
jailbreak; whether `/etc/systemd/system` and `/app` writes persist across
reboot and firmware/SINON updates; SMACK state on usb2root; the real
`/rw_data/om/boot.sh` boot trigger; and real payload-runner timing.
