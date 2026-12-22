#!/usr/bin/env python3
"""ScreenLink for Linux — send or receive a screen on the local network.

It speaks the same protocol as the macOS ScreenLink app (TCP port 5599, Bonjour service
_screenlink._tcp, SLNK1 broadcast discovery on UDP 5600), so Linux and Mac machines can
share screens in either direction.

  screenlink.py                     open the chooser window (send or receive)
  screenlink.py --receive           receive a screen (pairing code shown)
  screenlink.py --send HOST         send this screen to a Mac or Linux receiver
  screenlink.py --list              list receivers found on the network
"""
import argparse
import os
import random
import signal
import socket
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import screenlink_wire as wire  # noqa: E402
from screenlink_discovery import browse_receivers  # noqa: E402


def log(msg):
    sys.stderr.write(f"[{time.strftime('%H:%M:%S')}] {msg}\n")
    sys.stderr.flush()


def random_code():
    return f"{random.randint(1000, 9999)}"


def parse_size(text):
    try:
        w, h = text.lower().split("x")
        w, h = int(w), int(h)
        if w > 0 and h > 0:
            return w, h
    except (ValueError, AttributeError):
        pass
    raise argparse.ArgumentTypeError("size must look like 1920x1080")


# MARK: Headless modes

def run_receive(args):
    from screenlink_receiver import Receiver
    import gi
    from gi.repository import GLib
    code = "" if args.no_code else (args.code if args.code is not None else random_code())
    size = args.size if args.size else None
    recv = Receiver(code=code, name=args.name, headless=args.headless,
                    fullscreen=args.fullscreen, port=args.port, size=size, log=log)
    try:
        recv.start()
    except RuntimeError as e:
        log(f"receiver: {e}")
        return 1
    if code:
        print(f"Pairing code: {code}", flush=True)
    else:
        print("Pairing code: off", flush=True)
    print(f"Listening on port {args.port} ({recv.info.sizeText})", flush=True)
    loop = GLib.MainLoop()

    def quit_(*_a):
        loop.quit()

    signal.signal(signal.SIGINT, quit_)
    signal.signal(signal.SIGTERM, quit_)
    recv.on_closed = loop.quit
    try:
        loop.run()
    finally:
        recv.stop()
    return 0


def run_send(args):
    from screenlink_sender import Sender, monitor_region
    import gi
    from gi.repository import GLib
    code = "" if args.no_code else (args.code or "")
    region = None if args.capture == "test" else monitor_region()
    sender = Sender(args.send, port=args.port, code=code, name=args.name, size=args.size,
                    bitrate=int(args.bitrate * 1_000_000), fps=args.fps,
                    capture=args.capture, region=region, log=log)
    loop = GLib.MainLoop()
    result = {"error": None}

    def on_state(active, message):
        log(f"sender: {'streaming' if active else 'stopped'} — {message}")
        if not active:
            result["error"] = message if not sender._stopping or not sender._authorized.is_set() else None
            loop.quit()

    def on_stats(s):
        log(f"sender: {s['fps']} fps · {s['mbps']:.1f} Mb/s")

    sender.on_state = on_state
    sender.on_stats = on_stats
    sender.on_latency = lambda ms: None

    def worker():
        try:
            sender.start()
        except RuntimeError as e:
            result["error"] = str(e)
            log(f"sender: {e}")
            GLib.idle_add(loop.quit)

    threading.Thread(target=worker, daemon=True).start()

    def quit_(*_a):
        sender.stop()
        loop.quit()

    signal.signal(signal.SIGINT, quit_)
    signal.signal(signal.SIGTERM, quit_)
    loop.run()
    sender.stop()
    return 1 if result["error"] else 0


def run_list(args):
    found = browse_receivers(timeout=1.5)
    if not found:
        print("No receivers found.")
        return 1
    for r in found:
        info = wire.PeerInfo.from_txt(r.get("txt") or {})
        extra = f" ({info.sizeText})" if info and info.known else ""
        print(f"{r['name']}{extra} — {r['host']}:{r.get('port', wire.SERVICE_PORT)}")
    return 0


# MARK: GUI chooser

def run_gui(args):
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gdk, GLib, Gtk
    from screenlink_receiver import Receiver
    from screenlink_sender import Sender, monitor_region

    class Chooser:
        def __init__(self):
            self.receivers = []
            self.sender = None
            self.receiver = None
            self.receiving = False
            self._browsing = True

            self.win = Gtk.Window(title="ScreenLink")
            self.win.set_default_size(560, 520)
            self.win.set_position(Gtk.WindowPosition.CENTER)
            self.win.connect("destroy", self._on_destroy)
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
            for side in ("start", "end", "top", "bottom"):
                getattr(box, f"set_margin_{side}")(16)
            self.win.add(box)

            heading = Gtk.Label()
            heading.set_markup("<b>ScreenLink</b> — share a screen on the local network")
            heading.set_xalign(0)
            box.pack_start(heading, False, False, 0)

            # -- Send section
            send_frame = Gtk.Label(label="Send this screen")
            send_frame.set_xalign(0)
            box.pack_start(send_frame, False, False, 0)
            self.listbox = Gtk.ListBox()
            self.listbox.set_selection_mode(Gtk.SelectionMode.SINGLE)
            sw = Gtk.ScrolledWindow()
            sw.set_min_content_height(180)
            sw.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            sw.add(self.listbox)
            box.pack_start(sw, True, True, 0)

            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
            self.code_entry = Gtk.Entry()
            self.code_entry.set_placeholder_text("Pairing code (if required)")
            self.code_entry.set_width_chars(16)
            row.pack_start(self.code_entry, False, False, 0)
            self.send_btn = Gtk.Button(label="Send to selected")
            self.send_btn.connect("clicked", self._on_send)
            row.pack_start(self.send_btn, False, False, 0)
            self.stop_btn = Gtk.Button(label="Stop sending")
            self.stop_btn.set_sensitive(False)
            self.stop_btn.connect("clicked", self._on_stop_send)
            row.pack_start(self.stop_btn, False, False, 0)
            box.pack_start(row, False, False, 0)

            box.pack_start(Gtk.Separator(), False, False, 4)

            # -- Receive section
            recv_label = Gtk.Label(label="Receive on this Linux machine")
            recv_label.set_xalign(0)
            box.pack_start(recv_label, False, False, 0)
            rrow = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
            rrow.pack_start(Gtk.Label(label="Pairing code:"), False, False, 0)
            self.recv_code = Gtk.Entry()
            self.recv_code.set_text(random_code())
            self.recv_code.set_width_chars(6)
            self.recv_code.set_max_length(16)
            rrow.pack_start(self.recv_code, False, False, 0)
            self.require_code = Gtk.CheckButton(label="Require pairing code")
            self.require_code.set_active(True)
            rrow.pack_start(self.require_code, False, False, 0)
            self.recv_btn = Gtk.Button(label="Start receiver")
            self.recv_btn.connect("clicked", self._on_receive)
            rrow.pack_start(self.recv_btn, False, False, 0)
            box.pack_start(rrow, False, False, 0)

            self.status = Gtk.Label(label="Looking for receivers…")
            self.status.set_xalign(0)
            self.status.set_line_wrap(True)
            box.pack_start(self.status, False, False, 0)

            self.win.show_all()
            self.send_btn.set_sensitive(False)

            threading.Thread(target=self._browse_loop, daemon=True).start()
            GLib.timeout_add(1500, self._refresh_receivers)

        # -- browsing
        def _browse_loop(self):
            while self._browsing:
                try:
                    found = browse_receivers(timeout=1.2)
                except Exception as e:
                    log(f"browse error: {e}")
                    found = []
                GLib.idle_add(self._set_receivers, found)
                time.sleep(1.5)

        def _set_receivers(self, found):
            if not self._browsing:
                return False
            key = [(r["name"], r["host"], r.get("port", wire.SERVICE_PORT)) for r in found]
            if key != [(r["name"], r["host"], r.get("port", wire.SERVICE_PORT))
                       for r in self.receivers]:
                self.receivers = found
                selected = self._selected_index()
                for child in self.listbox.get_children():
                    self.listbox.remove(child)
                for r in found:
                    info = wire.PeerInfo.from_txt(r.get("txt") or {})
                    size = f" · {info.sizeText}" if info and info.known else ""
                    label = Gtk.Label(label=f"{r['name']}{size}  ({r['host']})")
                    label.set_xalign(0)
                    label.set_margin_top(6)
                    label.set_margin_bottom(6)
                    label.set_margin_start(8)
                    self.listbox.add(label)
                self.listbox.show_all()
                rows = self.listbox.get_children()
                if rows:
                    self.listbox.select_row(rows[min(max(selected, 0), len(rows) - 1)])
            if found:
                self.status.set_text(f"{len(found)} receiver(s) found")
            elif self.sender is None:
                self.status.set_text("No receivers found yet — make sure ScreenLink is running on the other Mac.")
            self.send_btn.set_sensitive(bool(found) and self.sender is None)
            return False

        def _refresh_receivers(self):
            return self._browsing

        def _selected_index(self):
            row = self.listbox.get_selected_row()
            if row is None:
                return 0
            return self.listbox.get_children().index(row)

        # -- sending
        def _on_send(self, _btn):
            if self.sender is not None:
                return
            idx = self._selected_index()
            if idx < 0 or idx >= len(self.receivers):
                return
            target = self.receivers[idx]
            code = self.code_entry.get_text().strip()
            sender = Sender(target["host"], port=target.get("port", wire.SERVICE_PORT),
                            code=code, name=args.name,
                            bitrate=int(args.bitrate * 1_000_000), fps=args.fps,
                            capture=args.capture, region=monitor_region(), log=log)
            self.sender = sender
            self.send_btn.set_sensitive(False)
            self.stop_btn.set_sensitive(True)
            self.status.set_text(f"Connecting to {target['name']}…")

            def on_state(active, message):
                def update():
                    if active:
                        self.status.set_text(message)
                    elif self.sender is sender:
                        self.status.set_text(message)
                        self.sender = None
                        self.stop_btn.set_sensitive(False)
                        self.send_btn.set_sensitive(bool(self.receivers))
                    return False
                GLib.idle_add(update)

            def on_stats(s):
                def update():
                    if self.sender is sender:
                        self.status.set_text(
                            f"{sender.size_used[0]}x{sender.size_used[1]} · "
                            f"{s['fps']} fps · {s['mbps']:.1f} Mb/s to {target['name']}")
                    return False
                GLib.idle_add(update)

            sender.on_state = on_state
            sender.on_stats = on_stats

            def worker():
                try:
                    sender.start()
                except RuntimeError as e:
                    if self.sender is sender:
                        self.sender = None
                        GLib.idle_add(self._send_failed, str(e))

            threading.Thread(target=worker, daemon=True).start()

        def _send_failed(self, message):
            self.status.set_text(message)
            self.stop_btn.set_sensitive(False)
            self.send_btn.set_sensitive(bool(self.receivers))
            return False

        def _on_stop_send(self, _btn):
            if self.sender is not None:
                self.status.set_text("Stopping…")
                threading.Thread(target=self.sender.stop, daemon=True).start()

        # -- receiving
        def _on_receive(self, btn):
            if not self.receiving:
                code = self.recv_code.get_text().strip() if self.require_code.get_active() else ""
                recv = Receiver(code=code, name=args.name, headless=False,
                                port=args.port, log=log)
                try:
                    recv.start()
                except Exception as e:
                    self.status.set_text(f"Cannot start receiver: {e}")
                    return
                self.receiver = recv
                self.receiving = True
                btn.set_label("Stop receiver")

                def closed():
                    self.receiving = False
                    self.receiver = None
                    btn.set_label("Start receiver")
                    self.status.set_text("Receiver stopped.")
                    return False

                recv.on_closed = lambda: GLib.idle_add(closed)
                self.status.set_text(f"Receiving — pairing code {code}" if code
                                     else "Receiving — no pairing code")
            else:
                recv, self.receiver = self.receiver, None
                self.receiving = False
                btn.set_label("Start receiver")
                self.status.set_text("Receiver stopped.")
                if recv is not None:
                    recv.stop()

        def _on_destroy(self, _w):
            self._browsing = False
            if self.sender is not None:
                self.sender.stop()
            if self.receiver is not None:
                self.receiver.stop()
            Gtk.main_quit()

    Gtk.init([])
    chooser = Chooser()  # noqa: F841  (keeps the window alive)
    Gtk.main()
    return 0


def main():
    p = argparse.ArgumentParser(description="ScreenLink for Linux (talks to the macOS ScreenLink app)")
    p.add_argument("--receive", action="store_true", help="receive a screen")
    p.add_argument("--send", metavar="HOST", help="send this screen to HOST")
    p.add_argument("--list", action="store_true", help="list receivers on the network and exit")
    p.add_argument("--code", default=None, help="pairing code")
    p.add_argument("--no-code", action="store_true", help="do not require a pairing code")
    p.add_argument("--name", default=None, help="name shown to the other machine")
    p.add_argument("--port", type=int, default=wire.SERVICE_PORT)
    p.add_argument("--headless", action="store_true",
                   help="run without a window (receiver decodes without showing)")
    p.add_argument("--fullscreen", action="store_true", help="fullscreen receiver window")
    p.add_argument("--size", type=parse_size, default=None, help="stream size WxH (default: receiver's native size)")
    p.add_argument("--bitrate", type=float, default=12.0, help="bitrate in Mb/s (default 12)")
    p.add_argument("--fps", type=int, default=60, help="frame rate (default 60)")
    p.add_argument("--capture", choices=["auto", "x11", "pipewire", "test"], default="auto",
                   help="screen capture source (default auto: PipeWire on Wayland, X11 otherwise)")
    args = p.parse_args()

    if args.list:
        return run_list(args)
    if args.receive:
        return run_receive(args)
    if args.send:
        return run_send(args)
    if args.headless:
        p.error("--headless needs --receive or --send HOST")
    return run_gui(args)


if __name__ == "__main__":
    sys.exit(main())
