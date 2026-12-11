#!/usr/bin/env bash
#
# Package the on-device updater as a flashable KernelSU/Magisk module zip:
#   rpi5-kernel-ota.zip   install in the KernelSU (BakaSU/FinaSU) manager:
#                         Modules -> Install from storage, then reboot.
#
# The module ships the tested ota/rpi5-kernel-ota script at system/bin (so it is
# on PATH as `rpi5-kernel-ota`), a boot service that checks GitHub periodically
# and notifies on a new kernel, and a WebUI with a one-tap "Flash & reboot".
#
# Usage: ota/build-ota-module.sh <output-dir> [<version>]
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTDIR="$(realpath -m "${1:?usage: $0 <output-dir> [version]}")"
VERSION="${2:-}"
MOD="$HERE/module"
SCRIPT="$HERE/rpi5-kernel-ota"

command -v zip >/dev/null || { echo "zip is required" >&2; exit 1; }
[ -f "$SCRIPT" ] || { echo "missing $SCRIPT" >&2; exit 1; }
[ -f "$MOD/module.prop" ] || { echo "missing $MOD/module.prop" >&2; exit 1; }

mkdir -p "$OUTDIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

# Module payload
mkdir -p "$STAGE/system/bin" "$STAGE/webroot" "$STAGE/META-INF/com/google/android"
install -m 0755 "$SCRIPT" "$STAGE/system/bin/rpi5-kernel-ota"   # single source of truth
install -m 0644 "$MOD/module.prop" "$STAGE/module.prop"
install -m 0755 "$MOD/customize.sh" "$STAGE/customize.sh"
install -m 0755 "$MOD/service.sh"   "$STAGE/service.sh"
cp -a "$MOD/webroot/." "$STAGE/webroot/"

# Optionally stamp the version into module.prop
if [ -n "$VERSION" ]; then
  sed -i -e "s/^version=.*/version=$VERSION/" "$STAGE/module.prop"
  code="$(printf '%s' "$VERSION" | tr -cd '0-9')"; [ -n "$code" ] && sed -i -e "s/^versionCode=.*/versionCode=$code/" "$STAGE/module.prop"
fi

# Standard module installer (KernelSU's manager uses its own installer and
# customize.sh; this update-binary keeps the zip flashable on Magisk too).
cat > "$STAGE/META-INF/com/google/android/update-binary" <<'EOF'
#!/sbin/sh
umask 022
ui_print() { echo "$1"; }
OUTFD=$2
ZIPFILE=$3
mount /data 2>/dev/null
if [ -f /data/adb/magisk/util_functions.sh ]; then
  . /data/adb/magisk/util_functions.sh
  install_module
  exit 0
fi
if [ -f /data/adb/ksu/bin/util_functions.sh ]; then
  . /data/adb/ksu/bin/util_functions.sh
  install_module
  exit 0
fi
ui_print "! Install this module from the KernelSU / BakaSU / FinaSU manager"
ui_print "! (Modules -> Install from storage), or from Magisk."
exit 1
EOF
echo "#MAGISK" > "$STAGE/META-INF/com/google/android/updater-script"

OUT="$OUTDIR/rpi5-kernel-ota.zip"
rm -f "$OUT"
(cd "$STAGE" && zip -qr9 -X "$OUT" .)
echo "Built: $OUT"
unzip -l "$OUT"
