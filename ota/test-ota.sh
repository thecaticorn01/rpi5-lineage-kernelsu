#!/usr/bin/env bash
#
# Off-device test of the on-device updater (ota/rpi5-kernel-ota). It builds a
# real add-on zip, serves it through the updater's OTA_FAKE_* offline hooks
# (no network), and drives check -> stage -> flash -> restore against a mock
# Raspberry Pi 5 boot partition (a bind-mounted directory), exactly like
# addon/test-addon.sh. Needs root or sudo (for the bind mount).
#
# Usage: ota/test-ota.sh
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OTA="$HERE/rpi5-kernel-ota"
SUDO=""; [ "$(id -u)" = 0 ] || SUDO=sudo

T="$(mktemp -d)"
trap '$SUDO umount "$T/mnt" 2>/dev/null || true; $SUDO umount /tmp/bakasu-boot 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/boot/overlays" "$T/backup" "$T/kdir/overlays" "$T/assets" "$T/state"
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- a mock built kernel (Image must carry a parseable "Linux version" and the
#     KernelSU marker so the installer treats it as a root kernel) ------------
KVER="6.18.66-gtest01-android17-v8-16k"
OLD_UNAME="6.18.66-gOLD000-android17-v8-16k"
printf 'Linux version %s (builder@ci) KernelSU mock image padding........\n' "$KVER" > "$T/kdir/Image"
for d in bcm2712-rpi-5-b bcm2712d0-rpi-5-b bcm2712-rpi-500; do echo "dtb-$d" > "$T/kdir/$d.dtb"; done
echo overlay > "$T/kdir/overlays/vc4-kms-v3d.dtbo"

# --- package it as the real add-on zips (install + restore) ------------------
ZNAME="BakaSU-kernel-rpi5-20261211"
"$ROOT/addon/build-addon-zip.sh" "$T/kdir" "$T/assets" "$ZNAME" "BakaSU" >/dev/null
[ -f "$T/assets/$ZNAME.zip" ] || fail "install zip not built"
[ -f "$T/assets/$ZNAME-restore.zip" ] || fail "restore zip not built"

# --- SHA256SUMS asset (as the release publishes) -----------------------------
( cd "$T/assets" && sha256sum -- *.zip > SHA256SUMS )
GOOD_SHA="$(awk -v f="$ZNAME.zip" '$2 ~ f {print $1}' "$T/assets/SHA256SUMS" | head -1)"

# --- fake releases API JSON referencing those assets -------------------------
OWNER_REPO="thecaticorn01/rpi5-lineage-kernelsu"
base="https://github.com/$OWNER_REPO/releases/download/kernel-bakasu-20261211-7"
cat > "$T/releases.json" <<JSON
[
  { "tag_name":"kernel-bakasu-20261211-7",
    "name":"BakaSU kernel for Raspberry Pi 5 ($KVER)",
    "assets":[
      {"name":"$ZNAME-restore.zip","browser_download_url":"$base/$ZNAME-restore.zip"},
      {"name":"$ZNAME.zip","browser_download_url":"$base/$ZNAME.zip"},
      {"name":"SHA256SUMS","browser_download_url":"$base/SHA256SUMS"}
    ] },
  { "tag_name":"kernel-finasu-20261211-7",
    "name":"FinaSU kernel for Raspberry Pi 5 (6.18.66-gfina-android17-v8-16k)",
    "assets":[
      {"name":"FinaSU-kernel-rpi5-20261211.zip","browser_download_url":"$base/FinaSU-kernel-rpi5-20261211.zip"}
    ] }
]
JSON

# --- mock boot partition + mount shim (same approach as test-addon.sh) -------
echo OLD-KERNEL > "$T/boot/Image"
for d in bcm2712-rpi-5-b bcm2712d0-rpi-5-b bcm2712-rpi-500; do echo old > "$T/boot/$d.dtb"; done
echo old > "$T/boot/overlays/vc4-kms-v3d.dtbo"
printf 'kernel=Image\ninitramfs ramdisk.img followkernel\n' > "$T/boot/config.txt"
cat > "$T/bin/mount" <<SHIM
#!/bin/sh
[ "\$1" = -t ] && [ "\$2" = vfat ] && [ -d "\$5" ] || exit 1
echo "\$6" >> "$T/mounts.log"
exec $SUDO /bin/mount --bind "\$5" "\$6"
SHIM
printf '#!/bin/sh\nexec %s /bin/umount "$@"\n' "$SUDO" > "$T/bin/umount"
chmod +x "$T/bin/mount" "$T/bin/umount"
printf 'Raspberry Pi 5 Model B Rev 1.0\0' > "$T/model"

# env shared by every updater invocation
ota() {
  PATH="$T/bin:$PATH" \
  OTA_STATE="$T/state" OTA_LOG="$T/state/ota.log" \
  OTA_FAKE_API_FILE="$T/releases.json" OTA_FAKE_ASSET_DIR="$T/assets" \
  OTA_FAKE_UNAME="$OLD_UNAME" OTA_REBOOT_CMD="echo REBOOTED >> '$T/state/reboots'" \
  BAKASU_MODEL_FILE="$T/model" BAKASU_BOOT_DEVICES="$T/boot" \
  BAKASU_BACKUP_ROOT="$T/backup" BAKASU_OTA_STATE="$T/state" \
  sh "$OTA" "$@"
}

# variant is normally recorded by a prior flash; seed it for the first checks
echo bakasu > "$T/state/variant"

echo "== status (update should be available) =="
ota status
case "$(ota status)" in *"available: yes"*) ;; *) fail "status did not report an available update";; esac

echo; echo "== check =="
case "$(ota check)" in *"Update available: $KVER"*) ;; *) fail "check did not detect the new build";; esac

echo; echo "== flash (dry run, no --yes: must NOT touch the boot partition) =="
ota flash
[ "$(cat "$T/boot/Image")" = OLD-KERNEL ] || fail "dry-run flash modified the boot partition"
[ ! -f "$T/state/reboots" ] || fail "dry-run flash rebooted"
echo "PASS: dry-run flash is inert"

# Booted Android has no /tmp (and a read-only /), unlike recovery: the
# installer must work - and mount the boot partition - under the updater's own
# work dir, never /tmp, and that dir must be gone afterwards.
check_work_dir() { # <label>
  [ -s "$T/mounts.log" ] || fail "$1: boot partition was never mounted"
  while IFS= read -r mp; do
    case "$mp" in "$T/state/work/"*) ;; *) fail "$1: boot partition mounted at '$mp', not under the updater work dir (no /tmp on Android)";; esac
  done < "$T/mounts.log"
  [ ! -e "$T/state/work" ] || fail "$1: work dir left behind"
  ! grep -qF " $T/state/work/" /proc/mounts || fail "$1: boot partition left mounted"
  rm -f "$T/mounts.log"
}

echo; echo "== flash --yes (stage + verify + run the zip's update-binary + reboot) =="
out="$(ota flash --yes)"; echo "$out"
case "$out" in *"Installing kernel (Image)"*) ;; *) fail "installer progress not shown to the caller";; esac
check_work_dir "flash"
unzip -p "$T/assets/$ZNAME.zip" kernel/Image | cmp -s - "$T/boot/Image" || fail "new kernel not installed to boot partition"
[ "$(cat "$T"/backup/*/Image)" = OLD-KERNEL ] || fail "stock kernel was not backed up"
[ "$(cat "$T/state/reboots" 2>/dev/null)" = REBOOTED ] || fail "did not reboot after flashing"
[ "$(cat "$T/state/flashed_kver")" = "$KVER" ] || fail "flashed_kver not recorded"
[ "$(cat "$T/state/variant")" = bakasu ] || fail "variant marker not written by update-binary"
echo "PASS: flash installed + backed up + recorded + rebooted"

echo; echo "== check again: now up to date (flashed == latest) =="
case "$(ota check)" in *"Up to date"*) ;; *) fail "still reports an update after flashing the latest";; esac
echo "PASS: no re-notify after flashing"

echo; echo "== SHA-256 mismatch is refused =="
cp "$T/assets/SHA256SUMS" "$T/assets/SHA256SUMS.bak"
# corrupt the hash for the install zip
sed -i "s/$GOOD_SHA/0000000000000000000000000000000000000000000000000000000000000000/" "$T/assets/SHA256SUMS"
rm -rf "$T/state/staged"
if ota stage >/dev/null 2>&1; then fail "stage accepted a bad SHA-256"; fi
echo "PASS: bad checksum rejected"
mv -f "$T/assets/SHA256SUMS.bak" "$T/assets/SHA256SUMS"

echo; echo "== restore --yes puts the stock kernel back =="
rm -rf "$T/state/staged"
ota restore --yes
[ "$(cat "$T/boot/Image")" = OLD-KERNEL ] || fail "restore did not put the stock kernel back"
[ ! -f "$T/state/flashed_kver" ] || fail "restore did not clear flashed_kver"
echo "PASS: restore"

echo; echo "== already-published zips (installer hard-codes /tmp) still flash from Android =="
# Recreate the old installer: TMP/BOOTMNT fixed under /tmp, no BAKASU_TMPDIR.
OLDZ="$T/oldzip"; mkdir -p "$OLDZ"
( cd "$OLDZ" && unzip -q "$T/assets/$ZNAME.zip" )
awk '/^TMPBASE=""/{print "TMP=/tmp/bakasu-addon"; print "BOOTMNT=/tmp/bakasu-boot"; skip=1; next}
     skip && /^\[ -n "\$TMPBASE" \]/ {skip=0; next} !skip' \
  "$OLDZ/META-INF/com/google/android/update-binary" > "$T/ub.old"
grep -q '^TMP=/tmp/bakasu-addon$' "$T/ub.old" && ! grep -q TMPBASE "$T/ub.old" || fail "could not build the old-format installer"
cp "$T/ub.old" "$OLDZ/META-INF/com/google/android/update-binary"
rm -f "$T/assets/$ZNAME.zip"; ( cd "$OLDZ" && zip -qr "$T/assets/$ZNAME.zip" . )
( cd "$T/assets" && sha256sum -- *.zip > SHA256SUMS )
rm -rf "$T/state/staged" "$T/state/reboots"
out="$(ota flash --yes)"; echo "$out"
unzip -p "$T/assets/$ZNAME.zip" kernel/Image | cmp -s - "$T/boot/Image" || fail "old-format zip: kernel not installed"
check_work_dir "old-format flash"
[ "$(cat "$T/state/reboots" 2>/dev/null)" = REBOOTED ] || fail "old-format zip: did not reboot"
echo "PASS: old-format zip flashed via the work dir"

echo; echo "== a failing installer: real error shown, no reboot, nothing left mounted =="
printf 'Raspberry Pi 4 Model B\0' > "$T/model"
rm -rf "$T/state/staged" "$T/state/reboots" "$T/state/flashed_kver"
if out="$(ota flash --yes 2>&1)"; then fail "flash succeeded on a non-Pi-5 model"; fi
echo "$out"
case "$out" in *"ERROR: this add-on is only for the Raspberry Pi 5 family"*) ;; *) fail "installer error not shown";; esac
[ ! -f "$T/state/reboots" ] || fail "rebooted after a failed flash"
[ ! -e "$T/state/work" ] || fail "work dir left behind after a failed flash"
printf 'Raspberry Pi 5 Model B Rev 1.0\0' > "$T/model"
case "$(ota log)" in *"flash end rc=1"*) ;; *) fail "'log' does not show the failed flash";; esac
echo "PASS: failure is visible and safe"

echo; echo "== variant auto-detect from marker when config has none =="
rm -f "$T/state/variant"; echo finasu > "$T/state/variant"
case "$(ota config)" in *"VARIANT=finasu"*) ;; *) fail "variant not read from marker";; esac
echo "PASS: variant marker honored"

echo; echo "ALL OTA TESTS PASSED"
