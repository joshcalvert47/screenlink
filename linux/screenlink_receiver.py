"""ScreenLink receiver for Linux: accepts one H.264 stream, decodes it with GStreamer
and shows it in a GTK window (or runs headless)."""
import math
import socket
import threading
import time

import gi
gi.require_version("Gst", "1.0")
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gst, Gtk  # noqa: E402

import screenlink_wire as wire  # noqa: E402
from screenlink_discovery import AvahiPublisher, BroadcastResponder  # noqa: E402

Gst.init(None)


class _Conn:
    def __init__(self, sock, addr):
        self.sock = sock
        self.addr = addr
        self.lock = threading.Lock()
        self.closed = False

    def send(self, data):
        if self.closed:
            return
        try:
            with self.lock:
                self.sock.sendall(data)
        except OSError:
            self.close()

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


class Receiver:
    def __init__(self, code="", name=None, headless=False, fullscreen=False,
                 port=wire.SERVICE_PORT, size=None, log=print):
        self.code = code
        self.name = name or socket.gethostname().split(".")[0]
        self.headless = headless
        self.fullscreen = fullscreen
        self.port = port
        self.log = log

        if size:
            w, h = size
            scale = 1.0
        elif not headless:
            display = Gdk.Display.get_default()
            mon = display.get_primary_monitor() or display.get_monitor(0)
            geo = mon.get_geometry()
            scale = mon.get_scale_factor()
            w, h = int(geo.width * scale), int(geo.height * scale)
        else:
            w, h = 1920, 1080
            scale = 1.0
        self.info = wire.PeerInfo(name=self.name, model="Linux", w=w, h=h, scale=scale, hz=60)

        self._lock = threading.Lock()
        self._gst_lock = threading.Lock()
        self._conns = set()
        self._listener = None
        self._stopped = True
        self._video = None
        self._ctrl = None
        self._video_authorized = False
        self._sps = None
        self._pps = None
        self._caps_ready = False
        self._last_pts = 0
        self._t0 = time.monotonic_ns()
        self._decoded = 0
        self._decoded_since = time.monotonic()

        # Overlay state (changed on the GLib main loop).
        self.pointer = None
        self.remote_point = (0.0, 0.0)
        self.video_size = (0.0, 0.0)
        self.cursor_pixbuf = None
        self.cursor_hot = (0.0, 0.0)
        self.cursor_size = (0.0, 0.0)

        self.pipeline = None
        self.appsrc = None
        self.video_widget = None
        self.window = None
        self.canvas = None
        self.banner = None
        self._css_loaded = False
        self._responder = BroadcastResponder(self.name, self.log)
        self._avahi = None
        self.on_closed = None

    # MARK: Start / stop

    def start(self):
        # Build the decode pipeline (widget only in GUI mode).
        desc = ("appsrc name=src format=time stream-type=stream is-live=true "
                "block=false max-bytes=16777216 ! h264parse ! decodebin ! videoconvert ! ")
        if self.headless:
            desc += "fakesink name=out sync=false signal-handoffs=true"
        else:
            desc += "gtksink name=sink sync=false"
        self.pipeline = Gst.parse_launch(desc)
        self.appsrc = self.pipeline.get_by_name("src")
        if self.headless:
            out = self.pipeline.get_by_name("out")
            out.connect("handoff", self._on_decoded)
            self._add_bus_watch()
        else:
            sink = self.pipeline.get_by_name("sink")
            self.video_widget = sink.get_property("widget")
            self._add_bus_watch()
            self._build_window()
        self.pipeline.set_state(Gst.State.PLAYING)

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            srv.bind(("0.0.0.0", self.port))
            srv.listen(16)
        except OSError as e:
            srv.close()
            raise RuntimeError(f"cannot listen on port {self.port}: {e}")
        srv.settimeout(0.5)
        self._listener = srv
        self._stopped = False
        threading.Thread(target=self._accept_loop, name="sl-accept", daemon=True).start()

        self._responder.name = self.name
        self._responder.start()
        self._avahi = AvahiPublisher(self.name, self.info.txt(), self.port, self.log)
        self._avahi.start()
        self.log(f"receiver: listening on {self.port} as {self.name} "
                 f"({self.info.sizeText}), code {self.code if self.code else 'off'}")

    def stop(self):
        if self._stopped:
            return
        self._stopped = True
        self._responder.stop()
        if self._avahi:
            self._avahi.stop()
            self._avahi = None
        srv, self._listener = self._listener, None
        if srv is not None:
            try:
                srv.close()
            except OSError:
                pass
        with self._lock:
            conns = list(self._conns)
        for c in conns:
            c.close()
        if self.pipeline is not None:
            self.pipeline.set_state(Gst.State.NULL)
            self.pipeline = None
            self.appsrc = None
        win, self.window = self.window, None
        if win is not None:
            try:
                win.destroy()
            except Exception:
                pass
        self.log("receiver: stopped")

    def _on_window_destroy(self, _w):
        GLib.idle_add(self._closed_idle)

    def _closed_idle(self):
        self.stop()
        if self.on_closed:
            self.on_closed()
        return False

    # MARK: Window and overlay

    def _build_window(self):
        self.window = Gtk.Window(title="ScreenLink Receiver")
        self.window.set_default_size(960, 600)
        self.window.set_position(Gtk.WindowPosition.CENTER)
        self.window.connect("destroy", self._on_window_destroy)

        overlay = Gtk.Overlay()
        self.video_box = Gtk.Box()
        self.video_box.set_hexpand(True)
        self.video_box.set_vexpand(True)
        overlay.add(self.video_box)
        if self.video_widget is not None:
            self.video_widget.set_hexpand(True)
            self.video_widget.set_vexpand(True)
            self.video_box.pack_start(self.video_widget, True, True, 0)

        self.canvas = Gtk.DrawingArea()
        self.canvas.set_halign(Gtk.Align.FILL)
        self.canvas.set_valign(Gtk.Align.FILL)
        self.canvas.set_hexpand(True)
        self.canvas.set_vexpand(True)
        self.canvas.connect("draw", self._on_draw)
        overlay.add_overlay(self.canvas)

        self.banner = Gtk.Label()
        self.banner.set_halign(Gtk.Align.START)
        self.banner.set_valign(Gtk.Align.END)
        for side in ("start", "end", "top", "bottom"):
            getattr(self.banner, f"set_margin_{side}")(24)
        self.banner.get_style_context().add_class("sl-banner")
        overlay.add_overlay(self.banner)

        self.window.add(overlay)
        if not self._css_loaded:
            self._css_loaded = True
            provider = Gtk.CssProvider()
            provider.load_from_data(
                b".sl-banner { background-color: rgba(0,0,0,0.65); color: #ffffff;"
                b" font-family: monospace; font-weight: bold; font-size: 20px;"
                b" padding: 16px; border-radius: 10px; }")
            Gtk.StyleContext.add_provider_for_screen(
                Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self._update_banner()
        self.window.show_all()
        if self.fullscreen:
            self.window.fullscreen()

    def _banner_text(self):
        if self._video_authorized:
            return ""
        if self.code:
            return f"ScreenLink — pairing code {self.code}"
        return "ScreenLink — waiting for a sender"

    def _update_banner(self):
        if self.banner is not None:
            self.banner.set_text(self._banner_text())
            self.banner.set_visible(bool(self._banner_text()))

    def _on_draw(self, area, cr):
        if not self.pointer:
            return False
        w = area.get_allocated_width()
        h = area.get_allocated_height()
        if w <= 0 or h <= 0:
            return False
        vw, vh = self.video_size
        if vw <= 0 or vh <= 0:
            vw, vh = float(w), float(h)
        s = min(w / vw, h / vh)
        rw, rh = vw * s, vh * s
        rx, ry = (w - rw) / 2.0, (h - rh) / 2.0
        px, py = self.pointer
        tipx = rx + px * rw
        tipy = ry + py * rh
        pw = self.remote_point[0]
        k = rw / pw if pw > 0 else 1.0
        k = min(max(k, 0.15), 8.0)

        if self.cursor_pixbuf is not None and self.cursor_size[0] > 0 and self.cursor_size[1] > 0:
            cw = self.cursor_size[0] * k
            ch = self.cursor_size[1] * k
            if 0 < cw <= 512 and 0 < ch <= 512:
                cr.save()
                cr.translate(tipx - self.cursor_hot[0] * k, tipy - self.cursor_hot[1] * k)
                cr.scale(cw / self.cursor_pixbuf.get_width(), ch / self.cursor_pixbuf.get_height())
                Gdk.cairo_set_source_pixbuf(cr, self.cursor_pixbuf, 0, 0)
                cr.paint()
                cr.restore()
            return False

        # Drawn arrow, same shape as the Mac receiver.
        pts = [(0, 0), (0, 15.1), (4, 11.1), (6.7, 16), (8.9, 15.1), (6.2, 10.2), (10.7, 10.2)]
        cr.move_to(tipx + pts[0][0] * k, tipy + pts[0][1] * k)
        for x, y in pts[1:]:
            cr.line_to(tipx + x * k, tipy + y * k)
        cr.close_path()
        cr.set_source_rgb(0, 0, 0)
        cr.fill_preserve()
        cr.set_source_rgb(1, 1, 1)
        cr.set_line_width(max(1.0, 1.5 * k))
        cr.set_line_join(1)  # round
        cr.stroke()
        return False

    def _set_banner_idle(self):
        self._update_banner()
        return False

    def _set_pointer_idle(self, visible, x, y, pw, ph):
        if pw > 0 and ph > 0:
            self.remote_point = (pw, ph)
        self.pointer = (x, y) if visible else None
        if self.canvas is not None:
            self.canvas.queue_draw()
        return False

    def _set_cursor_idle(self, payload):
        cur = wire.parse_cursor(payload)
        if cur is None:
            return False
        if not cur["png"]:
            self.cursor_pixbuf = None
        else:
            try:
                loader = GdkPixbuf.PixbufLoader()
                loader.write(cur["png"])
                loader.close()
                self.cursor_pixbuf = loader.get_pixbuf()
                self.cursor_hot = cur["hot"]
                self.cursor_size = cur["size"]
            except Exception:
                self.cursor_pixbuf = None
        if self.canvas is not None:
            self.canvas.queue_draw()
        return False

    def _set_video_size_idle(self, w, h):
        self.video_size = (float(w), float(h))
        if self.canvas is not None:
            self.canvas.queue_draw()
        return False

    def _reset_overlay_idle(self):
        self.pointer = None
        self.video_size = (0.0, 0.0)
        self._update_banner()
        if self.canvas is not None:
            self.canvas.queue_draw()
        return False

    # MARK: GStreamer

    def _on_decoded(self, _sink, _buf, _pad):
        self._decoded += 1
        now = time.monotonic()
        if now - self._decoded_since >= 2.0:
            self.log(f"receiver: decoding {self._decoded} frames in "
                     f"{now - self._decoded_since:.1f}s")
            self._decoded = 0
            self._decoded_since = now

    def _add_bus_watch(self):
        bus = self.pipeline.get_bus()
        bus.add_signal_watch()

        def on_message(_bus, msg):
            if msg.type == Gst.MessageType.ERROR:
                err, debug = msg.parse_error()
                self.log(f"receiver: decoder error: {err.message} ({debug})")
                self._send_keyframe_request()

        bus.connect("message", on_message)

    def _send_keyframe_request(self):
        c = self._video
        if c is not None:
            c.send(wire.packet(wire.Pkt.KEYFRAME, b"\x00"))

    def _reset_pipeline(self):
        with self._gst_lock:
            self._caps_ready = False
            self._last_pts = 0
            if self.pipeline is not None:
                try:
                    self.pipeline.send_event(Gst.Event.new_flush_start())
                    self.pipeline.send_event(Gst.Event.new_flush_stop(True))
                except Exception:
                    pass

    def _set_caps(self, sps, pps):
        codec = wire.build_codec_config(sps, pps)
        caps = Gst.Caps.from_string(
            "video/x-h264,stream-format=avc,alignment=au,codec_data=(buffer)" + codec.hex())
        with self._gst_lock:
            if self.pipeline is None:
                return
            self.appsrc.set_property("caps", caps)
            self._caps_ready = True

    def _push_frame(self, payload):
        with self._gst_lock:
            if not self._caps_ready or self.pipeline is None or self.appsrc is None:
                return
            buf = Gst.Buffer.new_wrapped(payload)
            pts = max(time.monotonic_ns() - self._t0, self._last_pts + 1)
            self._last_pts = pts
            buf.pts = pts
            buf.dts = pts
            self.appsrc.emit("push-buffer", buf)

    # MARK: Server

    def _accept_loop(self):
        while not self._stopped:
            srv = self._listener
            if srv is None:
                break
            try:
                sock, addr = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            conn = _Conn(sock, addr)
            with self._lock:
                self._conns.add(conn)
            self.log(f"receiver: connection from {addr[0]}:{addr[1]}")
            self._send_hello(conn)
            threading.Thread(target=self._reader, args=(conn,), name="sl-recv-conn",
                             daemon=True).start()

    def _reader(self, conn):
        while not self._stopped:
            pkt = wire.read_packet(conn.sock)
            if pkt is None:
                break
            self._handle(conn, pkt[0], pkt[1])
        self._connection_closed(conn)

    def _send_hello(self, conn):
        conn.send(wire.hello_packet(self.info))

    def _handle(self, conn, ptype, payload):
        if ptype == wire.Pkt.AUTH:
            self._handle_auth(conn, payload)
        elif ptype == wire.Pkt.POINTER:
            p = wire.parse_pointer(payload)
            if p:
                GLib.idle_add(self._set_pointer_idle, p["visible"], p["x"], p["y"],
                              p["pointW"], p["pointH"])
        elif ptype == wire.Pkt.CURSOR:
            if wire.parse_cursor(payload) is not None:
                GLib.idle_add(self._set_cursor_idle, payload)
        elif ptype == wire.Pkt.PING:
            conn.send(wire.packet(wire.Pkt.PONG, payload))
        elif ptype in (wire.Pkt.SPS, wire.Pkt.PPS, wire.Pkt.FRAME):
            with self._lock:
                ok = conn is self._video and self._video_authorized
            if ok:
                self._handle_video(ptype, payload)

    # MARK: Auth

    def _handle_auth(self, conn, payload):
        a = wire.parse_auth(payload)
        if a is None or (self.code and a["code"] != self.code):
            self.log(f"receiver: wrong pairing code from {a['name'] if a else 'unknown'} "
                     f"({conn.addr[0]})")
            conn.send(wire.packet(wire.Pkt.AUTH_RESULT, b"\x00"))
            time.sleep(0.05)
            conn.close()
            return
        if a["ctrl"]:
            with self._lock:
                old = self._ctrl
                self._ctrl = conn
            if old is not None and old is not conn:
                old.close()
            conn.send(wire.packet(wire.Pkt.AUTH_RESULT, b"\x01"))
            self.log(f"receiver: control channel from {a['name']}")
            return

        with self._lock:
            old = self._video
            self._video = conn
            self._video_authorized = True
            self._sps = None
            self._pps = None
        if old is not None and old is not conn:
            old.close()
        self._reset_pipeline()
        conn.send(wire.packet(wire.Pkt.AUTH_RESULT, b"\x01"))
        self._send_hello(conn)
        GLib.idle_add(self._reset_overlay_idle)
        GLib.idle_add(self._set_pointer_idle, False, 0, 0, 0, 0)
        self.log(f"receiver: streaming from {a['name']}")
        if not self.headless and self.window is not None:
            GLib.idle_add(self._set_title_idle, f"ScreenLink — streaming from {a['name']}")

    def _set_title_idle(self, title):
        if self.window is not None:
            self.window.set_title(title)
        return False

    def _connection_closed(self, conn):
        with self._lock:
            self._conns.discard(conn)
            was_video = conn is self._video
            if conn is self._ctrl:
                self._ctrl = None
            if was_video:
                self._video = None
                self._video_authorized = False
        conn.close()
        if was_video:
            self._reset_pipeline()
            GLib.idle_add(self._reset_overlay_idle)
            if not self.headless and self.window is not None:
                GLib.idle_add(self._set_title_idle, "ScreenLink Receiver")
            self.log("receiver: sender disconnected")
        else:
            self.log("receiver: control connection closed")

    # MARK: Video

    def _handle_video(self, ptype, payload):
        if ptype == wire.Pkt.SPS:
            with self._lock:
                self._sps = payload
            return
        if ptype == wire.Pkt.PPS:
            with self._lock:
                self._pps = payload
                sps = self._sps
            if not sps:
                return
            self._set_caps(sps, payload)
            dims = wire.sps_dimensions(sps)
            if dims:
                GLib.idle_add(self._set_video_size_idle, dims[0], dims[1])
            return
        self._push_frame(payload)
