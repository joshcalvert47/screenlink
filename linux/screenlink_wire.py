"""ScreenLink wire protocol (same as the Mac app's Wire.swift).

Packet format: [type:1][length:4 big-endian][payload]. No third-party modules here,
so this file also runs with a plain python3 on macOS for tests.
"""
import json
import socket
import struct
import time
from dataclasses import dataclass

SERVICE_TYPE = "_screenlink._tcp"
SERVICE_PORT = 5599
DISCOVERY_PORT = 5600


class Pkt:
    SPS = 1            # sender -> receiver
    PPS = 2            # sender -> receiver
    FRAME = 3          # sender -> receiver (H.264 in AVCC)
    HELLO = 8          # receiver -> sender (JSON PeerInfo; re-sent when the display changes)
    KEYFRAME = 9       # receiver -> sender (I'm out of sync)
    POINTER = 10       # sender -> receiver (normalized position, cheap)
    PING = 11          # sender -> receiver (8-byte timestamp, echoed)
    PONG = 12          # receiver -> sender
    AUTH = 13          # sender -> receiver (JSON: code, name, ctrl)
    AUTH_RESULT = 14   # receiver -> sender (1 byte: 1 = accepted)
    CURSOR = 15        # sender -> receiver (PNG of the real cursor + hot spot)


def packet(ptype, payload=b""):
    return bytes([ptype]) + struct.pack(">I", len(payload)) + payload


def recv_exact(sock, n):
    """Read exactly n bytes from a TCP socket. Returns None on EOF or error."""
    chunks = []
    got = 0
    while got < n:
        try:
            chunk = sock.recv(n - got)
        except (OSError, socket.timeout):
            return None
        if not chunk:
            return None
        chunks.append(chunk)
        got += len(chunk)
    return b"".join(chunks)


def read_packet(sock, max_len=50_000_000):
    """Read one packet. Returns (type, payload), or None when the stream ends."""
    head = recv_exact(sock, 5)
    if head is None:
        return None
    ptype = head[0]
    length = struct.unpack(">I", head[1:5])[0]
    if length > max_len:
        return None
    payload = recv_exact(sock, length) if length else b""
    if payload is None:
        return None
    return ptype, payload


@dataclass
class PeerInfo:
    name: str = ""
    model: str = ""
    w: int = 0
    h: int = 0
    scale: float = 1.0
    hz: int = 60

    @property
    def known(self):
        return self.w > 0 and self.h > 0

    @property
    def sizeText(self):
        return f"{self.w}x{self.h}"

    def txt(self):
        d = {"w": str(self.w), "h": str(self.h),
             "scale": f"{self.scale:.2f}", "hz": str(self.hz)}
        if self.name:
            d["name"] = self.name
        if self.model:
            d["m"] = self.model
        return d

    @staticmethod
    def from_txt(d):
        try:
            w = int(d.get("w") or "")
            h = int(d.get("h") or "")
        except ValueError:
            return None
        if w <= 0 or h <= 0:
            return None
        try:
            scale = float(d.get("scale") or "1")
        except ValueError:
            scale = 1.0
        try:
            hz = int(d.get("hz") or "60")
        except ValueError:
            hz = 60
        return PeerInfo(name=d.get("name", ""), model=d.get("m", ""), w=w, h=h, scale=scale, hz=hz)


def hello_packet(info):
    o = {"name": info.name, "model": info.model, "w": info.w, "h": info.h,
         "scale": info.scale, "hz": info.hz}
    return packet(Pkt.HELLO, json.dumps(o, separators=(",", ":")).encode())


def parse_hello(payload):
    try:
        o = json.loads(payload.decode("utf-8"))
        w, h = int(o["w"]), int(o["h"])
    except (ValueError, KeyError, TypeError):
        return None
    if w <= 0 or h <= 0:
        return None
    return PeerInfo(name=str(o.get("name", "")), model=str(o.get("model", "")),
                    w=w, h=h, scale=float(o.get("scale", 1)), hz=int(o.get("hz", 60)))


def txt_record_data(d):
    """DNS-SD TXT record: length-prefixed key=value strings."""
    out = bytearray()
    for key in sorted(d):
        raw = f"{key}={d[key]}".encode()
        if len(raw) <= 255:
            out.append(len(raw))
            out += raw
    return bytes(out)


def auth_packet(code, name, ctrl):
    o = {"code": code, "name": name, "ctrl": ctrl}
    return packet(Pkt.AUTH, json.dumps(o, separators=(",", ":")).encode())


def parse_auth(payload):
    try:
        o = json.loads(payload.decode("utf-8"))
    except (ValueError, TypeError):
        return None
    if not isinstance(o, dict):
        return None
    return {"code": str(o.get("code", "")), "name": str(o.get("name", "Unknown")),
            "ctrl": bool(o.get("ctrl", False))}


def pointer_packet(visible, x, y, pointW=0, pointH=0):
    vals = [int(max(0, min(65535, x * 65535))), int(max(0, min(65535, y * 65535))),
            int(max(0, min(65535, pointW))), int(max(0, min(65535, pointH)))]
    return packet(Pkt.POINTER, bytes([1 if visible else 0]) + struct.pack(">HHHH", *vals))


def parse_pointer(payload):
    if len(payload) < 5:
        return None
    px, py = struct.unpack(">HH", payload[1:5])
    pw = ph = 0
    if len(payload) >= 9:
        pw, ph = struct.unpack(">HH", payload[5:9])
    return {"visible": payload[0] != 0, "x": px / 65535.0, "y": py / 65535.0,
            "pointW": float(pw), "pointH": float(ph)}


def cursor_packet(png, hot_x, hot_y, w, h):
    vals = [int(max(0, min(65535, v))) for v in (hot_x, hot_y, w, h)]
    return packet(Pkt.CURSOR, struct.pack(">HHHH", *vals) + png)


def parse_cursor(payload):
    if len(payload) <= 8:
        return None
    hx, hy, w, h = struct.unpack(">HHHH", payload[:8])
    return {"png": payload[8:], "hot": (float(hx), float(hy)), "size": (float(w), float(h))}


def ping_packet(timestamp):
    return packet(Pkt.PING, struct.pack(">Q", timestamp))


def parse_timestamp(payload):
    if len(payload) < 8:
        return None
    return struct.unpack(">Q", payload[:8])[0]


# MARK: H.264 in AVCC (length-prefixed NAL units)

def split_avcc(data):
    """Split an AVCC buffer into NAL units. A malformed buffer returns []."""
    nals = []
    i = 0
    n = len(data)
    while i + 4 <= n:
        size = struct.unpack(">I", data[i:i + 4])[0]
        i += 4
        if size == 0 or i + size > n:
            return []
        nals.append(data[i:i + size])
        i += size
    return nals if i == n else []


def join_avcc(nals):
    return b"".join(struct.pack(">I", len(n)) + n for n in nals)


def nal_type(nal):
    return nal[0] & 0x1F if nal else 0


def parse_codec_config(record):
    """Return (sps, pps) from an AVCDecoderConfigurationRecord, or None."""
    try:
        if len(record) < 7 or record[0] != 1:
            return None
        count = record[5] & 0x1F
        i = 6
        sps = None
        for _ in range(count):
            size = struct.unpack(">H", record[i:i + 2])[0]
            i += 2
            nal = record[i:i + size]
            i += size
            if not sps and nal_type(nal) == 7:
                sps = nal
        count = record[i]
        i += 1
        pps = None
        for _ in range(count):
            size = struct.unpack(">H", record[i:i + 2])[0]
            i += 2
            nal = record[i:i + size]
            i += size
            if not pps and nal_type(nal) == 8:
                pps = nal
        if sps and pps:
            return sps, pps
    except (IndexError, struct.error):
        pass
    return None


def build_codec_config(sps, pps):
    return (bytes([1, sps[1], sps[2], sps[3], 0xFF, 0xE1]) +
            struct.pack(">H", len(sps)) + sps +
            bytes([1]) + struct.pack(">H", len(pps)) + pps)


class BitReader:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def bit(self):
        byte = self.data[self.pos >> 3]
        v = (byte >> (7 - (self.pos & 7))) & 1
        self.pos += 1
        return v

    def bits(self, n):
        v = 0
        for _ in range(n):
            v = (v << 1) | self.bit()
        return v

    def ue(self):
        zeros = 0
        while self.bit() == 0 and zeros < 32:
            zeros += 1
        return (1 << zeros) - 1 + self.bits(zeros) if zeros else 0

    def se(self):
        v = self.ue()
        return (v + 1) // 2 if v & 1 else -(v // 2)


def sps_dimensions(sps):
    """Picture width and height from an H.264 SPS NAL, or None."""
    try:
        rbsp = bytearray()
        i = 1
        while i < len(sps):
            if i + 2 < len(sps) and sps[i] == 0 and sps[i + 1] == 0 and sps[i + 2] == 3:
                rbsp += sps[i:i + 2]
                i += 3
            else:
                rbsp.append(sps[i])
                i += 1
        r = BitReader(rbsp)
        profile = r.bits(8)
        r.bits(16)
        r.ue()
        chroma = 1
        if profile in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135):
            chroma = r.ue()
            if chroma == 3:
                r.bit()
            r.ue()
            r.ue()
            r.bit()
            if r.bit():
                for i in range(8 if chroma != 3 else 12):
                    if r.bit():
                        last = nxt = 8
                        for _ in range(16 if i < 6 else 64):
                            if nxt != 0:
                                nxt = (last + r.se() + 256) % 256
                            last = nxt if nxt != 0 else last
        r.ue()
        poc = r.ue()
        if poc == 0:
            r.ue()
        elif poc == 1:
            r.bit()
            r.se()
            r.se()
            for _ in range(r.ue()):
                r.se()
        r.ue()
        r.bit()
        w_mbs = r.ue() + 1
        h_units = r.ue() + 1
        frame_mbs_only = r.bit()
        if not frame_mbs_only:
            r.bit()  # mb_adaptive_frame_field_flag
        r.bit()      # direct_8x8_inference_flag
        crop = r.bit()
        left = right = top = bottom = 0
        if crop:
            left, right, top, bottom = r.ue(), r.ue(), r.ue(), r.ue()
        width = w_mbs * 16
        height = h_units * 16 * (2 - frame_mbs_only)
        crop_x = 1 if chroma in (0, 3) else 2
        crop_y = (2 if chroma == 1 else 1) * (2 - frame_mbs_only)
        return width - crop_x * (left + right), height - crop_y * (top + bottom)
    except (IndexError, AttributeError):
        return None


# MARK: Broadcast discovery on the direct cable/LAN (no mDNS needed)

DISCOVERY_REQUEST = b"SLNK1?"
DISCOVERY_REPLY = b"SLNK1! "


def discover_receivers(timeout=1.0):
    """Broadcast 'SLNK1?' and return [{'name', 'host'}] for the receivers that answer."""
    found = []
    seen = set()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.settimeout(0.15)
        for target in ("255.255.255.255", "169.254.255.255"):
            try:
                sock.sendto(DISCOVERY_REQUEST, (target, DISCOVERY_PORT))
            except OSError:
                pass
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                data, addr = sock.recvfrom(512)
            except socket.timeout:
                continue
            except OSError:
                break
            if not data.startswith(DISCOVERY_REPLY):
                continue
            if addr[0] in seen:
                continue
            seen.add(addr[0])
            name = data[len(DISCOVERY_REPLY):].decode("utf-8", "replace").strip()
            found.append({"name": name or addr[0], "host": addr[0]})
    finally:
        sock.close()
    return found
