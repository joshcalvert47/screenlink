"""ScreenLink sender for Linux: captures the screen (X11 or PipeWire), encodes H.264 with
GStreamer and streams it to a receiver with the same wire protocol as the Mac app."""
import os
import socket
import threading
import time

import gi
gi.require_version("Gst", "1.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GLib, Gst  # noqa: E402

import screenlink_wire as wire  # noqa: E402

Gst.init(None)


def monitor_region():
    """Primary monitor geometry (x, y, w, h, scale) for X11 capture, or None."""
    try:
        display = Gdk.Display.get_default()
        if display is None:
            return None
        mon = display.get_primary_monitor() or display.get_monitor(0)
        geo = mon.get_geometry()
        return geo.x, geo.y, geo.width, geo.height, mon.get_scale_factor()
    except Exception:
        return None


class Sender:
    def __init__(self, host, port=wire.SERVICE_PORT, code="", name=None, size=None,
                 bitrate=12_000_000, fps=60, capture="auto", use_native=True,
                 region=None, log=print):
        self.host = host
        self.port = port
        self.code = code
        self.name = name or socket.gethostname().split(".")[0]
        self.size = size               # explicit (w, h), or None
        self.bitrate = bitrate
        self.fps = fps
        self.capture = capture         # auto | x11 | pipewire | test
        self.use_native = use_native
        self.region = region           # (x, y, w, h, scale) for ximagesrc
        self.log = log

        self.on_state = None           # (active: bool, message: str)
        self.on_stats = None           # ({'fps','mbps','skipped'})
        self.on_latency = None         # (ms: float)
        self.on_info = None            # (PeerInfo)

        self.hello = None
        self._hello_event = threading.Event()
        self._authorized = threading.Event()
        self._rejected = False
        self._stopping = False
        self._started = False
        self._video = None
        self._ctrl = None
        self._video_lock = threading.Lock()
        self._ctrl_lock = threading.Lock()
        self._ctrl_authorized = False
        self._pipeline = None
        self._appsink = None
        self._sps = None
        self._pps = None
        self._last_pointer = None
        self._pointer_timer = None
        self._ping_timer = None
        self._stat_timer = None
        self._frames = 0
        self._bytes = 0
        self._last_key_request = 0.0

    # MARK: Start / stop

    def start(self):
        """Connect, authenticate and start streaming. Blocks until connected or failed."""
        try:
            v = socket.create_connection((self.host, self.port), timeout=8)
        except OSError as e:
            raise RuntimeError(f"Could not connect to {self.host}:{self.port}: {e}")
        v.settimeout(None)
        try:
            v.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        self._video = v
        threading.Thread(target=self._reader, args=(v, False), name="sl-send-video",
                         daemon=True).start()
        self._send_video(wire.auth_packet(self.code, self.name, False))

        if not self._authorized.wait(15):
            self.stop()
            raise RuntimeError("Receiver did not answer")
        if self._rejected:
            self.stop()
            raise RuntimeError("Receiver rejected the connection — check the pairing code")
        if self._stopping:
            raise RuntimeError("Stopped while connecting")

        # The control channel carries the pointer and the ping.
        try:
            c = socket.create_connection((self.host, self.port), timeout=8)
            c.settimeout(None)
            try:
                c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            self._ctrl = c
            threading.Thread(target=self._reader, args=(c, True), name="sl-send-ctrl",
                             daemon=True).start()
            self._send_ctrl(wire.auth_packet(self.code, self.name, True))
        except OSError as e:
            self.log(f"sender: control channel failed ({e}) — pointer and latency off")

        # The receiver's native size usually arrives before auth completes.
        if self.size is None and self.use_native and self.hello is None:
            self._hello_event.wait(1.5)
        if self.size is not None:
            w, h = self.size
        elif self.hello is not None and self.hello.known:
            w, h = self.hello.w, self.hello.h
        else:
            reg = self.region or monitor_region()
            w, h = (reg[2], reg[3]) if reg else (1920, 1080)
        self.size_used = (w, h)
        if self._stopping:
            raise RuntimeError("Stopped while connecting")

        self._start_pipeline(w, h)
        self._started = True
        self._start_timers()
        self._state(True, f"Streaming to {self.host} ({w}x{h})")
        self.log(f"sender: streaming {w}x{h} at {self.bitrate // 1_000_000} Mbps to {self.host}")

    def stop(self):
        if self._stopping:
            return
        self._stopping = True
        self._started = False
        for name in ("_pointer_timer", "_ping_timer", "_stat_timer"):
            tid = getattr(self, name)
            setattr(self, name, None)
            if tid is not None:
                try:
                    GLib.source_remove(tid)
                except Exception:
                    pass
        p, self._pipeline = self._pipeline, None
        self._appsink = None
        if p is not None:
            try:
                p.set_state(Gst.State.NULL)
            except Exception:
                pass
        for attr, lock in (("_video", self._video_lock), ("_ctrl", self._ctrl_lock)):
            sock = getattr(self, attr)
            setattr(self, attr, None)
            if sock is not None:
                try:
                    with lock:
                        sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    sock.close()
                except OSError:
                    pass
        if self._started or self._authorized.is_set():
            self.log("sender: stopped")

    def _fail(self, message):
        if self._stopping:
            return
        was_started = self._started
        self.log(f"sender: {message}")
        self.stop()
        if was_started or not self._authorized.is_set():
            self._state(False, message)

    def _state(self, active, message):
        if self.on_state:
            self.on_state(active, message)

    # MARK: Connections and packets

    def _send_video(self, data):
        sock = self._video
        if sock is None:
            return
        try:
            with self._video_lock:
                sock.sendall(data)
        except OSError:
            self._fail("Connection to the receiver was lost")

    def _send_ctrl(self, data):
        sock = self._ctrl
        if sock is None:
            return
        try:
            with self._ctrl_lock:
                sock.sendall(data)
        except OSError:
            pass

    def _reader(self, sock, is_ctrl):
        while not self._stopping:
            pkt = wire.read_packet(sock, max_len=1_000_000)
            if pkt is None:
                break
            self._handle(pkt[0], pkt[1], is_ctrl)
        if self._stopping:
            return
        if is_ctrl:
            if sock is self._ctrl:
                self.log("sender: control channel closed")
            return
        if not self._authorized.is_set():
            # Connection went away before auth finished — wake up start().
            self._authorized.set()
        else:
            self._fail("Receiver disconnected")

    def _handle(self, ptype, payload, is_ctrl):
        if ptype == wire.Pkt.HELLO:
            info = wire.parse_hello(payload)
            if info is not None:
                self.hello = info
                self._hello_event.set()
                self.log(f"sender: hello from {info.name} {info.sizeText} "
                         f"scale {info.scale:g} {info.hz} Hz")
                if self.on_info:
                    self.on_info(info)
        elif ptype == wire.Pkt.AUTH_RESULT:
            ok = payload[:1] == b"\x01"
            if is_ctrl:
                self._ctrl_authorized = ok
            else:
                if not ok:
                    self._rejected = True
                self._authorized.set()
        elif ptype == wire.Pkt.KEYFRAME:
            self.request_keyframe()
        elif ptype == wire.Pkt.PONG and not is_ctrl:
            t = wire.parse_timestamp(payload)
            if t is not None and self.on_latency:
                self.on_latency((time.monotonic_ns() - t) / 1_000_000.0)

    # MARK: Pipeline

    def _capture_chain(self, w, h):
        capture = self.capture
        if capture == "auto":
            capture = "pipewire" if (os.environ.get("WAYLAND_DISPLAY") and
                                     not os.environ.get("DISPLAY")) else "x11"
        if capture == "test":
            return (f"videotestsrc is-live=true pattern=smpte ! "
                    f"video/x-raw,width={w},height={h},framerate={self.fps}/1")
        if capture == "pipewire":
            return "pipewiresrc do-timestamp=true"
        # X11: capture the primary monitor (or the whole root window when it is unknown).
        reg = self.region or monitor_region()
        opts = ["ximagesrc", "use-damage=false", "show-pointer=false"]
        display = os.environ.get("DISPLAY")
        if display:
            opts.append(f"display-name={display}")
        if reg:
            x, y, rw, rh, _scale = reg
            opts += [f"startx={x}", f"starty={y}", f"endx={x + rw - 1}", f"endy={y + rh - 1}"]
        return " ".join(opts)

    def _encoder_chain(self):
        custom = os.environ.get("SCREENLINK_ENCODER")
        if custom:
            return custom
        kbps = max(100, self.bitrate // 1000)
        if Gst.ElementFactory.find("x264enc"):
            return (f"x264enc tune=zerolatency speed-preset=ultrafast bitrate={kbps} "
                    f"key-int-max={self.fps} bframes=0")
        if Gst.ElementFactory.find("openh264enc"):
            return f"openh264enc bitrate={self.bitrate} gop-size={self.fps}"
        raise RuntimeError("No H.264 encoder found. Install gstreamer1.0-plugins-ugly (x264enc).")

    def _start_pipeline(self, w, h):
        src = self._capture_chain(w, h)
        enc = self._encoder_chain()
        desc = (f"{src} ! videorate ! videoconvert ! videoscale ! "
                f"video/x-raw,format=I420,width={w},height={h},framerate={self.fps}/1 ! "
                f"{enc} ! h264parse config-interval=-1 ! "
                f"video/x-h264,stream-format=avc,alignment=au ! "
                f"appsink name=enc emit-signals=true max-buffers=2 drop=true sync=false")
        self.log(f"sender: capture pipeline ({src.split(' ')[0]}, {enc.split(' ')[0]})")
        try:
            pipeline = Gst.parse_launch(desc)
        except GLib.Error as e:
            self._fail(f"Could not start capture: {e.message}")
            raise RuntimeError(f"Could not start capture: {e.message}")
        self._pipeline = pipeline
        sink = pipeline.get_by_name("enc")
        self._appsink = sink
        sink.connect("new-sample", self._on_sample)
        pipeline.set_state(Gst.State.PLAYING)
        bus = pipeline.get_bus()
        bus.add_signal_watch()

        def on_message(_bus, msg):
            if msg.type == Gst.MessageType.ERROR:
                err, debug = msg.parse_error()
                self._fail(f"Capture error: {err.message}")
            elif msg.type == Gst.MessageType.EOS:
                self._fail("Capture ended")

        bus.connect("message", on_message)

    def _on_sample(self, sink):
        if self._stopping:
            return Gst.FlowReturn.OK
        sample = sink.emit("pull-sample")
        if sample is None:
            return Gst.FlowReturn.OK
        try:
            buf = sample.get_buffer()
            size = buf.get_size()
            if size <= 0:
                return Gst.FlowReturn.OK
            data = bytes(buf.extract_dup(0, size))
            caps = sample.get_caps()
            if caps is not None and self._sps is None:
                st = caps.get_structure(0)
                codec = st.get_value("codec_data")
                if codec is not None:
                    raw = (bytes(codec.extract_dup(0, codec.get_size()))
                           if hasattr(codec, "extract_dup") else bytes(codec))
                    parsed = wire.parse_codec_config(raw)
                    if parsed:
                        self._sps, self._pps = parsed
            nals = wire.split_avcc(data)
            if not nals:
                return Gst.FlowReturn.OK
            keep = []
            has_idr = False
            for nal in nals:
                t = wire.nal_type(nal)
                if t == 7:
                    self._sps = nal
                    continue
                if t == 8:
                    self._pps = nal
                    continue
                if t == 5:
                    has_idr = True
                keep.append(nal)
            if not keep:
                return Gst.FlowReturn.OK
            if has_idr and self._sps and self._pps:
                self._send_video(wire.packet(wire.Pkt.SPS, self._sps))
                self._send_video(wire.packet(wire.Pkt.PPS, self._pps))
            frame = wire.packet(wire.Pkt.FRAME, wire.join_avcc(keep))
            self._bytes += len(frame)
            self._frames += 1
            self._send_video(frame)
        except Exception as e:  # never let a bad frame kill the streaming thread
            self.log(f"sender: encode error: {e}")
        return Gst.FlowReturn.OK

    def request_keyframe(self):
        now = time.monotonic()
        if now - self._last_key_request < 0.2:
            return
        self._last_key_request = now
        p = self._pipeline
        if p is None:
            return
        try:
            from gi.repository import GstVideo
            ev = GstVideo.video_event_new_upstream_force_key_unit(
                Gst.CLOCK_TIME_NONE, True, 0)
            p.send_event(ev)
        except Exception:
            # key-int-max still gives a keyframe within a second
            pass

    # MARK: Pointer, ping, stats

    def _start_timers(self):
        self._pointer_timer = GLib.timeout_add(16, self._pointer_tick)
        self._ping_timer = GLib.timeout_add(1000, self._ping_tick)
        self._stat_timer = GLib.timeout_add(1000, self._stat_tick)

    def _pointer_tick(self):
        if self._stopping or self._ctrl is None:
            return True
        try:
            display = Gdk.Display.get_default()
            if display is None:
                return True
            seat = display.get_default_seat()
            pointer = seat.get_pointer() if seat is not None else None
            if pointer is None:
                return True
            ok, _screen, x, y = pointer.get_position()
        except Exception:
            return True
        if not ok:
            return True
        try:
            mon = display.get_monitor_at_point(x, y)
            geo = mon.get_geometry()
        except Exception:
            return True
        if geo.width <= 0 or geo.height <= 0:
            return True
        inside = (geo.x <= x < geo.x + geo.width) and (geo.y <= y < geo.y + geo.height)
        payload = wire.pointer_packet(
            inside,
            (x - geo.x) / geo.width if inside else 0.0,
            (y - geo.y) / geo.height if inside else 0.0,
            geo.width, geo.height)
        if payload != self._last_pointer:
            self._last_pointer = payload
            self._send_ctrl(payload)
        return True

    def _ping_tick(self):
        if self._stopping:
            return False
        self._send_ctrl(wire.ping_packet(time.monotonic_ns()))
        return True

    def _stat_tick(self):
        if self._stopping:
            return False
        frames, nbytes = self._frames, self._bytes
        self._frames = 0
        self._bytes = 0
        if self.on_stats:
            self.on_stats({"fps": frames, "mbps": nbytes * 8 / 1_000_000.0, "skipped": 0})
        return True
