#!/usr/bin/env bash
#
# Off-device test of the add-on installer: runs update-binary from the zip
# against a mock Raspberry Pi 5 boot partition (a bind-mounted directory)
# and checks install, backup, restore and the device check.
#
# Usage: addon/test-addon.sh <BakaSU-kernel-rpi5-*.zip>   (needs root or sudo)
#
set -euo pipefail
ZIP="$(realpath "$1")"
RZIP="${ZIP%.zip}-restore.zip"
SUDO=""; [ "$(id -u)" = 0 ] || SUDO=sudo
T="$(mktemp -d)"
trap '$SUDO umount "$T/mnt" 2>/dev/null || true; $SUDO umount /tmp/bakasu-boot 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/boot/overlays" "$T/backup"

echo OLD-KERNEL > "$T/boot/Image"
for d in bcm2712-rpi-5-b bcm2712d0-rpi-5-b bcm2712-rpi-500; do echo old > "$T/boot/$d.dtb"; done
echo old > "$T/boot/overlays/vc4-kms-v3d.dtbo"
printf 'kernel=Image\ninitramfs ramdisk.img followkernel\n' > "$T/boot/config.txt"

# "mount -t vfat -o rw <dir> <mnt>" -> bind mount; everything else (e.g. /data) fails
cat > "$T/bin/mount" <<SHIM
#!/bin/sh
[ "\$1" = -t ] && [ "\$2" = vfat ] && [ -d "\$5" ] && exec $SUDO /bin/mount --bind "\$5" "\$6"
exit 1
SHIM
printf '#!/bin/sh\nexec %s /bin/umount "$@"\n' "$SUDO" > "$T/bin/umount"
chmod +x "$T/bin/mount" "$T/bin/umount"

unzip -p "$ZIP" META-INF/com/google/android/update-binary > "$T/update-binary"
# Variant recorded for the on-device updater; kept in a temp dir here so the
# test never touches the real /data/adb.
WANT_VARIANT="$(unzip -p "$ZIP" addon.prop | sed -n 's/^name=//p' | tr 'A-Z' 'a-z' | tr -d ' \r\n')"
run() { # <zip>
  PATH="$T/bin:$PATH" BAKASU_MODEL_FILE="$T/model" BAKASU_BOOT_DEVICES="$T/boot" \
    BAKASU_BACKUP_ROOT="$T/backup" BAKASU_OTA_STATE="$T/ota" \
    sh "$T/update-binary" 3 1 "$1" | sed -n 's/^ui_print //p' | sed '/^$/d'
  return "${PIPESTATUS[0]}"
}
fail() { echo "FAIL: $*" >&2; exit 1; }

printf 'Raspberry Pi 5 Model B Rev 1.0\0' > "$T/model"
run "$ZIP" || fail "install exited non-zero"
unzip -p "$ZIP" kernel/Image | cmp -s - "$T/boot/Image" || fail "kernel not installed"
[ "$(cat "$T"/backup/*/Image)" = OLD-KERNEL ] || fail "backup missing"
[ "$(cat "$T/ota/variant" 2>/dev/null)" = "$WANT_VARIANT" ] || fail "variant marker not recorded ($WANT_VARIANT)"
echo "PASS: install + backup + variant marker ($WANT_VARIANT)"

# Flashing an add-on over a root kernel (update / fixed build / switching
# BakaSU <-> FinaSU) must keep the original stock backup as the restore target.
sleep 1
run "$ZIP" || fail "second install exited non-zero"
[ "$(find "$T/backup" -mindepth 1 -maxdepth 1 -type d | wc -l)" = 1 ] || fail "root kernel was backed up again"
echo "PASS: re-flash keeps the original kernel backup"

sleep 1
run "$RZIP" || fail "restore exited non-zero"
[ "$(cat "$T/boot/Image")" = OLD-KERNEL ] || fail "restore did not put the old kernel back"
echo "PASS: restore"

printf 'Raspberry Pi 4 Model B Rev 1.5\0' > "$T/model"
if run "$ZIP" >/dev/null; then fail "installed on a Pi 4"; fi
[ "$(cat "$T/boot/Image")" = OLD-KERNEL ] || fail "Pi 4 boot partition was modified"
echo "PASS: refuses non-Pi 5 devices"
