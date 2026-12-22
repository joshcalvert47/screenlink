"""Linux receiver advertising: answers the SLNK1 broadcast and (if installed) publishes
a Bonjour/mDNS service through Avahi so Mac senders list this machine too."""
import shutil
import socket
import subprocess
import threading
import time

from screenlink_wire import (DISCOVERY_PORT, DISCOVERY_REPLY, DISCOVERY_REQUEST,
                             SERVICE_PORT, SERVICE_TYPE)


class BroadcastResponder:
    """Answers 'SLNK1?' broadcasts with 'SLNK1! <name>'."""

    def __init__(self, name, log=print):
        self.name = name
        self.log = log
        self._sock = None
        self._thread = None
        self._stopped = True

    def start(self):
        self.stop()
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                try:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                except OSError:
                    pass
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.bind(("", DISCOVERY_PORT))
            sock.settimeout(0.3)
        except OSError as e:
            self.log(f"discovery: cannot listen on {DISCOVERY_PORT}: {e}")
            sock.close()
            return
        self._sock = sock
        self._stopped = False
        self._thread = threading.Thread(target=self._serve, name="discovery", daemon=True)
        self._thread.start()
        self.log(f"discovery: answering broadcasts as {self.name}")

    def _serve(self):
        reply = DISCOVERY_REPLY + self.name.encode()[:400]
        while not self._stopped:
            try:
                data, addr = self._sock.recvfrom(512)
            except socket.timeout:
                continue
            except OSError:
                break
            if data.startswith(DISCOVERY_REQUEST):
                try:
                    self._sock.sendto(reply, addr)
                except OSError:
                    pass

    def stop(self):
        self._stopped = True
        sock, self._sock = self._sock, None
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


class AvahiPublisher:
    """Publishes _screenlink._tcp with avahi-publish-service, when it is installed."""

    def __init__(self, name, txt, port=SERVICE_PORT, log=print):
        self.name = name
        self.txt = dict(txt)
        self.port = port
        self.log = log
        self._proc = None

    def start(self):
        self.stop()
        tool = shutil.which("avahi-publish-service")
        if not tool:
            self.log("bonjour: avahi-publish-service not found — broadcast discovery only")
            return
        args = [tool, "--no-fail", self.name, SERVICE_TYPE, str(self.port)]
        args += [f"{k}={v}" for k, v in self.txt.items()]
        try:
            self._proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.log("bonjour: advertising through Avahi")
        except OSError as e:
            self.log(f"bonjour: could not start avahi-publish-service: {e}")

    def stop(self):
        proc, self._proc = self._proc, None
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                proc.kill()


def avahi_browse(timeout=2.0):
    """Browse _screenlink._tcp through Avahi. Returns [{'name','host','port','txt'}]."""
    tool = shutil.which("avahi-browse")
    if not tool:
        return []
    try:
        out = subprocess.run([tool, "-rpt", SERVICE_TYPE], capture_output=True,
                             text=True, timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    found = []
    for line in out.splitlines():
        if not line.startswith("="):
            continue
        f = line.split(";")
        # =;iface;proto;name;type;domain;hostname;address;port;"txt"
        if len(f) < 10 or f[2] != "IPv4":
            continue
        txt = {}
        raw = f[9].strip().strip('"')
        for part in raw.split(" "):
            if "=" in part:
                k, v = part.split("=", 1)
                txt[k] = v
        try:
            port = int(f[8])
        except ValueError:
            continue
        found.append({"name": f[3], "host": f[7], "port": port, "txt": txt})
    return found


def browse_receivers(timeout=1.0):
    """Receivers on the network: broadcast answers plus Avahi, merged by name/host."""
    import screenlink_wire as wire
    found = []
    seen_names = set()
    for r in wire.discover_receivers(timeout=min(timeout, 0.8)):
        if r["name"] not in seen_names:
            seen_names.add(r["name"])
            found.append({"name": r["name"], "host": r["host"], "port": SERVICE_PORT, "txt": {}})
    for r in avahi_browse(timeout=max(1.0, timeout)):
        if r["name"] not in seen_names:
            seen_names.add(r["name"])
            found.append(r)
        else:
            for f in found:
                if f["name"] == r["name"] and not f["txt"]:
                    f["txt"] = r["txt"]
                    f["port"] = r["port"]
    return found
