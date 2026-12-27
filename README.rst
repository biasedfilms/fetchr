fetchr
======

A native video and audio downloader for Mac.

.. image:: Assets/fetchr.png
   :width: 636px
   :alt: fetchr on macOS, showing a saved video in History

Install
-------

Runs on macOS 14 or later on Apple Silicon and Intel.

**Install from source.** Build on macOS 15.6 or later with Xcode 26.3 or newer
and `Homebrew <https://brew.sh/>`_.
Clone or download this repository, then run these commands in the source folder.

.. code-block:: sh

   brew install yt-dlp ffmpeg
   ./Scripts/build-local.sh
   open dist/fetchr-local/fetchr.app

If you installed the media tools another way, locate them under
**Settings → Tools**.

Use
---

1. Paste or drop a video or playlist link. Press **Return** or click **Add Link**.
2. Pick **Original**, **Compatible MP4**, or **Audio**. Review the available
   tracks and choose where to save.
3. Click **Download**. Find the file in **Downloads**, or reveal it from
   **History**.

**⌘L** focuses the link field. **Space** previews a selected history item.
Closing the window leaves your queue running.

Your library stays on your Mac. Clipboard suggestions and notifications
are off by default. Use links you have permission to download.

By Mikael Kalesaran. MIT licensed. Uses separately installed yt-dlp and FFmpeg.
