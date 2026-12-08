# 24 — External stock-init VM (authentic UI reference)

Status: **optional external reference, local-only; authentic Home/Settings/Radio
evidence captured on 2026-12-08.** This is not a SCOURGE deliverable and no code
is vendored. The public
[CloudPapi/ioniq5-gen5w_l-vm](https://github.com/CloudPapi/ioniq5-gen5w_l-vm)
checkout has no license, and its firmware inputs, screenshots, logs and unit
profiles are OEM/private. They stay in the owner's local workspace.

Local run: the vendor 260128 rootfs and the car's `navi2` UI assets booted
through `esinit` → systemd → Weston into the authentic Home tile grid, Settings
and FM Radio screens. The navigation frame was black because the omitted
`/navi/Data` map set was not supplied. Evidence and logs are under
`~/ioniq/vm/cloudpapi/evidence/`; none of it is committed.

## What it is

The stock-init VM boots the unit's own `esinit`, systemd units, Weston with the
vendor window manager, launcher/application stack, and a microcontroller
emulator on the unit UART. It reaches a real Home screen, Settings, Radio and
Navigation, with clickable touch and hardware keys. It also provides a CAN
bridge, MCU protocol tools, checkpoints and an observer shell.

It complements SCOURGE's `tools/vm`:

| | SCOURGE `tools/vm` | External stock-init VM |
|---|---|---|
| Kernel | exact vendor `4.1.27-abl` | mainline 6.1 with parameter modules and four patches |
| Boot | managed scenarios, vendor `esinit` partial/full slices | the firmware's own `esinit` → systemd → apps |
| Display | headless vendor kernel; compat QMP/UI smoke | vendor Weston/HMI under software GL |
| Evidence | schema-checked `result.json`, screenshots | authentic UI screenshots, MCU/CAN traces |
| Policy truth | vendor kernel only | no: kernel and GL are substitutions |

Use the external VM for **authentic userland behaviour and UI**, not for policy,
boot-chain or hardware-equivalence claims. `docs/DIFFERENCES.md` in that
checkout is authoritative for its substitutions.

## Local workflow

The driver scripts live outside the public repo:

```text
~/ioniq/vm/cloudpapi/prepare_firmware.sh
~/ioniq5-gen5w_l-vm/                      external checkout (not committed)
~/ioniq/vm/cloudpapi/run_and_capture.sh
~/ioniq/vm/cloudpapi/evidence/            local screenshots/logs (not committed)
```

The scripts use the owner's car capture (`rootfs.tar`, `navi2-nonmap.tar`) and
the external checkout. They are deliberately not part of `tools/vm`: the
checkout has no license, and the evidence contains OEM UI, VIN-adjacent logs and
unit state.

## Relationship to the SCOURGE fidelity boot

`tools/vm/build_vm.py fidelity` builds the vendor-kernel GPT projection and
`vendor-esinit-spi` reaches systemd Multi-User. That remains the policy/boot
slice. The external stock-init VM is the authentic-UI slice; neither substitutes
for the other.

## Honest limits

- No license on the external checkout: do not copy its code into SCOURGE.
- No stock hardware: mainline kernel, software GL, emulated MCU and CAN, no
  radios, cameras, key store, or modem.
- Evidence is local-only and specific to one owner's firmware/unit.
- The external VM is not a SCOURGE install path and is not car-validated.
