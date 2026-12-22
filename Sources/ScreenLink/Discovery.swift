import Foundation
import Darwin

/// A direct Ethernet cable between two Macs has no DHCP server, so both ends end up with a
/// self-assigned 169.254.x.x address and Bonjour is not always delivered. This port carries a
/// tiny broadcast "who is out there?" so the other Mac shows up without mDNS.
let discoveryPort: UInt16 = 5600

private let discoveryRequest = Array("SLNK1?".utf8)
private let discoveryReply = Array("SLNK1! ".utf8)   // followed by the Mac's name
private let ipBoundIf: Int32 = 25                    // IP_BOUND_IF from <netinet/in.h>

struct DiscoveryInterface {
    let name: String
    let index: UInt32
    let wired: Bool
}

/// The ports a discovery packet may travel on: the Ethernet ports when a cable is up, so the
/// cable always wins, and every active IPv4 port when there is none, so a Mac with no cable
/// plugged in is still found over Wi-Fi.
func discoveryInterfaces(ethernetFirst: Bool) -> [DiscoveryInterface] {
    let all = localIPv4s()
    let cable = all.filter { $0.wired }
    let ports = (ethernetFirst && !cable.isEmpty) ? cable : all
    var seen = Set<UInt32>()
    return ports.compactMap { ip in
        let index = if_nametoindex(ip.iface)
        guard index != 0, seen.insert(index).inserted else { return nil }   // one socket per port
        return DiscoveryInterface(name: ip.iface, index: index, wired: ip.wired)
    }
}

// MARK: Sockets

private func setIntOption(_ fd: Int32, _ level: Int32, _ option: Int32, _ value: Int32) {
    var v = value
    setsockopt(fd, level, option, &v, socklen_t(MemoryLayout<Int32>.size))
}

private func ipv4Sockaddr(_ host: String, port: UInt16) -> sockaddr_in {
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    var v = in_addr()
    inet_pton(AF_INET, host, &v)
    a.sin_addr = v
    return a
}

private let sockaddrInSize = socklen_t(MemoryLayout<sockaddr_in>.size)

/// Broadcasts on every eligible port and collects the Macs that answered.
func discoverMacs(ethernetFirst: Bool, timeout: TimeInterval = 0.6) -> [(name: String, host: String)] {
    var found: [(name: String, host: String)] = []
    var seen = Set<String>()
    var seenNames = Set<String>()   // ports are scanned wired-first, so the cable wins
    for iface in discoveryInterfaces(ethernetFirst: ethernetFirst) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        setIntOption(fd, SOL_SOCKET, SO_BROADCAST, 1)          // needed to send to x.x.x.255
        var index = iface.index
        setsockopt(fd, IPPROTO_IP, ipBoundIf, &index, socklen_t(MemoryLayout<UInt32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 150_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // A self-assigned cable answers on its link-local broadcast, a DHCP network on the
        // all-ones broadcast; both are worth a try on every port.
        for target in ["255.255.255.255", "169.254.255.255"] {
            var to = ipv4Sockaddr(target, port: discoveryPort)
            _ = withUnsafePointer(to: &to) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, discoveryRequest, discoveryRequest.count, 0, $0, sockaddrInSize)
                }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var from = sockaddr_in()
            var len = sockaddrInSize
            var buf = [UInt8](repeating: 0, count: 512)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &len)
                }
            }
            guard n > discoveryReply.count else { continue }   // timeout (-1) or junk
            guard Array(buf.prefix(discoveryReply.count)) == discoveryReply else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = withUnsafePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                }
            }
            guard ok == 0 else { continue }
            let address = String(cString: host)
            guard seen.insert(address).inserted else { continue }
            let reply = String(decoding: buf[discoveryReply.count..<n], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = reply.isEmpty ? address : reply
            // A Mac with Wi-Fi and a cable can answer on both; list it once.
            guard seenNames.insert(name).inserted else { continue }
            found.append((name, address))
        }
    }
    return found
}

// MARK: Answering

/// Answers the broadcast, so the sending Mac lists this one even when Bonjour stays quiet.
final class DiscoveryResponder {
    private let lock = NSLock()
    private var stopped = true

    func start(ethernetFirst: Bool, name: String) {
        stop()
        let ports = discoveryInterfaces(ethernetFirst: ethernetFirst)
        guard !ports.isEmpty else {
            log("discovery: no port to answer on")
            return
        }
        lock.lock(); stopped = false; lock.unlock()
        var opened = 0
        // One socket per port rather than one on every port, so the answer leaves on the port
        // that got the question: the other Mac then learns the cable's address even when
        // Wi-Fi also has a 169.254.x.x one.
        for port in ports {
            guard let fd = bindSocket(port.index) else { continue }
            opened += 1
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.serve(fd, name: name) }
        }
        log("discovery: answering on \(opened) port(s) as \(name)")
    }

    /// The serve loops close their own sockets, so nothing is closed here: they notice
    /// `stopped` within one 300 ms receive timeout.
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    private func isStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func bindSocket(_ index: UInt32) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        setIntOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
        setIntOption(fd, SOL_SOCKET, SO_REUSEPORT, 1)
        var i = index
        guard setsockopt(fd, IPPROTO_IP, ipBoundIf, &i, socklen_t(MemoryLayout<UInt32>.size)) == 0
        else { close(fd); return nil }
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)   // wake up often enough to notice `stop()`
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = ipv4Sockaddr("0.0.0.0", port: discoveryPort)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, sockaddrInSize) }
        }
        guard r == 0 else { close(fd); return nil }
        return fd
    }

    private func serve(_ fd: Int32, name: String) {
        defer { close(fd) }
        let reply = discoveryReply + Array(name.utf8)
        while !isStopped() {
            var from = sockaddr_in()
            var len = sockaddrInSize
            var buf = [UInt8](repeating: 0, count: 512)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &len)
                }
            }
            guard n >= discoveryRequest.count else { continue }
            guard Array(buf.prefix(discoveryRequest.count)) == discoveryRequest else { continue }
            var to = from
            _ = withUnsafePointer(to: &to) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, reply, reply.count, 0, $0, len)
                }
            }
        }
    }
}
