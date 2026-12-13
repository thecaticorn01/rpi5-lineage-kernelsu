# LineageOS 24.0 for Raspberry Pi 5 — with BakaSU root

Unofficial **LineageOS 24.0 (Android 17)** port for the **Raspberry Pi 5 Model B**
(also Pi 500 / CM5), with **BakaSU** (a KernelSU fork) built into the kernel
for root access and a working **LineageOS recovery**.

Hardware support comes from KonstaKANG's
[Raspberry Vanilla](https://github.com/raspberry-vanilla) project (`android-17.0`),
the same code base behind his
[LineageOS 24 builds for the Pi 5](https://konstakang.com/devices/rpi5/LineageOS24/).
This repository adds:

| Component | What this repo adds |
|---|---|
| **Kernel** | Linux 6.18.66 (`raspberry-vanilla/android_kernel_brcm_rpi`, pinned in [`kernel/KERNEL_REV`](kernel/KERNEL_REV)), built with Google's Kleaf toolchain, with **BakaSU** (`CONFIG_KSU=y`, tracepoint hooks) built in |
| **LineageOS device** | `lineage_rpi5` product on top of `android_device_brcm_rpi5` (wifi-only tablet config, LineageOS apps/settings/updater) |
| **Recovery** | LineageOS recovery as `ramdisk-recovery.img` in the boot partition, reachable from Android (*Reboot → Recovery*), with `adb reboot recovery`, or with GPIO21 held low at power-on |
| **Root manager** | `vendor/bakasu`, which can bundle the BakaSU manager app into the ROM |
| **NoMount (FinaSU)** | FinaSU's NoMount VFS driver compiled into the kernel (`CONFIG_NOMOUNT=y`), so its *Built-in (VFS)* module injection works without a per-kernel download |
| **Build system** | A pinned local manifest, patches for `device/brcm/rpi5` and `build/soong`, and scripts for kernel, source setup, ROM build and SD image |

> **Status:** The **kernel with BakaSU has been built** with this repo's scripts
> (see [`prebuilt/rpi5-kernel`](prebuilt/rpi5-kernel) and
> [docs/BUILD-LOG.md](docs/BUILD-LOG.md)). The **full ROM has not been built
> or booted yet**. A LineageOS tree needs about 300 GB of disk and 32 GB+ of RAM,
> which the machine this was prepared on did not have. Build it with the steps
> below. See [docs/DESIGN.md](docs/DESIGN.md) for how each part works and what
> to check first if something fails.

---

## Quick start: free, no build computer needed

The fastest way to LineageOS 24.0 with BakaSU root on a Pi 5:

1. Install **KonstaKANG's LineageOS 24.0** for the Pi 5 from
   **https://konstakang.com/devices/rpi5/LineageOS24/**. It already includes
   LineageOS recovery.
2. Download a **root kernel add-on** from this repo's
   [Releases](../../releases). There are two, each in its own release, and
   you need only one:
   * **BakaSU** (`kernel-bakasu-*` releases)
   * **[FinaSU](https://github.com/LyraVoid/FinaSU)** (`kernel-finasu-*`
     releases): KernelSU with the built-in FolkZygisk and Sui (Shizuku API)

   Both are built for free by GitHub Actions (*Actions → Kernel (BakaSU / FinaSU)*).
3. Flash it in recovery, reboot, and install the matching manager app.
4. Optional: flash `SUSFS-LKM-rpi5-*.zip` (in the same release) as a module
   in that manager to add [SUSFS](susfs-lkm/README.md) root hiding.

The kernel reports a GKI-style string like `6.18.66-g<hash>-android17-v8-16k`
so root managers can match it (KMI `android17-6.18`). FinaSU's NoMount driver is built
in. SUSFS on 6.18 is experimental (loadable module only; upstream has no native
6.18 patch yet) — see [susfs-lkm/README.md](susfs-lkm/README.md).

The exact upstream kernel commit is pinned in [`kernel/KERNEL_REV`](kernel/KERNEL_REV).
A scheduled workflow ([`kernel-autoupdate.yml`](.github/workflows/kernel-autoupdate.yml))
watches everything that goes into each kernel: raspberry-vanilla's kernel source
(rebuilds both variants), BakaSU's and FinaSU's kernel-side code (new commits
under `kernel/`, `uapi/`, and FinaSU's NoMount driver), and their manager
releases (each rebuilds only that variant). After a 10-minute quiet period it
builds and releases a fresh add-on, so the kernels stay current on their own.
Commits that only touch a manager app or docs don't change the kernel and
don't trigger a build.

Step-by-step instructions are in [addon/RELEASE_NOTES.md](addon/RELEASE_NOTES.md).
KonstaKANG asks that his builds not be mirrored, so this repo never
redistributes them. It only publishes the kernel add-on, which is built from
source here.

The rest of this README covers building **the whole ROM from source**. That
needs a large machine (see below and
[docs/GITHUB-ACTIONS.md](docs/GITHUB-ACTIONS.md)).

## Requirements

* x86-64 Linux (Ubuntu 22.04/24.04 recommended), **≥ 32 GB RAM** (64 GB
  preferred), **≥ 400 GB** free disk, many cores (a full build takes about
  2–6 h on 16–32 threads)
* [LineageOS build packages](https://wiki.lineageos.org/devices/rpi5/build/#install-the-build-packages)
  plus:
  ```bash
  sudo apt install git-lfs repo rsync dosfstools mtools e2fsprogs fdisk kpartx python3 curl
  ```
* A ≥ 16 GB microSD card (A2 class strongly recommended)

## Build

```bash
git clone https://github.com/thecaticorn01/LineageOS-RaspberryPi5-BakaSU
cd LineageOS-RaspberryPi5-BakaSU
```

### 1. Kernel with BakaSU (optional: a prebuilt one is in `prebuilt/rpi5-kernel`)

```bash
kernel/build-kernel.sh -w ~/rpi5-kernel-src -o out/rpi5-kernel
```

This syncs the Android `common-android17-6.18-lts` Kleaf workspace plus the
Raspberry Pi kernel (about 31 GB). It then vendors BakaSU into
`drivers/kernelsu`, enables it, applies [`kernel/patches`](kernel/patches) and runs
`tools/bazel build //common:rpi5`. To use a specific BakaSU release, pass
`-b <tag>`.

### 2. LineageOS source

```bash
scripts/setup-source.sh -s ~/lineage -k out/rpi5-kernel
```

This runs `repo init` for LineageOS `lineage-24.0`, adds
[`manifests/lineage-24.0-rpi5.xml`](manifests/lineage-24.0-rpi5.xml)
(Raspberry Pi projects pinned to tested commits), syncs, applies
[`device-patches/`](device-patches), installs the BakaSU kernel into
`device/brcm/rpi5-kernel`, and installs `vendor/bakasu` (downloading the
BakaSU manager APK when GitHub is reachable).

### 3. Build the ROM and the SD card image

```bash
scripts/build-lineage.sh -s ~/lineage
```

This is the same as running these by hand:

```bash
source build/envsetup.sh
breakfast rpi5            # lunch lineage_rpi5-cp2a-userdebug
m bacon                   # boot, system, vendor, recovery + OTA zip
./rpi5-mkimg.sh           # SD card image
```

Results in `out/target/product/rpi5/`:

* `lineage-24.0-<date>-UNOFFICIAL-BakaSU-rpi5.img`: write it to the SD card
  with Raspberry Pi Imager, `dd`, or `./rpi5-wrimg.sh`
* `lineage-24.0-<date>-UNOFFICIAL-rpi5.zip`: OTA, flash it from recovery
  (*Apply update → ADB sideload*)

## Using it

* **Root:** install the BakaSU manager if it isn't bundled. Get it from the
  [BakaSU releases](https://github.com/Baka-SU/BakaSU/releases); the official
  KernelSU manager and KOWSU also work. The manager should report
  *Working — Built-in*. Grant root per app; modules use KernelSU metamodules.
* **Recovery:** pick any of these:
  * enable *Settings → System → Buttons → Power menu → Advanced restart*, then
    *Power → Restart → Recovery*
  * run `adb reboot recovery`
  * hold a button that pulls **GPIO21 (pin 40) to GND** while powering on

  Recovery is controlled with a USB keyboard (arrows + Enter) or a touchscreen.
  ADB and sideload work over the USB-C port (peripheral mode). Rebooting from
  recovery returns to Android.
* **Updates:** sideload the OTA zip from recovery. The OTA rewrites the boot
  partition, so back up any `config.txt` changes first.
* **On-device kernel updates (no recovery):** install **`rpi5-kernel-ota.zip`**
  (published with every release) in the BakaSU/FinaSU manager. It then checks
  this repo's releases in the background, downloads + verifies new kernels, and
  lets you flash them from a notification / WebUI with one tap — no recovery
  trip. See [`ota/README.md`](ota/README.md).

## Partition layout (SD card)

| # | Partition | Size | Contents |
|---|---|---|---|
| p1 | boot (FAT32) | 128 MB | firmware config, `Image`, DTBs, overlays, `ramdisk.img`, `ramdisk-recovery.img`, `config.txt`, `tryboot.txt` |
| p2 | extended | — | — |
| p5 | system | 4096 MB | ext4 |
| p6 | vendor | 512 MB | ext4 |
| p7 | metadata | 16 MB | ext4 |
| p8 | misc | 4 MB | bootloader control block (recovery commands, factory reset) |
| p3 | userdata | rest | ext4 |

## Repository layout

```
kernel/            BakaSU integration + kernel build (Kleaf), kernel patches, config fragment
prebuilt/          Kernel built by kernel/build-kernel.sh (Image, DTBs, overlays, modules, config)
addon/             recovery add-on zip builder + installer (flash the kernel over LineageOS)
ota/               on-device updater: KernelSU module that flashes new kernels from Android
manifests/         repo local manifest for LineageOS 24.0 + Raspberry Vanilla
device-patches/    git-am patches for device/brcm/rpi5 and build/soong
vendor/bakasu/     optional BakaSU manager prebuilt
scripts/           setup-source.sh, build-lineage.sh
docs/              design notes and build log
```

## Credits and licences

* [KonstaKANG / Raspberry Vanilla](https://github.com/raspberry-vanilla): Raspberry Pi
  Android device trees, kernel, HALs, and the Pi 5 LineageOS work (Apache-2.0 / GPL-2.0)
* [LineageOS](https://lineageos.org) (Apache-2.0)
* [BakaSU](https://github.com/Baka-SU/BakaSU) and [KernelSU](https://github.com/tiann/KernelSU):
  the kernel part is GPL-2.0-only, the rest GPL-3.0
* Linux kernel (GPL-2.0)

This is an unofficial build, not affiliated with LineageOS, Raspberry Pi Ltd or
KonstaKANG. SELinux is permissive, as in the upstream Raspberry Pi builds.
Root access lowers device security; use at your own risk.
