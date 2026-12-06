#!/usr/bin/env bash
#
# Build SUSFS as a loadable kernel module (LKM) for the Raspberry Pi 5 kernel
# and package it as a flashable KernelSU module zip.
#
# SUSFS (simonpunk/susfs4ksu) hides root traces. Its classic form is a large
# kernel patch; the susfs4ksu-lkm project (inforcqb) ports it to a loadable
# module instead, which needs no kernel patch. Both BakaSU and FinaSU can load
# it as a KernelSU module, and the same .ko works on the stock KonstaKANG,
# BakaSU and FinaSU kernels of this release (same ACK source -> same vermagic
# suffix and symbol CRCs).
#
# This script:
#   1. checks out the pinned susfs4ksu-lkm commit (SUSFS_LKM_REF),
#   2. stages its kernel/ sources as a Kleaf external-module package, with our
#      overlay (forwarding Makefile, BUILD.bazel, extra GKI VFS namespace),
#   3. builds susfs_guard_lkm.ko against //common:rpi5 (--debug_modpost_warn,
#      because the module ships loader-resolved undefined symbols),
#   4. builds the arm64 susfs_insmod loader (addon/build-insmod.sh style),
#   5. packs the flashable module zip with the project's own pack_module.py.
#
# Usage: susfs-lkm/build-susfs-lkm.sh -k <kernel-workspace> -o <outdir> [-r <ref-or-dir>]
#   -k  kernel workspace that already has //common:rpi5 synced/built
#       (the same -w dir passed to kernel/build-kernel.sh)
#   -o  output directory for the zip
#   -r  susfs4ksu-lkm git ref or local checkout (default: pinned SUSFS_LKM_REF)
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KWS=""
OUT=""
REF="$(cat "$HERE/SUSFS_LKM_REF")"
LKM_URL="${SUSFS_LKM_URL:-https://github.com/inforcqb/susfs4ksu-for-lkm}"

while getopts "k:o:r:h" opt; do
  case "$opt" in
    k) KWS="$(realpath "$OPTARG")" ;;
    o) OUT="$(realpath -m "$OPTARG")" ;;
    r) REF="$OPTARG" ;;
    *) sed -n '2,30p' "$0"; exit 0 ;;
  esac
done
[ -n "$KWS" ] && [ -d "$KWS/common" ] || { echo "need -k <kernel workspace with common/>" >&2; exit 1; }
[ -n "$OUT" ] || { echo "need -o <outdir>" >&2; exit 1; }

# 1. Obtain the LKM source at the pinned commit.
if [ -d "$REF" ]; then
  SRC="$(realpath "$REF")"
else
  SRC="$(mktemp -d)/susfs4ksu-lkm"
  git clone --quiet "$LKM_URL" "$SRC"
  git -C "$SRC" checkout --quiet "$REF"
fi
echo "[+] susfs4ksu-lkm $(git -C "$SRC" rev-parse --short HEAD)"

# 2. Stage as a Kleaf package with our overlay.
PKG="$KWS/susfs_lkm"
rm -rf "$PKG"
mkdir -p "$PKG"
cp -aL "$SRC/kernel/." "$PKG/"          # dereference include/uapi-style symlinks
cp "$PKG/Makefile" "$PKG/Kbuild"        # upstream Makefile = kbuild fragment
cp "$HERE/overlay/Makefile" "$PKG/Makefile"
cp "$HERE/overlay/BUILD.bazel" "$PKG/BUILD.bazel"
cp "$HERE/overlay/rpi5_ns_import.c" "$PKG/rpi5_ns_import.c"
printf '\n# LineageOS-RaspberryPi5-BakaSU overlay: extra GKI VFS namespace import\nsusfs_guard_lkm-objs += rpi5_ns_import.o\n' >> "$PKG/Kbuild"

# 3. Build the .ko against our kernel.
echo "[+] Building susfs_guard_lkm.ko against //common:rpi5"
( cd "$KWS" && tools/bazel build --config=fast --debug_modpost_warn //susfs_lkm:susfs_guard_lkm )
KO="$KWS/bazel-bin/susfs_lkm/susfs_guard_lkm/susfs_guard_lkm.ko"
[ -f "$KO" ] || { echo "susfs_guard_lkm.ko not produced" >&2; exit 1; }

# 3b. Symbol-resolvability guard. --debug_modpost_warn lets the .ko ship with
# undefined symbols that susfs_insmod resolves by NAME from /proc/kallsyms at load
# time (KALLSYMS_ALL=y lists even static symbols). So every undefined symbol in the
# .ko must actually exist in the kernel we just built, or init_module fails with
# errno 2 (ENOENT, "Unknown symbol in module") and the module card shows
# "susfs_insmod rc=2". The kernel's System.map is the authoritative name set. This
# catches a kernel config that drops a symbol the module needs (e.g.
# saved_boot_config when CONFIG_BOOT_CONFIG=n) at build time instead of on-device.
SYSMAP="$KWS/bazel-bin/common/rpi5/System.map"
NM="$(ls "$KWS"/prebuilts/clang/host/linux-x86/clang-*/bin/llvm-nm 2>/dev/null | tail -1)"
[ -x "$NM" ] || NM="$(command -v llvm-nm || command -v nm || true)"
if [ -f "$SYSMAP" ] && [ -n "$NM" ]; then
  GUARD="$(mktemp -d)"
  "$NM" -u "$KO" | awk 'NF{print $NF}' | sort -u > "$GUARD/und.txt"
  awk '{print $3}' "$SYSMAP" | sort -u > "$GUARD/ksyms.txt"
  MISSING="$(comm -23 "$GUARD/und.txt" "$GUARD/ksyms.txt")"
  rm -rf "$GUARD"
  if [ -n "$MISSING" ]; then
    echo "[!] susfs_guard_lkm.ko needs kernel symbols this kernel does not provide:" >&2
    echo "$MISSING" | sed 's/^/        /' >&2
    echo "[!] it would fail to load (susfs_insmod -> init_module ENOENT). Enable the" >&2
    echo "    kernel config that defines them (see kernel/integrate-ksu.sh)." >&2
    exit 1
  fi
  echo "[+] symbol guard: all undefined .ko symbols resolve against the kernel System.map"
else
  echo "[!] symbol-resolvability guard skipped (System.map or nm not found)" >&2
fi

# 4. Build the arm64 loader.
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/ko"
cp "$KO" "$STAGE/ko/susfs_guard_lkm-android17-6.18.ko"
"$HERE/build-insmod.sh" "$SRC" "$KWS" "$STAGE/susfs_insmod"

# 5. Pack the flashable module zip.
mkdir -p "$OUT"
TAG="rpi5-$(date -u +%Y%m%d)-$(git -C "$SRC" rev-parse --short HEAD)"
python3 -I "$SRC/tools/pack_module.py" \
  --ko-dir "$STAGE/ko" --insmod "$STAGE/susfs_insmod" \
  --tag "$TAG" --kmi-override android17-6.18 \
  --sha "$(git -C "$SRC" rev-parse HEAD)" \
  --out "$OUT/SUSFS-LKM-rpi5-$(date -u +%Y%m%d).zip"
echo "[+] SUSFS LKM module ready in $OUT"
