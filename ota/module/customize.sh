#!/system/bin/sh
#
# Install hook for the RPi5 Kernel OTA module. Run by the KernelSU (or Magisk)
# module installer with $MODPATH set and ui_print / set_perm* available.
#
# The updater script itself ships at system/bin/rpi5-kernel-ota, so it lands in
# PATH (systemless) and can be run as `rpi5-kernel-ota ...`.

ui_print "- Installing RPi5 Kernel OTA"

set_perm_recursive "$MODPATH" 0 0 0755 0644
[ -f "$MODPATH/system/bin/rpi5-kernel-ota" ] && set_perm "$MODPATH/system/bin/rpi5-kernel-ota" 0 0 0755
[ -f "$MODPATH/service.sh" ] && set_perm "$MODPATH/service.sh" 0 0 0755

OTA_STATE=/data/adb/rpi5_kernel_ota
mkdir -p "$OTA_STATE"

# Seed a default config once (user-editable afterwards).
if [ ! -f "$OTA_STATE/config" ]; then
  cat > "$OTA_STATE/config" <<EOF
# rpi5-kernel-ota configuration (sourced as shell).
# Where to look for new kernels:
REPO="thecaticorn01/rpi5-lineage-kernelsu"
# VARIANT: leave blank to use the marker the kernel installer records on each
# flash, or force it to bakasu / finasu.
VARIANT=""
# How often the background service checks (hours):
CHECK_INTERVAL_HOURS="6"
EOF
  ui_print "- Wrote default config to $OTA_STATE/config"
fi

# Resolve the installed variant for the user's information.
V=""
[ -f "$OTA_STATE/variant" ] && V="$(cat "$OTA_STATE/variant" 2>/dev/null)"
if [ -z "$V" ] && [ -r /proc/config.gz ] && gzip -dc /proc/config.gz 2>/dev/null | grep -q '^CONFIG_NOMOUNT=y'; then
  echo finasu > "$OTA_STATE/variant"; V=finasu
fi

if [ -n "$V" ]; then
  ui_print "- Installed kernel variant: $V"
else
  ui_print "- Could not auto-detect the variant."
  ui_print "  Set VARIANT=bakasu or finasu in $OTA_STATE/config,"
  ui_print "  or just flash a kernel once (the installer records it)."
fi

ui_print " "
ui_print "- Done. You'll get a notification when a new kernel is published"
ui_print "  and downloaded. Flash it from this module's WebUI (one tap),"
ui_print "  or run:  su -c 'rpi5-kernel-ota flash --yes'"
ui_print "- A stock-kernel backup is always kept; revert with"
ui_print "  'rpi5-kernel-ota restore --yes'. The SD/boot partition is also"
ui_print "  recoverable from a PC if anything ever goes wrong."
