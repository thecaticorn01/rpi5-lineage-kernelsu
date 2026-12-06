#!/usr/bin/env bash
#
# Integrate a KernelSU-based root solution into the Raspberry Vanilla Android
# kernel (raspberry-vanilla/android_kernel_brcm_rpi):
#
#   bakasu  BakaSU  https://github.com/Baka-SU/BakaSU   (default ref: main)
#   finasu  FinaSU  https://github.com/LyraVoid/FinaSU  (default ref: master)
#
# Both projects' setup.sh symlink drivers/kernelsu -> ../KernelSU/kernel and
# compute the version with `git` at build time. Neither works inside Kleaf's
# hermetic Bazel sandbox (symlinks out of the package and .git are not
# staged), so this script:
#   1. vendors <repo>/kernel into drivers/kernelsu as real files (symlinks
#      such as include/uapi -> ../../uapi are dereferenced),
#   2. freezes the git-derived version info into the copied Kbuild,
#   3. wires it into drivers/Makefile + drivers/Kconfig,
#   4. appends kernel/<variant>.config to android_rpi5_defconfig,
#   5. applies the extra kernel patches in kernel/patches/,
#   6. makes the kernel trust the manager app you will install
#      (KSU_MANAGER_APK, see below).
#
# Usage: integrate-ksu.sh <kernel-common-dir> <bakasu|finasu> [<checkout-dir>|<git-ref>]
#
# KSU_MANAGER_APK=<manager.apk>
#   The kernel only talks to a manager app signed with a certificate it was
#   built to trust; otherwise the app shows "Not installed". The certificate of
#   this APK (APK Signature Scheme v2, as checked by kernel/manager/apk_sign.c)
#   is compiled in:
#     finasu: as the release key (KSU_EXPECTED_SIZE2/HASH2 +
#             KSU_SECOND_SIGNATURE_RELEASE=1), like FinaSU's own releases.
#             REQUIRED: without it FinaSU only trusts upstream KernelSU's key.
#     bakasu: as the custom key (KSU_EXPECTED_SIZE/HASH), unless BakaSU already
#             has that key built in. Optional.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KDIR="$(realpath "${1:?usage: $0 <kernel-common-dir> <bakasu|finasu> [dir|ref]}")"
VARIANT="${2:?usage: $0 <kernel-common-dir> <bakasu|finasu> [dir|ref]}"

case "$VARIANT" in
  bakasu) NAME=BakaSU; URL="${BAKASU_URL:-https://github.com/Baka-SU/BakaSU}"; DEFREF=main ;;
  finasu) NAME=FinaSU; URL="${FINASU_URL:-https://github.com/LyraVoid/FinaSU}"; DEFREF=master ;;
  *) echo "unknown variant: $VARIANT (bakasu|finasu)" >&2; exit 1 ;;
esac
ARG3="${3:-$DEFREF}"

[ -f "$KDIR/Makefile" ] && [ -d "$KDIR/drivers" ] || { echo "not a kernel tree: $KDIR" >&2; exit 1; }

if [ -d "$ARG3" ]; then
  KSU="$(realpath "$ARG3")"
else
  KSU="$(mktemp -d)/$NAME"
  git clone --quiet "$URL" "$KSU"
  git -C "$KSU" checkout --quiet "$ARG3"
fi
# Version codes are derived from the commit count, so full history is required.
if [ -f "$KSU/.git/shallow" ]; then
  git -C "$KSU" fetch --quiet --unshallow --tags
fi

COUNT="$(git -C "$KSU" rev-list --count HEAD)"
TAG="$(git -C "$KSU" describe --abbrev=0 --tags 2>/dev/null || true)"
SHA="$(git -C "$KSU" rev-parse --short=8 HEAD)"
BRANCH="$(git -C "$KSU" branch --show-current 2>/dev/null || true)"
BRANCH="${BRANCH:-$DEFREF}"

DST="$KDIR/drivers/kernelsu"
rm -rf "$DST"
mkdir -p "$DST"
cp -aL "$KSU/kernel/." "$DST/"

python3 - "$VARIANT" "$DST/Kbuild" "$COUNT" "$TAG" "$SHA" "$BRANCH" <<'EOF'
import re, sys
variant, path, count, tag, sha, branch = sys.argv[1:]
src = open(path).read()

def sub(pat, rep, flags=re.M):
    global src
    src, n = re.subn(pat, lambda m: rep, src, count=1, flags=flags)
    if n != 1:
        sys.exit(f'integrate-ksu ({variant}): pattern not found in Kbuild: {pat}')

if variant == 'bakasu':
    tag = tag or 'v4.1.0'
    sub(r'^LOCAL_GIT_EXISTS := .*$', 'LOCAL_GIT_EXISTS := 1')
    sub(r'^\$\(shell cd \$\(KSU_SRC\); \[ -f \.\./\.git/shallow \].*$',
        '# (git unshallow removed: version frozen by integrate-ksu.sh)')
    sub(r'^KSU_LOCAL_VERSION := .*$', f'KSU_LOCAL_VERSION := {count}')
    sub(r'^KSU_TAG_NAME\s*:= .*$', f'KSU_TAG_NAME    := {tag}')
    sub(r'^KSU_COMMIT_SHA\s*:= \$\(shell .*$', f'KSU_COMMIT_SHA  := {sha}')
    sub(r'^ifneq \(\$\(shell cd \$\(KSU_SRC\); \$\(GIT_BIN\) diff-index.*\n.*\nendif\n', '')
    sub(r'^KSU_BRANCH_NAME := .*$', f'KSU_BRANCH_NAME := {branch}')
else:  # finasu
    tag = (tag or 'unknown').lstrip('v')
    sub(r'^# Calculate version if git version is available$',
        '# Version frozen by integrate-ksu.sh (no .git inside the Kleaf sandbox)\n'
        f'KSU_GIT_VERSION := {count}\nKSU_GIT_VERSION_VALID := 1\n\n'
        '# Calculate version if git version is available')
    sub(r'^KSU_VERSION_TAG := \$\(shell .*$', f'KSU_VERSION_TAG := {tag}')
    sub(r'^KSU_VERSION_SHA := \$\(shell .*$', f'KSU_VERSION_SHA := {sha}')
    sub(r'^KSU_VERSION_BRANCH := \$\(shell .*$', f'KSU_VERSION_BRANCH := {branch}')
    # Fail instead of silently dropping the preinit runner.
    src = 'KSU_REQUIRE_PREINIT := 1\n' + src
open(path, 'w').write(src)
EOF
echo "[+] $NAME ${TAG:-untagged} ($SHA, $COUNT commits) vendored into drivers/kernelsu"

# Manager signing certificate the kernel must trust
CERT_SIZE=""; CERT_HASH=""
if [ -n "${KSU_MANAGER_APK:-}" ]; then
  read -r CERT_SIZE CERT_HASH < <(python3 -I "$HERE/../addon/apk-cert.py" "$KSU_MANAGER_APK")
  echo "[+] Manager APK certificate: size $CERT_SIZE, sha256 $CERT_HASH"
fi
prepend_kbuild() { # <lines...>: put make assignments at the top of the vendored Kbuild
  { printf '%s\n' "$@"; cat "$DST/Kbuild"; } > "$DST/Kbuild.new" && mv "$DST/Kbuild.new" "$DST/Kbuild"
}
case "$VARIANT" in
  finasu)
    [ -n "$CERT_HASH" ] || { echo "[!] FinaSU needs KSU_MANAGER_APK=<FinaSU manager apk> so the kernel trusts it" >&2; exit 1; }
    prepend_kbuild "# Manager release key, from $(basename "$KSU_MANAGER_APK") (integrate-ksu.sh)" \
      "KSU_EXPECTED_SIZE2 := $CERT_SIZE" "KSU_EXPECTED_HASH2 := $CERT_HASH" "KSU_SECOND_SIGNATURE_RELEASE := 1"
    echo "[+] FinaSU will trust this manager (release key slot)"
    ;;
  bakasu)
    if [ -n "$CERT_HASH" ]; then
      if grep -rqi "$CERT_HASH" "$DST"; then
        echo "[+] BakaSU already trusts this manager"
      else
        prepend_kbuild "# Custom manager key, from $(basename "$KSU_MANAGER_APK") (integrate-ksu.sh)" \
          "KSU_EXPECTED_SIZE := $CERT_SIZE" "KSU_EXPECTED_HASH := $CERT_HASH"
        echo "[+] BakaSU will trust this manager (custom key slot)"
      fi
    fi
    ;;
esac

grep -q 'kernelsu/' "$KDIR/drivers/Makefile" || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KDIR/drivers/Makefile"
grep -q 'drivers/kernelsu/Kconfig' "$KDIR/drivers/Kconfig" || \
  sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"\n' "$KDIR/drivers/Kconfig"
echo "[+] Wired into drivers/Makefile and drivers/Kconfig"

# FinaSU's NoMount VFS path-redirection driver, built INTO the kernel
# (CONFIG_NOMOUNT=y). FinaSU's manager drives it as the "Built-in (VFS)" Folk
# Mount provider. Built-in (not an LKM) it needs no per-KMI prebuilt .ko and no
# module load, so it sidesteps both the "kernel version could not be matched"
# failure and the module-namespace import that LKMs trip over on this ACK. The
# source ships in the same FinaSU repo (userspace/nomount), so it tracks the
# same ref as the KernelSU side.
if [ "$VARIANT" = finasu ]; then
  NM_SRC="$KSU/userspace/nomount/kernel/src"
  if [ -d "$NM_SRC" ]; then
    NM_DST="$KDIR/drivers/nomount"
    rm -rf "$NM_DST"; mkdir -p "$NM_DST"
    cp -aL "$NM_SRC/." "$NM_DST/"
    grep -q 'CONFIG_NOMOUNT' "$KDIR/drivers/Makefile" || \
      printf '\nobj-$(CONFIG_NOMOUNT) += nomount/\n' >> "$KDIR/drivers/Makefile"
    grep -q 'drivers/nomount/Kconfig' "$KDIR/drivers/Kconfig" || \
      sed -i '/^endmenu/i source "drivers/nomount/Kconfig"\n' "$KDIR/drivers/Kconfig"
    echo "[+] FinaSU NoMount VFS driver vendored into drivers/nomount (built-in)"
  else
    echo "[!] FinaSU NoMount source not found at $NM_SRC; skipping built-in NoMount" >&2
  fi
fi

DEFCONFIG="$KDIR/arch/arm64/configs/android_rpi5_defconfig"
sed -i '/^CONFIG_KSU[_=]/d; /^# CONFIG_KSU[_ ]/d' "$DEFCONFIG"
# Give the kernel a GKI-style release string so KernelSU-family tools can parse a
# KMI (androidNN-X.YY) from `uname -r`. The stock raspberry-vanilla string
# (6.18.62-...-v8-16k) carries no "androidNN" token, which is why FinaSU NoMount
# reports "kernel version could not be matched" and other per-KMI assets fail.
# setlocalversion always folds CONFIG_LOCALVERSION into the release string, so
# putting android17 there makes the KMI android17-6.18 parseable regardless of the
# build git hash the --config=stamp prefix adds (6.18.62-g<sha>-...-android17-v8-16k
# still parses). LOCALVERSION_AUTO / CONFIG_MODULE_SCMVERSION are left as the
# defconfig has them, or Kleaf's check_defconfig fails the build.
sed -i 's/^CONFIG_LOCALVERSION="-v8-16k"/CONFIG_LOCALVERSION="-android17-v8-16k"/' "$DEFCONFIG"
grep -q '^CONFIG_LOCALVERSION="-android17-v8-16k"$' "$DEFCONFIG" || {
  echo "[!] could not set android17 CONFIG_LOCALVERSION in $(basename "$DEFCONFIG")" >&2; exit 1; }
echo "[+] Kernel release string set to GKI-style -android17- (KMI android17-6.18)"

# Enable CONFIG_BOOT_CONFIG=y. The SUSFS LKM (and GKI-targeting hiding modules in
# general) read the kernel's static `saved_boot_config` pointer to spoof
# /proc/bootconfig; its loader resolves that symbol by name from /proc/kallsyms
# (KALLSYMS_ALL=y lists statics). But the symbol only exists when
# CONFIG_BOOT_CONFIG=y compiles fs/proc/bootconfig.c. GKI's own gki_defconfig has
# it on; raspberry-vanilla ships it off, so on our kernel the symbol is absent and
# `susfs_insmod` fails with init_module errno 2 (ENOENT, "Unknown symbol in
# module"). Its only dependency, BLK_DEV_INITRD, is already =y, so enabling it is
# safe and restores GKI parity. Replace the "is not set" line so check_defconfig
# sees a single, consistent assertion.
if grep -q '^# CONFIG_BOOT_CONFIG is not set$' "$DEFCONFIG"; then
  sed -i 's/^# CONFIG_BOOT_CONFIG is not set$/CONFIG_BOOT_CONFIG=y/' "$DEFCONFIG"
elif ! grep -q '^CONFIG_BOOT_CONFIG=y$' "$DEFCONFIG"; then
  echo 'CONFIG_BOOT_CONFIG=y' >> "$DEFCONFIG"
fi
grep -q '^CONFIG_BOOT_CONFIG=y$' "$DEFCONFIG" || {
  echo "[!] could not enable CONFIG_BOOT_CONFIG in $(basename "$DEFCONFIG")" >&2; exit 1; }
echo "[+] Enabled CONFIG_BOOT_CONFIG=y (SUSFS LKM needs kernel symbol saved_boot_config)"

cat "$HERE/$VARIANT.config" >> "$DEFCONFIG"
echo "[+] Enabled $NAME in $(basename "$DEFCONFIG")"

for p in "$HERE"/patches/*.patch; do
  [ -e "$p" ] || continue
  if patch -d "$KDIR" -p1 -R --dry-run -s -f < "$p" >/dev/null 2>&1; then
    echo "[=] already applied: $(basename "$p")"
  else
    patch -d "$KDIR" -p1 -s < "$p"
    echo "[+] applied: $(basename "$p")"
  fi
done

echo "[+] Done: $NAME integrated into $KDIR"
