# SUSFS (loadable kernel module)

[SUSFS](https://gitlab.com/simonpunk/susfs4ksu) hides common root traces
(mounts, paths, kstat, `uname`, bootconfig, ...). Its classic form is a large
kernel patch that enables `CONFIG_KSU_SUSFS`. Both BakaSU and FinaSU vendor the
KernelSU side of that interface, but it needs simonpunk's SUSFS kernel-tree patch
applied first — and upstream `susfs4ksu` currently has **no Android 17 / Linux
6.18 patch** (its newest branch is `gki-android16-6.12`). So native in-kernel
SUSFS cannot be enabled on this kernel yet.

Until it can, SUSFS ships as a **loadable module** via the 6.18-capable
[inforcqb/susfs4ksu-for-lkm](https://github.com/inforcqb/susfs4ksu-for-lkm)
(GPL-2.0) port. It provides SUSFS as `susfs_guard_lkm.ko`, loaded at boot by a
KernelSU module — no kernel patch, and the same module works with both BakaSU
and FinaSU.

> **Third-party port.** The LKM does deep, kernel-layout-sensitive runtime symbol
> resolution (static-call LSM table, BTF), so it is the least simple piece here.
> The known `susfs_insmod rc=2` load failure (the kernel lacked `saved_boot_config`)
> is fixed by enabling `CONFIG_BOOT_CONFIG=y`. If a future build still shows `❌`,
> the loader records the reason in `/data/adb/modules/susfs_guard_lkm/load.log`
> (and, on a timeout, `/data/adb/susfsload_timeout_dmesg.log`); attach those to an
> issue. Nothing else in the add-on depends on SUSFS loading. When upstream ships a
> 6.18 patch, native `CONFIG_KSU_SUSFS` (no LKM) is the better route.

## How it is built

`build-susfs-lkm.sh` builds the module against our own kernel through Kleaf, so
the result matches exactly:

* The `.ko` is built with the Kleaf `kernel_module` rule against `//common:rpi5`,
  so its vermagic suffix (`SMP preempt mod_unload modversions aarch64`) and
  symbol CRCs match the shipped kernel. `CONFIG_MODVERSIONS=y` makes the kernel
  ignore the vermagic version prefix at load, so one `.ko` loads on the stock
  KonstaKANG, BakaSU and FinaSU kernels of this release.
* It is built with `--debug_modpost_warn`. The module deliberately references a
  few symbols the kernel does not export (`mnt_id_xa`, `saved_boot_config`,
  `init_mm`, `__set_fixmap`, ...); these stay undefined in the `.ko` and are
  patched in from `/proc/kallsyms` by the `susfs_insmod` loader before
  `init_module`. KernelSU-family managers load it the same way. This only works
  if each such symbol actually exists in the running kernel. `saved_boot_config`
  is `static` in `fs/proc/bootconfig.c` and only exists when
  `CONFIG_BOOT_CONFIG=y`; raspberry-vanilla shipped it off, so the module used to
  fail with `init_module` errno 2 (`ENOENT`) and the card showed `susfs_insmod
  rc=2`. `kernel/integrate-ksu.sh` now turns `CONFIG_BOOT_CONFIG=y` on (GKI has it
  on anyway), and this script then runs a **symbol guard**: it compares every
  undefined `.ko` symbol against the kernel's `System.map` and fails the build if
  any is missing — so a kernel that would reject the module is caught here, not on
  a device.
* `overlay/rpi5_ns_import.c` adds `MODULE_IMPORT_NS(...)` for this ACK's VFS
  symbol namespace (`ANDROID_GKI_VFS_internal_..._NOT_a_driver`), which upstream
  imports under the unprefixed mainline name. Nothing in the upstream sources is
  changed; the overlay is a separate object.
* `build-insmod.sh` builds the arm64 `susfs_insmod` loader from the project's
  `tools/susfs_insmod.c` with the kernel tree's Android clang and a minimal
  `insmod_start.S` entry point (no NDK needed).

The project's own `tools/pack_module.py` then packs the `.ko`, the loader and
the module scripts into the flashable `SUSFS-LKM-rpi5-<date>.zip`, pinned to
`android17-6.18`.

Upstream commit is pinned in `SUSFS_LKM_REF`. Bump it to follow upstream; the
overlay files (forwarding `Makefile`, `BUILD.bazel`, namespace import) are
version-independent.

## Build it yourself

Needs a kernel workspace that has `//common:rpi5` synced (the `-w` dir from
`kernel/build-kernel.sh`):

```bash
kernel/build-kernel.sh -r finasu -w ~/rpi5-kernel-src -o out/rpi5-kernel
susfs-lkm/build-susfs-lkm.sh -k ~/rpi5-kernel-src -o out
```

## Install

Flash `SUSFS-LKM-rpi5-<date>.zip` in the BakaSU or FinaSU manager
(*Modules → Install from storage*) and reboot. It is loader-only: configure
SUSFS rules from the manager's SUSFS section. See
[../addon/RELEASE_NOTES.md](../addon/RELEASE_NOTES.md).

## Credits

* [simonpunk/susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) — SUSFS
* [inforcqb/susfs4ksu-for-lkm](https://github.com/inforcqb/susfs4ksu-for-lkm) —
  the loadable-module port, its loader and module scripts (GPL-2.0)
