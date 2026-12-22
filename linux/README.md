# ScreenLink for Linux

A Linux app that talks to the macOS ScreenLink app in both directions. It uses the same
protocol: TCP port 5599, H.264 video, Bonjour service `_screenlink._tcp`, and the
`SLNK1` broadcast on UDP 5600.

## Requirements

- Python 3 (3.8 or newer)
- GTK 3 and GStreamer 1.0 with Python bindings (PyGObject)
- GStreamer plugins: base, good (ximagesrc), ugly (x264enc), libav (avdec_h264)
- Optional: `avahi-utils` for Bonjour listing (`avahi-publish-service`, `avahi-browse`).
  Without it, receivers are still found through the broadcast.

On Ubuntu 24.04 / Debian 12+:

```bash
sudo apt install python3 python3-gi python3-gi-cairo gir1.2-gtk-3.0 \
  gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0 \
  gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
  gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-libav \
  gstreamer1.0-gtk3 avahi-utils
```

On Fedora, install the same set with `dnf`: `python3-gobject`, `gtk3`, the GStreamer 1.0
plugins (base, good, bad, ugly, libav) and their GObject typelibs, plus `avahi-tools`.
Package names differ between Fedora releases.

GTK 4 desktops: this app uses GTK 3, so install `gtk3` (and `gir1.2-gtk-3.0` on
Debian/Ubuntu) even if the desktop itself is GTK 4.

## Run

```bash
python3 linux/screenlink.py            # chooser window: pick a receiver, or start receiving
python3 linux/screenlink.py --receive  # receive a screen; the pairing code is shown
python3 linux/screenlink.py --send 192.168.1.20 --code 1234
python3 linux/screenlink.py --list     # list receivers on the network
```

Use the same pairing code as on the Mac receiver (or enter the Linux receiver's code in
the Mac app). Headless receiver: `--receive --headless`.

## Screen capture

- **X11:** `ximagesrc` captures the primary monitor. `show-pointer=false` keeps the arrow
  out of the video; the pointer travels on the control channel, like the Mac app.
- **Wayland:** set `--capture pipewire` (auto when only Wayland is present). PipeWire asks
  for screen permission through the desktop portal. Global pointer position is not
  available on Wayland, so the remote pointer is not sent there.
- `--capture test` sends `videotestsrc` instead of the screen (for testing).
- Set `SCREENLINK_ENCODER` to replace the encoder chain (default `x264enc`).
