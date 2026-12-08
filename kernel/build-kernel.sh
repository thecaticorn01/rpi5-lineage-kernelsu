#!/usr/bin/env bash
#
# Build the Raspberry Pi 5 Android kernel (raspberry-vanilla, Linux 6.18) with
# a KernelSU-based root solution (BakaSU or FinaSU) built in, using Google's
# Kleaf/Bazel toolchain exactly like Raspberry Vanilla does, and export it in
# the device/brcm/rpi5-kernel layout.
#
# Usage: kernel/build-kernel.sh [-r bakasu|finasu] [-m <manager.apk>] [-w <workdir>] [-o <outdir>] [-b <ref-or-dir>]
#   -r  root solution     (default: bakasu)
#   -w  kernel workspace  (default: ./kernel-src)       ~31 GB after sync
#   -o  output directory  (default: ./out/rpi5-kernel)
#   -b  git ref or local checkout of the root solution (default: its main branch)
#   -m  manager APK the kernel must trust (required for finasu; see
#       kernel/integrate-ksu.sh). Get it with addon/fetch-manager-apk.sh.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$PWD/kernel-src"
OUT="$PWD/out/rpi5-kernel"
ROOT_SOLUTION="bakasu"
KSU_REF=""
KERNEL_MANIFEST_BRANCH="common-android17-6.18-lts"
RPI_KERNEL_MANIFEST="https://raw.githubusercontent.com/raspberry-vanilla/android_kernel_manifest/android-17.0/manifest_brcm_rpi.xml"

while getopts "r:w:o:b:m:h" opt; do
  case "$opt" in
    w) WORK="$(realpath -m "$OPTARG")" ;;
    o) OUT="$(realpath -m "$OPTARG")" ;;
    r) ROOT_SOLUTION="$OPTARG" ;;
    m) KSU_MANAGER_APK="$(realpath "$OPTARG")"; export KSU_MANAGER_APK ;;
    b) KSU_REF="$OPTARG"; [ -d "$KSU_REF" ] && KSU_REF="$(realpath "$KSU_REF")" ;;
    *) sed -n '2,16p' "$0"; exit 0 ;;
  esac
done

for tool in repo git python3 rsync patch; do
  command -v "$tool" >/dev/null || { echo "missing host tool: $tool" >&2; exit 1; }
done

mkdir -p "$WORK"
cd "$WORK"
if [ ! -d .repo ]; then
  echo "[+] Initialising kernel workspace in $WORK"
  repo init -u https://android.googlesource.com/kernel/manifest -b "$KERNEL_MANIFEST_BRANCH" --depth=1
  mkdir -p .repo/local_manifests
  # Pin the Raspberry Pi kernel to the revision this port was tested with.
  curl -fsSL "$RPI_KERNEL_MANIFEST" \
    | sed 's|name="raspberry-vanilla/android_kernel_brcm_rpi" remote="github" revision="android-17.0"|name="raspberry-vanilla/android_kernel_brcm_rpi" remote="github" revision="'"${RPI_KERNEL_REV:-android-17.0}"'"|' \
    > .repo/local_manifests/manifest_brcm_rpi.xml
  # Fail loudly if the pin did not take (e.g. upstream changed the manifest's
  # default revision string): otherwise we would silently build android-17.0's
  # tip instead of the revision we were asked for.
  if [ -n "${RPI_KERNEL_REV:-}" ] && [ "${RPI_KERNEL_REV}" != android-17.0 ]; then
    grep -q "name=\"raspberry-vanilla/android_kernel_brcm_rpi\"[^>]*revision=\"${RPI_KERNEL_REV}\"" \
      .repo/local_manifests/manifest_brcm_rpi.xml || {
      echo "[!] could not pin android_kernel_brcm_rpi to '${RPI_KERNEL_REV}' (manifest format changed?)" >&2
      exit 1; }
    echo "[+] Pinned android_kernel_brcm_rpi to ${RPI_KERNEL_REV}"
  fi
fi
echo "[+] Syncing kernel sources"
# Retry transient fetch errors (e.g. googlesource returning HTTP 503 on a single
# project): --retry-fetches re-tries individual fetches, and the outer loop covers
# a whole-sync abort, so an unattended auto-update build is not defeated by a
# flaky mirror.
synced=
for attempt in 1 2 3; do
  if repo sync -c -j"$(nproc)" --no-tags --fail-fast --retry-fetches=3; then
    synced=1; break
  fi
  echo "[!] repo sync attempt $attempt failed; retrying in $((attempt*30))s" >&2
  sleep $((attempt*30))
done
[ -n "$synced" ] || { echo "[!] repo sync failed after 3 attempts" >&2; exit 1; }

echo "[+] Integrating $ROOT_SOLUTION"
git -C common reset --quiet --hard
git -C common clean -fdq
"$HERE/integrate-ksu.sh" "$WORK/common" "$ROOT_SOLUTION" ${KSU_REF:+"$KSU_REF"}

# Commit the integrated tree so the kernel release string stays clean. With
# --config=stamp, setlocalversion reads the git state at build time: an
# uncommitted (dirty) tree yields 6.18.62-g<sha>-dirty-android17-v8-16k, a
# committed one yields 6.18.62-g<sha>-android17-v8-16k (the -g<sha> is normal for
# a GKI kernel). The commit is local to this build checkout and never pushed.
git -C common add -A
git -C common -c user.email=build@localhost -c user.name=build \
  commit -q -m "integrate $ROOT_SOLUTION (build)" || \
  echo "[!] nothing to commit or commit failed; release string may show -dirty" >&2

echo "[+] Building //common:rpi5 with Kleaf"
# --config=stamp is required: android_rpi5_defconfig expects CONFIG_MODULE_SCMVERSION=y
# and Kleaf's check_defconfig fails without the stamp. The GKI-style KMI token comes
# from CONFIG_LOCALVERSION ("-android17-v8-16k", set in integrate-ksu.sh), which is
# independent of the stamp; the stamp only adds the build git hash to the string.
tools/bazel build --config=fast --config=stamp //common:rpi5

BIN="$WORK/bazel-bin/common/rpi5"
echo "[+] Exporting to $OUT"
rm -rf "$OUT"
mkdir -p "$OUT/overlays" "$OUT/modules"
cp "$BIN/Image" "$OUT/"
cp "$BIN"/bcm2712*.dtb "$OUT/"
cp "$BIN"/arch/arm64/boot/dts/overlays/*.dtbo "$OUT/overlays/"
cp "$WORK/common/arch/arm/boot/dts/overlays/README" "$OUT/overlays/" 2>/dev/null || true
# Same module set as device/brcm/rpi5-kernel/modules (the Raspberry Pi
# specific modules Kleaf copies to the top of the output directory).
cp "$BIN"/*.ko "$OUT/modules/"
cp "$BIN/System.map" "$OUT/" 2>/dev/null || true
cp "$WORK/bazel-bin/common/rpi5_config/out_dir/.config" "$OUT/config" 2>/dev/null || true

grep -q 'CONFIG_KSU=y' "$OUT/config" 2>/dev/null && echo "[+] CONFIG_KSU=y confirmed in kernel config"
strings "$OUT/Image" | grep -m1 'Linux version' || true
echo "[+] Kernel ready in $OUT"
