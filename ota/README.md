# On-device kernel updates (no recovery)

Flash new BakaSU / FinaSU kernels **from inside Android** instead of booting to
recovery every time. On the Pi 5 the kernel is just files on the FAT boot
partition, and the device is rooted — so a small root script can do exactly what
the recovery installer does (mount → back up → copy → reboot), pulling the right
build from this repo's GitHub releases.

> **Why not Settings → Updater?** LineageOS's built-in Updater only applies a
> **full ROM OTA** signed with KonstaKANG's release key, through
> `update_engine`/recovery. These kernels are an unsigned add-on, not a signed
> ROM, so the Updater can't use them (and it would still route through recovery).
> This replaces that path for the kernel.

## What it does

A background service checks this repo's releases every few hours. When a newer
kernel for your installed variant appears, it **downloads and SHA-256-verifies**
it, then posts a **notification**. You flash it with **one tap** in the module's
WebUI (or one command). Nothing is flashed or rebooted until you say so.

- Tracks the exact build the release publishes and compares it to your running
  `uname -r`, so it only offers genuinely newer kernels.
- Reuses the release's **own** recovery installer (`update-binary`) to do the
  flash — the same tested code as a recovery flash — so there's no second,
  diverging flasher to trust.
- Always keeps the stock-kernel backup the installer makes; `restore` reverts.

## Install

1. Build/boot a BakaSU or FinaSU kernel as usual (see the main README).
2. In the **BakaSU / FinaSU manager → Modules → Install from storage**, pick
   **`rpi5-kernel-ota.zip`** (published with every release), then **reboot**.

The same zip works for both variants; it detects which one you run. (On Magisk it
installs too, but these kernels use KernelSU managers.)

## Using it

**Automatic (the default):** when you get the “kernel update” notification, open
the module's **WebUI** (manager → this module → *Open*) and tap **Flash &
reboot**. Done.

**From a terminal / `adb` (always works, even without the WebUI):**

```bash
su -c 'rpi5-kernel-ota status'          # what's running vs. the latest release
su -c 'rpi5-kernel-ota check'           # is a newer build available?
su -c 'rpi5-kernel-ota flash --yes'     # download+verify+flash the latest, reboot
su -c 'rpi5-kernel-ota restore --yes'   # put the stock kernel back, reboot
su -c 'rpi5-kernel-ota log'             # what happened (last 80 lines of the log)
```

`flash` without `--yes` only shows what it *would* do. `flash --yes --no-reboot`
flashes but leaves rebooting to you (`rpi5-kernel-ota reboot`).

## Configuration

`/data/adb/rpi5_kernel_ota/config` (plain shell, created on install):

```sh
REPO="thecaticorn01/rpi5-lineage-kernelsu"   # where to look for releases
VARIANT=""                 # blank = use the marker the installer records; or bakasu/finasu
CHECK_INTERVAL_HOURS="6"   # background check cadence
```

**Variant detection:** every kernel flash (recovery *or* this updater) records
`bakasu`/`finasu` in `/data/adb/rpi5_kernel_ota/variant`, so the updater knows
which releases to track. If that marker is missing (e.g. you flashed an older
add-on), set `VARIANT=` in the config, or just flash a kernel once.

## Safety & recovery

- Downloads are **SHA-256-verified** against the release's `SHA256SUMS` before
  anything is flashed.
- The recovery installer's **stock-kernel backup** is always kept; revert with
  `rpi5-kernel-ota restore --yes`.
- The Pi 5 boot partition is plain FAT on the SD/USB/NVMe — **recoverable from a
  PC** if a kernel ever fails to boot. This is not a hard-brick path.
- The updater never flashes or reboots on its own.

## ⚠️ Status: logic tested off-device, not yet on real hardware

The updater **logic** is covered by `ota/test-ota.sh` (and runs in CI): release
parsing, version compare, checksum verify, and a full
`check → stage → flash → restore` cycle against a mock Pi 5 boot partition using
the real recovery installer. The flash itself is the **same `update-binary`**
that recovery flashing already uses and that `addon/test-addon.sh` exercises.

One difference from recovery matters on a booted phone: Android has no `/tmp`
(and `/` is read-only), where the recovery installer unpacks the zip and mounts
the boot partition. The updater gives it a work dir at
`/data/adb/rpi5_kernel_ota/work` instead, including for zips published before
that was supported (their `/tmp` paths are rewritten before running), and the
test checks that nothing is mounted under `/tmp`. Updater modules from releases
made before this fix fail at **Flash & reboot** with no visible error. Install
the `rpi5-kernel-ota.zip` from a newer release to fix that.

What hasn't been verified on an actual device yet is the Android *wrapper*: the
boot service, the notification, and the WebUI bridge (these vary a little between
KernelSU forks). So the first time, please:

1. `su -c 'rpi5-kernel-ota check'` — confirm it sees the latest release.
2. `su -c 'rpi5-kernel-ota flash --yes'` once, by hand, and confirm it boots.
3. Keep the matching `*-restore.zip` handy (or use `rpi5-kernel-ota restore`).

If the WebUI button or notification misbehaves on your manager, the command above
still does the whole job. A failed flash now shows the installer's own error
in the WebUI, and **Show log** (or `rpi5-kernel-ota log`) has the details.

## Files

| File | What it is |
|---|---|
| `rpi5-kernel-ota` | the updater script (runs as root; also shipped in the module at `system/bin/`) |
| `module/` | KernelSU/Magisk module sources (`module.prop`, `customize.sh`, `service.sh`, `webroot/`) |
| `build-ota-module.sh` | packages `rpi5-kernel-ota.zip` |
| `test-ota.sh` | off-device test of the whole flow against a mock boot partition |
