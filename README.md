# StreamCapture

Easily capture direct video streams on your Android device with an intuitive web UI.

# Description:
StreamCapture is a root module that provides a user-friendly webUI interface for capturing direct video streams from your Android device. It's ideal for recording video calls, separating user and partner feeds in their original format. Supported applications include Messenger, WhatsApp, and TikTok Live. Please note: ffmpeg must be installed via Termux for this application to function.

# Features:
*   Web UI for easy stream capture.
*   Captures user and partner video feeds separately.
*   Preserves original video stream format and size.
*   Supports popular applications like Messenger, WhatsApp, and TikTok Live.

# Benefits:
*   Maintain access to the original frames of your video streams
*   Avoid additional compression artifacts
*   Avoid inflated video sizes from screen recording

# Installation:
```bash
# Install through Termux
pkg update && pkg upgrade
pkg install ffmpeg
```
Open your root manager and flash the module zip (release binary includes required `frida-inject`)

# Quick start / Usage:
1.  Ensure ffmpeg is installed via Termux.
2.  Open the WebUI in your root manager.
3.  "Start capture" for your video stream BEFORE initiating the call.
4.   Some apps only support recording from the very first frame.
5.  "Stop" when you are done recording.


# Configuration:
Ummm honestly just ask AI to explain this module to you I don't have time to write this all out from mobile


# License:
[MIT License](LICENSE)
