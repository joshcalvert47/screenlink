import Cocoa
import VideoToolbox
import AVFoundation
import CoreMedia
import CoreGraphics
import ImageIO

struct StreamStats {
    var fps = 0
    var mbps = 0.0
    var skipped = 0
    var short: String { String(format: "%d fps · %.1f Mb/s", fps, mbps) }
    var detail: String { short + (skipped > 0 ? " · skipped \(skipped)" : "") }
}

/// One stream to one receiver. The controller makes a new Sender when a setting changes.
final class Sender {
    let endpoint: NWEndpoint
    let peerName: String
    let hiDPI: Bool
    /// True when the picture should follow the receiver's native size (rebuild if it changes).
    let useNative: Bool
    let bitrate: Int
    /// Set once the stream's connection is up and shows it left over an Ethernet port.
    /// A cable has bandwidth to spare, so it is spent on a steady 60 fps.
    private var onEthernet = false
    private let code: String
    private(set) var size: (Int, Int)

    var onState: ((Bool, String) -> Void)?   // active, status message (always on main)
    var onStats: ((StreamStats) -> Void)?
    var onLatency: ((Double) -> Void)?
    var onInfo: ((PeerInfo) -> Void)?
    var onAuthFailed: (() -> Void)?

    private let q = DispatchQueue(label: "screenlink.sender")
    /// "Ethernet first" is a preference, not a cage: it is cleared when a connection pinned to
    /// the cable cannot be made, so the stream still starts over Wi-Fi instead of failing.
    private var pinnedToCable: Bool
    /// True once the video connection was up, so a later drop retries instead of falling back.
    private var everConnected = false
    private var videoConn: NWConnection?
    private var ctrlConn: NWConnection?
    private var display: CGVirtualDisplay?
    private var stream: CGDisplayStream?
    private var session: VTCompressionSession?
    private var statTimer: DispatchSourceTimer?
    private var pointerTimer: Timer?
    private var pingTimer: Timer?

    // Touched on `q` only.
    private var inflight = 0
    private var inflightLimit = 150_000
    private var needKey = true
    private var statFrames = 0, statBytes = 0, statDropped = 0
    private var authorized = false
    private var stopped = false
    private var lastPointer: Data?
    private var lastCursor: (png: Data, hot: CGPoint, size: CGSize)?
    private var lastCursorCheck = Date.distantPast
    private var captureIdleLogs = 0
    private var lastHello: PeerInfo?
    private var displayID: CGDirectDisplayID = 0
    /// Last time any packet arrived from the receiver. Used to notice a dead cable or sleep.
    private var lastRx = Date()
    /// The rate the encoder is really using (the menu setting only picks the Wi-Fi rate).
    private var streamRate = 0

    init(endpoint: NWEndpoint, peerName: String, code: String, width: Int, height: Int,
         bitrate: Int, hiDPI: Bool, useNative: Bool, ethernetFirst: Bool) {
        self.endpoint = endpoint
        self.peerName = peerName
        self.code = code
        self.size = (width, height)
        self.bitrate = bitrate
        self.hiDPI = hiDPI
        self.useNative = useNative
        pinnedToCable = ethernetFirst
        inflightLimit = max(bitrate / 8 / 25, 500_000)   // ~40 ms of data, and enough for a key frame
        // Remember the MacBook's own screen mode before any virtual display exists.
        BuiltInDisplay.remember()
    }

    var isStreaming: Bool { authorized }

    /// The controller lets go of a sender when its connection drops, which can happen while
    /// the stream is still running. Releasing a live display stream is what makes the display
    /// server deliver one last frame to a handler that no longer exists, so stop it here too.
    deinit {
        if let s = stream { s.stop(); StoppedStreams.hold(s) }
        stream = nil
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        display = nil
    }

    // MARK: Lifecycle

    func start() {
        // Without Screen Recording permission every capture returns nothing, which looks
        // like a connected stream that never shows a picture. Say so instead.
        if #available(macOS 10.15, *) {
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
                log("sender: Screen Recording permission is missing — allow ScreenLink in System Settings")
                report(false, "Screen Recording permission needed — allow ScreenLink in System Settings")
                return
            }
        }
        openVideo()
    }

    /// Opens the video connection on the cable when one is up, otherwise anywhere.
    private func openVideo() {
        videoConn?.cancel()
        let c = NWConnection(to: endpoint, using: tcpParams(ethernetFirst: pinnedToCable, to: endpoint))
        videoConn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self, !self.stopped else { return }
            switch st {
            case .ready:
                self.everConnected = true
                self.updateLink(c)
                log("sender: connected to \(self.peerName)")
                self.sendAuth(on: c, ctrl: false)
                self.readLoop(c)
            case .failed(let e):
                guard !self.fallBackToAny(e) else { return }
                self.fail("Connection failed: \(e.localizedDescription)")
            case .waiting(let e):
                guard !self.fallBackToAny(e) else { return }
                self.report(false, "Waiting for \(self.peerName)… (\(e.localizedDescription))")
            default:
                break
            }
        }
        c.start(queue: q)
    }

    /// A cable port with an address can still sit on a different subnet than the receiver; a
    /// connection pinned to it would then wait or fail forever. One unpinned attempt is made
    /// before anything is reported as unreachable.
    private func fallBackToAny(_ e: NWError) -> Bool {
        guard pinnedToCable, !everConnected else { return false }
        pinnedToCable = false
        log("sender: cable path unavailable (\(e.localizedDescription)) — trying any interface")
        openVideo()
        return true
    }

    func stop() {
        stopped = true
        authorized = false
        onMain { [weak self] in
            self?.pointerTimer?.invalidate(); self?.pointerTimer = nil
            self?.pingTimer?.invalidate(); self?.pingTimer = nil
        }
        // Every capture object belongs to `q`, the queue its frames arrive on; stopping it
        // from the main thread while a frame is being delivered is a use-after-free. The
        // block holds the sender alive, so the teardown still runs if the controller has
        // already dropped its reference.
        q.async { [self] in
            statTimer?.cancel(); statTimer = nil
            stopCapture()
            // Tell the receiver the stream is over, so it resets to "waiting" at once
            // instead of holding the last picture until the socket close is noticed.
            let bye = packet(Pkt.bye, Data())
            let v = videoConn, ctl = ctrlConn
            if let c = v { c.send(content: bye, completion: .contentProcessed { _ in }) }
            if let c = ctl { c.send(content: bye, completion: .contentProcessed { _ in }) }
            videoConn = nil; ctrlConn = nil
            q.asyncAfter(deadline: .now() + 0.08) {
                v?.cancel()
                ctl?.cancel()
            }
        }
    }

    /// Stops the encoder and the virtual display and asks the stream to stop. Runs on `q`.
    private func stopCapture() {
        if let s = stream { holdStoppedStream(s) }
        stream = nil
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        display = nil   // releasing removes the virtual display
        displayID = 0
        // Releasing a display can make macOS re-pick the built-in screen mode. Put it back.
        BuiltInDisplay.restoreIfNeeded()
    }

    /// Core Graphics only allows a display stream to be released once the display server has
    /// called its handler with `kCGDisplayStreamFrameStatusStopped`. Releasing it right after
    /// `stop()` — as this used to — leaves SkyLight delivering one last frame to a handler that
    /// Swift has already freed, which crashes on a null call.
    private func holdStoppedStream(_ s: CGDisplayStream) {
        s.stop()
        StoppedStreams.hold(s)
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        log("sender: \(message)")
        stop()
        report(false, message)
    }

    private func report(_ active: Bool, _ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onState?(active, message) }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: Auth handshake

    /// Notice whether the stream left over an Ethernet port. A dock's Ethernet with a DHCP
    /// address looks like every other link before the connection exists; the address the
    /// connection actually used tells it for certain.
    private func updateLink(_ c: NWConnection) {
        guard case let .hostPort(host, _) = c.currentPath?.localEndpoint else { return }
        let address = "\(host)"
        guard !address.contains(":") else { return }   // IPv6: cannot tell, stay conservative
        onEthernet = localIPv4s().contains { $0.wired && $0.ipv4 == address }
    }

    private func sendAuth(on c: NWConnection, ctrl: Bool) {
        let name = Host.current().localizedName ?? "Mac"
        c.send(content: authPacket(code: code, name: name, ctrl: ctrl), completion: .contentProcessed { _ in })
    }

    private func beginStreaming() {
        guard !stopped else { return }
        // The hello usually arrives before auth completes; honour it so the first frame is the right size.
        if useNative, let hello = lastHello, hello.known { size = (hello.w, hello.h) }
        guard makeDisplayAndEncoder() else { return }
        guard startCapture() else {
            log("sender: capture failed — Screen Recording permission is missing?")
            report(false, "Screen Recording permission needed — allow ScreenLink in System Settings")
            return
        }
        startStats()
        startControlConnection()
        let dpi = hiDPI ? " HiDPI" : ""
        report(true, "Streaming to \(peerName) (\(size.0)x\(size.1)\(dpi))")
        log("sender: streaming \(size.0)x\(size.1)\(dpi) at \((streamRate > 0 ? streamRate : bitrate) / 1_000_000) Mbps to \(peerName)")
    }

    // MARK: Connections

    private func startControlConnection() {
        guard ctrlConn == nil else { return }
        let c = NWConnection(to: endpoint, using: tcpParams(ethernetFirst: pinnedToCable, to: endpoint))
        ctrlConn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self, !self.stopped else { return }
            switch st {
            case .ready:
                self.sendAuth(on: c, ctrl: true)
                self.readLoop(c)
            case .failed, .cancelled:
                self.ctrlConn = nil
            default:
                break
            }
        }
        c.start(queue: q)
    }

    private func readLoop(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] d, _, _, err in
            guard let self = self, !self.stopped, err == nil, let d = d, d.count == 5 else { return }
            let b = [UInt8](d)
            let len = Int(b[1]) << 24 | Int(b[2]) << 16 | Int(b[3]) << 8 | Int(b[4])
            guard len >= 0, len < 100_000 else { return }
            if len == 0 {
                self.handle(b[0], Data(), c)
                self.readLoop(c)
                return
            }
            c.receive(minimumIncompleteLength: len, maximumLength: len) { p, _, _, err in
                guard !self.stopped, err == nil, let p = p, p.count == len else { return }
                self.handle(b[0], Data(p), c)
                self.readLoop(c)
            }
        }
    }

    private func handle(_ type: UInt8, _ payload: Data, _ c: NWConnection) {
        lastRx = Date()
        switch type {
        case Pkt.hello:
            guard let info = parseHello(payload) else { return }
            lastHello = info
            log("sender: hello from \(info.name) \(info.sizeText) scale \(info.scale) \(info.hz) Hz (receiver build \(info.build.isEmpty ? "old" : info.build))")
            DispatchQueue.main.async { [weak self] in self?.onInfo?(info) }
            maybeRebuild(to: info)
        case Pkt.keyframe:
            needKey = true
        case Pkt.authResult:
            guard payload.first == 1 else {
                log("sender: auth rejected by \(peerName)")
                DispatchQueue.main.async { [weak self] in self?.onAuthFailed?() }
                fail("Receiver rejected the connection — check the pairing code")
                return
            }
            authorized = true
            if c === videoConn {
                beginStreaming()
            } else {
                startPointerLoop()
                startPingLoop()
            }
        case Pkt.pong:
            guard let t = parseTimestamp(payload) else { return }
            let rtt = Double(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000
            DispatchQueue.main.async { [weak self] in self?.onLatency?(rtt) }
        default:
            break
        }
    }

    private func send(_ c: NWConnection, _ d: Data) {
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    private func sendData(_ d: Data) {
        guard let c = videoConn else { return }
        inflight += d.count
        statBytes += d.count
        c.send(content: d, completion: .contentProcessed { [weak self] err in
            if let err = err { log("sender: send failed — \(err.localizedDescription)") }
            self?.q.async { self?.inflight -= d.count }
        })
    }

    // MARK: Pointer + latency (control channel)

    private func startPointerLoop() {
        onMain { [weak self] in
            guard let self = self else { return }
            self.pointerTimer?.invalidate()
            self.lastCursor = nil   // a new session gets the picture again
            self.lastCursorCheck = .distantPast
            self.pointerTimer = scheduledTimer(every: 1.0 / 60.0, repeats: true) { [weak self] in
                self?.sendPointer()
                self?.sendCursor()
            }
            self.sendCursor()
        }
    }

    /// The pointer is a small message on its own connection, so it does not queue behind video.
    private func sendPointer() {
        guard displayID != 0 else { return }
        let bounds = CGDisplayBounds(displayID)
        let mouse = NSEvent.mouseLocation
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let point = CGPoint(x: mouse.x, y: mainHeight - mouse.y)   // Cocoa -> CG (top-left origin)
        let inside = bounds.width > 0 && bounds.height > 0 && bounds.contains(point)
        let payload = pointerPacket(visible: inside,
                                    x: inside ? Double((point.x - bounds.minX) / bounds.width) : 0,
                                    y: inside ? Double((point.y - bounds.minY) / bounds.height) : 0,
                                    pointW: Double(bounds.width), pointH: Double(bounds.height))
        guard payload != lastPointer else { return }
        lastPointer = payload
        sendOnControl(payload)
    }

    /// Send the shared Mac's own cursor picture whenever it changes, so the receiver shows
    /// the real hand, crosshair or resize handle rather than a drawn look-alike.
    private func sendCursor() {
        // `NSCursor.currentSystem` hands out a new object on every query, so identity cannot
        // be the change test: compare the picture itself, a few times a second. Encoding it on
        // every pointer tick would keep the main thread busy with a PNG for an unchanged arrow.
        let now = Date()
        guard now.timeIntervalSince(lastCursorCheck) >= 0.25 else { return }
        lastCursorCheck = now
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image
        // The plain arrow and the I-beam are drawn by the window server and have no bitmap
        // AppKit will hand out. An empty picture asks the receiver to use its drawn arrow
        // instead of leaving the last shape on screen.
        let png = image.size.width > 0 ? pngData(image) : nil
        let size = png == nil ? .zero : image.size
        // `NSCursor.hotSpot` is measured from the top-left of the image, which is exactly what
        // the overlay draws against: flipping it here would put the cursor one hot-spot height
        // away from the point that receives the click.
        let hot = png == nil ? .zero : cursor.hotSpot
        if let last = lastCursor, last.png == (png ?? Data()), last.hot == hot, last.size == size { return }
        lastCursor = (png ?? Data(), hot, size)
        sendOnControl(cursorPacket(png: png ?? Data(), hot: hot, size: size))
    }

    /// The pointer loop reads AppKit state on the main thread; the connection itself is only
    /// ever touched on `q`.
    private func sendOnControl(_ d: Data) {
        q.async { [weak self] in
            guard let self = self, !self.stopped, let c = self.ctrlConn else { return }
            self.send(c, d)
        }
    }

    /// The cursor's bitmap as PNG. Taken straight from its `CGImage` rather than through
    /// `tiffRepresentation` + `NSBitmapImageRep`, which re-encodes a system cursor image on the
    /// main thread every time its shape changes. Cursors are tiny, so this only runs at 4 Hz.
    private func pngData(_ image: NSImage) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dst, cg, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return out as Data
    }

    private func startPingLoop() {
        onMain { [weak self] in
            guard let self = self else { return }
            self.pingTimer?.invalidate()
            self.pingTimer = scheduledTimer(every: 1, repeats: true) { [weak self] in
                guard let self = self, let c = self.ctrlConn else { return }
                self.send(c, pingPacket(DispatchTime.now().uptimeNanoseconds))
                // No answer for 4 s: the cable was pulled or the receiver went away.
                self.q.async { [weak self] in
                    guard let self = self, !self.stopped, self.authorized else { return }
                    if Date().timeIntervalSince(self.lastRx) > 4 {
                        self.fail("Connection lost — reconnecting…")
                    }
                }
            }
        }
    }

    // MARK: Virtual display + encoder

    @discardableResult
    private func makeDisplayAndEncoder() -> Bool {
        let (w, h) = size
        // The private virtual-display API does not exist before macOS 11. On older systems
        // (macOS 10.10–10.15) mirror the main display instead.
        if NSClassFromString("CGVirtualDisplay") == nil {
            display = nil
            displayID = CGMainDisplayID()
            log("sender: no virtual display API — mirroring the main display")
            guard setupEncoder(w, h) else {
                fail("Encoder failed")
                return false
            }
            needKey = true
            return true
        }
        // macOS stores a display configuration per vendor/product/serial and restores it
        // every time a display with that identity connects. If the saved state is bad (for
        // example after "Stop Extending" in the menu bar), the display is created but never
        // joins the desktop: no "ScreenLink Display" and only black frames. Each failed
        // attempt moves to the next serial, which gives macOS a clean identity to use.
        var serial = Sender.storedSerial()
        var created: CGVirtualDisplay?
        for attempt in 0..<12 {
            let desc = CGVirtualDisplayDescriptor()
            desc.queue = q
            desc.name = "ScreenLink Display"
            // The HiDPI mode is twice the size in pixels. A smaller ceiling makes macOS reject
            // that mode, and a display left with only a 1x mode can stay offline on macOS 27.
            let pixelW = w * (hiDPI ? 2 : 1), pixelH = h * (hiDPI ? 2 : 1)
            desc.maxPixelsWide = UInt32(pixelW)
            desc.maxPixelsHigh = UInt32(pixelH)
            let ppi = hiDPI ? 220.0 : 110.0
            desc.sizeInMillimeters = CGSize(width: 25.4 * Double(w) / ppi, height: 25.4 * Double(h) / ppi)
            desc.vendorID = 0x4C4B; desc.productID = 0x0001; desc.serialNum = serial
            guard let d = CGVirtualDisplay(descriptor: desc) else {
                log("sender: could not create the virtual display (serial \(serial)) — trying a new identity")
                serial = attempt == 0 ? UInt32.random(in: 100...60_000) : serial &+ 1
                continue
            }
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = hiDPI ? 1 : 0
            var modes = [CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 60)]
            if hiDPI { modes.append(CGVirtualDisplayMode(width: UInt32(w / 2), height: UInt32(h / 2), refreshRate: 60)) }
            settings.modes = modes
            guard d.apply(settings) else {
                log("sender: could not apply display settings (serial \(serial)) — trying a new identity")
                serial = attempt == 0 ? UInt32.random(in: 100...60_000) : serial &+ 1
                continue
            }
            let id = d.displayID
            // Wait for WindowServer to put the display into the desktop. A saved bad config
            // leaves the display object existing but offline, which captures as black.
            var online = false
            for _ in 0..<20 {
                if CGDisplayIsOnline(id) != 0 && CGDisplayIsActive(id) == 1 { online = true; break }
                usleep(50_000)
            }
            if online {
                created = d
                Sender.saveSerial(serial)
                break
            }
            log("sender: virtual display did not come online (serial \(serial)) — trying a new identity")
            serial = attempt == 0 ? UInt32.random(in: 100...60_000) : serial &+ 1
        }
        guard let d = created else {
            fail("Could not bring the virtual display online")
            return false
        }
        display = d
        displayID = d.displayID
        let id = d.displayID
        log("sender: virtual display ready (id \(id), serial \(serial))")
        // macOS can treat the virtual display as a TV and put it in a mirror set. Detach it
        // so the desktop extends onto it rather than mirroring the built-in screen.
        for delay in [0.5, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, !self.stopped, self.displayID == id else { return }
                Sender.ensureNotMirrored(id)
            }
        }

        guard setupEncoder(w, h) else {
            fail("Encoder failed")
            return false
        }
        needKey = true
        if hiDPI {
            q.asyncAfter(deadline: .now() + 1) { Sender.selectHiDPIMode(id, pixelWidth: w) }
        }
        return true
    }

    private static let serialKey = "virtualDisplaySerial"

    private static func storedSerial() -> UInt32 {
        let saved = UserDefaults.standard.integer(forKey: serialKey)
        return saved > 0 ? UInt32(saved) : 1
    }

    private static func saveSerial(_ serial: UInt32) {
        UserDefaults.standard.set(Int(serial), forKey: serialKey)
    }

    /// A display-mode change means the picture should follow the receiver again.
    private func maybeRebuild(to info: PeerInfo) {
        guard useNative, authorized, info.known, (info.w, info.h) != size else { return }
        log("sender: receiver is now \(info.w)x\(info.h) — rebuilding")
        size = (info.w, info.h)
        stopCapture()
        report(true, "Receiver changed its display — rebuilding at \(info.w)x\(info.h)…")
        q.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self = self, !self.stopped, self.authorized else { return }
            if self.makeDisplayAndEncoder() { self.startCapture() }
        }
    }

    /// Detaches the virtual display from a system mirror set so it is an extended desktop.
    /// Session scope: a permanent mirror change on a virtual display is refused.
    private static func ensureNotMirrored(_ id: CGDirectDisplayID) {
        guard CGDisplayIsInMirrorSet(id) == 1 else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        // Also detach any display that mirrors the virtual one.
        var n: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &n)
        var list = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetActiveDisplayList(n, &list, &n)
        for other in list where other != id && CGDisplayMirrorsDisplay(other) == id {
            CGConfigureDisplayMirrorOfDisplay(config, other, kCGNullDirectDisplay)
        }
        let err = CGCompleteDisplayConfiguration(config, .forSession)
        log("sender: detached the virtual display from a mirror set (result \(err.rawValue))")
    }

    static func selectHiDPIMode(_ id: CGDirectDisplayID, pixelWidth: Int) {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode],
              let mode = modes.filter({ $0.pixelWidth == pixelWidth }).min(by: { $0.width < $1.width }) else {
            log("sender: no \(pixelWidth) pixel wide mode found — capture may be scaled")
            return
        }
        var cfg: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&cfg) == .success {
            CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
            let err = CGCompleteDisplayConfiguration(cfg, .forSession)
            log("sender: virtual display mode \(mode.width)x\(mode.height) pt, \(mode.pixelWidth)x\(mode.pixelHeight) px (result \(err.rawValue))")
        }
    }

    private func setupEncoder(_ w: Int, _ h: Int) -> Bool {
        // Wired: raise the budget to what 60 fps needs instead of squeezing the picture into
        // a Wi-Fi sized rate, where the encoder has to drop frames under motion.
        let rate = onEthernet ? max(bitrate, bitrateFor60fps(w, h)) : bitrate
        streamRate = rate
        inflightLimit = max(rate / 8 / 25, 500_000)   // ~40 ms of data keeps dragging responsive
        // Low-latency rate control turns off look-ahead and frame reordering, so the encoder
        // answers a moving window at once instead of holding a few frames first.
        var spec: [CFString: Any] = [:]
        if #available(macOS 11.3, *) {
            spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = kCFBooleanTrue
        }
        var s: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec.isEmpty ? nil : spec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: encodeCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &s) == noErr, let session = s else { return false }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // High profile gives finer quantisation and better motion handling than Main.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // CABAC packs more detail into the same bits than CAVLC (macOS 10.9+).
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: rate))
        // Allow a burst of motion to use spare bits instead of turning blocky.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [NSNumber(value: Int(Double(rate) * 1.5 / 8)), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 60))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        // Tag the video as BT.709 so the iMac shows the same colours as the MacBook.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries,
                             value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction,
                             value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if onEthernet {
            // Keep quality while moving: do not ask the encoder to trade detail for speed.
            if #available(macOS 11.0, *) {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                                     value: kCFBooleanFalse)
            }
            // Stop the encoder from spending too few bits on small text in quiet areas.
            if #available(macOS 12.0, *) {
                let st = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                                              value: NSNumber(value: 24))
                log("sender: text quality cap (QP 24) \(st == noErr ? "on" : "not accepted: \(st)")")
            }
            log("sender: Ethernet link — \(rate / 1_000_000) Mbps for 60 fps at \(w)x\(h)")
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
        return true
    }

    // MARK: Capture

    @discardableResult
    private func startCapture() -> Bool {
        guard !stopped, displayID != 0 else { return false }
        if let old = stream { holdStoppedStream(old) }
        let (w, h) = size
        guard let newStream = (CGDisplayStream(dispatchQueueDisplay: displayID, outputWidth: w, outputHeight: h,
                                 pixelFormat: Int32(kCVPixelFormatType_32BGRA),
                                 // The pointer travels on the control channel, so don't burn it into the video.
                                 // One frame of queue depth and no hold-back time: less waiting on the sender.
                                 properties: [CGDisplayStream.showCursor: false,
                                              CGDisplayStream.queueDepth: 1,
                                              CGDisplayStream.minimumFrameTime: 1.0 / 60.0] as CFDictionary, queue: q) {
            [weak self] status, _, surface, _ in
            guard let self = self, !self.stopped else { return }
            guard status == .frameComplete, let surface = surface, let session = self.session else {
                if self.captureIdleLogs < 3 {
                    self.captureIdleLogs += 1
                    log("sender: capture callback status \(status.rawValue), surface \(surface != nil)")
                }
                return
            }
            // Backpressure: skip frames BEFORE encoding, so lag cannot build up and the picture stays clean.
            if self.inflight > self.inflightLimit { self.statDropped += 1; return }
            var pb: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(nil, surface, nil, &pb) == kCVReturnSuccess,
                  let buffer = pb?.takeRetainedValue() else { return }
            // Tell the encoder which colour space the screen pixels use, so it converts
            // them to YCbCr with the same matrix the receiver will use to convert back.
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            var props: CFDictionary? = nil
            if self.needKey {
                props = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
                self.needKey = false
            }
            // The block form of EncodeFrame needs macOS 10.11; the callback form (set up in
            // setupEncoder) works from 10.8.
            VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                duration: CMTime.invalid, frameProperties: props,
                sourceFrameRefcon: nil, infoFlagsOut: nil)
        }) else {
            log("sender: CGDisplayStream returned nil — Screen Recording permission blocked capture")
            return false
        }
        stream = newStream
        let err = newStream.start()
        log("sender: capture started on display \(displayID) at \(w)x\(h) (result \(err.rawValue))")
        if err.rawValue != 0 {
            stream = nil
            return false
        }
        return true
    }

    fileprivate func handleEncoded(_ sb: CMSampleBuffer) {
        if statFrames < 3 { log("sender: encoded frame received (videoConn \(videoConn != nil))") }
        q.async { [weak self] in self?.send(sb) }
    }

    private func send(_ sb: CMSampleBuffer) {
        let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (atts?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        if !notSync, let fd = CMSampleBufferGetFormatDescription(sb) {
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?; var sz = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &sz, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = p {
                    sendData(packet(UInt8(i + 1), Data(bytes: p, count: sz)))
                }
            }
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        var len = 0; var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len,
                                          dataPointerOut: &ptr) == noErr, let ptr = ptr else { return }
        sendData(packet(Pkt.frame, Data(bytes: ptr, count: len)))
        statFrames += 1
        if statFrames <= 3 { log("sender: sent frame \(statFrames) (\(len) bytes, key \(!notSync))") }
    }

    // MARK: Stats

    private func startStats() {
        statTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let stats = StreamStats(fps: self.statFrames,
                                    mbps: Double(self.statBytes) * 8 / 1_000_000,
                                    skipped: self.statDropped)
            self.statFrames = 0; self.statBytes = 0; self.statDropped = 0
            DispatchQueue.main.async { self.onStats?(stats) }
        }
        t.resume()
        statTimer = t
    }
}

/// VideoToolbox output callback. The refcon is the live Sender whose session produced the frame.
private let encodeCallback: VTCompressionOutputCallback = { refcon, _, status, _, sb in
    if status != noErr { log("sender: encoder callback status \(status)") }
    guard status == noErr, let sb = sb, let refcon = refcon else { return }
    let sender = Unmanaged<Sender>.fromOpaque(refcon).takeUnretainedValue()
    sender.handleEncoded(sb)
}

/// Keeps the MacBook's own screen mode stable. Creating or removing the virtual display, or
/// waking from sleep, can make macOS switch the built-in display to a zoomed mode for a while.
/// Save the mode and put it back when that happens.
enum BuiltInDisplay {
    static let id: CGDirectDisplayID = {
        var n: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &n)
        var list = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetActiveDisplayList(n, &list, &n)
        return list.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()
    }()

    private static var savedMode: CGDisplayMode?
    private static let lock = NSLock()

    /// Save the current mode of the built-in screen. Log only when it changes.
    static func remember() {
        lock.lock(); defer { lock.unlock() }
        guard let mode = CGDisplayCopyDisplayMode(id) else { return }
        if let old = savedMode, old.ioDisplayModeID == mode.ioDisplayModeID { return }
        savedMode = mode
        log("sender: built-in display mode saved (\(mode.pixelWidth)x\(mode.pixelHeight), id \(mode.ioDisplayModeID))")
    }

    /// Put the built-in screen back in its saved mode if macOS changed it.
    static func restoreIfNeeded() {
        lock.lock()
        let mode = savedMode
        lock.unlock()
        guard let mode = mode, let current = CGDisplayCopyDisplayMode(id),
              current.ioDisplayModeID != mode.ioDisplayModeID else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        let err = CGCompleteDisplayConfiguration(cfg, .forSession)
        log("sender: built-in display mode was \(current.pixelWidth)x\(current.pixelHeight) — restored \(mode.pixelWidth)x\(mode.pixelHeight) (result \(err.rawValue))")
    }
}

/// Display streams that have been asked to stop but are still delivering their last callback.
/// Holding them here keeps the stream (and with it the frame handler SkyLight calls) alive
/// until the display server is done with it.
enum StoppedStreams {
    private static let lock = NSLock()
    private static var held: [CGDisplayStream] = []

    static func hold(_ s: CGDisplayStream) {
        lock.lock(); held.append(s); lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            lock.lock()
            held.removeAll { $0 === s }
            lock.unlock()
        }
    }
}
