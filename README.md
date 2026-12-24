Project StreamCapture

Easily capture direct video streams on your Android device with an intuitive web UI.

Description:
Project StreamCapture provides a user-friendly Apache web interface for capturing direct video streams from your Android device. It's ideal for recording video calls, separating user and partner feeds in their original format. Supported applications include Messenger, WhatsApp, and TikTok Live. Please note: ffmpeg must be installed via Termux for this application to function.

Features:
*   Apache Web UI for easy stream capture.
*   Captures user and partner video feeds separately.
*   Preserves original video stream format.
*   Supports popular applications like Messenger, WhatsApp, and TikTok Live.

Installation:
```bash
# Install through Termux
pkg update && pkg upgrade
pkg install ffmpeg apache2
```

Quick start / Usage:
1.  Ensure ffmpeg is installed via Termux.
2.  Navigate to your project directory in Termux.
3.  Start the Apache server:
    ```bash
    apachectl start
    ```
4.  Access the web UI by opening `http://localhost:8080` in your Android device's browser.
5.  Follow the on-screen instructions to select and capture your desired video streams.

Configuration:
Refer to the `apache2.conf` file within the Termux installation for Apache server configuration. Specific StreamCapture configurations will be managed through the web interface.

Contributing:
We welcome contributions to Project StreamCapture! Please see our [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on how to get involved.

License:
[MIT License](LICENSE)