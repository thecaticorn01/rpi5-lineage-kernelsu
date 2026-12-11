@ROOT@ root kernel for **LineageOS 24.0 on the Raspberry Pi 5** (also Pi 500 / CM5).

It's KonstaKANG's Raspberry Pi kernel (Linux 6.18) with [@ROOT@](@ROOT_URL@) built in, built by GitHub Actions from this repository.

### Install

1. Install **KonstaKANG's LineageOS 24.0 for Raspberry Pi 5** from **https://konstakang.com/devices/rpi5/LineageOS24/**. Follow his instructions; his builds are not mirrored here, at his request. Boot it once.
2. Copy **`@ROOT@-kernel-rpi5-<date>.zip`** to a USB stick, or keep it on a PC for `adb sideload`.
3. Boot into **recovery**: *Settings → System → Buttons → Power menu → Advanced restart*, then *Power → Restart → Recovery*.
4. Choose **Apply update** → *Apply from USB* (or *Apply from ADB* and run `adb sideload @ROOT@-kernel-rpi5-<date>.zip`). Accept the "signature verification failed" warning; add-on zips are unsigned.
5. **Reboot system now**, then install **`@ROOT@-manager.apk` from this same release**. It should show *Working (Built-in)*. The kernel only accepts the manager app whose signing certificate was built into it, so use this APK, not one from elsewhere.

### Undo

Flash **`@ROOT@-kernel-rpi5-<date>-restore.zip`** the same way. It restores the kernel backed up to `/data/rpi5-kernel-backup/`. Flashing KonstaKANG's OTA zip also restores his kernel.

### Update automatically, without recovery (optional)

Tired of booting to recovery for each new kernel? Install **`rpi5-kernel-ota.zip`**
once (in the @ROOT@ manager: **Modules → Install from storage**, then reboot). It
checks this repo's releases in the background, downloads + SHA-256-verifies new
@ROOT@ kernels, and lets you flash them **from a notification / WebUI with one
tap — no recovery**. Or from a terminal: `su -c 'rpi5-kernel-ota flash --yes'`.
The stock-kernel backup is still kept, so `rpi5-kernel-ota restore --yes` reverts.
The Android wrapper (service/notification/WebUI) is new and not yet verified on
hardware, so the first time, run `rpi5-kernel-ota check` and one manual
`flash --yes` to confirm it boots.

### Troubleshooting

* **Manager says "Not installed".** Check *Settings → About tablet → Android version → Kernel version*. Our kernels show a version containing `-android17-` (e.g. `6.18.66-g<hash>-android17-v8-16k`). If you see something else, the add-on wasn't applied; flash it again. If you see that, make sure the manager is the APK from this release. FinaSU add-ons built before 2026-12-02 had this bug (the kernel didn't trust the FinaSU manager); flash a newer one directly over it.
* **Flashing a newer add-on over an older one is fine.** The installer sees the root kernel already installed and keeps the original LineageOS kernel backup, so the restore zip still brings back the stock kernel.

### NoMount (FinaSU only)

FinaSU injects module files with its **NoMount** VFS driver. This kernel has that
driver **built in**, so in the FinaSU manager, *NoMount → Driver* shows
**Ready (kernel built-in)** with nothing to download. If a NoMount build for your
exact kernel is missing it would say *"the kernel version could not be matched"*;
the built-in driver avoids that entirely. (BakaSU has no NoMount; ignore this.)

### SUSFS (optional)

SUSFS hides root traces from apps that look for them. Native in-kernel SUSFS
(`CONFIG_KSU_SUSFS`) needs an upstream `susfs4ksu` kernel patch, and upstream
currently has no patch for Android 17 / Linux 6.18 (it tops out at
`android16-6.12`). SUSFS therefore ships as a **loadable module**
(`SUSFS-LKM-rpi5-<date>.zip`), via the 6.18-capable `susfs4ksu-for-lkm` port.

> An earlier build failed to load with `load failed ... susfs_insmod rc=2`: the
> module reads the kernel's `saved_boot_config` symbol, which only exists when
> `CONFIG_BOOT_CONFIG=y`, and that was off. The kernel now enables it (GKI does
> too), so use a build dated after this note.

1. Install @ROOT@ as above and reboot.
2. In the @ROOT@ manager, open **Modules → Install from storage** and pick
   `SUSFS-LKM-rpi5-<date>.zip`, then reboot.
3. The module card shows `✅ loaded | kernel ...`. Configure SUSFS rules from
   the @ROOT@ manager's SUSFS section.

The module is the same for @ROOT@ and @OTHER@ (it is built against this kernel).
It is loader-only: it applies no rules by itself. To remove it, disable it in the
manager and reboot.

**If the card shows `❌`** (failed to load), the loader records exactly why.
With a file manager (as root) or `adb`, grab:

* `/data/adb/modules/susfs_guard_lkm/load.log`
* `/data/adb/susfsload_timeout_dmesg.log` (only if it timed out)

Open an issue with those two files attached. The kernel, @ROOT@ and the rest of
the add-on are unaffected if SUSFS does not load.

### Notes


* Use one root solution at a time (@ROOT@ *or* @OTHER@): each add-on replaces the kernel. To switch, just flash the other add-on (and install its manager app); the original kernel backup is kept.
* After updating LineageOS with an OTA, flash the add-on again; OTAs replace the kernel.
* This add-on tracks the latest raspberry-vanilla kernel (currently Linux **6.18.66**), the same source KonstaKANG's LineageOS 24.0 images are built from. Flash the add-on whose kernel version matches (or is newer than) your LineageOS build; new kernels are built and released automatically.
* Root lowers device security. Grant it only to apps you trust.

### Files

| File | What it is |
|---|---|
| `@ROOT@-kernel-rpi5-<date>.zip` | recovery add-on: installs the @ROOT@ kernel |
| `@ROOT@-kernel-rpi5-<date>-restore.zip` | recovery add-on: restores the previous kernel |
| `@ROOT@-manager.apk` | @ROOT@ manager app, from the @ROOT@ releases |
| `SUSFS-LKM-rpi5-<date>.zip` | optional SUSFS, flashed as a @ROOT@ module |
| `rpi5-kernel-ota.zip` | optional on-device updater: flash future kernels from Android, no recovery |
| `rpi5-kernel-@ROOTLC@.tar.gz` | kernel files for building the ROM from source (`device/brcm/rpi5-kernel`) |
| `SHA256SUMS` | checksums |
