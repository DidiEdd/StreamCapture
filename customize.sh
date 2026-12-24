#!/system/bin/sh
MOD_VER="$(awk -F= '/^version=/{print $2; exit}' "$MODPATH/module.prop" 2>/dev/null)"
[ -z "$MOD_VER" ] && MOD_VER="v1.9.47"
ui_print "****************************************"
ui_print "  StreamCapture ${MOD_VER}"
ui_print "****************************************"
ui_print "- Setting permissions for StreamCapture ${MOD_VER}..."
set_perm_recursive "$MODPATH" 0 0 0755 0644
[ -f "$MODPATH/bin/frida-inject" ] && set_perm "$MODPATH/bin/frida-inject" 0 0 0755
set_perm "$MODPATH/bin/capture.sh" 0 0 0755
mkdir -p /sdcard/StreamCapture

rm -rf /data/adb/modules/stream_grabber /data/adb/modules_update/stream_grabber 2>/dev/null

LIVE_DIR="/data/adb/modules/stream_capture"
if [ "$MODPATH" != "$LIVE_DIR" ]; then
  ui_print "- Applying live update (${MOD_VER}, no reboot needed)..."
  rm -rf "$LIVE_DIR"
  mkdir -p "$LIVE_DIR"
  cp -af "$MODPATH"/. "$LIVE_DIR"/
  chmod 755 "$LIVE_DIR/bin/"*
fi

ui_print "- Ready. Output folder: /sdcard/StreamCapture"
ui_print "- Successfully installed ${MOD_VER}. Just exit and reopen APatch; no restart required."
