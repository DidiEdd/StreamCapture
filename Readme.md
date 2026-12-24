&lt;div align=&quot;center&quot;&gt;

&lt;img src=&quot;./docs/banner.jpg&quot; alt=&quot;StreamCapture Banner&quot; width=&quot;100%&quot; /&gt;

&lt;h1&gt;StreamCapture&lt;/h1&gt;

&lt;p&gt;
  &lt;strong&gt;Lossless, crash-safe direct video &amp;amp; audio stream capture for Android video calls and live broadcasts.&lt;/strong&gt;
&lt;/p&gt;

&lt;p&gt;
  &lt;a href=&quot;https://github.com/&quot;&gt;
    &lt;img src=&quot;https://img.shields.io/badge/Version-v1.9.48-10b981?style=for-the-badge&quot; alt=&quot;Version v1.9.48&quot; /&gt;
  &lt;/a&gt;
  &lt;img src=&quot;https://img.shields.io/badge/Platform-Android%20%7C%20APatch-0ea5e9?style=for-the-badge&amp;logo=android&amp;logoColor=white&quot; alt=&quot;Android APatch&quot; /&gt;
  &lt;img src=&quot;https://img.shields.io/badge/Frida-17.24.2-f59e0b?style=for-the-badge&quot; alt=&quot;Frida 17.24.2&quot; /&gt;
  &lt;img src=&quot;https://img.shields.io/badge/FFmpeg-Termux-22c55e?style=for-the-badge&amp;logo=ffmpeg&amp;logoColor=white&quot; alt=&quot;Termux FFmpeg&quot; /&gt;
  &lt;img src=&quot;https://img.shields.io/badge/Tests-68%2F68%20Passing-10b981?style=for-the-badge&quot; alt=&quot;Tests 68/68 Passing&quot; /&gt;
&lt;/p&gt;

&lt;p&gt;
  &lt;a href=&quot;#-features&quot;&gt;Features&lt;/a&gt; •
  &lt;a href=&quot;#-how-it-works&quot;&gt;How It Works&lt;/a&gt; •
  &lt;a href=&quot;#-supported-apps&quot;&gt;Supported Apps&lt;/a&gt; •
  &lt;a href=&quot;#-installation&quot;&gt;Installation&lt;/a&gt; •
  &lt;a href=&quot;#-usage&quot;&gt;Usage&lt;/a&gt; •
  &lt;a href=&quot;#-project-structure&quot;&gt;Structure&lt;/a&gt; •
  &lt;a href=&quot;#-testing&quot;&gt;Testing&lt;/a&gt;
&lt;/p&gt;

&lt;/div&gt;

---

## Overview

**StreamCapture** is a root **APatch** module with a built-in mobile WebUI that captures video call and live stream media **directly from native codec pipelines** instead of screen recording.

No status bars, no floating buttons, no cropping, no double-compression — just the original compressed bitstream (AV1, HEVC, H.264, VP8/VP9, and Opus) written safely to disk during capture and automatically stream-copied into clean, seekable containers when you stop.

---

## ✨ Features

| Category | What You Get |
| --- | --- |
| **Direct Native Capture** | Hooks native C/C++ codec and renderer entry points (`libdav1d.so`, `libstagefright.so`, `libmediandk.so`, `libopus_mlow.so`, `libcluster.so`) via bundled `frida-inject` `17.24.2` |
| **Crash-Safe Containers** | Records raw `.ivf` / `.h264` / `.h265` / `.ogg` live with frequent flushes, then auto-remuxes to **lossless `.mkv`** (`-c:v copy`) on stop, orphan rescue, or Sessions reload |
| **Smart Format Export** | One-tap **`To MP4`** (instant stream copy for H.264/HEVC with `hvc1` tag) and **`To WebM`** (stream copy for AV1/VP8/VP9/Opus), highlighted with a subtle 5-second golden pulse (paused automatically off-tab, hidden, or while encoding) |
| **Dual-Track Audio** | Separates incoming partner audio (`audio_l_partner.ogg`) and outgoing mic audio (`audio_r_mic.ogg`) for clean stereo/dual-channel review |
| **Orphan Rescue & Guards** | Never wipes `sg_dump` if media files remain; auto-rescues orphaned captures even after a crash or reboot; trims truncated trailing IVF frames before remuxing |
| **Configurable Disk Guard** | Snapping slider in Settings (**Off / 100 MB / 200 MB / 500 MB / 1 GB / 1.5 GB**, default **200 MB**) with live `NOTICE\|` toast alerts if a capture stops early |
| **Instant Screenshots** | Dedicated **Screenshot** button (and volume-key trigger) capturing clean WebP frames straight into `/sdcard/StreamCapture/Screenshots/` |
| **Built-In Diagnostics** | Optional **Full Diagnostics** toggle (default OFF) capturing non-truncated symbol dumps (`APP_MODS` prioritized first), hook heartbeats, and system call-state logs |
| **Persistent WebUI** | Remembers your active tab, app preset, package name, capture mode, **Direct Feed / Compressed Feed** toggle, and settings across APatch switches |

---

## 🧠 How It Works

&lt;div align=&quot;center&quot;&gt;
  &lt;img src=&quot;./docs/architecture.jpg&quot; alt=&quot;StreamCapture Architecture Diagram&quot; width=&quot;100%&quot; /&gt;
&lt;/div&gt;

1. **Process & Module Discovery:** `capture.sh` matches the target app's active PIDs, filters against `/proc/<pid>/maps` for the selected mode's required libraries, and injects `bin/hook.js` using `frida-inject`.
2. **Crash-Safe Live Capture:** Native hooks write raw compressed frames directly to `/data/user/0/<pkg>/files/sg_dump/` with periodic flushes and wall-clock `START\|` / `LAST\|` markers in `sg_timing.log`.
3. **Resilient Finalization:** On stop (or recovery on next reload), `capture.sh` moves all files to `/sdcard/StreamCapture/<App>_<YYYY-MM-DD_HH-MM-SS>/`, trims any incomplete trailing IVF frame, pairs L/R audio tracks, and auto-remuxes raw video streams to `.mkv` using `-c:v copy`.
4. **One-Tap Export in WebUI:** Convert any session track directly to `.mp4` or `.webm` with honest progress/indeterminate status indicators (`MP4...` / `WebM...`).

---

## 📱 Supported Apps

| App | Package | Default Mode | Capture Pipeline |
| --- | --- | --- | --- |
| **WhatsApp** | `com.whatsapp` | `mediacodec` | Incoming AV1 via `libdav1d.so!dav1d_send_data` (`rtc_in_av1_*.ivf` → `.mkv`) + dual-track Opus/MLow via `libopus_mlow.so` (`audio_l_partner.ogg` / `audio_r_mic.ogg`) |
| **TikTok Live** | `com.zhiliaoapp.musically` / `com.ss.android.ugc.trill` | `mediacodec` | Native C++ `libstagefright.so!MediaCodec::queueInputBuffer` (`ABuffer*` indirection, `RefBase::decStrong` leak-free) → `.h264` / `.h265` → `.mkv` / `.mp4` |
| **Messenger** | `com.facebook.orca` | `webrtc_pkt` | Direct WebRTC encoded streams (`libcluster.so` / `libandromeda.so`) + Opus audio |
| **Instagram / LINE / Discord / Telegram / Meet / Zoom** | Preset / Custom | `webrtc_pkt` / `egl` / `anw` | Configurable per-app preset with automatic `[RUNNING]` badge detection |

---

## ⚙️ Capture Modes

| Mode | Best For | Output |
| --- | --- | --- |
| **`webrtc_pkt`** | WebRTC-based video calls (Messenger, etc.) | Direct encoded AV1/H.264 + Opus |
| **`mediacodec`** | TikTok Live & WhatsApp | Native Stagefright HEVC/H.264, WhatsApp `dav1d` AV1 + `libopus_mlow.so` |
| **`egl`** | Fallback for GL-rendered feeds | Raw RGBA frames via `eglSwapBuffers` / `glReadPixels` |
| **`anw`** | Fallback for `ANativeWindow` surfaces | Raw RGBA frames (capped at 15 fps) |
| **`probe`** | Researching new/unsupported apps | Non-intrusive symbol & hook heartbeat diagnostics |

---

## 📦 Installation

### Requirements
- Rooted **Android** device (arm64, tested on Pixel 8a / Android 16) with **APatch**
- **[Termux](https://www.google.com/search?q=https%3A%2F%2Ftermux.dev%2F)** with `ffmpeg` installed (`pkg install ffmpeg`)
- Sufficient free storage on `/data` and `/sdcard`

### Steps
1. Download the latest release zip: **`StreamCapture_v1.9.48.zip`**.
2. Open **APatch** → **Modules** → **Install from storage** → select the zip.
3. Reboot your device.
4. Open **APatch** → **Modules** → **StreamCapture** → tap the **WebUI** button.
5. Confirm the header badge shows **`TERMUX`** (green) and **`v1.9.48`**.

---

## 🚀 Usage

### Capture Tab
- Pick an app preset (e.g., **WhatsApp**, **TikTok**, **Messenger**) or **Custom** package name.
- Choose a capture mode (auto-suggested per app, never overwritten by background auto-scan on reload).
- Toggle **Direct Feed** / **Compressed Feed** depending on your preferred capture source.
- Tap **Start** — if the call hasn't started yet, StreamCapture arms a background waiter (`WAITING`) and attaches automatically when the target process appears.
- Tap **Screenshot** anytime during a live capture to save a clean WebP frame.
- Tap **Stop** when done — files are moved, truncated trailing frames are trimmed, and raw video is auto-remuxed to `.mkv`.

### Sessions Tab
- Browse all saved sessions sorted chronologically, with color-coded role tags (**Partner's Feed**, **Your Direct Feed**, **Your Processed Feed**, **Screen / UI**).
- Tap the glowing gold export button (**`To MP4`** for H.264/HEVC, **`To WebM`** for AV1/VP8/VP9/Opus) for the optimal lossless/copy container.
- Originals (`.ivf`, `.h264`, `.h265`) are never deleted automatically so you always stay in control.

### Settings Modal
- **Disk Guard:** Off / 100 MB / 200 MB / 500 MB / 1 GB / 1.5 GB
- **Auto-Capture:** Automatically watch and capture calls in the background (persists across reboots via `service.sh`)
- **Screenshot Format:** WebP (lossless) / PNG / JPEG
- **Date Format:** Relative (`5m ago`) or absolute timestamp

### Output Layout

```text
/sdcard/StreamCapture/
├── Screenshots/
│   └── snap_2026-12-21_08-06-11.webp
└── WhatsApp_2026-12-21_08-03-31/
    ├── rtc_in_av1_1797804254.ivf        # Crash-safe raw AV1 stream
    ├── rtc_in_av1_1797804254.mkv        # Auto-remuxed lossless Matroska (-c:v copy)
    ├── audio_l_partner.ogg              # Incoming partner audio (Left)
    ├── audio_r_mic.ogg                  # Outgoing mic audio (Right)
    ├── sg_timing.log                    # Per-track START/LAST wall-clock sync markers
    ├── stream_grabber.log               # Full capture & remux log
    └── .sg_meta                         # Session metadata & user role tags
```

---

## 🗂 Project Structure

```text
stream_grabber/
├── module.prop             # APatch module metadata (id, name, version, versionCode)
├── customize.sh            # Installer script & permission setup
├── service.sh              # Boot service (restores Auto-Capture watcher if enabled)
├── bin/
│   ├── capture.sh          # Orchestration, PID/maps filter, rescue, IVF trim, FFmpeg remux
│   ├── hook.js             # Frida 17 native hooks (AV1, HEVC, H.264, Opus, EGL, ANW, diagnostics)
│   └── frida-inject        # Bundled arm64 frida-inject binary (17.24.2)
├── webroot/
│   └── index.html          # Single-file APatch WebUI (Capture, Sessions, Logs, Settings)
└── docs/
    ├── banner.jpg          # Repository hero banner
    └── architecture.jpg    # Capture pipeline diagram
```

---

## 🧪 Testing

The module ships with an automated regression test suite covering syntax, version consistency, shell logic, WebUI state/localStorage, Frida JS helpers, and smoke encodes:

```bash
python3 stream_grabber_tests/run_tests.py
```

Latest verified result: **`PASS=68 FAIL=0 SKIP=0`** (~3.2s total).

---

## 🛟 Troubleshooting

- **Header badge shows `NO FF`:** Open Termux and run `pkg install ffmpeg`, then reopen the WebUI.
- **Capture stopped immediately with Disk Guard toast:** Free space on `/data` or adjust the **Disk Guard** slider in Settings.
- **Mid-call capture produced no video (`media=0`):** Video codecs like AV1/HEVC/H.264 require a keyframe (`OBU_SEQUENCE_HEADER` / SPS) to start decoding cleanly. Start capture before the call connects, or have the sender briefly toggle their camera.
- **Unrescued files after a sudden crash/reboot:** Opening the **Sessions** tab automatically triggers `rescue_orphaned_dump` even if the PID file was cleared.

---

&lt;div align=&quot;center&quot;&gt;
  &lt;sub&gt;Built for personal, local-only archival on devices you own and control. Always respect privacy and applicable recording laws in your jurisdiction.&lt;/sub&gt;
&lt;/div&gt;
