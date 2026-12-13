# Design notes

## Starting point

KonstaKANG publishes two things for the Pi 5:

* **Raspberry Vanilla** (public, `github.com/raspberry-vanilla`, branch
  `android-17.0`): an AOSP 17 device tree (`android_device_brcm_rpi5`), a
  prebuilt-kernel repo, the kernel source, and forks of mesa, minigbm,
  drm_hwcomposer, libcamera, ffmpeg, v4l2_codec2 and others.
* **LineageOS 24.0 builds** (binary only, built from the same code base).

The LineageOS device tree behind those builds is not published, so this
repo ports the public AOSP tree to LineageOS 24.0. Raspberry Vanilla ships
forks of `build/make` and `build/soong`, but their only Pi-specific changes are:

* `build/make`: *Add BOARD_CUSTOM_BOOTIMG_MK support*. LineageOS already has
  this.
* `build/soong`: allow `mcopy`, `mkfs.fat` and `mmd` on the host-tool PATH.
  This is ported as `device-patches/build_soong/0001-*.patch`.

So LineageOS keeps its own `build/make` and `build/soong`. The local manifest
only adds or replaces the hardware projects (graphics, camera, codecs, audio,
utilities). Every Raspberry Vanilla project is pinned to the commit this port
was written against, with `upstream="android-17.0"`, so builds are
reproducible. Bump the SHAs to follow upstream.

## Device tree changes (`device-patches/device_brcm_rpi5`)

* `lineage_rpi5.mk`: the tablet product, plus
  `vendor/lineage/config/common_full_tablet_wifionly.mk` and
  `vendor/bakasu/bakasu.mk`. Lunch target: `lineage_rpi5-cp2a-userdebug`
  (`breakfast rpi5`). The AOSP products (`aosp_rpi5*`) are kept.
* `BoardConfig.mk`:
  * `TARGET_PREBUILT_KERNEL := device/brcm/rpi5-kernel/Image`. LineageOS's
    `kernel.mk` installs it as `$OUT/kernel`, so the old `PRODUCT_COPY_FILES`
    entry is dropped.
  * recovery is enabled (`BOARD_RECOVERYIMAGE_PARTITION_SIZE`,
    `TARGET_RECOVERY_FSTAB`, `BOARD_USES_FULL_RECOVERY_IMAGE`);
    `TARGET_NO_RECOVERY` is gone
  * system 3 → 4 GB and vendor 384 → 512 MB, to make room for LineageOS
* `mkbootimg.mk`: `boot.img` is still a FAT32 image. It now also contains
  `ramdisk-recovery.img` and `tryboot.txt`, and copies files in the recipe
  (the old version ran `mcopy` in `$(shell)` at parse time). `recovery.img` is
  a copy of the recovery ramdisk, used only for target-files/OTA packaging.
* `ramdisk/fstab.rpi5` + `recovery/recovery.fstab`: add the **misc**
  partition (`mmcblk0p8`). It holds the bootloader control block that
  `RecoverySystem` uses for *factory reset*, *install update*, and recovery
  commands. The recovery fstab lists `/boot` as `emmc`, so OTA packages can
  rewrite it.
* `recovery/init.recovery.rpi5.rc`: configfs USB gadget on the dwc2
  controller (`1000480000.usb`), for ADB and sideload in recovery.
* `mkimg.sh`: LineageOS image name, new sizes, misc partition.

## Recovery boot flow

The Pi has no Android bootloader. The VideoCore firmware reads `config.txt`
from the FAT partition and loads `kernel=` and `initramfs=`. Recovery is
chosen in one of three ways:

1. **`reboot recovery`** (Android power menu, `adb reboot recovery`, or
   `RecoverySystem`). Init calls `reboot(RESTART2, "recovery")`.
   `kernel/patches/0001` makes the firmware's reboot notifier
   (`drivers/firmware/raspberrypi.c`) set the firmware **tryboot** flag for
   `recovery*` and `sideload*`. This only happens when
   `raspberrypi.recovery_tryboot=1` is on the kernel command line, which
   `BoardConfig.mk` adds. It is off by default, so the same kernel
   behaves exactly like KonstaKANG's on his images (the recovery add-on). On the next boot the firmware reads
   **`tryboot.txt`** instead of `config.txt`. That file is
   `include config.txt` + `initramfs ramdisk-recovery.img followkernel`. The
   flag is one-shot, so the following reboot is a normal Android boot again.
2. **GPIO21 held low** at power-on. `config.txt` sets `gpio=21=ip,pu` and has a
   `[gpio21=0]` section that switches `initramfs` to the recovery ramdisk.
   This matches the "DIY power button on GPIO21" convention of KonstaKANG's
   builds.
3. Recovery's own *Reboot to recovery* works the same way as (1).

The recovery ramdisk is a standard non-A/B recovery root. First-stage init
detects recovery mode because `/system/bin/recovery` exists, so no special
kernel command line is needed. Everything recovery needs (SD/USB/NVMe
storage, VC4 KMS display, USB HID) is built into the kernel, so the recovery
ramdisk needs no kernel modules.

## BakaSU / FinaSU integration (`kernel/integrate-ksu.sh`)

BakaSU's `kernel/setup.sh` symlinks `drivers/kernelsu → KernelSU/kernel` and
runs `git` inside `Kbuild` to compute the version. Kleaf builds in a hermetic
Bazel sandbox, where neither the out-of-package symlink nor `.git` is
available. The script therefore:

1. copies `BakaSU/kernel/` into `common/drivers/kernelsu/`
2. computes the version (`30000 + commit count + 700`, tag, short SHA,
   branch) on the host and writes those constants into the copied `Kbuild`
3. adds `obj-$(CONFIG_KSU) += kernelsu/` and `source "drivers/kernelsu/Kconfig"`
4. appends `kernel/bakasu.config` to `android_rpi5_defconfig`:
   `CONFIG_KSU=y`, `CONFIG_KSU_TRACEPOINT_HOOK=y` (the default GKI 2.0 hook
   mode for 5.10+, which needs no source hooks),
   `CONFIG_KSU_MULTI_MANAGER_SUPPORT=y`
5. applies `kernel/patches/*.patch`
6. compiles the manager app's signing certificate into the kernel's trusted
   slot (`KSU_MANAGER_APK`, read by `addon/apk-cert.py`). FinaSU trusts only
   one key: without this it would trust upstream KernelSU's key and the
   FinaSU manager would show "Not installed". BakaSU already trusts its own
   key and only gets an extra custom slot if the APK uses another one.

The kernel modules must come from the same build as `Image` (vermagic and
module signing key), so `build-kernel.sh` exports `Image`, DTBs, overlays and
all `.ko` files together. `setup-source.sh` then replaces the whole content of
`device/brcm/rpi5-kernel`.

## Kernel identifier (KMI)

KernelSU-family tools derive a *KMI* (`androidNN-X.YY`) from the kernel release
string by matching the pattern `(\d+\.\d+)...(android\d+)`. The stock
raspberry-vanilla release string is `6.18.66-...-v8-16k`, which has **no
`androidNN` token**, so every KMI-keyed lookup fails:

* FinaSU's NoMount shows *"the kernel version could not be matched to a NoMount
  module"* (`ksud`'s `get_current_kmi()` returns an error);
* per-KMI assets and some root apps report "kernel doesn't match".

`integrate-ksu.sh` therefore sets `CONFIG_LOCALVERSION="-android17-v8-16k"`.
`scripts/setlocalversion` always folds `CONFIG_LOCALVERSION` into the release
string (`${KERNELVERSION}${file_localversion}${config_localversion}...`), so the
kernel now reports **`6.18.66-g<sha>-android17-v8-16k`**, which parses to the KMI
**`android17-6.18`** (ACK branch `common-android17-6.18-lts`).

`--config=stamp` stays on (the defconfig needs `CONFIG_MODULE_SCMVERSION=y`, and
Kleaf's `check_defconfig` fails without it), so the scm `-g<sha>` prefix is
expected and normal for a GKI kernel. To keep the string clean,
`build-kernel.sh` commits the integrated tree before building, so the stamp sees
no uncommitted changes and does not append `-dirty`. The `-g<sha>` does not
affect KMI parsing (the regex matches `android17` wherever it lands).

## NoMount (FinaSU only)

FinaSU's "Built-in (VFS)" Folk Mount injects module files through the **NoMount**
VFS path-redirection driver (`userspace/nomount/kernel/src/nomount.c`, GPL). That
driver can be a per-KMI loadable module *or* compiled into the kernel
(`CONFIG_NOMOUNT=y`); `ksud` reports `driver_kind=builtin` for the latter, which
needs no KMI match and no downloaded `.ko`. Our build had neither, so the driver
was absent and NoMount fell back to the slower built-in engine.

`integrate-ksu.sh` now vendors that driver into `drivers/nomount/` and the FinaSU
config fragment sets `CONFIG_NOMOUNT=y`, so it is **built into the kernel**. It
registers a `nomount` key type at boot (hence `CONFIG_KEYS=y`), which the
manager's probe (`keyctl` via that key type) answers -> *Ready*. Built-in also
sidesteps the GKI VFS symbol-namespace import that trips loadable modules on this
ACK, because namespace checks only apply to modules. The source lives in the same
FinaSU repo as the KernelSU side, so it tracks the same ref. BakaSU has no NoMount.

## SUSFS

Both BakaSU and FinaSU vendor SUSFS in their KernelSU source
(`CONFIG_KSU_SUSFS` + `SUS_PATH/SUS_MOUNT/SUS_KSTAT/SPOOF_UNAME/...`), but that
**native** path depends on simonpunk's SUSFS kernel-tree patch being applied
first (FinaSU: *"the SUSFS kernel implementation still has to be applied to the
kernel tree"*; BakaSU fails the build if the hooks are missing). Upstream
`susfs4ksu` currently tops out at **`gki-android16-6.12`** — there is **no
`android17`/6.18 patch**, so native SUSFS cannot be enabled on this kernel yet
(`CONFIG_KSU_SUSFS` stays off in both fragments).

SUSFS is therefore shipped as a **loadable module** instead, via the
`inforcqb/susfs4ksu-for-lkm` port, which does support 6.18+. It is built against
our own kernel (Kleaf `kernel_module`), so vermagic and symbol CRCs match; one
module works for both BakaSU and FinaSU and applies no rules until configured in
the manager. See [../susfs-lkm/README.md](../susfs-lkm/README.md).

The `.ko` ships with a handful of **undefined** symbols on purpose: the
`susfs_insmod` loader resolves them by name from `/proc/kallsyms` (the kernel has
`CONFIG_KALLSYMS_ALL=y`, so even `static` symbols are listed) and rewrites them to
absolute addresses before `init_module`. That only works if the symbol actually
exists in the running kernel. One of them, `saved_boot_config` (used to spoof
`/proc/bootconfig`), is `static` in `fs/proc/bootconfig.c` and only compiled when
`CONFIG_BOOT_CONFIG=y`. GKI's `gki_defconfig` sets that; raspberry-vanilla shipped
it **off**, so the symbol was absent and the module failed to load with
`init_module` errno 2 (`ENOENT`, "Unknown symbol in module") — the manager card
showed `load failed ... susfs_insmod rc=2`. `kernel/integrate-ksu.sh` now enables
`CONFIG_BOOT_CONFIG=y` for both variants (its only dependency, `BLK_DEV_INITRD`,
is already on), restoring GKI parity. To stop this class of regression reaching a
device, `susfs-lkm/build-susfs-lkm.sh` has a build-time guard that fails the build
if any undefined `.ko` symbol is missing from the kernel's `System.map`.

The LKM still does deep, layout-sensitive runtime symbol resolution (static-call
LSM table, BTF), so it remains the least simple piece here. If it ever fails to
load, the loader writes the reason to
`/data/adb/modules/susfs_guard_lkm/load.log` and, on a timeout,
`/data/adb/susfsload_timeout_dmesg.log`. When upstream ships an `android17-6.18`
SUSFS patch, switching to native `CONFIG_KSU_SUSFS` (no LKM) is preferable.

## Kernel version pinning and auto-update

The kernel source commit is pinned in `kernel/KERNEL_REV` (a 40-char SHA from
`raspberry-vanilla/android_kernel_brcm_rpi`, branch `android-17.0`; comment lines
are ignored). This is the single source of truth: the Kernel workflow reads it
(unless a `kernel_ref` input overrides it) and `build-kernel.sh` pins the repo
manifest to it, failing the build if the pin does not take. Pinning a SHA keeps
builds reproducible and records exactly which upstream kernel each release used.

`.github/workflows/kernel-autoupdate.yml` (logic in `kernel/autoupdate.sh`,
tested by `kernel/test-autoupdate.sh`) keeps the kernels current. It is a
scheduled poll (every ~10 min) that compares, per variant, the three upstream
inputs a kernel is built from against what was last built:

| Input | Where | Rebuilds |
|---|---|---|
| kernel | `raspberry-vanilla/android_kernel_brcm_rpi` branch tip | both |
| source | newest commit on the root's build branch touching a compiled path: BakaSU `main` `kernel/` `uapi/`; FinaSU `master` `kernel/` `uapi/` `userspace/nomount/kernel/src/` | that variant |
| manager | the release whose APK the build bundles (same choice as `addon/fetch-manager-apk.sh`) | that variant |

`uapi/` is included because `kernel/include/uapi` is a symlink to it in both
root repos, and FinaSU's NoMount VFS driver is compiled in from its userspace
tree. Watching the root *source*, not only its releases, matters: the build
always compiles the root's branch, and BakaSU has gone months between releases
while its kernel code kept changing. Commits that only touch a manager app,
ksud, docs or CI produce the same kernel and are ignored.

Changes are **debounced**: an input counts only once its newest commit or
release is at least `DEBOUNCE_MINUTES` (10) old, i.e. upstream has been quiet
that long. Because the check uses the upstream *timestamp*, a fresh commit
during the window pushes the "quiet since" point forward and the wait
effectively restarts — so a burst of commits collapses into one rebuild, with no
timer state to store. A variant builds when one of its inputs is ready and none
is still inside its window.

GitHub runs schedules on a best-effort basis: despite asking for every 10
minutes (off the busy top of the hour), it has fired this workflow only every
several hours. Correctness doesn't depend on the cadence, since the debounce
uses upstream timestamps. Each run also finishes its own wait. When a change is
still inside its quiet window, the run stays alive (up to `MAX_WAIT_MINUTES`,
45) and re-checks when the window ends, rather than leaving it to a scheduled
run that may be hours away. Running the workflow by hand ("Run workflow")
checks immediately; its `force` input also skips the quiet window.

What each variant was last built from is recorded in
`kernel/roots/<variant>.state` (`kernel=`, `source=`, `manager=`, `built=`). A
missing file counts as changed, so a variant with no state is built once to
establish it; deleting a state file forces one rebuild. The Kernel workflow is
dispatched with `release = true`, `root` set to only the changed variant(s), and
`kernel_ref` / `bakasu_ref` / `finasu_ref` pinned to the exact commits that were
checked, so the recorded state is what was built. `kernel/KERNEL_REV` (the
default for manual builds) is bumped when an automatic build uses a newer
kernel. State advances at dispatch; if a build then fails, GitHub emails the
failure and the run can be re-run from the Actions tab with the same inputs.

In the Kernel workflow, concurrency is per variant: release builds queue behind
each other and are never cancelled (not by a dispatch for the other variant, and
not by a push), while plain push/CI builds are grouped separately.

State is committed with the default `GITHUB_TOKEN`, whose pushes deliberately
do **not** trigger other workflows (GitHub's loop guard), so a build starts
only from the explicit `workflow_dispatch` — never twice. The device KonstaKANG
ships (`android_device_brcm_rpi5-kernel`) is built from this same source branch,
so tracking the branch tip keeps our kernel matched to the LineageOS image the
add-on is flashed over. Scheduled workflows run from the repository's default
branch, so this file must live there to fire; it is also gated to this
repository so forks do not build on their own schedule.

## Things to check first when bringing it up

* **First LineageOS build.** LineageOS may require overlays or props the AOSP
  tree does not set, such as `config_deviceHardwareKeys` or LineageHW
  features. These are build-time or cosmetic issues and do not affect boot.
* **`[gpio21=0]` default.** BCM2712 GPIO21 has a pull-down at reset. If
  your firmware does not apply `gpio=21=ip,pu` before evaluating the filter,
  the Pi will always boot recovery. In that case remove the `[gpio21=0]` block
  from `config.txt` and use `reboot recovery` only.
* **Boot from USB/NVMe.** The fstabs use `mmcblk0pN`, like Raspberry Vanilla.
  For USB or NVMe, change `mmcblk0p` to `sda` or `nvme0n1p` in
  `ramdisk/fstab.rpi5` and `recovery/recovery.fstab`.
* **SELinux** is permissive (`androidboot.selinux=permissive`), as upstream.
  BakaSU also works in enforcing mode, but the Pi HALs need policy work first.
