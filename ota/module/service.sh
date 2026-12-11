#!/system/bin/sh
#
# Background update checker for the RPi5 Kernel OTA module. Started at boot
# (late_start service) by the root manager. It periodically runs
# `rpi5-kernel-ota notify-check`, which checks GitHub, and if a newer kernel
# exists downloads + verifies it and posts a notification. It never flashes or
# reboots on its own - the user does that from the WebUI or with
# `rpi5-kernel-ota flash --yes`.

MODDIR=${0%/*}
OTA_STATE=/data/adb/rpi5_kernel_ota
mkdir -p "$OTA_STATE" 2>/dev/null

BIN=/system/bin/rpi5-kernel-ota
[ -x "$BIN" ] || BIN="$MODDIR/system/bin/rpi5-kernel-ota"

INT=6
# shellcheck disable=SC1090
[ -f "$OTA_STATE/config" ] && . "$OTA_STATE/config" 2>/dev/null
[ -n "${CHECK_INTERVAL_HOURS:-}" ] && INT="$CHECK_INTERVAL_HOURS"
case "$INT" in ''|*[!0-9]*) INT=6 ;; esac
[ "$INT" -ge 1 ] 2>/dev/null || INT=6

PIDF="$OTA_STATE/checker.pid"
# Already running? (survives a service.sh re-run.)
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then
  exit 0
fi

# Detach a simple check loop. Root process, so it is not subject to app standby;
# during deep sleep the sleep just stretches, which only means less frequent
# checks - fine for this purpose.
(
  echo $$ > "$PIDF"
  sleep 120                      # let boot + connectivity settle
  while true; do
    "$BIN" notify-check >/dev/null 2>&1
    sleep $(( INT * 3600 ))
  done
) &
