#!/system/bin/sh
MODDIR="/data/adb/modules/stream_capture"
OUT_DIR="/sdcard/StreamCapture"
PID_FILE="/data/local/tmp/stream_grabber.pid"
WATCHER_PID_FILE="/data/local/tmp/stream_grabber.watcher.pid"
WAIT_PID_FILE="/data/local/tmp/stream_grabber.wait.pid"
STOP_LOCK_FILE="/data/local/tmp/stream_grabber.stopping"
FFMPEG_PIDS_FILE="/data/local/tmp/stream_grabber.ffmpeg.pids"
TARGET_PIDS_FILE="/data/local/tmp/stream_grabber.target_pids"
PKG_FILE="/data/local/tmp/stream_grabber.pkg"
SESSION_FILE="/data/local/tmp/stream_grabber.session"
START_FILE="/data/local/tmp/stream_grabber.start"
LOG_FILE="/data/local/tmp/stream_grabber.log"
SNAP_FMT_FILE="/data/local/tmp/stream_grabber.snap_fmt"
AUTO_PID_FILE="/data/local/tmp/stream_grabber.auto.pid"
AUTO_CFG_FILE="/data/local/tmp/stream_grabber.auto.cfg"
AUTO_LOG_FILE="/data/local/tmp/stream_grabber.auto.log"
DIAG_CFG_FILE="/data/local/tmp/stream_grabber.diag"
DIAG_PID_FILE="/data/local/tmp/stream_grabber.diag.pid"
VOL_PID_FILE="/data/local/tmp/stream_grabber.vol.pid"
GUARD_PID_FILE="/data/local/tmp/stream_grabber.guard.pid"
REMUX_LOCK_DIR="/data/local/tmp/sg_jobs/remux_all.lock"
FRIDA_BIN="$MODDIR/bin/frida-inject"
MIN_FREE_KB=200000
MIN_FREE_RAW_KB=1500000
DISK_GUARD_FILE="/data/local/tmp/stream_grabber.disk_guard"
NOTICE_FILE="/data/local/tmp/stream_grabber.notice"
WAIT_MAX_S=7200

JOBS_DIR="/data/local/tmp/sg_jobs"
mkdir -p "$OUT_DIR" "$JOBS_DIR"

# v1.9.37: only ever match OUR frida-inject (never other tools' injectors).
frida_running() { pgrep -f "$FRIDA_BIN" >/dev/null 2>&1; }

# v1.9.37: PIDs of processes belonging to a package (exact name or name:sub),
# instead of grepping the full ps -ef line (which also matches e.g. com.whatsapp.w4b).
pkg_pids() {
  _PK="$1"
  _OUT=$(ps -A -o PID,NAME 2>/dev/null)
  if [ -n "$_OUT" ]; then
    printf '%s\n' "$_OUT" | awk -v p="$_PK" 'NR>1 && ($2==p || index($2, p ":")==1) {print $1}'
  else
    ps -ef | grep "$_PK" | grep -v grep | grep -v "capture.sh" | awk '{print $2}'
  fi
}

# v1.9.37: keep only PIDs that actually have a library the chosen mode needs mapped.
# Fails open (keeps the PID) if /proc/PID/maps cannot be read.
filter_pids_for_mode() {
  _MODE="$1"; shift
  case "$_MODE" in
    webrtc_pkt) _LIB="libcluster.so" ;;
    egl)        _LIB="libEGL.so" ;;
    anw)        _LIB="libandroid.so" ;;
    mediacodec) _LIB="libmediandk.so|libstagefright.so" ;;
    *)          _LIB="" ;;
  esac
  for _P in "$@"; do
    if [ -z "$_LIB" ] || [ ! -r "/proc/$_P/maps" ] || grep -qE "$_LIB" "/proc/$_P/maps" 2>/dev/null; then
      echo "$_P"
    fi
  done
}

# v1.9.37: `nice -n 10 run_ffmpeg` cannot work (nice is an external binary and cannot call a
# shell function). Resolve the binary once, set the Termux env, and exec nice on the real path.
NICE_CMD=""
[ -x /system/bin/nice ] && NICE_CMD="/system/bin/nice -n 10"
ffmpeg_env_setup() {
  case "$1" in
    *com.termux*)
      _TB=$(dirname "$1")
      LD_LIBRARY_PATH="${_TB%/bin}/lib:${LD_LIBRARY_PATH}"
      PATH="${_TB}:${PATH}"
      export LD_LIBRARY_PATH PATH
      ;;
  esac
}

# Stop live encoders: they are subshells (pid in FFMPEG_PIDS_FILE) with an ffmpeg child.
# Graceful first (TERM lets ffmpeg write trailers), then KILL for anything still stuck on a FIFO.
kill_encoders() {
  [ -f "$FFMPEG_PIDS_FILE" ] || return 0
  for _FP in $(cat "$FFMPEG_PIDS_FILE" 2>/dev/null); do
    kill -0 "$_FP" 2>/dev/null && pkill -TERM -P "$_FP" 2>/dev/null
  done
  _N=0
  while [ "$_N" -lt 8 ]; do
    _ST=0
    for _FP in $(cat "$FFMPEG_PIDS_FILE" 2>/dev/null); do kill -0 "$_FP" 2>/dev/null && _ST=1; done
    [ "$_ST" -eq 0 ] && break
    sleep 0.5; _N=$((_N + 1))
  done
  for _FP in $(cat "$FFMPEG_PIDS_FILE" 2>/dev/null); do
    if kill -0 "$_FP" 2>/dev/null; then
      log_msg "Encoder $_FP still stuck on FIFO; killing"
      pkill -KILL -P "$_FP" 2>/dev/null
      kill -KILL "$_FP" 2>/dev/null
    fi
  done
  rm -f "$FFMPEG_PIDS_FILE"
}

# Kill background helpers of the previous session (watchers, volume-key reader, diagnostics).
reap_helpers() {
  for _PF in "$WATCHER_PID_FILE" "$VOL_PID_FILE" "$DIAG_PID_FILE" "$GUARD_PID_FILE"; do
    [ -f "$_PF" ] || continue
    _HP=$(head -n 1 "$_PF" 2>/dev/null)
    case "$_HP" in ''|*[!0-9]*) ;; *) pkill -P "$_HP" 2>/dev/null; kill "$_HP" 2>/dev/null ;; esac
    rm -f "$_PF"
  done
  pkill -f "getevent -l" 2>/dev/null
}

do_vibrate() {
  MS="${1:-25}"
  (cmd vibrator_manager synced -f oneshot "$MS" 220 >/dev/null 2>&1 || cmd vibrator vibrate "$MS" >/dev/null 2>&1) &
}

get_total_us() {
  SRC="$1"
  DUR=$(run_ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$SRC" 2>/dev/null | head -n 1)
  if [ -n "$DUR" ] && [ "$DUR" != "N/A" ]; then
    awk -v d="$DUR" 'BEGIN{printf "%d", d * 1000000}'
    return 0
  fi
  case "$SRC" in
    *.h264)
      if [ -s "${SRC}.pts" ]; then
        LMS=$(awk -F',' 'NF>=1 && ($1+0)>0 {m=$1+0} END {print m+0}' "${SRC}.pts" 2>/dev/null)
        if [ "${LMS:-0}" -gt 0 ] 2>/dev/null; then
          echo $((LMS * 1000))
          return 0
        fi
      fi
      ;;
    *.ivf|*.mkv|*.webm)
      LAST_PTS=$(run_ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 "$SRC" 2>/dev/null | tail -n 1)
      if [ -n "$LAST_PTS" ] && [ "$LAST_PTS" != "N/A" ]; then
        awk -v d="$LAST_PTS" 'BEGIN{if (d > 0) printf "%d", d * 1000000; else print 0}'
        return 0
      fi
      ;;
  esac
  case "$SRC" in
    *.raw)
      BN=$(basename "$SRC")
      RES=$(echo "$BN" | awk -F_ '{print $2}')
      W=${RES%x*}; H=${RES#*x}
      SZ=$(stat -c '%s' "$SRC" 2>/dev/null || wc -c < "$SRC" 2>/dev/null)
      if [ -n "$W" ] && [ -n "$H" ] && [ -n "$SZ" ] && [ "$W" -gt 0 ] && [ "$H" -gt 0 ]; then
        awk -v sz="$SZ" -v w="$W" -v h="$H" 'BEGIN{printf "%d", (sz / (w * h * 4 * 30)) * 1000000}'
        return 0
      fi
      ;;
  esac
  echo "0"
}

ENC_CACHE="/data/local/tmp/stream_grabber.encoders"

detect_encoders() {
  FFMPEG=$(find_ffmpeg)
  [ -z "$FFMPEG" ] && return 1
  SIG=$(ls -l "$FFMPEG" 2>/dev/null | awk '{print $5"_"$6"_"$7"_"$8}')
  KEY="${FFMPEG}|${SIG}"
  if [ -f "$ENC_CACHE" ] && [ "$(head -n 1 "$ENC_CACHE" 2>/dev/null)" = "$KEY" ]; then
    return 0
  fi
  AVAIL=$(run_ffmpeg -encoders 2>/dev/null | awk '{print $2}')
  {
    echo "$KEY"
    for E in vp9_mediacodec vp8_mediacodec av1_mediacodec hevc_mediacodec h264_mediacodec libvpx-vp9 libvpx libx265 libx264; do
      if printf '%s
' "$AVAIL" | grep -qx "$E"; then
        echo "$E"
      fi
    done
  } > "$ENC_CACHE"
  return 0
}

has_encoder() {
  detect_encoders || return 1
  grep -qx "$1" "$ENC_CACHE" 2>/dev/null
}

list_encoders_line() {
  detect_encoders || { echo "NONE"; return 1; }
  tail -n +2 "$ENC_CACHE" | tr '
' ' ' | sed 's/ *$//'
}

log_msg() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$1" >> "$LOG_FILE"
}

is_stopping() {
  [ -f "$STOP_LOCK_FILE" ] || return 1
  SPID="$(head -n 1 "$STOP_LOCK_FILE" 2>/dev/null)"
  if [ -n "$SPID" ] && kill -0 "$SPID" 2>/dev/null; then
    return 0
  fi
  rm -f "$STOP_LOCK_FILE"
  return 1
}

stop_step_msg() {
  [ -f "$STOP_LOCK_FILE" ] && tail -n +2 "$STOP_LOCK_FILE" 2>/dev/null | head -n 1 || echo "Saving session..."
}

set_stop_step() {
  printf '%s\n%s\n' "$$" "$1" > "$STOP_LOCK_FILE"
  log_msg "$1"
}

auto_log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$1" >> "$AUTO_LOG_FILE"
}

get_version() {
  awk -F= '/^version=/{print $2; exit}' "$MODDIR/module.prop" 2>/dev/null || echo "v1.9.48"
}

app_label() {
  case "$1" in
    com.facebook.orca) echo "Messenger" ;;
    com.instagram.android) echo "Instagram" ;;
    com.whatsapp) echo "WhatsApp" ;;
    jp.naver.line.android) echo "LINE" ;;
    com.discord) echo "Discord" ;;
    org.telegram.messenger) echo "Telegram" ;;
    com.google.android.apps.tachyon) echo "GoogleMeet" ;;
    us.zoom.videomeet) echo "Zoom" ;;
    com.zhiliaoapp.musically|com.ss.android.ugc.trill) echo "TikTok" ;;
    *) echo "$1" | tr -cd 'A-Za-z0-9._-' ;;
  esac
}

find_ffmpeg() {
  for bin in \
    "/data/data/com.termux/files/usr/bin/ffmpeg" \
    "/data/user/0/com.termux/files/usr/bin/ffmpeg" \
    "/data_mirror/data_ce/null/0/com.termux/files/usr/bin/ffmpeg" \
    /data/user/*/com.termux/files/usr/bin/ffmpeg \
    /data_mirror/data_ce/null/*/com.termux/files/usr/bin/ffmpeg \
    "$(command -v ffmpeg 2>/dev/null)" \
    "/data/local/tmp/ffmpeg" \
    "$MODDIR/bin/ffmpeg"
  do
    if [ -n "$bin" ] && [ -f "$bin" ] && [ -x "$bin" ]; then
      echo "$bin"
      return 0
    fi
  done
  return 1
}

run_ffmpeg() {
  FFMPEG=$(find_ffmpeg)
  [ -z "$FFMPEG" ] && return 127
  case "$FFMPEG" in
    *com.termux*)
      T_BIN_DIR=$(dirname "$FFMPEG")
      T_LIB_DIR="${T_BIN_DIR%/bin}/lib"
      export LD_LIBRARY_PATH="${T_LIB_DIR}:${LD_LIBRARY_PATH}"
      export PATH="${T_BIN_DIR}:${PATH}"
      ;;
  esac
  "$FFMPEG" -nostdin "$@"
}

run_ffprobe() {
  FFMPEG=$(find_ffmpeg)
  [ -z "$FFMPEG" ] && return 127
  FFPROBE="$(dirname "$FFMPEG")/ffprobe"
  [ ! -x "$FFPROBE" ] && return 127
  case "$FFMPEG" in
    *com.termux*)
      T_BIN_DIR=$(dirname "$FFMPEG")
      T_LIB_DIR="${T_BIN_DIR%/bin}/lib"
      export LD_LIBRARY_PATH="${T_LIB_DIR}:${LD_LIBRARY_PATH}"
      ;;
  esac
  "$FFPROBE" "$@"
}

classify_ffmpeg_err() {
  ERR_TAIL=$(tail -n 30 "$LOG_FILE" 2>/dev/null)
  if echo "$ERR_TAIL" | grep -qi "No space left"; then
    echo "ERR: Not enough storage space on device"
  elif echo "$ERR_TAIL" | grep -qiE "Cannot allocate memory|Out of memory|Killed"; then
    echo "ERR: Out of memory or killed by Android"
  elif echo "$ERR_TAIL" | grep -qiE "Sequence header|could not find codec parameters|Invalid data found"; then
    echo "ERR: Incomplete video header (toggle camera on keyframe)"
  elif echo "$ERR_TAIL" | grep -qi "No such file"; then
    echo "ERR: Source file missing or deleted"
  elif echo "$ERR_TAIL" | grep -qi "Permission denied"; then
    echo "ERR: Permission denied writing output"
  else
    LAST_LINE=$(echo "$ERR_TAIL" | grep -iE "error|failed|invalid|unable" | tail -n 1 | tr '|' '/' | cut -c1-110)
    [ -n "$LAST_LINE" ] && echo "ERR: $LAST_LINE" || echo "ERR: Encode failed (check Logs tab)"
  fi
}

is_streamcapture_source() {
  case "$1" in
    egl_*.mkv|egl_*.raw|rtc_*.ivf|rtc_*.h264|rtc_*.h265|rtc_*.bin|anw_*.raw|ndk_*.ivf|ndk_*.h264|ndk_*.h265|ndk_*.bin|audio_l_partner.ogg|audio_r_mic.ogg) return 0 ;;
    *) return 1 ;;
  esac
}

ensure_session_meta() {
  SDIR="$1"
  META="$SDIR/.sg_meta"
  [ -f "$META" ] && return 0

  HAS_KNOWN=0
  for f in "$SDIR"/*; do
    [ -f "$f" ] || continue
    BN=${f##*/}
    if is_streamcapture_source "$BN"; then
      HAS_KNOWN=1
      break
    fi
  done
  [ "$HAS_KNOWN" -eq 0 ] && return 1

  : > "$META"
  assign_roles_to_meta "$SDIR"
  return 0
}

assign_roles_to_meta() {
  SDIR="$1"
  META="$SDIR/.sg_meta"
  for f in "$SDIR"/*; do
    [ -f "$f" ] || continue
    BN=${f##*/}
    is_streamcapture_source "$BN" || continue
    grep -q "^SRC|$BN|" "$META" 2>/dev/null && continue
    case "$BN" in
      *_1080x2400_*|*_2400x1080_*) ROLE="ui" ;;
      rtc_out_*|rtc_stg_out_*) ROLE="direct" ;;
      rtc_in_*|rtc_stg_in_*) ROLE="partner" ;;
      *) ROLE="unlabeled" ;;
    esac
    printf 'SRC|%s|%s\n' "$BN" "$ROLE" >> "$META"
  done
}

merge_lr_audio() {
  # v1.9.3: Keep raw mono .ogg tracks untouched (zero re-encode) for multi-track MKV/WebM.
  # Only encode any raw .pcm fallback (if ffmpeg FIFO wasn't active) to .ogg, then remove .pcm.
  SDIR="$1"
  L_OGG="$SDIR/audio_l_partner.ogg"
  R_OGG="$SDIR/audio_r_mic.ogg"
  L_PCM="$SDIR/audio_l_partner.pcm"
  R_PCM="$SDIR/audio_r_mic.pcm"

  FFMPEG=$(find_ffmpeg)
  if [ -n "$FFMPEG" ]; then
    if [ ! -s "$L_OGG" ] && [ -s "$L_PCM" ]; then
      log_msg "Encoding fallback partner PCM -> audio_l_partner.ogg"
      run_ffmpeg -y -f s16le -ar 48000 -ac 1 -i "$L_PCM" -c:a libopus -b:a 64k "$L_OGG" >> "$LOG_FILE" 2>&1
    fi
    if [ ! -s "$R_OGG" ] && [ -s "$R_PCM" ]; then
      log_msg "Encoding fallback mic PCM -> audio_r_mic.ogg"
      run_ffmpeg -y -f s16le -ar 48000 -ac 1 -i "$R_PCM" -c:a libopus -b:a 64k "$R_OGG" >> "$LOG_FILE" 2>&1
    fi
  fi
  rm -f "$L_PCM" "$R_PCM"
  [ -s "$L_OGG" ] && log_msg "Kept untouched partner track: audio_l_partner.ogg ($(ls -lh "$L_OGG" 2>/dev/null | awk '{print $5}'))"
  [ -s "$R_OGG" ] && log_msg "Kept untouched mic track: audio_r_mic.ogg ($(ls -lh "$R_OGG" 2>/dev/null | awk '{print $5}'))"
}

watch_fifos() {
  PKG="$1"
  SESSION_DIR="$2"
  : > "$FFMPEG_PIDS_FILE"
  FFBIN=$(find_ffmpeg)
  [ -z "$FFBIN" ] && return 0
  while [ -f "$PID_FILE" ]; do
    for D in "/data/user/0/$PKG/files/sg_dump" "/data_mirror/data_ce/null/0/$PKG/files/sg_dump" "/data/user/0/$PKG/cache/sg_dump" "/data_mirror/data_ce/null/0/$PKG/cache/sg_dump"; do
      [ -d "$D" ] || continue
      for fifo in "$D"/*.fifo; do
        [ -p "$fifo" ] || continue
        LOCK="${fifo}.lock"
        [ -f "$LOCK" ] && continue
        touch "$LOCK"

        BNAME=$(basename "$fifo" .fifo)
        case "$BNAME" in
          audio_*)
            OUT_OGG="$SESSION_DIR/${BNAME}.ogg"
            log_msg "Live audio FIFO encoder started: $BNAME -> $(basename "$OUT_OGG")"
            (
              ffmpeg_env_setup "$FFBIN"
              $NICE_CMD "$FFBIN" -nostdin -y -f s16le -ar 48000 -ac 1 -i "$fifo" \
                -c:a libopus -b:a 64k "$OUT_OGG" >> "$LOG_FILE" 2>&1
              rm -f "$fifo" "$LOCK"
              log_msg "Live audio FIFO encoder finished: $(basename "$OUT_OGG") ($(ls -lh "$OUT_OGG" 2>/dev/null | awk '{print $5}'))"
            ) &
            echo $! >> "$FFMPEG_PIDS_FILE"
            ;;
          *)
            PREFIX=$(echo "$BNAME" | awk -F_ '{print $1}')
            RES=$(echo "$BNAME" | awk -F_ '{print $2}')
            PIX=$(echo "$BNAME" | awk -F_ '{print $3}')
            [ -z "$PIX" ] && PIX="rgba"
            VF_ARG="-vf scale=trunc(iw/2)*2:trunc(ih/2)*2"
            [ "$PREFIX" = "egl" ] && VF_ARG="-vf vflip,scale=trunc(iw/2)*2:trunc(ih/2)*2"

            OUT_MKV="$SESSION_DIR/${BNAME}.mkv"
            log_msg "Live FIFO encoder started: $BNAME -> $(basename "$OUT_MKV")"
            (
              ffmpeg_env_setup "$FFBIN"
              $NICE_CMD "$FFBIN" -nostdin -y -threads 2 -use_wallclock_as_timestamps 1 -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$fifo" \
                $VF_ARG -fps_mode vfr -c:v ffv1 -level 3 -pix_fmt bgr0 "$OUT_MKV" >> "$LOG_FILE" 2>&1
              rm -f "$fifo" "$LOCK"
              log_msg "Live FIFO encoder finished: $(basename "$OUT_MKV") ($(ls -lh "$OUT_MKV" 2>/dev/null | awk '{print $5}'))"
            ) &
            echo $! >> "$FFMPEG_PIDS_FILE"
            ;;
        esac
      done
    done
    sleep 0.3
  done
}

run_ffmpeg_logged() {
  FF_ERR="/data/local/tmp/sg_ff_err_$$.tmp"
  rm -f "$FF_ERR"
  run_ffmpeg "$@" 2>"$FF_ERR"
  RC=$?
  if [ -s "$FF_ERR" ]; then
    grep -vE "Failed to read unit|Failed to parse temporal unit|Error parsing OBU data|Error submitting packet to decoder|No sequence header available" "$FF_ERR" | tail -n 120 >> "$LOG_FILE"
    SKIP_CNT=$(grep -cE "No sequence header available" "$FF_ERR" 2>/dev/null)
    if [ "${SKIP_CNT:-0}" -gt 0 ]; then
      log_msg "(suppressed $SKIP_CNT repeated AV1 sequence-header warnings)"
    fi
  fi
  rm -f "$FF_ERR"
  return $RC
}

find_python3() {
  for pbin in     "/data/data/com.termux/files/usr/bin/python3"     "/data/user/0/com.termux/files/usr/bin/python3"     "/data_mirror/data_ce/null/0/com.termux/files/usr/bin/python3"     "$(command -v python3 2>/dev/null)"
  do
    if [ -n "$pbin" ] && [ -f "$pbin" ] && [ -x "$pbin" ]; then
      echo "$pbin"
      return 0
    fi
  done
  return 1
}

# Auto-trim leading AV1 IVF frames that precede the first Sequence Header OBU (mid-call capture recovery).
# Prints "TRIMMED|skipped|kept|base_pts" on stdout and writes clean IVF to OUT_IVF.
trim_av1_ivf() {
  IN_IVF="$1"
  OUT_IVF="$2"
  PY3=$(find_python3)
  [ -z "$PY3" ] && return 1
  "$PY3" - "$IN_IVF" "$OUT_IVF" << 'PYEOF'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]

def is_strict_av1_tu(data):
    i, n = 0, len(data)
    if n == 0:
        return False
    obu_count = 0
    while i < n:
        b0 = data[i]; i += 1
        if (b0 & 0x80) != 0 or (b0 & 0x01) != 0:
            return False
        t = (b0 >> 3) & 0x0f
        if t == 0 or (t > 8 and t != 15):
            return False
        has_ext = (b0 >> 2) & 1
        has_size = (b0 >> 1) & 1
        if has_ext:
            if i >= n: return False
            i += 1
        if not has_size:
            return False
        sz, shift = 0, 0
        while True:
            if i >= n: return False
            b = data[i]; i += 1
            sz |= (b & 0x7f) << shift
            if not (b & 0x80): break
            shift += 7
            if shift > 28: return False
        if i + sz > n:
            return False
        i += sz
        obu_count += 1
    return obu_count > 0 and i == n

def has_av1_seq(data):
    i, n = 0, len(data)
    while i < n:
        b0 = data[i]; i += 1
        if b0 & 0x80: return False
        t = (b0 >> 3) & 0x0f
        has_ext = (b0 >> 2) & 1
        has_size = (b0 >> 1) & 1
        if has_ext:
            if i >= n: return False
            i += 1
        if t == 1:
            return True
        if not has_size:
            return False
        sz, shift = 0, 0
        while True:
            if i >= n: return False
            b = data[i]; i += 1
            sz |= (b & 0x7f) << shift
            if not (b & 0x80): break
            shift += 7
            if shift > 28: return False
        i += sz
    return False

with open(src, "rb") as fi:
    hdr32 = fi.read(32)
    if len(hdr32) < 32 or hdr32[0:4] != b"DKIF" or hdr32[8:12] != b"AV01":
        sys.exit(2)
    started = False
    skipped = 0
    bad = 0
    kept = 0
    base_pts = 0
    with open(dst, "wb") as fo:
        fo.write(hdr32)
        while True:
            fh = fi.read(12)
            if len(fh) < 12: break
            sz = struct.unpack("<I", fh[0:4])[0]
            pts = struct.unpack("<Q", fh[4:12])[0]
            payload = fi.read(sz)
            if len(payload) < sz: break
            if not is_strict_av1_tu(payload):
                bad += 1
                continue
            if not started:
                if has_av1_seq(payload):
                    started = True
                    base_pts = pts
                else:
                    skipped += 1
                    continue
            fo.write(struct.pack("<IQ", sz, pts - base_pts))
            fo.write(payload)
            kept += 1
if not started or kept == 0:
    sys.exit(3)
print(f"TRIMMED|{skipped + bad}|{kept}|{base_pts}|{bad}")
PYEOF
}

# Computes exact ffmpeg input sync flag (-ss or -itsoffset) for an audio track relative to a video track.
# Uses sg_timing.log wall-clock open timestamps + any trimmed leading ms so tracks cannot desync.
track_sync_arg() {
  V_BN="$1"
  TRIM_MS="${2:-0}"
  A_BN="$3"
  SDIR_IN="$4"
  case "$TRIM_MS" in ''|*[!0-9]*) TRIM_MS=0 ;; esac
  TLOG="$SDIR_IN/sg_timing.log"
  if [ -f "$TLOG" ]; then
    V_MS=$(awk -F'|' -v k="$V_BN" '$1=="START" && $2==k {print $3; exit}' "$TLOG" 2>/dev/null)
    A_MS=$(awk -F'|' -v k="$A_BN" '$1=="START" && $2==k {print $3; exit}' "$TLOG" 2>/dev/null)
    case "$V_MS" in ''|*[!0-9]*) V_MS="" ;; esac
    case "$A_MS" in ''|*[!0-9]*) A_MS="" ;; esac
    if [ -n "$V_MS" ] && [ -n "$A_MS" ]; then
      OFF_MS=$(awk -v v="$V_MS" -v t="$TRIM_MS" -v a="$A_MS" 'BEGIN{printf "%.0f", (v + t) - a}')
      if [ "$OFF_MS" -gt 0 ] 2>/dev/null && [ "$OFF_MS" -lt 3600000 ] 2>/dev/null; then
        OFF_SEC=$(awk -v m="$OFF_MS" 'BEGIN{printf "%.3f", m/1000.0}')
        echo "-ss $OFF_SEC"
        return 0
      elif [ "$OFF_MS" -lt 0 ] 2>/dev/null && [ "$OFF_MS" -gt -3600000 ] 2>/dev/null; then
        OFF_SEC=$(awk -v m="$OFF_MS" 'BEGIN{printf "%.3f", (-m)/1000.0}')
        echo "-itsoffset $OFF_SEC"
        return 0
      fi
      echo ""
      return 0
    fi
  fi
  # Legacy fallback when sg_timing.log is absent
  if [ "$TRIM_MS" -gt 0 ] 2>/dev/null && [ "$TRIM_MS" -lt 3600000 ] 2>/dev/null; then
    OFF_SEC=$(awk -v m="$TRIM_MS" 'BEGIN{printf "%.3f", m/1000.0}')
    echo "-ss $OFF_SEC"
  else
    echo ""
  fi
}

has_valid_video_frame() {
  SRC_CHK="$1"
  CHK_ERR="/data/local/tmp/sg_chk_$$.tmp"
  run_ffmpeg -v error -i "$SRC_CHK" -map 0:v:0 -frames:v 1 -f null - >/dev/null 2>"$CHK_ERR"
  RC=$?
  if [ "$RC" -ne 0 ] && [ -s "$CHK_ERR" ]; then
    head -n 5 "$CHK_ERR" >> "$LOG_FILE"
  fi
  rm -f "$CHK_ERR"
  return $RC
}

detect_fixed_vf() {
  SRC_CHK="$1"
  # Use ffprobe beside ffmpeg if available for first decoded frame dimensions
  FFPROBE=$(dirname "$(find_ffmpeg)")/ffprobe
  DIMS=""
  if [ -x "$FFPROBE" ]; then
    DIMS=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$SRC_CHK" 2>/dev/null | head -n 1)
  fi
  DW=${DIMS%x*}
  DH=${DIMS#*x}
  case "$DW" in ''|*[!0-9]*) DW=0 ;; esac
  case "$DH" in ''|*[!0-9]*) DH=0 ;; esac
  # Round up to even dimensions; ensure min width 360 for smooth hardware codec support
  if [ "$DW" -gt 0 ] && [ "$DH" -gt 0 ]; then
    if [ "$DW" -lt 360 ] && [ "$DH" -lt 360 ]; then
      if [ "$DH" -ge "$DW" ]; then
        TW=368
        TH=$(( (DH * 368 / DW + 15) / 16 * 16 ))
      else
        TH=368
        TW=$(( (DW * 368 / DH + 15) / 16 * 16 ))
      fi
    else
      TW=$(( (DW + 15) / 16 * 16 ))
      TH=$(( (DH + 15) / 16 * 16 ))
    fi
    echo "scale=${TW}:${TH}:force_original_aspect_ratio=decrease,pad=${TW}:${TH}:(ow-iw)/2:(oh-ih)/2,setsar=1,format=yuv420p"
  else
    echo "scale=trunc(iw/2)*2:trunc(ih/2)*2,setsar=1,format=yuv420p"
  fi
}

encode_mp4_args() {
  SRC_ARG="$1"
  VF_PART="$2"
  OUT_ARG="$3"
  AUD_PART="$4"
  PROG_PART="$5"
  if has_encoder hevc_mediacodec; then
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v hevc_mediacodec -b:v 8M -g 60 -tag:v hvc1 -pix_fmt yuv420p $AUD_PART -movflags +faststart "$OUT_ARG" && return 0
  fi
  if has_encoder h264_mediacodec; then
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v h264_mediacodec -b:v 12M -g 60 -pix_fmt yuv420p $AUD_PART -movflags +faststart "$OUT_ARG" && return 0
  fi
  if has_encoder libx265; then
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v libx265 -preset ultrafast -crf 20 -g 60 -tag:v hvc1 -pix_fmt yuv420p $AUD_PART -movflags +faststart "$OUT_ARG" && return 0
  fi
  if has_encoder libx264; then
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v libx264 -preset veryfast -crf 16 -g 60 -pix_fmt yuv420p $AUD_PART -movflags +faststart "$OUT_ARG" && return 0
  fi
  return 1
}

try_vp8_copy_webm() {
  SRC_CHK="$1"
  L_IN="$2"
  R_IN="$3"
  OUT_ARG="$4"
  PROG_PART="$5"
  L_SYNC="$6"
  R_SYNC="$7"
  FFPROBE=$(dirname "$(find_ffmpeg)")/ffprobe
  [ -x "$FFPROBE" ] || return 1
  CODEC_N=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$SRC_CHK" 2>/dev/null | head -n 1)
  case "$CODEC_N" in vp8|av1) ;; *) return 1 ;; esac
  log_msg "$CODEC_N detected — trying instant zero-re-encode stream copy to WebM..."
  if [ -n "$L_IN" ] && [ -n "$R_IN" ]; then
    run_ffmpeg_logged -y $PROG_PART -fflags +genpts -i "$SRC_CHK" $L_SYNC -i "$L_IN" $R_SYNC -i "$R_IN" -map 0:v -map 1:a -map 2:a -c copy -metadata:s:a:0 title=Partner -metadata:s:a:1 title=Mic "$OUT_ARG" && return 0
  elif [ -n "$L_IN" ]; then
    run_ffmpeg_logged -y $PROG_PART -fflags +genpts -i "$SRC_CHK" $L_SYNC -i "$L_IN" -c copy "$OUT_ARG" && return 0
  else
    run_ffmpeg_logged -y $PROG_PART -fflags +genpts -i "$SRC_CHK" -c copy "$OUT_ARG" && return 0
  fi
  return 1
}

try_h26x_copy_mp4() {
  SRC_CHK="$1"
  L_IN="$2"
  R_IN="$3"
  OUT_ARG="$4"
  PROG_PART="$5"
  L_SYNC="$6"
  R_SYNC="$7"
  FFPROBE=$(dirname "$(find_ffmpeg)")/ffprobe
  [ -x "$FFPROBE" ] || return 1
  CODEC_N=$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$SRC_CHK" 2>/dev/null | head -n 1)
  case "$CODEC_N" in h264|hevc) ;; *) return 1 ;; esac
  TAG_ARG=""
  [ "$CODEC_N" = "hevc" ] && TAG_ARG="-tag:v hvc1"
  FPS_ARG=""
  case "$SRC_CHK" in
    *.h264|*.h265)
      RFPS=$(calc_pts_fps "$SRC_CHK")
      [ -n "$RFPS" ] && FPS_ARG="-r $RFPS"
      ;;
  esac
  log_msg "$CODEC_N detected — trying instant zero-re-encode stream copy to MP4..."
  if [ -n "$L_IN" ] && [ -n "$R_IN" ]; then
    run_ffmpeg_logged -y $PROG_PART $FPS_ARG -fflags +genpts -i "$SRC_CHK" $L_SYNC -i "$L_IN" $R_SYNC -i "$R_IN" -filter_complex "[1:a][2:a]amerge=inputs=2[aout]" -map 0:v:0 -map "[aout]" -c:v copy $TAG_ARG -c:a aac -b:a 128k -movflags +faststart "$OUT_ARG" && return 0
  elif [ -n "$L_IN" ]; then
    run_ffmpeg_logged -y $PROG_PART $FPS_ARG -fflags +genpts -i "$SRC_CHK" $L_SYNC -i "$L_IN" -map 0:v:0 -map 1:a:0 -c:v copy $TAG_ARG -c:a aac -b:a 128k -movflags +faststart "$OUT_ARG" && return 0
  else
    run_ffmpeg_logged -y $PROG_PART $FPS_ARG -fflags +genpts -i "$SRC_CHK" -map 0:v:0 -c:v copy $TAG_ARG -movflags +faststart "$OUT_ARG" && return 0
  fi
  return 1
}

calc_pts_fps() {
  RAW_F="$1"
  PTS_F="${RAW_F}.pts"
  [ -s "$PTS_F" ] || { echo "25"; return 0; }
  FPS_V=$(awk -F, '
    NF>=1 && $1+0==$1 {
      if (n==0) t0=$1;
      t1=$1;
      n++;
    }
    END {
      if (n>=2 && t1>t0) {
        fps = (n-1) * 1000.0 / (t1 - t0);
        if (fps < 5) fps = 5;
        if (fps > 120) fps = 120;
        printf "%.2f", fps;
      } else {
        print "25";
      }
    }
  ' "$PTS_F" 2>/dev/null)
  [ -n "$FPS_V" ] && echo "$FPS_V" || echo "25"
}

# Trim any incomplete/truncated trailing frame from an IVF file (from crashed/killed captures).
trim_truncated_ivf() {
  _IVF="$1"
  [ -s "$_IVF" ] || return 0
  PY3=$(find_python3)
  [ -z "$PY3" ] && return 0
  "$PY3" - "$_IVF" << 'PYEOF'
import os, struct, sys
path = sys.argv[1]
try:
    st_sz = os.path.getsize(path)
    if st_sz < 44:
        sys.exit(0)
    with open(path, 'rb+') as f:
        hdr = f.read(32)
        if hdr[:4] != b'DKIF':
            sys.exit(0)
        off = 32
        good_end = 32
        while off + 12 <= st_sz:
            f.seek(off)
            fh = f.read(12)
            if len(fh) < 12:
                break
            fsz = struct.unpack('<I', fh[:4])[0]
            if fsz > 16 * 1024 * 1024 or off + 12 + fsz > st_sz:
                break
            off += 12 + fsz
            good_end = off
        if good_end > 32 and good_end < st_sz:
            drop = st_sz - good_end
            f.truncate(good_end)
            print(f"TRIMMED|{drop}|{good_end}")
except Exception:
    pass
PYEOF
}

remux_raw_to_mkv() {
  S_DIR="$1"
  [ -n "$S_DIR" ] && [ -d "$S_DIR" ] || return 0
  FF_BIN=$(find_ffmpeg)
  [ -n "$FF_BIN" ] || return 0
  for RAW in "$S_DIR"/*.h264 "$S_DIR"/*.h265 "$S_DIR"/*.ivf; do
    [ -s "$RAW" ] || continue
    BASE_N="${RAW%.*}"
    OUT_MKV="${BASE_N}.mkv"
    [ -s "$OUT_MKV" ] && continue
    IN_ARGS="-fflags +genpts"
    case "$RAW" in
      *.h264|*.h265)
        RFPS=$(calc_pts_fps "$RAW")
        IN_ARGS="-r ${RFPS:-25} -fflags +genpts"
        ;;
      *.ivf)
        T_IVF=$(trim_truncated_ivf "$RAW" 2>/dev/null)
        if [ -n "$T_IVF" ]; then
          log_msg "Trimmed truncated trailing IVF bytes on $(basename "$RAW"): $T_IVF"
        fi
        ;;
    esac
    FAIL_MARK="$S_DIR/.sg_rmfail_${RAW##*/}"
    [ -e "$FAIL_MARK" ] && continue
    if run_ffmpeg -y -v error $IN_ARGS -i "$RAW" -map 0:v:0 -c:v copy "${OUT_MKV}.tmp.mkv" >/dev/null 2>&1 && [ -s "${OUT_MKV}.tmp.mkv" ]; then
      mv -f "${OUT_MKV}.tmp.mkv" "$OUT_MKV"
      log_msg "Auto-remuxed $(basename "$RAW") -> $(basename "$OUT_MKV") (stream copy)"
    else
      rm -f "${OUT_MKV}.tmp.mkv"
      : > "$FAIL_MARK"   # v1.9.37: do not retry a failing file on every list refresh
    fi
  done
}

remux_missing_mkv_all() {
  [ -d "$OUT_DIR" ] || return 0
  # v1.9.37: single-instance lock (mkdir is atomic). A lock older than 10 min is stale.
  if ! mkdir "$REMUX_LOCK_DIR" 2>/dev/null; then
    if [ -n "$(find "$REMUX_LOCK_DIR" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
      rm -rf "$REMUX_LOCK_DIR"
      mkdir "$REMUX_LOCK_DIR" 2>/dev/null || return 0
    else
      return 0
    fi
  fi
  ACT_SESS=""
  if frida_running; then
    ACT_SESS=$(cat "$SESSION_FILE" 2>/dev/null)
  fi
  for D in "$OUT_DIR"/*; do
    [ -d "$D" ] || continue
    [ "$D" = "$OUT_DIR/Screenshots" ] && continue
    [ -n "$ACT_SESS" ] && [ "$D" = "$ACT_SESS" ] && continue
    NEED_R=0
    for RAW in "$D"/*.h264 "$D"/*.h265 "$D"/*.ivf; do
      [ -s "$RAW" ] || continue
      [ -e "$D/.sg_rmfail_${RAW##*/}" ] && continue
      [ -s "${RAW%.*}.mkv" ] || { NEED_R=1; break; }
    done
    [ "$NEED_R" -eq 1 ] && remux_raw_to_mkv "$D"
  done
  rm -rf "$REMUX_LOCK_DIR"
}

encode_webm_args() {
  SRC_ARG="$1"
  VF_PART="$2"
  OUT_ARG="$3"
  AUD_PART="$4"
  PROG_PART="$5"
  # Smart resolution-scaled bitrate for hardware codecs so small calls stay compact
  HW_BR="4M"
  case "$VF_PART" in
    *scale=360:*|*scale=*:360*|*scale=240:*|*scale=*:240*) HW_BR="1500k" ;;
    *scale=1080:*|*scale=*:1080*|*scale=1280:*|*scale=*:1280*) HW_BR="8M" ;;
  esac
  if has_encoder vp9_mediacodec; then
    [ -n "$PROG_FILE" ] && : > "$PROG_FILE"
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v vp9_mediacodec -b:v "$HW_BR" -g 60 -pix_fmt yuv420p $AUD_PART "$OUT_ARG" && return 0
  fi
  if has_encoder vp8_mediacodec; then
    [ -n "$PROG_FILE" ] && : > "$PROG_FILE"
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v vp8_mediacodec -b:v "$HW_BR" -g 60 -pix_fmt yuv420p $AUD_PART "$OUT_ARG" && return 0
  fi
  if has_encoder libvpx-vp9; then
    [ -n "$PROG_FILE" ] && : > "$PROG_FILE"
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v libvpx-vp9 -deadline realtime -cpu-used 5 -row-mt 1 -tile-columns 2 -threads 4 -b:v 0 -crf 20 -g 60 -keyint_min 30 -pix_fmt yuv420p $AUD_PART "$OUT_ARG" && return 0
  fi
  if has_encoder libvpx; then
    [ -n "$PROG_FILE" ] && : > "$PROG_FILE"
    run_ffmpeg_logged -y $PROG_PART $SRC_ARG $VF_PART -c:v libvpx -deadline realtime -cpu-used 5 -threads 4 -b:v "$HW_BR" -g 60 -pix_fmt yuv420p $AUD_PART "$OUT_ARG" && return 0
  fi
  return 1
}

# Detach background daemons into a new session so closing APatch WebUI never kills them.
bg_run() {
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" </dev/null >/dev/null 2>&1 &
  elif command -v busybox >/dev/null 2>&1 && busybox setsid true >/dev/null 2>&1; then
    busybox setsid "$@" </dev/null >/dev/null 2>&1 &
  else
    nohup "$@" </dev/null >/dev/null 2>&1 &
  fi
}

# Rescue orphaned files left in sg_dump when a capture exits without stop().
rescue_orphaned_dump() {
  RPKG="$1"
  [ -n "$RPKG" ] || RPKG=$(cat "$PKG_FILE" 2>/dev/null)
  [ -n "$RPKG" ] || return 0
  frida_running && return 0
  is_stopping && return 0
  FOUND=0
  for D in "/data/user/0/$RPKG/files/sg_dump" "/data_mirror/data_ce/null/0/$RPKG/files/sg_dump" "/data/user/0/$RPKG/cache/sg_dump"; do
    [ -d "$D" ] || continue
    for f in "$D"/*.h264 "$D"/*.h265 "$D"/*.ivf "$D"/*.ogg "$D"/*.raw; do
      [ -s "$f" ] && FOUND=1 && break
    done
    [ "$FOUND" -eq 1 ] && break
  done
  [ "$FOUND" -eq 1 ] || return 0
  RLBL=$(app_label "$RPKG")
  RSESS="$OUT_DIR/${RLBL}_rescued_$(date '+%Y-%m-%d_%H-%M-%S')"
  mkdir -p "$RSESS"
  : > "$RSESS/.sg_meta" 
  RMOVED=0
  for D in "/data/user/0/$RPKG/files/sg_dump" "/data_mirror/data_ce/null/0/$RPKG/files/sg_dump" "/data/user/0/$RPKG/cache/sg_dump"; do
    [ -d "$D" ] || continue
    for f in "$D"/*.raw "$D"/*.h264 "$D"/*.pts "$D"/*.h265 "$D"/*.ivf "$D"/*.bin "$D"/*.ogg "$D"/*.pcm "$D"/sg_timing.log "$D"/probe_symbols.log "$D"/diag_detail.log "$D"/diag_sys_heartbeat.log "$D"/diag_hook_heartbeat.log; do
      [ -f "$f" ] || continue
      if mv "$f" "$RSESS/" 2>/dev/null; then RMOVED=$((RMOVED + 1)); fi
    done
  done
  if [ "$RMOVED" -gt 0 ]; then
    merge_lr_audio "$RSESS"
    assign_roles_to_meta "$RSESS"
    remux_raw_to_mkv "$RSESS"
    log_msg "RESCUED orphaned session -> $(basename "$RSESS") (moved=$RMOVED)"
    [ -s "$LOG_FILE" ] && cp "$LOG_FILE" "$RSESS/stream_grabber.log" 2>/dev/null
    rm -f "$PID_FILE" "$START_FILE"
  fi
}

# Auto-trim leading H.264 Annex-B frames before the first SPS (NAL 7) for mid-call captures.
# Prints "TRIMMED|byte_off|trim_ms|kept_bytes" on stdout.
trim_h264_annexb() {
  IN_H264="$1"
  OUT_H264="$2"
  PTS_FILE="${IN_H264}.pts"
  PY3=$(find_python3)
  [ -z "$PY3" ] && return 1
  "$PY3" - "$IN_H264" "$OUT_H264" "$PTS_FILE" << 'PYEOF'
import mmap, os, sys
src, dst, pts_path = sys.argv[1], sys.argv[2], sys.argv[3]
# v1.9.37: memory-map instead of read() the whole file, and use bytes.find instead of a
# per-byte Python loop. Same result (offset of the first SPS start code), no 2x RAM spike.
n = os.path.getsize(src)
if n < 5:
    sys.exit(2)
sps_off = -1
with open(src, "rb") as fi:
    mm = mmap.mmap(fi.fileno(), 0, access=mmap.ACCESS_READ)
    try:
        pos = 0
        while True:
            idx = mm.find(b"\x00\x00\x01", pos)
            if idx < 0 or idx + 3 >= n:
                break
            if (mm[idx + 3] & 0x1f) == 7:
                sps_off = idx - 1 if (idx > 0 and mm[idx - 1] == 0) else idx
                break
            pos = idx + 3
        if sps_off < 0:
            sys.exit(2)
        with open(dst, "wb") as fo:
            CH = 4 * 1024 * 1024
            p = sps_off
            while p < n:
                fo.write(mm[p:min(p + CH, n)])
                p += CH
    finally:
        mm.close()
trim_ms = 0
if pts_path and os.path.isfile(pts_path):
    cum = 0
    with open(pts_path, "r") as fp:
        for line in fp:
            parts = line.strip().split(",")
            if len(parts) >= 2:
                try:
                    ms = int(parts[0])
                    sz = int(parts[1])
                except ValueError:
                    continue
                if cum >= sps_off:
                    trim_ms = ms
                    break
                cum += sz
print(f"TRIMMED|{sps_off}|{trim_ms}|{n - sps_off}")
PYEOF
}

h264_pts_scale_val() {
  SRC_FILE="$1"
  PTS_OVERRIDE="$2"
  TRIM_MS_OFF="${3:-0}"
  case "$SRC_FILE" in
    *.h264) ;;
    *) return 0 ;;
  esac
  PTS_FILE="${PTS_OVERRIDE:-${SRC_FILE}.pts}"
  [ -s "$PTS_FILE" ] || return 0
  FFPROBE=$(dirname "$(find_ffmpeg)")/ffprobe
  [ -x "$FFPROBE" ] || return 0
  LAST_MS=$(awk -F',' 'NF>=1 && ($1+0)>=0 {m=$1+0} END {print m+0}' "$PTS_FILE" 2>/dev/null)
  LAST_MS=$((LAST_MS - TRIM_MS_OFF))
  [ "${LAST_MS:-0}" -gt 500 ] 2>/dev/null || return 0
  PROBE_KV=$("$FFPROBE" -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets,r_frame_rate -of default=noprint_wrappers=1 "$SRC_FILE" 2>/dev/null)
  NB_PKTS=$(printf '%s\n' "$PROBE_KV" | awk -F'=' '/^nb_read_packets=/{print $2+0; exit}')
  FR_RAW=$(printf '%s\n' "$PROBE_KV" | awk -F'=' '/^r_frame_rate=/{print $2; exit}')
  [ "${NB_PKTS:-0}" -gt 1 ] 2>/dev/null || return 0
  awk -v ms="$LAST_MS" -v pkts="$NB_PKTS" -v fr="$FR_RAW" 'BEGIN {
    fps = 25.0;
    if (fr != "") {
      n = split(fr, a, "/");
      if (n == 2 && (a[2]+0) > 0) fps = (a[1]+0) / (a[2]+0);
      else if (n == 1 && (a[1]+0) > 0) fps = (a[1]+0);
    }
    if (fps < 1.0 || fps > 240.0) fps = 25.0;
    raw_dur = pkts / fps;
    real_dur = ms / 1000.0;
    if (raw_dur <= 0.1) exit 1;
    sc = real_dur / raw_dur;
    if (sc < 0.2 || sc > 20.0) exit 1;
    printf "%.4f", sc;
  }' 2>/dev/null
}

convert_media() {
  SRC="$1"
  TARGET_FMT="$2"
  PROG_FILE="$3"
  PROG_PART=""
  [ -n "$PROG_FILE" ] && PROG_PART="-progress $PROG_FILE -nostats"
  FFMPEG=$(find_ffmpeg)
  [ -z "$FFMPEG" ] && echo "ERR: Termux ffmpeg not found (pkg install ffmpeg)" && return 1
  [ ! -f "$SRC" ] && echo "ERR: Source file missing or deleted" && return 1

  SDIR=$(dirname "$SRC")
  SRC_BN=$(basename "$SRC")
  BASE="${SRC%.*}"
  OUT="${BASE}.${TARGET_FMT}"
  OUT_BN=$(basename "$OUT")
  [ "$SRC" = "$OUT" ] && echo "OK: Already ${TARGET_FMT}: $OUT_BN" && return 0

  L_OGG="$SDIR/audio_l_partner.ogg"
  R_OGG="$SDIR/audio_r_mic.ogg"
  AUDIO_OGG="$SDIR/audio_lr.ogg"
  HAS_L=0; HAS_R=0; HAS_LR=0
  [ -s "$L_OGG" ] && HAS_L=1
  [ -s "$R_OGG" ] && HAS_R=1
  [ -s "$AUDIO_OGG" ] && HAS_LR=1
  HAS_AUDIO=0
  if [ "$HAS_L" -eq 1 ] || [ "$HAS_R" -eq 1 ] || [ "$HAS_LR" -eq 1 ]; then HAS_AUDIO=1; fi

  case "$SRC" in
    *.raw)
      PREFIX=$(echo "$SRC_BN" | awk -F_ '{print $1}')
      RES=$(echo "$SRC_BN" | awk -F_ '{print $2}')
      PIX=$(echo "$SRC_BN" | awk -F_ '{print $3}')
      [ -z "$PIX" ] && PIX="rgba"
      VF_ARG="-vf scale=trunc(iw/2)*2:trunc(ih/2)*2"
      [ "$PREFIX" = "egl" ] && VF_ARG="-vf vflip,scale=trunc(iw/2)*2:trunc(ih/2)*2"

      log_msg "Encoding raw -> $OUT_BN"
      if [ "$TARGET_FMT" = "mkv" ]; then
        run_ffmpeg -y $PROG_PART -f rawvideo -pixel_format "$PIX" -video_size "$RES" -framerate 30 -i "$SRC" \
          $VF_ARG -c:v ffv1 -level 3 -pix_fmt bgr0 "$OUT" >> "$LOG_FILE" 2>&1
      elif [ "$TARGET_FMT" = "webm" ]; then
        encode_webm_args "-f rawvideo -pixel_format $PIX -video_size $RES -framerate 30 -i $SRC" "$VF_ARG" "$OUT" "" "$PROG_PART"
      else
        encode_mp4_args "-f rawvideo -pixel_format $PIX -video_size $RES -framerate 30 -i $SRC" "$VF_ARG" "$OUT" "" "$PROG_PART"
      fi
      ;;
    *)
      case "$SRC" in
        *.ogg|*.opus|*.m4a|*.wav|*.pcm)
          log_msg "Convert ERR: $SRC_BN is audio-only (no video stream)"
          echo "ERR: Audio-only file (no video stream to convert)"
          return 1
          ;;
      esac
      TRIM_TMP=""
      TRIM_MS=0
      ORIG_PTS="${SRC}.pts"
      BAD_AV1_DROPPED=0
      case "$SRC" in
        *.ivf)
          TRIM_TMP="/data/local/tmp/sg_trim_$$.ivf"
          rm -f "$TRIM_TMP"
          TRIM_RES=$(trim_av1_ivf "$SRC" "$TRIM_TMP" 2>/dev/null)
          if [ -s "$TRIM_TMP" ] && printf '%s' "$TRIM_RES" | grep -q '^TRIMMED|'; then
            TR_SKIP=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $2}')
            TR_KEPT=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $3}')
            TRIM_MS=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $4}')
            BAD_AV1_DROPPED=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $5+0}')
            if [ "${TR_SKIP:-0}" -gt 0 ] || [ "${TRIM_MS:-0}" -gt 0 ]; then
              if has_valid_video_frame "$TRIM_TMP"; then
                log_msg "Auto-trimmed AV1 IVF: skipped ${TR_SKIP} bad/headerless frames (bad=${BAD_AV1_DROPPED}), kept ${TR_KEPT} (offset=${TRIM_MS}ms)"
                SRC="$TRIM_TMP"
              else
                rm -f "$TRIM_TMP"
                TRIM_TMP=""
              fi
            else
              rm -f "$TRIM_TMP"
              TRIM_TMP=""
            fi
          else
            rm -f "$TRIM_TMP"
            TRIM_TMP=""
          fi
          ;;
      esac
      if ! has_valid_video_frame "$SRC"; then
        case "$SRC" in
          *.h264)
            TRIM_TMP="/data/local/tmp/sg_trim_$$.h264"
            rm -f "$TRIM_TMP"
            TRIM_RES=$(trim_h264_annexb "$SRC" "$TRIM_TMP" 2>/dev/null)
            if [ -s "$TRIM_TMP" ] && printf '%s' "$TRIM_RES" | grep -q '^TRIMMED|' && has_valid_video_frame "$TRIM_TMP"; then
              TR_OFF=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $2}')
              TRIM_MS=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $3}')
              TR_KEPT=$(printf '%s' "$TRIM_RES" | awk -F'|' '{print $4}')
              log_msg "Auto-trimmed H.264 Annex-B: skipped ${TR_OFF}B pre-SPS, kept ${TR_KEPT}B (offset=${TRIM_MS}ms)"
              SRC="$TRIM_TMP"
            else
              rm -f "$TRIM_TMP"
              TRIM_TMP=""
            fi
            ;;
        esac
      fi
      L_SYNC_ARG=$(track_sync_arg "$SRC_BN" "$TRIM_MS" "audio_l_partner.ogg" "$SDIR")
      R_SYNC_ARG=$(track_sync_arg "$SRC_BN" "$TRIM_MS" "audio_r_mic.ogg" "$SDIR")
      PTS_SCALE=$(h264_pts_scale_val "$SRC" "$ORIG_PTS" "$TRIM_MS")
      ERR_RATE_ARG=""
      [ "${BAD_AV1_DROPPED:-0}" -gt 0 ] 2>/dev/null && ERR_RATE_ARG="-max_error_rate 1.0"
      VID_IN_ARG="-fflags +genpts $ERR_RATE_ARG -i $SRC"
      FPS_MODE_ARG=""
      if [ -z "$TRIM_TMP" ] && ! has_valid_video_frame "$SRC"; then
        log_msg "Convert ERR: $SRC_BN -> $TARGET_FMT (pre-flight failed: no decodable video header)"
        echo "ERR: Incomplete video header (toggle camera on keyframe)"
        return 1
      fi
      FIXED_VF=$(detect_fixed_vf "$SRC")
      if [ -n "$PTS_SCALE" ]; then
        FIXED_VF="setpts=${PTS_SCALE}*PTS,${FIXED_VF}"
        FPS_MODE_ARG="-fps_mode vfr"
      fi
      log_msg "Converting $SRC_BN -> $OUT_BN (L=$HAS_L R=$HAS_R LR=$HAS_LR) [sync L=${L_SYNC_ARG:-0} R=${R_SYNC_ARG:-0}] [pts_scale=${PTS_SCALE:-none}] [vf=$FIXED_VF] [enc=$(list_encoders_line)]"
      if [ "$TARGET_FMT" = "webm" ]; then
        if [ "${BAD_AV1_DROPPED:-0}" -eq 0 ] && [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 1 ] && try_vp8_copy_webm "$SRC" "$L_OGG" "$R_OGG" "$OUT" "$PROG_PART" "$L_SYNC_ARG" "$R_SYNC_ARG"; then
          :
        elif [ "${BAD_AV1_DROPPED:-0}" -eq 0 ] && [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 0 ] && try_vp8_copy_webm "$SRC" "$L_OGG" "" "$OUT" "$PROG_PART" "$L_SYNC_ARG" ""; then
          :
        elif [ "${BAD_AV1_DROPPED:-0}" -eq 0 ] && [ "$HAS_L" -eq 0 ] && [ "$HAS_R" -eq 1 ] && try_vp8_copy_webm "$SRC" "$R_OGG" "" "$OUT" "$PROG_PART" "$R_SYNC_ARG" ""; then
          :
        elif [ "${BAD_AV1_DROPPED:-0}" -eq 0 ] && [ "$HAS_L" -eq 0 ] && [ "$HAS_R" -eq 0 ] && try_vp8_copy_webm "$SRC" "" "" "$OUT" "$PROG_PART" "" ""; then
          :
        elif [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 1 ]; then
          encode_webm_args "$VID_IN_ARG $L_SYNC_ARG -i $L_OGG $R_SYNC_ARG -i $R_OGG" "-map 0:v -map 1:a -map 2:a $FPS_MODE_ARG -vf $FIXED_VF -metadata:s:a:0 title=Partner -metadata:s:a:1 title=Mic" "$OUT" "-c:a copy" "$PROG_PART"
        elif [ "$HAS_L" -eq 1 ] || [ "$HAS_R" -eq 1 ] || [ "$HAS_LR" -eq 1 ]; then
          ONE_A="$AUDIO_OGG"; [ "$HAS_L" -eq 1 ] && ONE_A="$L_OGG"; [ "$HAS_R" -eq 1 ] && ONE_A="$R_OGG"
          ONE_SYNC_ARG="$L_SYNC_ARG"; [ "$HAS_R" -eq 1 ] && [ "$HAS_L" -eq 0 ] && ONE_SYNC_ARG="$R_SYNC_ARG"
          encode_webm_args "$VID_IN_ARG $ONE_SYNC_ARG -i $ONE_A" "$FPS_MODE_ARG -vf $FIXED_VF" "$OUT" "-c:a copy" "$PROG_PART"
        else
          encode_webm_args "$VID_IN_ARG" "$FPS_MODE_ARG -vf $FIXED_VF" "$OUT" "" "$PROG_PART"
        fi
      elif [ "$TARGET_FMT" = "mp4" ]; then
        if [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 1 ] && try_h26x_copy_mp4 "$SRC" "$L_OGG" "$R_OGG" "$OUT" "$PROG_PART" "$L_SYNC_ARG" "$R_SYNC_ARG"; then
          :
        elif [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 0 ] && try_h26x_copy_mp4 "$SRC" "$L_OGG" "" "$OUT" "$PROG_PART" "$L_SYNC_ARG" ""; then
          :
        elif [ "$HAS_L" -eq 0 ] && [ "$HAS_R" -eq 1 ] && try_h26x_copy_mp4 "$SRC" "$R_OGG" "" "$OUT" "$PROG_PART" "$R_SYNC_ARG" ""; then
          :
        elif [ "$HAS_L" -eq 0 ] && [ "$HAS_R" -eq 0 ] && [ "$HAS_LR" -eq 0 ] && try_h26x_copy_mp4 "$SRC" "" "" "$OUT" "$PROG_PART" "" ""; then
          :
        elif [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 1 ]; then
          encode_mp4_args "$VID_IN_ARG $L_SYNC_ARG -i $L_OGG $R_SYNC_ARG -i $R_OGG" "$FPS_MODE_ARG -filter_complex [0:v]${FIXED_VF}[vout];[1:a][2:a]amerge=inputs=2[aout] -map [vout] -map [aout]" "$OUT" "-c:a aac -b:a 128k" "$PROG_PART"
        elif [ "$HAS_L" -eq 1 ] || [ "$HAS_R" -eq 1 ] || [ "$HAS_LR" -eq 1 ]; then
          ONE_A="$AUDIO_OGG"; [ "$HAS_L" -eq 1 ] && ONE_A="$L_OGG"; [ "$HAS_R" -eq 1 ] && ONE_A="$R_OGG"
          ONE_SYNC_ARG="$L_SYNC_ARG"; [ "$HAS_R" -eq 1 ] && [ "$HAS_L" -eq 0 ] && ONE_SYNC_ARG="$R_SYNC_ARG"
          encode_mp4_args "$VID_IN_ARG $ONE_SYNC_ARG -i $ONE_A" "$FPS_MODE_ARG -vf $FIXED_VF" "$OUT" "-c:a aac -b:a 128k" "$PROG_PART"
        else
          encode_mp4_args "$VID_IN_ARG" "$FPS_MODE_ARG -vf $FIXED_VF" "$OUT" "" "$PROG_PART"
        fi
      else
        if [ "$HAS_L" -eq 1 ] && [ "$HAS_R" -eq 1 ]; then
          run_ffmpeg -y $PROG_PART -i "$SRC" $L_SYNC_ARG -i "$L_OGG" $R_SYNC_ARG -i "$R_OGG" -map 0:v -map 1:a -map 2:a \
            -metadata:s:a:0 title=Partner -metadata:s:a:1 title=Mic -c copy "$OUT" >> "$LOG_FILE" 2>&1
        elif [ "$HAS_L" -eq 1 ] || [ "$HAS_R" -eq 1 ] || [ "$HAS_LR" -eq 1 ]; then
          ONE_A="$AUDIO_OGG"; [ "$HAS_L" -eq 1 ] && ONE_A="$L_OGG"; [ "$HAS_R" -eq 1 ] && ONE_A="$R_OGG"
          ONE_SYNC_ARG="$L_SYNC_ARG"; [ "$HAS_R" -eq 1 ] && [ "$HAS_L" -eq 0 ] && ONE_SYNC_ARG="$R_SYNC_ARG"
          run_ffmpeg -y $PROG_PART -i "$SRC" $ONE_SYNC_ARG -i "$ONE_A" -c copy "$OUT" >> "$LOG_FILE" 2>&1
        else
          run_ffmpeg -y $PROG_PART -i "$SRC" -c copy "$OUT" >> "$LOG_FILE" 2>&1
        fi
      fi
      ;;
  esac

  [ -n "$TRIM_TMP" ] && rm -f "$TRIM_TMP"
  if [ -f "$OUT" ] && [ -s "$OUT" ]; then
    SZ=$(ls -lh "$OUT" 2>/dev/null | awk '{print $5}')
    touch "$SDIR/.sg_meta"
    grep -v "^ENC|$SRC_BN|$TARGET_FMT|" "$SDIR/.sg_meta" > "$SDIR/.sg_meta.tmp" 2>/dev/null
    mv "$SDIR/.sg_meta.tmp" "$SDIR/.sg_meta"
    printf 'ENC|%s|%s|%s\n' "$SRC_BN" "$TARGET_FMT" "$OUT_BN" >> "$SDIR/.sg_meta"
    log_msg "Convert OK: $OUT_BN ($SZ)"
    echo "OK: $OUT_BN ($SZ)"
    return 0
  else
    rm -f "$OUT"
    ERR_MSG=$(classify_ffmpeg_err)
    log_msg "Convert ERR: $SRC_BN -> $TARGET_FMT ($ERR_MSG)"
    echo "$ERR_MSG"
    return 1
  fi
}

combine_media() {
  SESS="$1"
  F1="$2"
  F2="$3"
  LAYOUT="$4"
  FMT="$5"

  FFMPEG=$(find_ffmpeg)
  [ -z "$FFMPEG" ] && echo "ERR: Termux ffmpeg not found" && return 1

  SDIR="$OUT_DIR/$SESS"
  SRC1="$SDIR/$F1"
  SRC2="$SDIR/$F2"
  [ ! -f "$SRC1" ] && echo "ERR: Source file missing or deleted ($F1)" && return 1
  [ ! -f "$SRC2" ] && echo "ERR: Source file missing or deleted ($F2)" && return 1

  DIM1=$(run_ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$SRC1" 2>/dev/null | head -n 1)
  DIM2=$(run_ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$SRC2" 2>/dev/null | head -n 1)
  W1=${DIM1%x*}; H1=${DIM1#*x}
  W2=${DIM2%x*}; H2=${DIM2#*x}
  [ -z "$W1" ] && W1=720
  [ -z "$H1" ] && H1=720
  [ -z "$W2" ] && W2=720
  [ -z "$H2" ] && H2=720

  if [ "$LAYOUT" = "vstack" ]; then
    TW="$W1"; [ "$W2" -gt "$TW" ] 2>/dev/null && TW="$W2"
    TW=$(( ((TW + 1) / 2) * 2 ))
    [ "$TW" -lt 2 ] && TW=720
    FILTER="[0:v]fps=30,scale=${TW}:-2:flags=lanczos,setsar=1[v0];[1:v]fps=30,scale=${TW}:-2:flags=lanczos,setsar=1[v1];[v0][v1]vstack=inputs=2[v]"
  else
    LAYOUT="hstack"
    TH="$H1"; [ "$H2" -gt "$TH" ] 2>/dev/null && TH="$H2"
    TH=$(( ((TH + 1) / 2) * 2 ))
    [ "$TH" -lt 2 ] && TH=720
    FILTER="[0:v]fps=30,scale=-2:${TH}:flags=lanczos,setsar=1[v0];[1:v]fps=30,scale=-2:${TH}:flags=lanczos,setsar=1[v1];[v0][v1]hstack=inputs=2[v]"
  fi

  STAMP=$(date '+%H%M%S')
  OUT_BN="combined_${LAYOUT}_${STAMP}.${FMT}"
  OUT="$SDIR/$OUT_BN"
  log_msg "Combining ($LAYOUT) $F1 + $F2 -> $OUT_BN"

  if [ "$FMT" = "webm" ]; then
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v vp9_mediacodec -b:v 12M -pix_fmt yuv420p "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v vp8_mediacodec -b:v 12M -pix_fmt yuv420p "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v libvpx-vp9 -deadline realtime -cpu-used 5 -row-mt 1 -tile-columns 2 -threads 4 -b:v 0 -crf 18 -pix_fmt yuv420p "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v libvpx -deadline realtime -cpu-used 5 -threads 4 -b:v 8M -pix_fmt yuv420p "$OUT" >> "$LOG_FILE" 2>&1
  elif [ "$FMT" = "mkv" ]; then
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v ffv1 -level 3 -pix_fmt bgr0 "$OUT" >> "$LOG_FILE" 2>&1
  else
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v libx265 -preset veryfast -crf 20 -tag:v hvc1 -pix_fmt yuv420p -movflags +faststart "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v hevc_mediacodec -b:v 8M -tag:v hvc1 -pix_fmt yuv420p -movflags +faststart "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p -movflags +faststart "$OUT" >> "$LOG_FILE" 2>&1 || \
    run_ffmpeg -y -i "$SRC1" -i "$SRC2" -filter_complex "$FILTER" -map "[v]" \
      -c:v h264_mediacodec -b:v 12M -pix_fmt yuv420p -movflags +faststart "$OUT" >> "$LOG_FILE" 2>&1
  fi

  if [ -f "$OUT" ] && [ -s "$OUT" ]; then
    SZ=$(ls -lh "$OUT" 2>/dev/null | awk '{print $5}')
    touch "$SDIR/.sg_meta"
    printf 'CMB|%s|%s|%s\n' "$OUT_BN" "$LAYOUT" "$FMT" >> "$SDIR/.sg_meta"
    log_msg "Combine OK: $OUT_BN ($SZ)"
    echo "OK: $OUT_BN ($SZ)"
    return 0
  else
    rm -f "$OUT"
    ERR_MSG=$(classify_ffmpeg_err)
    log_msg "Combine ERR: $LAYOUT -> $FMT ($ERR_MSG)"
    echo "$ERR_MSG"
    return 1
  fi
}


do_snap() {
  FMT="${1:-$(cat "$SNAP_FMT_FILE" 2>/dev/null)}"
  [ -z "$FMT" ] && FMT="webp"
  PKG=$(cat "$PKG_FILE" 2>/dev/null)
  [ -z "$PKG" ] && echo "ERR: No active capture" && return 1
  DUMP_DIR="/data/user/0/$PKG/files/sg_dump"
  [ -d "$DUMP_DIR" ] || DUMP_DIR="/data_mirror/data_ce/null/0/$PKG/files/sg_dump"
  [ -d "$DUMP_DIR" ] || DUMP_DIR="/data/user/0/$PKG/cache/sg_dump"
  touch "$DUMP_DIR/snap.flag"
  chmod 666 "$DUMP_DIR/snap.flag" 2>/dev/null
  sleep 0.5
  SNAP_DIR="$OUT_DIR/Screenshots"
  mkdir -p "$SNAP_DIR"
  COUNT=0
  for raw in "$DUMP_DIR"/snap_*.raw; do
    [ -f "$raw" ] || continue
    BN=$(basename "$raw" .raw)
    RES=$(echo "$BN" | awk -F_ '{print $2}')
    PIX=$(echo "$BN" | awk -F_ '{print $3}')
    [ -z "$PIX" ] && PIX="rgba"
    IMG_OUT="$SNAP_DIR/${BN}.${FMT}"
    if [ "$FMT" = "webp" ]; then
      run_ffmpeg -y -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$raw" -vf vflip -frames:v 1 -c:v libwebp -lossless 1 -q:v 100 "$IMG_OUT" >> "$LOG_FILE" 2>&1
    elif [ "$FMT" = "avif" ]; then
      run_ffmpeg -y -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$raw" -vf vflip -frames:v 1 -c:v libaom-av1 -crf 20 -still-picture 1 "$IMG_OUT" >> "$LOG_FILE" 2>&1 || \
      run_ffmpeg -y -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$raw" -vf vflip -frames:v 1 -c:v libwebp -lossless 1 -q:v 100 "${SNAP_DIR}/${BN}.webp" >> "$LOG_FILE" 2>&1
    elif [ "$FMT" = "jpg" ]; then
      run_ffmpeg -y -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$raw" -vf vflip -frames:v 1 -q:v 2 "$IMG_OUT" >> "$LOG_FILE" 2>&1
    else
      run_ffmpeg -y -f rawvideo -pixel_format "$PIX" -video_size "$RES" -i "$raw" -vf vflip -frames:v 1 "$IMG_OUT" >> "$LOG_FILE" 2>&1
    fi
    rm -f "$raw"
    [ -s "$IMG_OUT" ] || [ -s "${SNAP_DIR}/${BN}.webp" ] && COUNT=$((COUNT + 1))
  done
  # Fallback for webrtc_pkt / mediacodec modes: extract a clean frame from active bitstream(s)
  if [ "$COUNT" -eq 0 ]; then
    FF_BIN=$(find_ffmpeg)
    if [ -n "$FF_BIN" ]; then
      STAMP_S=$(date '+%Y%m%d_%H%M%S')
      SESS_D=$(cat "$SESSION_FILE" 2>/dev/null)
      for CAND_DIR in "/data/user/0/$PKG/files/sg_dump" "/data_mirror/data_ce/null/0/$PKG/files/sg_dump" "/data/user/0/$PKG/cache/sg_dump" "$SESS_D"; do
        [ -n "$CAND_DIR" ] && [ -d "$CAND_DIR" ] || continue
        for vf in "$CAND_DIR"/rtc_*.ivf "$CAND_DIR"/rtc_*.h264 "$CAND_DIR"/rtc_*.h265 "$CAND_DIR"/ndk_*.ivf "$CAND_DIR"/ndk_*.h264 "$CAND_DIR"/ndk_*.h265 "$CAND_DIR"/egl_*.mkv; do
          [ -s "$vf" ] || continue
          VBN=$(basename "$vf")
          VTAG="${VBN%.*}"
          IMG_OUT="$SNAP_DIR/snap_${VTAG}_${STAMP_S}.${FMT}"
          rm -f "$IMG_OUT"
          if [ "$FMT" = "webp" ]; then
            run_ffmpeg -y -v error -fflags +genpts -sseof -3 -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -c:v libwebp -lossless 1 -q:v 100 "$IMG_OUT" 2>>"$LOG_FILE" || run_ffmpeg -y -v error -fflags +genpts -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -c:v libwebp -lossless 1 -q:v 100 "$IMG_OUT" 2>>"$LOG_FILE" 
          elif [ "$FMT" = "avif" ]; then
            run_ffmpeg -y -v error -fflags +genpts -sseof -3 -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -c:v libaom-av1 -crf 20 -still-picture 1 "$IMG_OUT" >/dev/null 2>&1 ||             run_ffmpeg -y -v error -fflags +genpts -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -c:v libwebp -lossless 1 -q:v 100 "$SNAP_DIR/snap_${VTAG}_${STAMP_S}.webp" >/dev/null 2>&1
          elif [ "$FMT" = "jpg" ]; then
            run_ffmpeg -y -v error -fflags +genpts -sseof -3 -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -q:v 2 "$IMG_OUT" >/dev/null 2>&1 ||             run_ffmpeg -y -v error -fflags +genpts -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 -q:v 2 "$IMG_OUT" >/dev/null 2>&1
          else
            run_ffmpeg -y -v error -fflags +genpts -sseof -3 -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 "$IMG_OUT" >/dev/null 2>&1 ||             run_ffmpeg -y -v error -fflags +genpts -max_error_rate 1.0 -i "$vf" -map 0:v:0 -frames:v 1 "$IMG_OUT" >/dev/null 2>&1
          fi
          if [ -s "$IMG_OUT" ] || [ -s "$SNAP_DIR/snap_${VTAG}_${STAMP_S}.webp" ]; then
            COUNT=$((COUNT + 1))
          fi
        done
        [ "$COUNT" -gt 0 ] && break
      done
    fi
  fi
  if [ "$COUNT" -gt 0 ]; then
    log_msg "Screenshot saved ($COUNT $FMT) -> $SNAP_DIR"
    echo "OK: Saved $COUNT $FMT screenshot(s) to Screenshots/"
  else
    echo "ERR: No active video frame captured"
  fi
}

is_diag_enabled() {
  if [ ! -f "$DIAG_CFG_FILE" ]; then
    return 1
  fi
  V=$(cat "$DIAG_CFG_FILE" 2>/dev/null | tr -d '[:space:]')
  case "$V" in
    on|1|true|ON|TRUE) return 0 ;;
    *) return 1 ;;
  esac
}

diag_watch_loop() {
  D_DUMP="$1"
  D_PKG="$2"
  D_START=$(date '+%s')
  [ -d "$D_DUMP" ] || return 0
  HB_FILE="$D_DUMP/diag_sys_heartbeat.log"
  HB_N=0; TEL_S=""; AUD_S=""; NOT_S=""; TOP_S=""
  printf 'HB_START|%s|pkg=%s|pid=%s\n' "$(date '+%H:%M:%S')" "$D_PKG" "$$" >> "$HB_FILE"
  while [ -f "$DIAG_PID_FILE" ] && [ -f "$PID_FILE" ]; do
    NOW_S=$(date '+%s')
    ELAPSED=$((NOW_S - D_START))
    DIR_OK=0
    FILES_SUM="none"
    if [ -d "$D_DUMP" ]; then
      DIR_OK=1
      FILES_SUM=$(ls -l "$D_DUMP" 2>/dev/null | awk 'NR>1{printf "%s:%s,", $NF, $5}' | sed 's/,$//')
      [ -z "$FILES_SUM" ] && FILES_SUM="empty"
    fi
    ACT_PIDS=$(cat "$TARGET_PIDS_FILE" 2>/dev/null | tr '\n' ',')
    FRIDA_CNT=$(pgrep -f "$FRIDA_BIN" 2>/dev/null | wc -l | tr -d ' ')
    # v1.9.37: the dumpsys snapshots (esp. `activity activities`, which holds the WM lock)
    # run every 3rd beat (30 s) instead of every 10 s; the cheap file/pid sample stays at 10 s.
    HB_N=$((HB_N + 1))
    if [ $((HB_N % 3)) -eq 1 ]; then
    TEL_S=$(dumpsys telecom 2>/dev/null | grep -iE 'STATE_|ACTIVE|DIALING|RINGING|CONNECTING' | head -n 3 | tr '\n' ' ' | sed 's/  */ /g')
    AUD_S=$(dumpsys audio 2>/dev/null | grep -iE 'mMode[:=]|mode=|IN_COMMUNICATION' | head -n 2 | tr '\n' ' ' | sed 's/  */ /g')
    NOT_S=$(dumpsys notification --noredact 2>/dev/null | grep -E "category=call|CallStyle|Ongoing call|Video call|Voice call|$D_PKG" | head -n 3 | tr '\n' ' ' | sed 's/  */ /g')
    TOP_S=$(dumpsys activity activities 2>/dev/null | grep -iE 'topResumedActivity|mResumedActivity|ResumedActivity:' | head -n 2 | tr '\n' ' ' | sed 's/  */ /g')
    fi
    printf '[%s] +%ss dir=%d frida=%s pids=%s files=%s | tel=%s | aud=%s | top=%s | notif=%s\n'       "$(date '+%H:%M:%S')" "$ELAPSED" "$DIR_OK" "$FRIDA_CNT" "${ACT_PIDS:-none}" "$FILES_SUM"       "${TEL_S:-none}" "${AUD_S:-none}" "${TOP_S:-none}" "${NOT_S:-none}" >> "$HB_FILE"
    sleep 10
  done
  printf 'HB_END|%s\n' "$(date '+%H:%M:%S')" >> "$HB_FILE"
}

auto_watch_loop() {
  AUTO_TMP="/data/local/tmp/stream_grabber.auto.tmp"
  IDLE_STREAK=0
  SAW_CALL=0
  auto_log "=== Auto-Capture watcher active (PID=$$) ==="
  auto_log "Diag audio: $(dumpsys audio 2>/dev/null | grep -iE 'mMode[:=]|mode[:=]|IN_COMM|CALL' | head -n 4 | tr '\n' ' ')"
  auto_log "Diag telecom: $(dumpsys telecom 2>/dev/null | grep -iE 'Call |STATE_|ACTIVE|DIALING|RINGING|orca' | head -n 4 | tr '\n' ' ')"
  while [ -f "$AUTO_PID_FILE" ]; do
    CFG=$(cat "$AUTO_CFG_FILE" 2>/dev/null)
    TARGET_P=${CFG%%|*}
    TARGET_M=${CFG#*|}
    [ -z "$TARGET_P" ] && TARGET_P="com.facebook.orca"
    [ -z "$TARGET_M" ] && TARGET_M="webrtc_pkt"

    # Respect in-progress shutdown so Auto-Capture never races stop()
    if is_stopping; then
      sleep 2
      continue
    fi

    # v1.9.37: poll interval is tunable (/data/local/tmp/stream_grabber.auto.interval, 3-60 s,
    # default 8). Each dumpsys is a heavy system_server call, so do the cheap checks first.
    POLL_S=$(cat /data/local/tmp/stream_grabber.auto.interval 2>/dev/null)
    case "$POLL_S" in ''|*[!0-9]*) POLL_S=8 ;; esac
    [ "$POLL_S" -lt 3 ] && POLL_S=3
    [ "$POLL_S" -gt 60 ] && POLL_S=60

    TARGET_UP=0
    [ -n "$(pkg_pids "$TARGET_P")" ] && TARGET_UP=1
    RUNNING_CAP=0
    frida_running && RUNNING_CAP=1

    IN_CALL=0
    CALL_SRC=""
    CALL_HIT=""
    # Nothing to start (target not running) and nothing to stop (no capture) => skip every dumpsys.
    if [ "$TARGET_UP" -eq 1 ] || [ "$RUNNING_CAP" -eq 1 ]; then
      CALL_RE_T="STATE_ACTIVE|STATE_DIALING|STATE_RINGING|ACTIVE|DIALING|RINGING|CONNECTING"
      CALL_RE_N="category=call|CallStyle|Ongoing call|Video call|Voice call"
      CALL_RE_A="MODE_IN_COMMUNICATION|IN_COMMUNICATION|mode=3|mMode[:=] ?3"
      TELECOM_OUT=$(dumpsys telecom 2>/dev/null)
      if printf '%s' "$TELECOM_OUT" | grep -q "$TARGET_P" && printf '%s' "$TELECOM_OUT" | grep -qiE "$CALL_RE_T"; then
        IN_CALL=1; CALL_SRC="telecom"
        CALL_HIT=$(printf '%s' "$TELECOM_OUT" | grep -iEm1 "$CALL_RE_T" | cut -c1-160)
      else
        NOTIF_OUT=$(dumpsys notification --noredact 2>/dev/null)
        if printf '%s' "$NOTIF_OUT" | grep -q "$TARGET_P" && printf '%s' "$NOTIF_OUT" | grep -qiE "$CALL_RE_N"; then
          IN_CALL=1; CALL_SRC="notification"
          CALL_HIT=$(printf '%s' "$NOTIF_OUT" | grep -iEm1 "$CALL_RE_N" | cut -c1-160)
        else
          AUDIO_OUT=$(dumpsys audio 2>/dev/null)
          if printf '%s' "$AUDIO_OUT" | grep -qiE "$CALL_RE_A"; then
            IN_CALL=1; CALL_SRC="audio"
            CALL_HIT=$(printf '%s' "$AUDIO_OUT" | grep -iEm1 "$CALL_RE_A" | cut -c1-160)
          fi
        fi
      fi
      TELECOM_OUT=""; NOTIF_OUT=""; AUDIO_OUT=""   # release the (large) buffers
    fi

    [ "$IN_CALL" -eq 1 ] && SAW_CALL=1
    if [ "$IN_CALL" -eq 1 ] && [ "$RUNNING_CAP" -eq 0 ]; then
      IDLE_STREAK=0
      if [ "$TARGET_UP" -eq 1 ]; then
        auto_log "Triggering via $CALL_SRC ($TARGET_P [$TARGET_M]) matched: $CALL_HIT"
        # v1.9.37: output goes to a file, never a pipe, so a leaked child can't block this loop
        sh "$MODDIR/bin/capture.sh" start "$TARGET_P" "$TARGET_M" >"$AUTO_TMP" 2>&1 </dev/null
        START_RES=$(cat "$AUTO_TMP" 2>/dev/null)
        auto_log "start result: $START_RES"
      fi
    elif [ "$IN_CALL" -eq 0 ] && [ "$RUNNING_CAP" -eq 1 ]; then
      ST_TS=$(cat "$START_FILE" 2>/dev/null)
      NOW_S=$(date '+%s')
      case "$ST_TS" in ''|*[!0-9]*) ST_TS="$NOW_S" ;; esac
      CAP_AGE=$((NOW_S - ST_TS))
      if [ "$CAP_AGE" -lt 60 ] || [ "$SAW_CALL" -eq 0 ]; then
        IDLE_STREAK=0
      else
        IDLE_STREAK=$((IDLE_STREAK + 1))
        if [ "$IDLE_STREAK" -ge 3 ]; then
          auto_log "Call ended (age=${CAP_AGE}s); stopping capture..."
          sh "$MODDIR/bin/capture.sh" stop >"$AUTO_TMP" 2>&1 </dev/null
          STOP_RES=$(cat "$AUTO_TMP" 2>/dev/null)
          auto_log "stop result: $STOP_RES"
          IDLE_STREAK=0
          SAW_CALL=0
        fi
      fi
    elif [ "$RUNNING_CAP" -eq 0 ] && [ -f "$PID_FILE" ]; then
      auto_log "Target/injector exited; finalizing session..."
      sh "$MODDIR/bin/capture.sh" stop >"$AUTO_TMP" 2>&1 </dev/null
      STOP_RES=$(cat "$AUTO_TMP" 2>/dev/null)
      auto_log "stop result: $STOP_RES"
      IDLE_STREAK=0
    else
      IDLE_STREAK=0
    fi
    # poll faster while a capture is live so the end of the call is noticed promptly
    if [ "$RUNNING_CAP" -eq 1 ]; then sleep 4; else sleep "$POLL_S"; fi
  done
  auto_log "=== Auto-Capture watcher stopped ==="
}

# Disk guard: stop the capture before /data fills up (raw modes can write GB/min).
capture_guard() {
  GUARD_MB=$(cat "$DISK_GUARD_FILE" 2>/dev/null)
  case "$GUARD_MB" in
    0) return 0 ;;
    ''|*[!0-9]*)
      GUARD_LIM="$MIN_FREE_KB"
      case "$1" in egl|anw) GUARD_LIM="$MIN_FREE_RAW_KB" ;; esac
      ;;
    *) GUARD_LIM=$((GUARD_MB * 1024)) ;;
  esac
  while [ -f "$PID_FILE" ]; do
    FREE_KB=$(df -k /data 2>/dev/null | tail -n 1 | awk '{print $(NF-2)}')
    case "$FREE_KB" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$FREE_KB" -lt "$GUARD_LIM" ]; then
          FREE_MB=$((FREE_KB / 1024))
          LIM_MB=$((GUARD_LIM / 1024))
          echo "Disk Guard stopped capture: only ${FREE_MB} MB free on /data (limit: ${LIM_MB} MB)" > "$NOTICE_FILE"
          log_msg "DISK GUARD: only ${FREE_KB}KB free on /data (limit: ${GUARD_LIM}KB); stopping capture"
          bg_run sh "$MODDIR/bin/capture.sh" stop   # detached: stop reaps this guard
          return 0
        fi
        ;;
    esac
    sleep 5
  done
}

watch_vol_snap() {
  LAST_T=0
  VOL_DEV=$(getevent -pl 2>/dev/null | awk '/^add device/{d=$4} /KEY_VOLUMEDOWN/{print d; exit}')
  [ -n "$VOL_DEV" ] && [ ! -e "$VOL_DEV" ] && VOL_DEV=""
  getevent -l $VOL_DEV 2>/dev/null | while read -r LINE; do
    [ -f "$PID_FILE" ] || break
    case "$LINE" in
      *KEY_VOLUMEDOWN*DOWN*)
        NOW_T=$(date '+%s')
        if [ $((NOW_T - LAST_T)) -le 1 ]; then
          do_snap >/dev/null 2>&1 &
          LAST_T=0
        else
          LAST_T="$NOW_T"
        fi
        ;;
    esac
  done
}

case "$1" in
  start)
    PKG="$2"
    MODE="${3:-webrtc_pkt}"
    DIRECT_ARG="${4:-direct}"
    DIAG_ARG="${5:-}"
    USE_DIRECT_JS="true"
    [ "$DIRECT_ARG" = "processed" ] || [ "$DIRECT_ARG" = "0" ] || [ "$DIRECT_ARG" = "false" ] && USE_DIRECT_JS="false"

    [ -z "$PKG" ] && echo "ERR: No package specified" && exit 1
    if is_stopping; then
      SMSG="$(stop_step_msg)"
      echo "ERR: Still saving previous session (${SMSG:-please wait})"
      exit 1
    fi
    if [ ! -x "$MODDIR/bin/frida-inject" ]; then
      echo "ERR: Missing $MODDIR/bin/frida-inject"
      exit 1
    fi

    # v1.9.37: only touch OUR injector, and clean up the previous session's helpers first.
    pkill -f "$FRIDA_BIN" 2>/dev/null
    rm -f "$PID_FILE"
    reap_helpers
    kill_encoders
    rm -f "$LOG_FILE" "$NOTICE_FILE"

    # Cancel any previous armed waiter
    if [ -f "$WAIT_PID_FILE" ]; then
      kill "$(cat "$WAIT_PID_FILE")" 2>/dev/null
      rm -f "$WAIT_PID_FILE"
    fi

    PIDS=$(pkg_pids "$PKG")
    if [ -z "$PIDS" ]; then
      log_msg "Armed Start waiter for $PKG [$MODE] (waiting for app to open...)"
      echo "$PKG" > "$PKG_FILE"
      echo "pending" > "$WAIT_PID_FILE"   # v1.9.37: exists before the loop starts (was racy)
      (
        W_T0=$(date '+%s')
        while [ -f "$WAIT_PID_FILE" ]; do
          if [ $(( $(date '+%s') - W_T0 )) -gt "$WAIT_MAX_S" ]; then
            log_msg "Armed Start waiter timed out for $PKG"
            echo "Capture waiter timed out waiting for $PKG to open" > "$NOTICE_FILE"
            rm -f "$WAIT_PID_FILE"
            exit 0
          fi
          WP=$(pkg_pids "$PKG")
          if [ -n "$WP" ]; then
            rm -f "$WAIT_PID_FILE"
            log_msg "App detected ($PKG PID=$WP) — starting capture now!"
            sh "$MODDIR/bin/capture.sh" start "$PKG" "$MODE" "$DIRECT_ARG" "$DIAG_ARG" >/dev/null 2>&1
            exit 0
          fi
          sleep 3
        done
      ) </dev/null >/dev/null 2>&1 &
      echo $! > "$WAIT_PID_FILE"
      echo "OK: WAITING for $PKG [$MODE] (will attach automatically)"
      exit 0
    fi

    # v1.9.37: only inject into processes that have the library this mode hooks mapped.
    FPIDS=$(filter_pids_for_mode "$MODE" $PIDS)
    if [ -z "$FPIDS" ]; then
      log_msg "No $PKG process has the libraries needed for mode=$MODE yet; injecting into all matches"
      FPIDS="$PIDS"
    fi
    PIDS="$FPIDS"
    if [ "$MODE" = "egl" ] && [ -z "$(find_ffmpeg)" ]; then
      echo "ERR: EGL mode needs Termux ffmpeg (raw dump would fill storage). Run: pkg install ffmpeg"
      exit 1
    fi

    LABEL=$(app_label "$PKG")
    STAMP=$(date '+%Y-%m-%d_%H-%M-%S')
    SESSION_DIR="$OUT_DIR/${LABEL}_${STAMP}"
    mkdir -p "$SESSION_DIR"
    : > "$SESSION_DIR/.sg_meta"
    echo "$SESSION_DIR" > "$SESSION_FILE"
    date '+%s' > "$START_FILE"

    FFMPEG=$(find_ffmpeg)
    USE_FIFO="false"
    [ -n "$FFMPEG" ] && USE_FIFO="true"

    log_msg "=== START CAPTURE ($(get_version)): $PKG ($LABEL) [mode=$MODE fifo=$USE_FIFO direct=$USE_DIRECT_JS] ==="
    log_msg "Session folder: $SESSION_DIR"
    log_msg "FFmpeg: ${FFMPEG:-NONE}"
    log_msg "SELinux: $(getenforce 2>/dev/null || echo unknown)"
    echo "$PIDS" > "$TARGET_PIDS_FILE"
    log_msg "Matched PIDs: $(echo $PIDS | tr '\n' ' ')"

    rescue_orphaned_dump "$PKG"
    LEFTOVER=0
    for _LD in "/data/user/0/$PKG/files/sg_dump" "/data_mirror/data_ce/null/0/$PKG/files/sg_dump" "/data/user/0/$PKG/cache/sg_dump"; do
      [ -d "$_LD" ] || continue
      for _LF in "$_LD"/*.h264 "$_LD"/*.h265 "$_LD"/*.ivf "$_LD"/*.ogg "$_LD"/*.raw; do
        [ -s "$_LF" ] && LEFTOVER=1 && break
      done
    done
    if [ "$LEFTOVER" -eq 0 ]; then
      rm -rf "/data/user/0/$PKG/files/sg_dump" "/data_mirror/data_ce/null/0/$PKG/files/sg_dump" "/data/user/0/$PKG/cache/sg_dump" 2>/dev/null
    else
      log_msg "WARN: Kept existing sg_dump (unrescued media files remain); aborting wipe"
    fi
    CACHE_BASE="/data/user/0/$PKG/files"
    [ -d "$CACHE_BASE" ] || mkdir -p "$CACHE_BASE"
    CACHE_DUMP="$CACHE_BASE/sg_dump"
    mkdir -p "$CACHE_DUMP"
    chmod 777 "$CACHE_DUMP"
    if [ -d "$CACHE_BASE" ]; then
      APP_OWNER=$(stat -c '%u:%g' "$CACHE_BASE" 2>/dev/null)
      [ -n "$APP_OWNER" ] && chown "$APP_OWNER" "$CACHE_DUMP" 2>/dev/null
      chcon --reference="$CACHE_BASE" "$CACHE_DUMP" 2>/dev/null
    fi

    DIAG_ARG="${5:-}"
    if [ "$DIAG_ARG" = "on" ] || [ "$DIAG_ARG" = "1" ] || [ "$DIAG_ARG" = "true" ]; then
      ENABLE_DIAG_JS="true"
      echo "on" > "$DIAG_CFG_FILE"
    elif [ "$DIAG_ARG" = "off" ] || [ "$DIAG_ARG" = "0" ] || [ "$DIAG_ARG" = "false" ]; then
      ENABLE_DIAG_JS="false"
      echo "off" > "$DIAG_CFG_FILE"
    elif is_diag_enabled; then
      ENABLE_DIAG_JS="true"
    else
      ENABLE_DIAG_JS="false"
    fi
    log_msg "Full Diagnostics: $ENABLE_DIAG_JS"

    TMP_JS="/data/local/tmp/sg_active.js"
    printf 'const TARGET_PKG = "%s";\nconst CAPTURE_MODE = "%s";\nconst STREAM_FIFO = %s;\nconst USE_DIRECT_FEED = %s;\nconst ENABLE_DIAG = %s;\n' \
      "$PKG" "$MODE" "$USE_FIFO" "$USE_DIRECT_JS" "$ENABLE_DIAG_JS" > "$TMP_JS"
    cat "$MODDIR/bin/hook.js" >> "$TMP_JS"
    chmod 644 "$TMP_JS"

    echo "$PKG" > "$PKG_FILE"
    : > "$PID_FILE"

    if [ "$USE_FIFO" = "true" ] && { [ "$MODE" = "egl" ] || [ "$MODE" = "webrtc_pkt" ]; }; then
      watch_fifos "$PKG" "$SESSION_DIR" >/dev/null 2>&1 </dev/null &
      echo $! > "$WATCHER_PID_FILE"
    fi
    # v1.9.37: detach stdio (a held-open stdout pipe blocked the Auto-Capture loop's $(...) forever)
    watch_vol_snap >/dev/null 2>&1 </dev/null &
    echo $! > "$VOL_PID_FILE"
    capture_guard "$MODE" >/dev/null 2>&1 </dev/null &
    echo $! > "$GUARD_PID_FILE"

    if [ "$ENABLE_DIAG_JS" = "true" ]; then
      echo "starting" > "$DIAG_PID_FILE"
      diag_watch_loop "$CACHE_DUMP" "$PKG" </dev/null >/dev/null 2>&1 &
      echo $! > "$DIAG_PID_FILE"
    else
      rm -f "$DIAG_PID_FILE" 2>/dev/null
    fi

    for P in $PIDS; do
      log_msg "Launching frida-inject on PID $P..."
      if command -v setsid >/dev/null 2>&1; then
        setsid "$MODDIR/bin/frida-inject" -p "$P" -s "$TMP_JS" </dev/null >> "$LOG_FILE" 2>&1 &
      else
        nohup "$MODDIR/bin/frida-inject" -p "$P" -s "$TMP_JS" </dev/null >> "$LOG_FILE" 2>&1 &
      fi
      echo $! >> "$PID_FILE"
    done

    sleep 1
    ALIVE=0
    for FP in $(cat "$PID_FILE" 2>/dev/null); do
      kill -0 "$FP" 2>/dev/null && ALIVE=$((ALIVE + 1))
    done
    log_msg "Active frida-inject processes: $ALIVE"
    echo "OK: $(basename "$SESSION_DIR") [$MODE] (injectors: $ALIVE)"
    ;;
  stop)
    if [ -f "$DIAG_PID_FILE" ]; then
      kill "$(cat "$DIAG_PID_FILE")" 2>/dev/null
      rm -f "$DIAG_PID_FILE"
    fi
    if [ -f "$WAIT_PID_FILE" ]; then
      kill "$(cat "$WAIT_PID_FILE")" 2>/dev/null
      rm -f "$WAIT_PID_FILE"
      if [ ! -f "$PID_FILE" ]; then
        log_msg "=== CANCELLED ARMED WAITER ==="
        echo "STOPPED: Cancelled waiting"
        exit 0
      fi
    fi
    if is_stopping; then
      SMSG="$(stop_step_msg)"
      echo "STOPPING: Already saving (${SMSG:-please wait})"
      exit 0
    fi
    trap 'rm -f "$STOP_LOCK_FILE"' EXIT
    set_stop_step "=== STOP CAPTURE ==="
    rm -f "$PID_FILE" "$START_FILE"
    if [ -f "$WATCHER_PID_FILE" ]; then
      WPID="$(cat "$WATCHER_PID_FILE" 2>/dev/null)"
      set_stop_step "Stopping watcher (PID $WPID)..."
      kill "$WPID" 2>/dev/null
      rm -f "$WATCHER_PID_FILE"
    fi

    set_stop_step "Stopping injector & hooks..."
    # v1.9.37: give the injector time to unload hooks cleanly (SIGINT), only SIGKILL as a last
    # resort, and only OUR frida-inject (the old code killed any frida-inject after 1.2 s).
    pkill -INT -f "$FRIDA_BIN" 2>/dev/null
    for i in $(seq 1 24); do
      frida_running || break
      sleep 0.25
    done
    if frida_running; then
      log_msg "frida-inject did not exit after SIGINT; killing"
      pkill -9 -f "$FRIDA_BIN" 2>/dev/null
    fi
    reap_helpers

    set_stop_step "Waiting for encoders to finish..."
    for i in $(seq 1 8); do
      STILL=0
      for FP in $(cat "$FFMPEG_PIDS_FILE" 2>/dev/null); do
        kill -0 "$FP" 2>/dev/null && STILL=$((STILL + 1))
      done
      [ "$STILL" -eq 0 ] && break
      sleep 0.5
    done
    kill_encoders   # anything still blocked on a FIFO whose writer never closed

    PKG=$(cat "$PKG_FILE" 2>/dev/null)
    SESSION_DIR=$(cat "$SESSION_FILE" 2>/dev/null)
    [ -z "$SESSION_DIR" ] && SESSION_DIR="$OUT_DIR/Capture_$(date '+%Y-%m-%d_%H-%M-%S')"
    mkdir -p "$SESSION_DIR"
    set_stop_step "Moving captured files to session folder..."

    MOVED_CNT=0
    CANDIDATES="/data/user/0/$PKG/files/sg_dump /data_mirror/data_ce/null/0/$PKG/files/sg_dump /data/user/0/$PKG/cache/sg_dump /data_mirror/data_ce/null/0/$PKG/cache/sg_dump /data/data/$PKG/cache"
    for TP in $(cat "$TARGET_PIDS_FILE" 2>/dev/null); do
      [ -d "/proc/$TP" ] && CANDIDATES="$CANDIDATES /proc/$TP/root/data/user/0/$PKG/files/sg_dump /proc/$TP/root/data/user/0/$PKG/cache/sg_dump"
    done
    for D in $CANDIDATES; do
      [ -n "$PKG" ] && [ -d "$D" ] || continue
      log_msg "Stop step 4: scanning $D"
      for f in "$D"/*.raw "$D"/*.h264 "$D"/*.pts "$D"/*.h265 "$D"/*.ivf "$D"/*.bin "$D"/*.ogg "$D"/*.pcm "$D"/sg_timing.log "$D"/probe_symbols.log "$D"/diag_detail.log "$D"/diag_heartbeat.log "$D"/diag_sys_heartbeat.log "$D"/diag_hook_heartbeat.log; do
        [ -f "$f" ] || continue
        BN_M=$(basename "$f")
        if mv "$f" "$SESSION_DIR/"; then
          MOVED_CNT=$((MOVED_CNT + 1))
          log_msg "Moved $BN_M -> $(basename "$SESSION_DIR")/"
        else
          log_msg "ERR moving $f -> $SESSION_DIR/"
        fi
      done
      rm -f "$D"/*.fifo "$D"/*.lock 2>/dev/null
    done

    set_stop_step "Finalizing audio tracks & session..."
    merge_lr_audio "$SESSION_DIR"
    assign_roles_to_meta "$SESSION_DIR"
    remux_raw_to_mkv "$SESSION_DIR"
    MEDIA_CNT=$(ls "$SESSION_DIR" 2>/dev/null | grep -vE "^(\.sg_meta|stream_grabber\.log|stream_grabber\.auto\.log|sg_timing\.log|probe_symbols\.log|diag_detail\.log|diag_heartbeat\.log|diag_sys_heartbeat\.log|diag_hook_heartbeat\.log|.*\.pts)$" | wc -l)
    if [ "${MEDIA_CNT:-0}" -eq 0 ] && [ ! -s "$SESSION_DIR/.sg_meta" ]; then
      log_msg "Note: No media files captured in $(basename "$SESSION_DIR")"
    fi
    log_msg "STOPPED: Session saved -> $(basename "$SESSION_DIR") (moved=$MOVED_CNT media=$MEDIA_CNT)"
    cp "$LOG_FILE" "$SESSION_DIR/stream_grabber.log" 2>/dev/null
    if is_diag_enabled && [ -s "$AUTO_LOG_FILE" ]; then cp "$AUTO_LOG_FILE" "$SESSION_DIR/stream_grabber.auto.log" 2>/dev/null; fi
    echo "STOPPED: Session saved -> $(basename "$SESSION_DIR")"
    ;;
  combine)
    SESS="$2"; F1="$3"; F2="$4"; LAYOUT="${5:-hstack}"; FMT="${6:-mp4}"
    case "$SESS/$F1/$F2" in
      *..*) echo "ERR: Invalid path" && exit 1 ;;
    esac
    case "$FMT" in
      mp4|webm|mkv) ;;
      *) echo "ERR: Format must be mp4, webm, or mkv" && exit 1 ;;
    esac
    combine_media "$SESS" "$F1" "$F2" "$LAYOUT" "$FMT"
    ;;
  tag)
    SESS="$2"; FNAME="$3"; ROLE="$4"
    case "$SESS/$FNAME" in
      *..*) echo "ERR: Invalid path" && exit 1 ;;
    esac
    META="$OUT_DIR/$SESS/.sg_meta"
    [ -f "$META" ] || exit 1
    grep -v "^SRC|$FNAME|" "$META" > "$META.tmp" 2>/dev/null
    printf 'SRC|%s|%s\n' "$FNAME" "$ROLE" >> "$META.tmp"
    mv "$META.tmp" "$META"
    echo "OK"
    ;;
  snap)
    do_snap "$2"
    ;;
  setsnap)
    echo "$2" > "$SNAP_FMT_FILE"
    echo "OK"
    ;;
  setdiskguard)
    VAL="$2"
    case "$VAL" in
      0)
        echo "0" > "$DISK_GUARD_FILE"
        echo "OK"
        ;;
      ''|*[!0-9]*)
        echo "ERR: invalid limit"
        ;;
      *)
        echo "$VAL" > "$DISK_GUARD_FILE"
        echo "OK"
        ;;
    esac
    ;;
  auto)
    ACT="$2"; PKG_A="${3:-com.facebook.orca}"; MODE_A="${4:-webrtc_pkt}"
    if [ "$ACT" = "on" ]; then
      printf '%s|%s\n' "$PKG_A" "$MODE_A" > "$AUTO_CFG_FILE"
      if [ -f "$AUTO_PID_FILE" ] && kill -0 "$(cat "$AUTO_PID_FILE" 2>/dev/null)" 2>/dev/null; then
        auto_log "Config updated -> $PKG_A [$MODE_A]"
        echo "OK: Auto-Capture updated ($PKG_A [$MODE_A])"
      else
        : > "$AUTO_LOG_FILE"
        echo "1" > "/data/local/tmp/stream_grabber.auto.on"
        echo "pending" > "$AUTO_PID_FILE"
        bg_run sh "$MODDIR/bin/capture.sh" _autoloop
        echo $! > "$AUTO_PID_FILE"
        sleep 0.3
        if kill -0 "$(cat "$AUTO_PID_FILE" 2>/dev/null)" 2>/dev/null; then
          echo "OK: Auto-Capture enabled ($PKG_A [$MODE_A])"
        else
          rm -f "$AUTO_PID_FILE"
          echo "ERR: Auto-Capture watcher failed to start"
        fi
      fi
    else
      if [ -f "$AUTO_PID_FILE" ]; then
        kill "$(cat "$AUTO_PID_FILE" 2>/dev/null)" 2>/dev/null
      fi
      rm -f "$AUTO_PID_FILE" "/data/local/tmp/stream_grabber.auto.on"
      auto_log "Disabled via UI"
      echo "OK: Auto-Capture disabled"
    fi
    ;;
  auto_status)
    if [ -f "$AUTO_PID_FILE" ] && kill -0 "$(cat "$AUTO_PID_FILE" 2>/dev/null)" 2>/dev/null; then
      CFG=$(cat "$AUTO_CFG_FILE" 2>/dev/null)
      echo "ON|$(cat "$AUTO_PID_FILE")|${CFG}"
    else
      rm -f "$AUTO_PID_FILE" 2>/dev/null
      echo "OFF"
    fi
    ;;
  _autoloop)
    auto_watch_loop
    ;;
  diag)
    DSTATE="${2:-on}"
    if [ "$DSTATE" = "off" ] || [ "$DSTATE" = "0" ] || [ "$DSTATE" = "false" ]; then
      echo "off" > "$DIAG_CFG_FILE"
      echo "OK: Full Diagnostics OFF"
    else
      echo "on" > "$DIAG_CFG_FILE"
      echo "OK: Full Diagnostics ON"
    fi
    ;;
  diag_status)
    if is_diag_enabled; then
      echo "ON"
    else
      echo "OFF"
    fi
    ;;
  vibrate)
    do_vibrate "${2:-25}"
    ;;
  encoders)
    list_encoders_line
    ;;
  remux_bg)
    REL="$2"
    FMT="$3"
    case "$REL" in
      *..*) echo "ERR: Invalid path" && exit 1 ;;
    esac
    case "$FMT" in
      mp4|webm|mkv) ;;
      *) echo "ERR: Format must be mp4, webm, or mkv" && exit 1 ;;
    esac
    SRC="$OUT_DIR/$REL"
    [ ! -f "$SRC" ] && echo "ERR: Source file missing or deleted" && exit 1
    SESS=$(dirname "$REL")
    FNAME=$(basename "$REL")
    JOB_KEY=$(printf '%s__%s__%s' "$SESS" "$FNAME" "$FMT" | tr -cd 'A-Za-z0-9._-')
    META_F="$JOBS_DIR/${JOB_KEY}.meta"
    PROG_F="$JOBS_DIR/${JOB_KEY}.prog"
    if [ -f "$META_F" ] && grep -q "|RUNNING|" "$META_F" 2>/dev/null; then
      echo "OK: RUNNING|$JOB_KEY"
      exit 0
    fi
    TOTAL_US=$(get_total_us "$SRC")
    : > "$PROG_F"
    NOW_TS=$(date '+%s')
    printf '%s|%s|%s|%s|RUNNING|Starting...|%s
' "$SESS" "$FNAME" "$FMT" "$TOTAL_US" "$NOW_TS" > "$META_F"
    do_vibrate 18
    bg_run sh "$MODDIR/bin/capture.sh" _run_remux "$REL" "$FMT" "$JOB_KEY"
    echo $! > "$JOBS_DIR/${JOB_KEY}.pid"
    echo "OK: STARTED|$JOB_KEY"
    ;;
  _run_remux)
    REL="$2"; FMT="$3"; JOB_KEY="$4"
    META_F="$JOBS_DIR/${JOB_KEY}.meta"
    PROG_F="$JOBS_DIR/${JOB_KEY}.prog"
    SESS=$(dirname "$REL")
    FNAME=$(basename "$REL")
    TOTAL_US=$(awk -F'|' '{print $4; exit}' "$META_F" 2>/dev/null)
    OUT_RES=$(convert_media "$OUT_DIR/$REL" "$FMT" "$PROG_F")
    RC=$?
    NOW_TS=$(date '+%s')
    CLEAN_RES=$(printf '%s' "$OUT_RES" | tr '|' '/' | tr '
' ' ')
    if [ "$RC" -eq 0 ]; then
      printf '%s|%s|%s|%s|DONE|%s|%s
' "$SESS" "$FNAME" "$FMT" "$TOTAL_US" "$CLEAN_RES" "$NOW_TS" > "$META_F"
      do_vibrate 45
    else
      printf '%s|%s|%s|%s|ERR|%s|%s
' "$SESS" "$FNAME" "$FMT" "$TOTAL_US" "$CLEAN_RES" "$NOW_TS" > "$META_F"
      do_vibrate 80
    fi
    ;;
  jobs)
    NOW_TS=$(date '+%s')
    for MF in "$JOBS_DIR"/*.meta; do
      [ -f "$MF" ] || continue
      JK=$(basename "$MF" .meta)
      PF="$JOBS_DIR/${JK}.prog"
      LINE=$(head -n 1 "$MF")
      SESS=$(printf '%s' "$LINE" | awk -F'|' '{print $1}')
      FNAME=$(printf '%s' "$LINE" | awk -F'|' '{print $2}')
      FMT=$(printf '%s' "$LINE" | awk -F'|' '{print $3}')
      TOTAL_US=$(printf '%s' "$LINE" | awk -F'|' '{print $4}')
      STATE=$(printf '%s' "$LINE" | awk -F'|' '{print $5}')
      MSG=$(printf '%s' "$LINE" | awk -F'|' '{print $6}')
      TS=$(printf '%s' "$LINE" | awk -F'|' '{print $7}')
      PCT=0
      if [ "$STATE" = "DONE" ]; then
        PCT=100
      elif [ "$STATE" = "RUNNING" ]; then
        PID_F="$JOBS_DIR/${JK}.pid"
        if [ -f "$PID_F" ] && [ $((NOW_TS - TS)) -gt 2 ]; then
          JPID=$(cat "$PID_F" 2>/dev/null)
          if [ -n "$JPID" ] && ! kill -0 "$JPID" 2>/dev/null; then
            STATE="ERR"
            MSG="ERR: Encode exited unexpectedly (check Logs tab)"
            printf '%s|%s|%s|%s|ERR|%s|%s\n' "$SESS" "$FNAME" "$FMT" "$TOTAL_US" "$MSG" "$NOW_TS" > "$MF"
            rm -f "$PID_F"
          fi
        fi
        CUR_US=$(tail -n 40 "$PF" 2>/dev/null | grep -E '^out_time_us=[0-9]+' | tail -n 1 | cut -d= -f2)
        [ -z "$CUR_US" ] && CUR_US=0
        if [ -n "$TOTAL_US" ] && [ "$TOTAL_US" -gt 0 ] 2>/dev/null; then
          PCT=$(awk -v c="$CUR_US" -v t="$TOTAL_US" 'BEGIN{p=int((c*100)/t); if(p<1)p=1; if(p>99)p=99; print p}')
        else
          # Honest indeterminate state when duration is unknown (no fake curve)
          PCT=-1
        fi
        if tail -n 8 "$PF" 2>/dev/null | grep -q '^progress=end' && [ "$PCT" -ge 95 ] 2>/dev/null; then
          PCT=99
        fi
      fi
      printf 'JOB|%s|%s|%s|%s|%s|%s|%s
' "$JK" "$SESS" "$FNAME" "$FMT" "$PCT" "$STATE" "$MSG"
      if [ "$STATE" != "RUNNING" ] && [ $((NOW_TS - TS)) -gt 12 ]; then
        rm -f "$MF" "$PF" "$JOBS_DIR/${JK}.pid"
      fi
    done
    ;;
  remux)
    REL="$2"
    FMT="$3"
    case "$REL" in
      *..*) echo "ERR: Invalid path" && exit 1 ;;
    esac
    case "$FMT" in
      mp4|webm|mkv) ;;
      *) echo "ERR: Format must be mp4, webm, or mkv" && exit 1 ;;
    esac
    convert_media "$OUT_DIR/$REL" "$FMT"
    ;;
  delete)
    REL="$2"
    case "$REL" in
      *..*) echo "ERR: Invalid path" && exit 1 ;;
    esac
    TARGET="$OUT_DIR/$REL"
    if [ -f "$TARGET" ]; then
      rm -f "$TARGET"
      echo "Deleted source stream"
    else
      echo "ERR: File not found"
    fi
    ;;
  resolve_tiktok)
    for P in com.ss.android.ugc.trill com.zhiliaoapp.musically; do
      if ps -ef | grep -v grep | grep -q "$P"; then
        echo "$P"
        exit 0
      fi
    done
    for P in com.ss.android.ugc.trill com.zhiliaoapp.musically; do
      if pm path "$P" >/dev/null 2>&1; then
        echo "$P"
        exit 0
      fi
    done
    echo "com.zhiliaoapp.musically"
    ;;
  apps)
    for P in com.facebook.orca com.instagram.android com.whatsapp jp.naver.line.android com.discord org.telegram.messenger com.google.android.apps.tachyon us.zoom.videomeet com.zhiliaoapp.musically com.ss.android.ugc.trill; do
      if ps -ef | grep -v grep | grep -q "$P"; then
        echo "$P"
      fi
    done
    ;;
  logs)
    if [ -f "$LOG_FILE" ]; then
      tail -n 150 "$LOG_FILE"
    else
      echo "No log file yet ($LOG_FILE)."
    fi
    ;;
  clearlog)
    : > "$LOG_FILE"
    echo "Log cleared."
    ;;
  status_v2)
    A_ST="OFF"
    if [ -f "$AUTO_PID_FILE" ] && kill -0 "$(cat "$AUTO_PID_FILE" 2>/dev/null)" 2>/dev/null; then
      A_ST="ON"
    fi
    D_ST="OFF"
    is_diag_enabled && D_ST="ON"
    echo "META|${A_ST}|${D_ST}"
    if [ -s "$NOTICE_FILE" ]; then
      echo "NOTICE|$(head -n 1 "$NOTICE_FILE" | tr '|' ' ')"
      rm -f "$NOTICE_FILE"
    fi
    exec sh "$MODDIR/bin/capture.sh" status
    ;;
  status)
    VER=$(get_version)
    FFMPEG_BIN=$(find_ffmpeg)
    FF_TYPE="NONE"
    if [ -n "$FFMPEG_BIN" ]; then
      case "$FFMPEG_BIN" in
        *com.termux*) FF_TYPE="TERMUX" ;;
        *) FF_TYPE="LOCAL" ;;
      esac
    fi

    ELAPSED="0"
    if [ -f "$START_FILE" ]; then
      NOW=$(date '+%s')
      ST=$(cat "$START_FILE" 2>/dev/null)
      [ -n "$ST" ] && ELAPSED=$((NOW - ST))
    fi

    SESS_NAME=$(basename "$(cat "$SESSION_FILE" 2>/dev/null)" 2>/dev/null)
    SESS_SIZE="0K"
    ST_PKG=$(cat "$PKG_FILE" 2>/dev/null)
    TOT_KB=0
    if [ -n "$SESS_NAME" ] && [ -d "$OUT_DIR/$SESS_NAME" ]; then
      K1=$(du -sk "$OUT_DIR/$SESS_NAME" 2>/dev/null | awk '{print $1}')
      [ -n "$K1" ] && TOT_KB=$((TOT_KB + K1))
    fi
    if [ -n "$ST_PKG" ] && [ -d "/data/user/0/$ST_PKG/files/sg_dump" ]; then
      K2=$(du -sk "/data/user/0/$ST_PKG/files/sg_dump" 2>/dev/null | awk '{print $1}')
      [ -n "$K2" ] && TOT_KB=$((TOT_KB + K2))
    fi
    if [ "$TOT_KB" -ge 1024 ]; then
      SESS_SIZE=$(awk -v k="$TOT_KB" 'BEGIN{printf "%.1fM", k/1024}')
    else
      SESS_SIZE="${TOT_KB}K"
    fi

    SNIP=$(tail -n 2 "$LOG_FILE" 2>/dev/null | tr '\n' ' ')
    if is_stopping; then
      SMSG="$(stop_step_msg)"
      echo "STOPPING|0|$FF_TYPE|$SESS_SIZE|$SESS_NAME|$VER|$SMSG"
    elif frida_running; then
      echo "RUNNING|$ELAPSED|$FF_TYPE|$SESS_SIZE|$SESS_NAME|$VER|$SNIP"
    elif [ -f "$WAIT_PID_FILE" ] && kill -0 "$(cat "$WAIT_PID_FILE" 2>/dev/null)" 2>/dev/null; then
      echo "WAITING|0|$FF_TYPE|$SESS_SIZE|$SESS_NAME|$VER|$SNIP"
    else
      echo "IDLE|0|$FF_TYPE|$SESS_SIZE|$SESS_NAME|$VER|$SNIP"
    fi
    ;;
  list)
    remux_missing_mkv_all >/dev/null 2>&1 &
    frida_running || rescue_orphaned_dump
    NOW_EP=$(date '+%s')
    for d in $(ls -d "$OUT_DIR"/*/ 2>/dev/null | sort -r); do
      d=${d%/}; DNAME=${d##*/}
      ensure_session_meta "$d" || continue
      META="$d/.sg_meta"

      APP_NAME=${DNAME%%_*}
      REST=${DNAME#*_}
      DATE_PART=${REST%%_*}
      TIME_PART=$(echo "${REST#*_}" | tr '-' ':')
      SESS_EP=$(date -d "$DATE_PART $TIME_PART" '+%s' 2>/dev/null || echo 0)

      ls -lh "$d" 2>/dev/null | awk -v dname="$DNAME" -v app="$APP_NAME" -v sep="$SESS_EP" -v sdate="$DATE_PART $TIME_PART" -v nowep="$NOW_EP" -v meta="$META" '
        NR > 1 && NF >= 8 {
          sz = $5
          fname = $NF
          sizes[fname] = sz
        }
        END {
          missing = 0
          src_n = 0
          cmb_n = 0
          while ((getline line < meta) > 0) {
            split(line, a, "|")
            if (a[1] == "ENC") {
              if (a[4] in sizes) {
                enc[a[2] "|" a[3]] = a[4]
                encsz[a[2] "|" a[3]] = sizes[a[4]]
              }
            } else if (a[1] == "SRC") {
              src_n++
              src_fn[src_n] = a[2]
              src_role[src_n] = a[3]
              if (!(a[2] in sizes)) missing++
            } else if (a[1] == "CMB") {
              if (a[2] in sizes) {
                cmb_n++
                cmb_line[cmb_n] = "CMB|" dname "|" a[2] "|" a[3] "|" a[4] "|" sizes[a[2]]
              }
            }
          }
          close(meta)
          if (src_n == 0) exit
          printf "SESS|%s|%s|%s|%s|%d|%s\n", dname, app, sep, sdate, missing, nowep
          for (i = 1; i <= src_n; i++) {
            fn = src_fn[i]
            ex = (fn in sizes) ? 1 : 0
            sz = ex ? sizes[fn] : "0B"
            split(fn, fp, "_")
            res = fp[2]
            if (fp[1] == "rtc" && (fp[2] == "out" || fp[2] == "in") && fp[3] != "") res = toupper(fp[3])
            else if (fp[1] == "rtc" && fp[2] == "stg" && fp[4] != "") res = toupper(fp[4])
            else if (fp[1] == "audio" && (fp[2] == "l" || fp[2] == "r")) res = toupper(fp[2])
            m_out = ((fn "|mp4") in enc) ? enc[fn "|mp4"] : ""
            m_sz  = ((fn "|mp4") in encsz) ? encsz[fn "|mp4"] : ""
            w_out = ((fn "|webm") in enc) ? enc[fn "|webm"] : ""
            w_sz  = ((fn "|webm") in encsz) ? encsz[fn "|webm"] : ""
            printf "SRC|%s|%s|%s|%s|%s|%d|%s|%s|%s|%s\n", dname, fn, sz, src_role[i], res, ex, m_out, m_sz, w_out, w_sz
          }
          for (i = 1; i <= cmb_n; i++) print cmb_line[i]
        }
      '
    done
    ;;
esac
