import Cocoa
import VideoToolbox
import AVFoundation
import CoreMedia
import CoreGraphics
import ImageIO

/// Draws the remote pointer locally and shows the pairing code while idle.
final class PointerOverlayView: NSView {
    /// Normalized (0…1) position with the origin at the top-left of the video.
    var pointer: CGPoint? { didSet { needsDisplay = true } }
    /// Pixel size of the picture being shown. The layer letterboxes it, so the pointer has to
    /// follow that fitted rect rather than the whole view, or it drifts off the content.
    var videoSize: CGSize = .zero { didSet { needsDisplay = true } }
    /// Point size of the sender's display: the picture is a scaled copy of it, so the pointer
    /// is drawn at the size it has over there.
    var remotePointSize: CGSize = .zero
    /// Extra multiplier for the pointer. 0 keeps it at the size it has on the shared Mac.
    var pointerScale: Double = 0
    /// The sender's own cursor bitmap, decoded off the main thread. A `CGImage` rather than an
    /// `NSImage`: an image view is main-thread only, and this one is built on the receiver queue.
    var cursorImage: CGImage? { didSet { needsDisplay = true } }
    /// The cursor's size in the sender's points, not its pixels: a Retina cursor is twice as
    /// many pixels as it is points wide, and it has to be drawn at the point size.
    var cursorSize: CGSize = .zero { didSet { needsDisplay = true } }
    /// Hot spot measured from the top-left of the image, how the sender reports it.
    var cursorHotspot: CGPoint = .zero
    var idleText: String? { didSet { needsDisplay = true } }

    override var isOpaque: Bool { false }
    /// Where the video actually sits inside the view (matches the layer's `resizeAspect`).
    private var videoRect: NSRect {
        guard videoSize.width > 0, videoSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return bounds }
        let s = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let w = videoSize.width * s, h = videoSize.height * s
        return NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard NSGraphicsContext.current?.cgContext != nil else { return }
        if let p = pointer {
            let r = videoRect
            let tip = NSPoint(x: r.minX + p.x * r.width, y: r.minY + (1 - p.y) * r.height)
            let k = remotePointSize.width > 0 ? r.width / remotePointSize.width : 1
            let m = pointerScale > 0 ? CGFloat(pointerScale) : 1
            let scale = min(max(k * m, 0.15), 8)
            if let image = cursorImage, cursorSize.width > 0, cursorSize.height > 0 {
                drawCursor(image, at: tip, scale: scale)
            } else {
                drawArrow(at: tip, scale: scale)
            }
        }
        if let text = idleText, !text.isEmpty {
            drawBanner(text)
        }
    }

    /// A 16 pt arrow — the size of the system cursor — multiplied by how much the picture is
    /// scaled relative to the sender's display.
    private func drawArrow(at tip: NSPoint, scale k: CGFloat) {
        // This view is not flipped, so y grows upward: the tail of the cursor must go to
        // *lower* y than the tip, otherwise the arrow comes out upside down.
        let path = NSBezierPath()
        path.move(to: tip)
        path.line(to: NSPoint(x: tip.x, y: tip.y - 15.1 * k))
        path.line(to: NSPoint(x: tip.x + 4 * k, y: tip.y - 11.1 * k))
        path.line(to: NSPoint(x: tip.x + 6.7 * k, y: tip.y - 16 * k))
        path.line(to: NSPoint(x: tip.x + 8.9 * k, y: tip.y - 15.1 * k))
        path.line(to: NSPoint(x: tip.x + 6.2 * k, y: tip.y - 10.2 * k))
        path.line(to: NSPoint(x: tip.x + 10.7 * k, y: tip.y - 10.2 * k))
        path.close()
        path.lineJoinStyle = .round
        NSColor.white.setStroke()
        path.lineWidth = max(1, 1.5 * k)
        path.stroke()
        NSColor.black.setFill()
        path.fill()
    }

    /// The sender's real cursor bitmap, its hot spot exactly on the pointer position.
    private func drawCursor(_ image: CGImage, at tip: NSPoint, scale k: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              k.isFinite, tip.x.isFinite, tip.y.isFinite,
              cursorSize.width.isFinite, cursorSize.height.isFinite else { return }
        let size = CGSize(width: cursorSize.width * k, height: cursorSize.height * k)
        let rect = NSRect(x: tip.x - cursorHotspot.x * k,
                          y: tip.y + cursorHotspot.y * k - size.height,
                          width: size.width, height: size.height)
        // A wild pointer packet must not turn into a wild draw rect.
        guard rect.width > 0, rect.height > 0, rect.width <= 512, rect.height <= 512,
              rect.minX.isFinite, rect.minY.isFinite else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }

    private func drawBanner(_ text: String) {
        let font: NSFont
        if #available(macOS 10.15, *) {
            font = NSFont.monospacedSystemFont(ofSize: 20, weight: .medium)
        } else {
            font = NSFont.userFixedPitchFont(ofSize: 20) ?? NSFont.systemFont(ofSize: 20)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad: CGFloat = 16
        let rect = NSRect(x: 24, y: 24, width: size.width + pad * 2, height: size.height + pad)
        NSColor(calibratedWhite: 0, alpha: 0.65).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
        (text as NSString).draw(at: NSPoint(x: rect.minX + pad, y: rect.minY + pad / 2), withAttributes: attrs)
    }
}

/// Accepts one stream, decodes it into an AVSampleBufferDisplayLayer, and echoes pointer/ping traffic.
final class Receiver {
    let code: String
    let askBeforeAccept: Bool
    let ethernetFirst: Bool
    private(set) var info = PeerInfo()

    var onInfo: ((PeerInfo) -> Void)?

    private let q = DispatchQueue(label: "screenlink.receiver")
    private var listener: NWListener?
    private var videoConn: NWConnection?
    private var ctrlConn: NWConnection?
    private var videoAuthorized = false
    private var sps: Data?
    private var pps: Data?
    private var fmt: CMVideoFormatDescription?
    private var screenObserver: NSObjectProtocol?
    private var decodeObserver: NSObjectProtocol?
    /// Monotonic presentation timestamps. AVSampleBufferDisplayLayer on macOS 10.10 can
    /// refuse a sample that has no timing info at all and leave the screen black.
    private var frameCounter: Int64 = 0
    /// Frames waiting for the display layer, and the queue that feeds it the way
    /// AVSampleBufferDisplayLayer expects: only while it is ready for more data. Feeding it
    /// faster makes the layer freeze after one or two frames (known on older macOS).
    private let mediaDataQueue = DispatchQueue(label: "screenlink.receiver.feed")
    // Feed state. Touched on `mediaDataQueue` only, so a reset is always ordered before the
    // frames of a new connection and never races with the layer's ready callback.
    private var pendingFrames: [CMSampleBuffer] = []
    private var requestingMediaData = false
    private var needVideoKey = true
    /// Set when the queue overflowed: flush the layer before the next key frame.
    private var needFlush = false
    private var framesEnqueued = 0
    private let responder = DiscoveryResponder()
    /// Macs allowed once during this run, so a sender that reconnects after a drop does not
    /// get asked again.
    private var sessionApproved = Set<String>()
    /// The real iMac pointer is hidden while it sits over the video, so only the sender's
    /// pointer is seen. ⌘K brings the real one back and hides it again.
    private var cursorTimer: Timer?
    private var keyMonitor: Any?
    private var localCursorHidden = false
    private var keepLocalCursor = false
    /// Main-thread copy of whether video is on screen (the socket state lives on `q`).
    private var streamingOnScreen = false
    /// Last time any packet arrived. A silent connection is a pulled cable or a sleeping Mac.
    private var lastPacket = Date()
    private var watchdog: DispatchSourceTimer?
    private var stopped = false
    private var hintWork: DispatchWorkItem?

    private(set) var layer = AVSampleBufferDisplayLayer()
    private var videoView: NSView?
    let overlay = PointerOverlayView()
    var window: NSWindow?

    init(code: String, askBeforeAccept: Bool, pointerScale: Double = 0, ethernetFirst: Bool = true) {
        self.code = code
        self.askBeforeAccept = askBeforeAccept
        self.ethernetFirst = ethernetFirst
        overlay.pointerScale = pointerScale
    }

    // MARK: Start / stop

    func start() throws {
        stopped = false
        buildWindow()
        info = currentInfo()
        log("receiver: native size \(info.sizeText) (\(info.model)), \(info.hz) Hz, code \(code.isEmpty ? "off" : code)")

        makeListener()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self, !self.stopped else { return }
            guard self.videoConn != nil || self.ctrlConn != nil else { return }
            if Date().timeIntervalSince(self.lastPacket) > 4 {
                log("receiver: sender silent for 4 s — closing the dead connection")
                if let c = self.videoConn {
                    self.videoConn?.cancel()
                    self.connectionClosed(c)
                }
                self.ctrlConn?.cancel(); self.ctrlConn = nil
                self.lastPacket = Date()
            }
        }
        t.resume()
        watchdog = t

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.screenChanged() }
        decodeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("AVSampleBufferDisplayLayerFailedToDecodeNotification"),
            object: nil, queue: nil) { [weak self] note in
            let err = note.userInfo?["AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey"]
            log("receiver: video decoder failed — \(err ?? "unknown")")
            guard let self = self else { return }
            self.q.async {
                self.resetFeed()
                self.requestKeyframe()
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.cursorTimer?.invalidate()
            self.cursorTimer = scheduledTimer(every: 0.12, repeats: true) { [weak self] in
                self?.updateLocalCursor()
            }
            self.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self = self else { return event }
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "k" {
                    self.keepLocalCursor.toggle()
                    log(self.keepLocalCursor ? "receiver: real cursor shown (⌘K)"
                                             : "receiver: real cursor hidden (⌘K)")
                    self.updateLocalCursor()
                    return nil
                }
                return event
            }
        }
    }

    /// The listener is open on every port even for "Ethernet first": requiring a wired port
    /// type leaves a USB adapter that Network.framework does not call Ethernet unbound, and
    /// then this Mac is discovered on the cable but refuses every connection. The cable is
    /// enforced per connection instead, on the address it arrived on.
    private func makeListener() {
        guard !stopped, listener == nil else { return }
        let l: NWListener
        do {
            l = try NWListener(using: tcpParams(), on: servicePort)
        } catch {
            log("receiver: could not open listener (\(error.localizedDescription)) — retrying")
            retryListener()
            return
        }
        applyService(l)
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self = self, let l = l, self.listener === l else { return }
            switch st {
            case .ready:
                log("receiver: listening on \(servicePort.rawValue)")
                // Advertise only now: a listener that never came up would be listed on the
                // other Mac and refuse the connection.
                self.responder.start(ethernetFirst: self.ethernetFirst,
                                     name: Host.current().localizedName ?? "Mac")
            case .waiting(let e):
                log("receiver: cannot listen — \(e.localizedDescription)")
            case .failed(let e):
                self.responder.stop()
                log("receiver: listener failed — \(e.localizedDescription) — reopening it")
                self.listener = nil
                l.cancel()
                self.retryListener()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            c.stateUpdateHandler = { [weak self] st in
                guard let self = self else { return }
                switch st {
                case .ready:
                    if self.ethernetFirst, self.cableIsUp(), self.arrivedOnCable(c) == false {
                        log("receiver: refused a connection that did not arrive on the cable")
                        c.cancel()
                        return
                    }
                    self.lastPacket = Date()
                    self.sendHello(to: c)
                case .failed, .cancelled:
                    self.connectionClosed(c)
                default:
                    break
                }
            }
            // A fresh connection means the sender is back. Do not let an old one time out the watchdog.
            self.lastPacket = Date()
            c.start(queue: self.q)
            self.readLoop(c)
        }
        l.start(queue: q)
        listener = l
    }

    /// A cable replug can kill the old listener. Open a new one without touching the window,
    /// so the receiver never needs a restart.
    private func retryListener() {
        q.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.makeListener()
        }
    }

    func stop() {
        stopped = true
        watchdog?.cancel(); watchdog = nil
        hintWork?.cancel(); hintWork = nil
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        if let o = decodeObserver { NotificationCenter.default.removeObserver(o); decodeObserver = nil }
        cursorTimer?.invalidate(); cursorTimer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        DispatchQueue.main.async { [weak self] in self?.showLocalCursor() }
        responder.stop()
        listener?.cancel(); listener = nil
        videoConn?.cancel(); videoConn = nil
        ctrlConn?.cancel(); ctrlConn = nil
        window?.close(); window = nil
        log("receiver: stopped")
    }

    func setInfo(_ new: PeerInfo) {
        guard new != info else { return }
        info = new
        listener?.service = nil
        if let l = listener { applyService(l) }
        onInfo?(new)
        log("receiver: native size is now \(new.sizeText)")
    }

    /// Whether this Mac has a cable port with an address. Without one, "Ethernet first" has
    /// nothing to insist on and a Wi-Fi sender is let in instead of being turned away.
    private func cableIsUp() -> Bool { localIPv4s().contains { $0.wired } }

    /// The local address a connection arrived on, when it is an IPv4 one we can judge.
    private func arrivedOnCable(_ c: NWConnection) -> Bool? {
        guard case let .hostPort(host, _) = c.currentPath?.localEndpoint else { return nil }
        let address = "\(host)"
        guard !address.contains(":") else { return nil }   // IPv6: cannot tell, let it in
        return localIPv4s().contains { $0.wired && $0.ipv4 == address }
    }

    // MARK: Advertising

    private func applyService(_ l: NWListener) {
        let name = Host.current().localizedName ?? "Mac"
        l.service = NWListener.Service(name: name, type: serviceType, domain: nil,
                                       txtRecord: txtRecordData(info.txt))
    }

    // MARK: Window

    private func buildWindow() {
        let fresh = AVSampleBufferDisplayLayer()
        fresh.videoGravity = .resizeAspect
        fresh.backgroundColor = NSColor.black.cgColor
        fresh.isHidden = true
        layer = fresh

        let vv = NSView()
        vv.wantsLayer = true
        vv.layer = fresh
        videoView = vv

        overlay.wantsLayer = true
        overlay.autoresizingMask = [.width, .height]
        overlay.idleText = waitingText

        let root = NSView()
        root.wantsLayer = true
        root.addSubview(vv)
        root.addSubview(overlay)
        vv.frame = root.bounds
        vv.autoresizingMask = [.width, .height]
        overlay.frame = root.bounds

        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let w = NSWindow(contentRect: screen, styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "ScreenLink Receiver"
        w.isReleasedWhenClosed = false
        w.contentView = root
        w.collectionBehavior = [.fullScreenPrimary]
        w.makeKeyAndOrderFront(nil)
        w.toggleFullScreen(nil)
        window = w
    }

    // MARK: Native size

    /// The largest pixel mode the display can show — not point size × scale, which scaled
    /// Retina modes make wrong.
    func currentInfo() -> PeerInfo {
        let screen = window?.screen ?? NSScreen.main
        var id = CGMainDisplayID()
        if let n = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            id = n.uint32Value
        }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        var best = (0, 0)
        if let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] {
            for m in modes where m.pixelWidth * m.pixelHeight > best.0 * best.1 {
                best = (m.pixelWidth, m.pixelHeight)
            }
        }
        let scale = Double(screen?.backingScaleFactor ?? 1)
        if best.0 == 0 {
            let f = screen?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
            best = (Int(f.width * CGFloat(scale)), Int(f.height * CGFloat(scale)))
        }
        var hz = Int(CGDisplayCopyDisplayMode(id)?.refreshRate ?? 60)
        if hz <= 0 { hz = 60 }
        return PeerInfo(name: Host.current().localizedName ?? "Mac", model: machineModelName(),
                        w: best.0, h: best.1, scale: scale, hz: hz)
    }

    private func screenChanged() {
        setInfo(currentInfo())
        for c in [videoConn, ctrlConn].compactMap({ $0 }) { sendHello(to: c) }
    }

    private func sendHello(to c: NWConnection) {
        let data = helloPacket(info)
        c.send(content: data, completion: .contentProcessed { _ in })
    }

    private func send(_ c: NWConnection, _ d: Data) {
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    // MARK: Reading

    private func readLoop(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] d, _, _, err in
            guard let self = self, err == nil, let d = d, d.count == 5 else { return }
            let b = [UInt8](d)
            let len = Int(b[1]) << 24 | Int(b[2]) << 16 | Int(b[3]) << 8 | Int(b[4])
            guard len > 0, len < 50_000_000 else { return }
            c.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] p, _, _, err in
                guard let self = self, err == nil, let p = p, p.count == len else { return }
                self.lastPacket = Date()
                self.handle(c, b[0], Data(p))
                self.readLoop(c)
            }
        }
    }

    private func handle(_ c: NWConnection, _ type: UInt8, _ payload: Data) {
        switch type {
        case Pkt.auth:
            handleAuth(c, payload)
        case Pkt.pointer:
            guard let p = parsePointer(payload) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if p.pointW > 0 && p.pointH > 0 {
                    self.overlay.remotePointSize = CGSize(width: p.pointW, height: p.pointH)
                }
                self.overlay.pointer = p.visible ? CGPoint(x: p.x, y: p.y) : nil
            }
        case Pkt.cursor:
            guard let cur = parseCursor(payload) else { return }
            // No picture: the sender cannot read this shape (the plain arrow, the I-beam), so
            // go back to the drawn arrow rather than keep showing the previous cursor.
            guard !cur.png.isEmpty else {
                DispatchQueue.main.async { [weak self] in self?.overlay.cursorImage = nil }
                return
            }
            // ImageIO is thread safe, so the PNG is decoded here on the receiver queue and the
            // view is only ever handed the finished bitmap, on the main thread.
            guard let src = CGImageSourceCreateWithData(cur.png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  cur.size.width > 0, cur.size.height > 0 else { return }
            DispatchQueue.main.async { [weak self] in
                self?.overlay.cursorImage = image
                self?.overlay.cursorSize = cur.size
                self?.overlay.cursorHotspot = cur.hot
            }
        case Pkt.ping:
            send(c, packet(Pkt.pong, payload))
        case Pkt.bye:
            // The sender stopped the stream on purpose. Reset now.
            if c === videoConn || c === ctrlConn {
                log("receiver: sender closed the stream — resetting")
                connectionClosed(c)
                c.cancel()
            }
        case Pkt.sps, Pkt.pps, Pkt.frame:
            guard c === videoConn, videoAuthorized else { return }
            handleVideo(type, payload)
        default:
            break
        }
    }

    private func handleVideo(_ type: UInt8, _ payload: Data) {
        switch type {
        case Pkt.sps:
            sps = payload
        case Pkt.pps:
            pps = payload
            guard let sps = sps, let pps = pps else { return }
            sps.withUnsafeBytes { (sb: UnsafeRawBufferPointer) in
                pps.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
                    let ptrs = [sb.bindMemory(to: UInt8.self).baseAddress!,
                                pb.bindMemory(to: UInt8.self).baseAddress!]
                    var f: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                        parameterSetPointers: ptrs, parameterSetSizes: [sps.count, pps.count],
                        nalUnitHeaderLength: 4, formatDescriptionOut: &f)
                    log("receiver: format status \(status) sps \(sps.count) pps \(pps.count)")
                    if let f = f {
                        fmt = f
                        let dims = CMVideoFormatDescriptionGetDimensions(f)
                        let size = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
                        DispatchQueue.main.async { [weak self] in self?.overlay.videoSize = size }
                        log("receiver: video format \(dims.width)x\(dims.height) from \(sps.count)+\(pps.count) byte parameter sets")
                    }
                }
            }
        default:   // frame
            guard let fmt = fmt else { return }
            let n = payload.count
            var bb: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: n,
                    flags: 0, blockBufferOut: &bb) == noErr, let block = bb,
                  CMBlockBufferAssureBlockMemory(block) == noErr else { return }
            _ = payload.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: n)
            }
            frameCounter &+= 1
            // C functions and constants only: the Swift `CMTime(...)` initializer lives in the
            // new SDK overlay, which macOS 10.10 does not have.
            var timing = CMSampleTimingInfo(duration: CMTimeMake(value: 1, timescale: 60),
                                            presentationTimeStamp: CMTimeMake(value: frameCounter, timescale: 60),
                                            decodeTimeStamp: CMTime.invalid)
            var sbuf: CMSampleBuffer?
            let made = withUnsafePointer(to: &timing) { t in
                CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt,
                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: t,
                    sampleSizeEntryCount: 0, sampleSizeArray: nil,
                    sampleBufferOut: &sbuf)
            }
            guard made == noErr, let sample = sbuf else { return }
            if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
                a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
            }
            enqueueFrame(sample)
        }
    }

    /// Throws away queued frames and flushes the layer. Runs on `q`; the layer work is put
    /// on `mediaDataQueue` so it is ordered with the ready callback and never runs beside it.
    private func resetFeed() {
        mediaDataQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingFrames.removeAll()
            self.requestingMediaData = false
            self.needVideoKey = true
            self.needFlush = false
            self.layer.stopRequestingMediaData()
            self.layer.flush()
        }
    }

    /// Queues a frame for the display layer. Never call into the display layer on the
    /// network queue: on Yosemite these calls can wait for the window server and stop the
    /// socket from being read.
    private func enqueueFrame(_ sample: CMSampleBuffer) {
        mediaDataQueue.async { [weak self] in self?.appendFrame(sample) }
    }

    /// Runs on `mediaDataQueue`.
    private func appendFrame(_ sample: CMSampleBuffer) {
        let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (atts?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        var askKey = false
        if pendingFrames.count >= 3 {
            // Too far behind, or the receiver's decoder is slower than the stream. A small
            // cap keeps the wait short while a window is dragged. Never drop single frames
            // inside the coded sequence: the decoder then uses the wrong picture as its
            // reference and the image breaks into blocks while moving. Throw the sequence
            // away, flush the layer, and start clean on the next key frame.
            pendingFrames.removeAll()
            needVideoKey = true
            needFlush = true
            askKey = true
        }
        if needVideoKey {
            if notSync {
                if askKey { requestKeyframe() }
                return   // wait for the key frame after a flush
            }
            needVideoKey = false
        }
        pendingFrames.append(sample)
        if askKey { requestKeyframe() }
        if !requestingMediaData {
            requestingMediaData = true
            layer.requestMediaDataWhenReady(on: mediaDataQueue) { [weak self] in
                self?.pumpFrames()
            }
        }
    }

    /// Runs on `mediaDataQueue` while the layer is ready for more data.
    private func pumpFrames() {
        while true {
            if layer.status == .failed {
                log("receiver: layer failed (\(layer.error?.localizedDescription ?? "no error")) — flushing and asking for a key frame")
                pendingFrames.removeAll()
                needVideoKey = true
                needFlush = false
                requestingMediaData = false
                layer.stopRequestingMediaData()
                layer.flush()
                requestKeyframe()
                return
            }
            guard layer.isReadyForMoreMediaData else { return }
            if pendingFrames.isEmpty {
                requestingMediaData = false
                layer.stopRequestingMediaData()
                return
            }
            let flush = needFlush
            needFlush = false
            let sample = pendingFrames.removeFirst()
            if flush {
                log("receiver: behind the stream — flushed, restarting on a key frame")
                layer.flush()
            }
            layer.enqueue(sample)
            if framesEnqueued < 3 {
                framesEnqueued += 1
                log("receiver: enqueued frame \(framesEnqueued) (layer status \(layer.status.rawValue), ready \(layer.isReadyForMoreMediaData))")
            }
        }
    }

    private func requestKeyframe() {
        q.async { [weak self] in
            guard let self = self, let c = self.videoConn else { return }
            self.send(c, packet(Pkt.keyframe, Data([0])))
        }
    }

    // MARK: Local cursor

    /// Hides the real cursor only while it is over the receiver window and video is showing.
    private func updateLocalCursor() {
        guard let w = window, w.isVisible, streamingOnScreen, NSApp.isActive, w.isKeyWindow else {
            showLocalCursor()
            return
        }
        let inside = w.frame.contains(NSEvent.mouseLocation)
        if inside && !keepLocalCursor {
            hideLocalCursor()
        } else {
            showLocalCursor()
        }
    }

    private func hideLocalCursor() {
        guard !localCursorHidden else { return }
        localCursorHidden = true
        NSCursor.hide()
        log("receiver: real cursor hidden over video (⌘K shows it)")
    }

    private func showLocalCursor() {
        guard localCursorHidden else { return }
        localCursorHidden = false
        NSCursor.unhide()
    }

    // MARK: Auth

    private func handleAuth(_ c: NWConnection, _ payload: Data) {
        guard let a = parseAuth(payload) else { reject(c); return }
        if !code.isEmpty && a.code != code {
            log("receiver: wrong pairing code from \(a.name) (\(c.endpoint.debugDescription))")
            reject(c)
            return
        }
        if a.ctrl {
            if ctrlConn !== c { ctrlConn?.cancel(); ctrlConn = c }
            lastPacket = Date()
            send(c, packet(Pkt.authResult, Data([1])))
            log("receiver: control channel from \(a.name)")
            return
        }
        if askBeforeAccept && !approvedNames().contains(a.name) && !sessionApproved.contains(a.name) {
            log("receiver: asking whether to allow \(a.name)")
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let allowed = self.askAllow(name: a.name, host: c.endpoint.debugDescription)
                self.q.async { allowed ? self.adoptVideo(c, name: a.name) : self.reject(c) }
            }
            return
        }
        adoptVideo(c, name: a.name)
    }

    private func adoptVideo(_ c: NWConnection, name: String) {
        if let old = videoConn, old !== c { old.cancel() }
        videoConn = c
        videoAuthorized = true
        lastPacket = Date()
        sps = nil; pps = nil; fmt = nil
        // Order the reset before the sender can send a frame on this new connection.
        resetFeed()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.window == nil { self.buildWindow() }
            self.installLayer(hidden: false)
            self.overlay.pointer = nil
            self.overlay.idleText = "⌘K shows your cursor"
            self.hintWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.streamingOnScreen else { return }
                self.overlay.idleText = nil
            }
            self.hintWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
            self.streamingOnScreen = true
            self.window?.title = "ScreenLink — streaming from \(name)"
            self.window?.makeKeyAndOrderFront(nil)
        }
        send(c, packet(Pkt.authResult, Data([1])))
        sendHello(to: c)
        log("receiver: streaming from \(name) — waiting for video")
    }

    private func connectionClosed(_ c: NWConnection) {
        if c === ctrlConn { ctrlConn = nil; return }
        guard c === videoConn else { return }
        videoConn = nil
        videoAuthorized = false
        sps = nil; pps = nil; fmt = nil
        resetFeed()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.hintWork?.cancel(); self.hintWork = nil
            self.streamingOnScreen = false
            self.showLocalCursor()
            // A brand-new hidden layer: Yosemite can keep the last picture on a flushed one.
            self.installLayer(hidden: true)
            self.overlay.pointer = nil
            self.overlay.cursorImage = nil
            self.overlay.videoSize = .zero
            self.overlay.idleText = self.waitingText
            self.window?.title = "ScreenLink — waiting for connection"
            self.window?.makeKeyAndOrderFront(nil)
        }
        log("receiver: sender disconnected — waiting for connection")
    }

    /// Replaces the display layer with a clean one. Main thread only. The old layer's
    /// media request is stopped on `mediaDataQueue`, the queue that owns it.
    private func installLayer(hidden: Bool) {
        let old = layer
        let fresh = AVSampleBufferDisplayLayer()
        fresh.videoGravity = .resizeAspect
        fresh.backgroundColor = NSColor.black.cgColor
        fresh.isHidden = hidden
        layer = fresh
        videoView?.layer = fresh
        mediaDataQueue.async { old.stopRequestingMediaData() }
    }

    private func reject(_ c: NWConnection) {
        // Close only once the rejection is on the wire. Cancelling straight after send() can
        // drop the packet, which leaves the sender with a bare "connection failed" and no
        // prompt to enter the pairing code.
        c.send(content: packet(Pkt.authResult, Data([0])), completion: .contentProcessed { _ in
            c.cancel()
        })
    }

    private var waitingText: String {
        code.isEmpty ? "Waiting for connection…"
                    : "Waiting for connection… · pairing code \(code)"
    }

    private func approvedNames() -> [String] {
        UserDefaults.standard.stringArray(forKey: "approvedSenders") ?? []
    }

    private func askAllow(name: String, host: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow “\(name)” to send its screen?"
        alert.informativeText = "From \(host). Only allow Macs you trust — anyone you allow can show whatever is on their screen."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Deny")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            sessionApproved.insert(name)
            return true
        }
        if response == .alertSecondButtonReturn {
            var names = approvedNames()
            names.append(name)
            UserDefaults.standard.set(names, forKey: "approvedSenders")
            return true
        }
        return false
    }
}
