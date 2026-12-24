#!/system/bin/sh
MODDIR="${0%/*}"
AUTO_CFG="/data/local/tmp/stream_grabber.auto.cfg"
AUTO_ON="/data/local/tmp/stream_grabber.auto.on"

# Wait for Android boot to finish before starting watcher
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 3
done
sleep 5

if [ -f "$AUTO_ON" ] && [ -f "$MODDIR/bin/capture.sh" ]; then
  CFG=$(cat "$AUTO_CFG" 2>/dev/null)
  PKG_A=${CFG%%|*}
  MODE_A=${CFG#*|}
  [ -z "$PKG_A" ] && PKG_A="com.facebook.orca"
  [ -z "$MODE_A" ] && MODE_A="webrtc_pkt"
  sh "$MODDIR/bin/capture.sh" auto on "$PKG_A" "$MODE_A" >/dev/null 2>&1
fi
