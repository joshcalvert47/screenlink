import Foundation

let serviceType = "_screenlink._tcp"
let servicePort: NWEndpoint.Port = 5599

// Wire format: [type:1][length:4 big-endian][payload].
enum Pkt {
    static let sps: UInt8 = 1          // sender -> receiver
    static let pps: UInt8 = 2          // sender -> receiver
    static let frame: UInt8 = 3        // sender -> receiver (H.264 in AVCC)
    static let hello: UInt8 = 8        // receiver -> sender (JSON PeerInfo; re-sent when the display changes)
    static let keyframe: UInt8 = 9     // receiver -> sender (I'm out of sync)
    static let pointer: UInt8 = 10     // sender -> receiver (normalized position, cheap)
    static let ping: UInt8 = 11        // sender -> receiver (8-byte timestamp, echoed)
    static let pong: UInt8 = 12        // receiver -> sender
    static let auth: UInt8 = 13        // sender -> receiver (JSON: code, name, ctrl)
    static let authResult: UInt8 = 14  // receiver -> sender (1 byte: 1 = accepted)
    static let cursor: UInt8 = 15      // sender -> receiver (PNG of the real cursor + hot spot)
    static let bye: UInt8 = 16         // sender -> receiver (stream stopped, reset to waiting)
}

/// `ethernetFirst` keeps the stream on an Ethernet port — a dock's Ethernet or a USB adapter —
/// whenever one has an address, so it cannot quietly slide over to Wi-Fi when both are up. It
/// is only a preference: with no cable port up the connection is allowed anywhere, so a Mac
/// with nothing plugged in still works.
func tcpParams(ethernetFirst: Bool = false, to endpoint: NWEndpoint? = nil) -> NWParameters {
    let t = NWProtocolTCP.Options()
    t.noDelay = true
    t.connectionTimeout = 8
    let p = NWParameters(tls: nil, tcp: t)
    p.serviceClass = .interactiveVideo
    // A 169.254.x.x receiver is on the other end of a cable, and every port with a
    // self-assigned address holds its own 169.254/16 route, so the connection can otherwise
    // leave over Wi-Fi. Naming a local address on that port as the source keeps it on the
    // cable, and unlike requiring a wired port type it cannot get stuck on an adapter that
    // Network.framework does not recognise as Ethernet.
    let source = endpoint.flatMap { isLinkLocal($0) ? cableSourceAddress() : nil }
        ?? (ethernetFirst ? wiredSourceAddress() : nil)
    if let source = source {
        p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(source), port: .any)
    }
    return p
}

func isLinkLocal(_ endpoint: NWEndpoint) -> Bool {
    guard case let .hostPort(host, _) = endpoint else { return false }
    return "\(host)".hasPrefix("169.254.")
}

/// The self-assigned address of this Mac's cable port, if it has one (a self-assigned Wi-Fi
/// address is the same kind of link, so it is the fallback).
func cableSourceAddress() -> String? {
    let selfAssigned = localIPv4s().filter { $0.selfAssigned }
    return (selfAssigned.first { $0.wired } ?? selfAssigned.first)?.ipv4
}

/// Any address on a wired port, used to keep an "Ethernet first" stream off Wi-Fi.
func wiredSourceAddress() -> String? {
    localIPv4s().first { $0.wired }?.ipv4
}

/// What 60 fps of screen content costs at a given size: about 0.40 bit per pixel per frame
/// (88 Mbps at 2560x1440). A direct cable has the headroom, so this is what the encoder is
/// allowed when the stream is wired. H.264 needs this much to keep small text sharp and
/// moving video clean; a smaller budget blurs both.
func bitrateFor60fps(_ w: Int, _ h: Int) -> Int {
    min(140_000_000, max(12_000_000, Int(Double(w * h) * 60 * 0.40)))
}

func packet(_ type: UInt8, _ payload: Data) -> Data {
    var d = Data([type])
    var n = UInt32(payload.count).bigEndian
    d.append(Data(bytes: &n, count: 4))
    d.append(payload)
    return d
}

// MARK: Peer info (the receiver's display)

struct PeerInfo: Equatable {
    var name: String = ""
    var model: String = ""
    var w: Int = 0
    var h: Int = 0
    var scale: Double = 1
    var hz: Int = 60
    var build: String = ""

    var sizeText: String { "\(w)x\(h)" }
    var known: Bool { w > 0 && h > 0 }
    var aspect: Double { h > 0 ? Double(w) / Double(h) : 16.0 / 9.0 }
    /// "2880x1800 (MacBook Pro)" — what the menu shows for the native entry.
    var title: String {
        guard known else { return "unknown" }
        return model.isEmpty ? sizeText : "\(sizeText) (\(model))"
    }

    /// Bonjour TXT record, so the "Send to" list can show the size before connecting.
    var txt: [String: String] {
        var d = ["w": String(w), "h": String(h),
                 "scale": String(format: "%.2f", scale), "hz": String(hz)]
        if !name.isEmpty { d["name"] = name }
        if !model.isEmpty { d["m"] = model }
        return d
    }

    static func fromTXT(_ d: [String: String]) -> PeerInfo? {
        guard let w = Int(d["w"] ?? ""), let h = Int(d["h"] ?? ""), w > 0, h > 0 else { return nil }
        return PeerInfo(name: d["name"] ?? "", model: d["m"] ?? "", w: w, h: h,
                        scale: Double(d["scale"] ?? "") ?? 1, hz: Int(d["hz"] ?? "") ?? 60)
    }
}

func helloPacket(_ i: PeerInfo) -> Data {
    let o: [String: Any] = ["name": i.name, "model": i.model, "w": i.w, "h": i.h,
                            "scale": i.scale, "hz": i.hz, "build": appBuild]
    return packet(Pkt.hello, (try? JSONSerialization.data(withJSONObject: o)) ?? Data())
}

/// Changes whenever the receiver side changes, so the sender log shows which build is on
/// the other Mac.
let appBuild = "9"

func parseHello(_ d: Data) -> PeerInfo? {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let w = o["w"] as? Int, let h = o["h"] as? Int, w > 0, h > 0 else { return nil }
    return PeerInfo(name: o["name"] as? String ?? "", model: o["model"] as? String ?? "",
                    w: w, h: h, scale: o["scale"] as? Double ?? 1, hz: o["hz"] as? Int ?? 60,
                    build: o["build"] as? String ?? "old")
}

// DNS-SD TXT record: length-prefixed key=value strings.
func txtRecordData(_ dict: [String: String]) -> Data {
    var out = Data()
    for key in dict.keys.sorted() {
        let bytes = Array("\(key)=\(dict[key]!)".utf8)
        guard bytes.count <= 255 else { continue }
        out.append(UInt8(bytes.count))
        out.append(contentsOf: bytes)
    }
    return out
}

// MARK: Pointer, ping, auth

/// `pointW`/`pointH` are the sender's display size in points, so the receiver can draw the
/// pointer at the same size it has there, however far the picture is scaled up or down.
func pointerPacket(visible: Bool, x: Double, y: Double, pointW: Double = 0, pointH: Double = 0) -> Data {
    var d = Data([visible ? 1 : 0])
    for v in [x, y] {
        var n = UInt16(max(0, min(65535, v * 65535))).bigEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
    }
    for v in [pointW, pointH] {
        var n = UInt16(max(0, min(65535, v))).bigEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
    }
    return packet(Pkt.pointer, d)
}

func parsePointer(_ d: Data) -> (visible: Bool, x: Double, y: Double, pointW: Double, pointH: Double)? {
    guard d.count >= 5 else { return nil }
    let b = [UInt8](d.prefix(9))
    let x = Double(Int(b[1]) << 8 | Int(b[2])) / 65535
    let y = Double(Int(b[3]) << 8 | Int(b[4])) / 65535
    var pw = 0.0, ph = 0.0
    if b.count >= 9 {
        pw = Double(Int(b[5]) << 8 | Int(b[6]))
        ph = Double(Int(b[7]) << 8 | Int(b[8]))
    }
    return (b[0] != 0, x, y, pw, ph)
}

/// The sender's own pointer picture, so the receiver shows the arrow (or I-beam, resize
/// handle …) that Mac is really displaying instead of a drawn stand-in. The hot spot is
/// measured from the top-left of the image, which is how the overlay draws it.
func cursorPacket(png: Data, hot: CGPoint, size: CGSize) -> Data {
    var d = Data()
    for v in [hot.x, hot.y, size.width, size.height] {
        var n = UInt16(max(0, min(65535, v))).bigEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
    }
    d.append(png)
    return packet(Pkt.cursor, d)
}

func parseCursor(_ d: Data) -> (png: Data, hot: CGPoint, size: CGSize)? {
    guard d.count > 8 else { return nil }
    let b = [UInt8](d.prefix(8))
    func u(_ i: Int) -> CGFloat { CGFloat(Int(b[i * 2]) << 8 | Int(b[i * 2 + 1])) }
    return (Data(d.dropFirst(8)), CGPoint(x: u(0), y: u(1)), CGSize(width: u(2), height: u(3)))
}

func pingPacket(_ timestamp: UInt64) -> Data {
    var d = Data()
    for i in (0..<8).reversed() { d.append(UInt8((timestamp >> (UInt64(i) * 8)) & 0xff)) }
    return packet(Pkt.ping, d)
}

func parseTimestamp(_ d: Data) -> UInt64? {
    guard d.count >= 8 else { return nil }
    var v: UInt64 = 0
    for b in d.prefix(8) { v = v << 8 | UInt64(b) }
    return v
}

func authPacket(code: String, name: String, ctrl: Bool) -> Data {
    let o: [String: Any] = ["code": code, "name": name, "ctrl": ctrl]
    return packet(Pkt.auth, (try? JSONSerialization.data(withJSONObject: o)) ?? Data())
}

func parseAuth(_ d: Data) -> (code: String, name: String, ctrl: Bool)? {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
    return (o["code"] as? String ?? "", o["name"] as? String ?? "Unknown Mac", o["ctrl"] as? Bool ?? false)
}
