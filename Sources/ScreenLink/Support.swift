import Cocoa
import Carbon.HIToolbox
import IOKit.pwr_mgt
import SystemConfiguration
import Darwin

// MARK: Diagnostics log

/// Keeps the last few thousand lines in memory so "Export Diagnostics…" has something to write.
final class Log {
    static let shared = Log()
    private let lock = NSLock()
    private var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir ?? URL(fileURLWithPath: "/tmp"),
                                                 withIntermediateDirectories: true)
        return (dir ?? URL(fileURLWithPath: "/tmp")).appendingPathComponent("ScreenLink.log")
    }()

    func add(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)"
        lock.lock()
        lines.append(line)
        if lines.count > 4000 { lines.removeFirst(lines.count - 4000) }
        lock.unlock()
        if let data = (line + "\n").data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: fileURL) {
                h.seekToEndOfFile()
                h.write(data)
                h.closeFile()
            } else {
                try? data.write(to: fileURL)
            }
        }
        NSLog("%@", line)
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

func log(_ message: String) { Log.shared.add(message) }

// MARK: Timers

/// Block-based Timer needs macOS 10.12, so wrap the older target/action form.
private final class TimerBox: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func fire() { block() }
}

func scheduledTimer(every interval: TimeInterval, repeats: Bool,
                    block: @escaping () -> Void) -> Timer {
    let box = TimerBox(block)
    let t = Timer(timeInterval: interval, target: box, selector: #selector(TimerBox.fire),
                  userInfo: nil, repeats: repeats)
    RunLoop.main.add(t, forMode: .common)
    return t
}

// MARK: Machine

/// "MacBookPro10,1" -> "MacBook Pro", so the menu can say "2880x1800 (MacBook Pro)".
func machineModelName() -> String {
    var size = 0
    guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "" }
    let id = String(cString: buffer)
    let names: [(String, String)] = [
        ("MacBookPro", "MacBook Pro"), ("MacBookAir", "MacBook Air"), ("MacBook", "MacBook"),
        ("Macmini", "Mac mini"), ("MacPro", "Mac Pro"), ("MacStudio", "Mac Studio"),
        ("iMac", "iMac"), ("Mac", "Mac"),
    ]
    for (prefix, name) in names where id.hasPrefix(prefix) { return name }
    return id
}

// MARK: Network addresses

/// One IPv4 address on this Mac. A cable between two Macs has no DHCP server, so both ends
/// end up with a self-assigned 169.254.x.x address on a wired port.
struct LocalIP {
    let iface: String        // "en7"
    let label: String        // "USB 10/100/1000 LAN", or the port name
    let wired: Bool
    let ipv4: String

    var selfAssigned: Bool { ipv4.hasPrefix("169.254.") }
    /// Higher is a better address to hand the other Mac over a cable.
    var score: Int { (wired ? 4 : 0) + (selfAssigned ? 2 : 0) }
}

func localIPv4s() -> [LocalIP] {
    var ports: [String: (label: String, wired: Bool)] = [:]
    for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []) {
        guard let bsd = SCNetworkInterfaceGetBSDName(i) as String? else { continue }
        let label = (SCNetworkInterfaceGetLocalizedDisplayName(i) as String?) ?? bsd
        let type = SCNetworkInterfaceGetInterfaceType(i) as String?
        ports[bsd] = (label, type != kSCNetworkInterfaceTypeIEEE80211 as String)
    }
    var out: [LocalIP] = []
    var addrs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
    defer { freeifaddrs(first) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        let a = cur.pointee
        let flags = Int32(bitPattern: a.ifa_flags)
        if let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
           flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let name = String(cString: a.ifa_name)
                let port = ports[name]
                out.append(LocalIP(iface: name, label: port?.label ?? name,
                                   wired: port?.wired ?? false, ipv4: String(cString: host)))
            }
        }
        p = a.ifa_next
    }
    return out.sorted { $0.score > $1.score }
}

// MARK: Sleep prevention

final class PowerAssertion {
    private var id: IOPMAssertionID = 0

    func acquire(_ reason: String) {
        guard id == 0 else { return }
        var aid: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 reason as CFString, &aid)
        if status == kIOReturnSuccess { id = aid; log("power: holding assertion (\(reason))") }
    }

    func release() {
        guard id != 0 else { return }
        IOPMAssertionRelease(id)
        id = 0
        log("power: released assertion")
    }
}

// MARK: Wake a sleeping receiver

/// Sends a Wake-on-LAN magic packet to a receiver that was seen before. The MAC address is
/// read from this Mac's ARP table. Best effort: some links and switches drop broadcast packets.
func wakeOnLAN(host: String) {
    guard let mac = arpMAC(for: host) else {
        log("wake: no MAC address for \(host) in the ARP table — skipped")
        return
    }
    var pkt = Data(repeating: 0xFF, count: 6)
    for _ in 0..<16 { pkt.append(contentsOf: mac) }
    let targets = host.hasPrefix("169.254.") ? ["255.255.255.255", "169.254.255.255"] : ["255.255.255.255"]
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
    for addr in targets {
        var sa = sockaddr_in()
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = UInt16(9).bigEndian
        inet_pton(AF_INET, addr, &sa.sin_addr)
        _ = pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &sa) { p in
                sendto(fd, raw.baseAddress, pkt.count, 0,
                       UnsafePointer<sockaddr>(OpaquePointer(p)), socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    log("wake: sent a wake packet to \(host)")
}

private func arpMAC(for host: String) -> [UInt8]? {
    let p = Process()
    p.launchPath = "/usr/sbin/arp"
    p.arguments = ["-n", host]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    if #available(macOS 10.13, *) {
        try? p.run()
    } else {
        p.launch()
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let text = String(data: data, encoding: .utf8), let range = text.range(of: " at ") else { return nil }
    let after = text[range.upperBound...].prefix(17)
    let parts = after.split(separator: ":")
    guard parts.count == 6 else { return nil }
    let bytes = parts.compactMap { UInt8($0, radix: 16) }
    return bytes.count == 6 ? bytes : nil
}

// MARK: Launch at login (LaunchAgent; the SMAppService API needs macOS 13)

enum LoginItem {
    static let label = "com.example.screenlink"

    static var path: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: path) }

    static func set(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            // `--receiver` makes the receiver start by itself when the app opens at login.
            let plist: [String: Any] = ["Label": label, "ProgramArguments": [exe, "--receiver"], "RunAtLoad": true]
            let dir = (path as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            if (plist as NSDictionary).write(toFile: path, atomically: true) {
                run("/bin/launchctl", ["load", path])
                log("login: installed LaunchAgent at \(path)")
            }
        } else {
            run("/bin/launchctl", ["unload", path])
            try? fm.removeItem(atPath: path)
            log("login: removed LaunchAgent")
        }
    }

    private static func run(_ tool: String, _ args: [String]) {
        let p = Process()
        p.launchPath = tool
        p.arguments = args
        if let devNull = FileHandle(forWritingAtPath: "/dev/null") {
            p.standardOutput = devNull
            p.standardError = devNull
        }
        if #available(macOS 10.13, *) {
            try? p.run()
        } else {
            p.launch()
        }
        p.waitUntilExit()
    }
}

// MARK: Global hotkey (Carbon; works without an Accessibility grant)

final class HotKey {
    static let shared = HotKey()
    var handler: (() -> Void)?
    private var ref: EventHotKeyRef?

    func register() {
        guard ref == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async { HotKey.shared.handler?() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x534C4E4B), id: 1)   // 'SLNK'
        if RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(cmdKey | optionKey), id,
                               GetApplicationEventTarget(), 0, &ref) == noErr {
            log("hotkey: ⌥⌘S registered")
        }
    }
}
