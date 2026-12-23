import Cocoa

struct Peer {
    let name: String
    let endpoint: NWEndpoint
    var online: Bool?
    var info: PeerInfo?
}

/// A stream the user asked for. Kept even while it is reconnecting.
struct SendTarget {
    let endpoint: NWEndpoint
    let name: String
    var info: PeerInfo?
    var attempts = 0
    var authRetries = 0
}

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    var receiver: Receiver?
    var browser: NWBrowser?
    var peers: [Peer] = []
    /// Found by the broadcast on the cable rather than by Bonjour.
    var lanPeers: [Peer] = []
    var scanning = false

    var senders: [NWEndpoint: Sender] = [:]
    var targets: [NWEndpoint: SendTarget] = [:]
    /// Endpoints that are currently streaming (not just connecting or reconnecting).
    var streaming: Set<NWEndpoint> = []
    var stats: [NWEndpoint: StreamStats] = [:]
    var latency: [NWEndpoint: Double] = [:]
    var reconnectWork: [NWEndpoint: DispatchWorkItem] = [:]
    var permissionTimer: Timer?

    var probeTimer: Timer?
    var statusText = "Idle"
    var resolutionIndex = -1     // -1 native, -2 auto, >= 0 index into `resolutions`
    var qualityIndex = 1
    var hiDPI = true
    var showStats = true
    var autoReconnect = true
    var askBeforeAccept = true
    var requirePairing = true
    var pointerScale = 0.0        // 0 = match the shared Mac, otherwise a fixed multiplier
    var ethernetFirst = true         // Ethernet is the main path; Wi-Fi only when no cable is up
    var pairingCode = ""
    var lastThroughput = 0.0     // Mb/s measured in the last session
    var congestionStreak = 0
    var lastEndpoint: NWEndpoint?
    var lastName = ""

    let power = PowerAssertion()
    let resolutions: [(Int, Int)] = [(1280, 720), (1920, 1080), (2560, 1440), (2880, 1800)]
    let qualities: [(String, Int)] = [("Low (6 Mbps)", 6_000_000), ("Medium (12 Mbps)", 12_000_000),
                                      ("High (25 Mbps)", 25_000_000)]

    // MARK: Launch

    func applicationDidFinishLaunching(_ n: Notification) {
        registerDefaults()
        pairingCode = UserDefaults.standard.string(forKey: "pairingCode") ?? randomCode()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        if let button = statusItem.button {
            button.imagePosition = .imageLeft
        }
        updateIcon()

        HotKey.shared.handler = { [weak self] in self?.toggleSendingShortcut() }
        HotKey.shared.register()

        let b = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            let old = self.peers
            self.peers = results.compactMap { r -> Peer? in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                var info: PeerInfo?
                if case let .bonjour(txt) = r.metadata { info = PeerInfo.fromTXT(txt.dictionary) }
                let prev = old.first(where: { $0.endpoint == r.endpoint })
                return Peer(name: name, endpoint: r.endpoint, online: prev?.online,
                            info: info ?? prev?.info)
            }
            for peer in self.peers {
                if let i = peer.info { self.targets[peer.endpoint]?.info = i }
            }
            self.probeAll()
        }
        b.start(queue: .main)
        browser = b
        probeTimer = scheduledTimer(every: 5, repeats: true) { [weak self] in
            self?.probeAll()
            self?.scanEthernet()
        }
        scanEthernet()

        // Bring back the last receiver name so "Reconnect" is one click away.
        lastName = UserDefaults.standard.string(forKey: "lastReceiverName") ?? ""
        if let host = UserDefaults.standard.string(forKey: "lastReceiverHost"), !host.isEmpty {
            lastEndpoint = .hostPort(host: NWEndpoint.Host(host), port: servicePort)
        }

        // Wake: put the MacBook's own screen mode back first, then reconnect at once.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            BuiltInDisplay.remember()
            log("app: going to sleep")
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            log("app: woke from sleep")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                BuiltInDisplay.restoreIfNeeded()
                self?.restartSendersAfterWake()
            }
        }

        // Opened by the login agent: start the receiver without any click.
        if CommandLine.arguments.contains("--receiver") && receiver == nil {
            DispatchQueue.main.async { [weak self] in self?.toggleReceiver() }
        }
        log("app: started (model \(machineModelName()))")
    }

    func applicationWillTerminate(_ n: Notification) {
        permissionTimer?.invalidate()
        stopAllSending()
        receiver?.stop()
        power.release()
    }

    private func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            "resolution": -1, "quality": 1, "hiDPI": true, "showMenuBarStats": false,
            "autoReconnect": true, "askBeforeAccept": true, "requirePairing": true,
            "lastThroughput": 0.0, "approvedSenders": [], "pointerScale": 0.0,
            "ethernetFirst": true,
        ])
        let d = UserDefaults.standard
        resolutionIndex = d.integer(forKey: "resolution")
        qualityIndex = d.integer(forKey: "quality")
        hiDPI = d.bool(forKey: "hiDPI")
        showStats = d.bool(forKey: "showMenuBarStats")
        autoReconnect = d.bool(forKey: "autoReconnect")
        askBeforeAccept = d.bool(forKey: "askBeforeAccept")
        requirePairing = d.bool(forKey: "requirePairing")
        lastThroughput = d.double(forKey: "lastThroughput")
        pointerScale = d.double(forKey: "pointerScale")
        ethernetFirst = d.bool(forKey: "ethernetFirst")
    }

    private func saveSettings() {
        let d = UserDefaults.standard
        d.set(resolutionIndex, forKey: "resolution")
        d.set(qualityIndex, forKey: "quality")
        d.set(hiDPI, forKey: "hiDPI")
        d.set(showStats, forKey: "showMenuBarStats")
        d.set(autoReconnect, forKey: "autoReconnect")
        d.set(askBeforeAccept, forKey: "askBeforeAccept")
        d.set(requirePairing, forKey: "requirePairing")
        d.set(pointerScale, forKey: "pointerScale")
        d.set(ethernetFirst, forKey: "ethernetFirst")
        d.set(pairingCode, forKey: "pairingCode")
    }

    private func randomCode() -> String { String(format: "%04d", Int.random(in: 1000...9999)) }

    // MARK: Icon / status

    func updateIcon() {
        let state: IconState = targets.isEmpty ? (receiver != nil ? .receiving : .idle) : .sending
        let statsText = combinedStats
        let title = (state == .sending && showStats && !statsText.isEmpty) ? " " + statsText : ""
        if let button = statusItem.button {
            button.image = makeStatusIcon(state)
            button.title = title
        } else {
            // macOS 10.10 can leave `button` nil until the item is shown; the older
            // properties still display it.
            statusItem.image = makeStatusIcon(state)
            statusItem.title = title
        }
    }

    private var combinedStats: String {
        let all = Array(stats.values)
        guard !all.isEmpty else { return "" }
        let fps = all.reduce(0) { $0 + $1.fps }
        let mbps = all.reduce(0.0) { $0 + $1.mbps }
        return String(format: "%d fps · %.1f Mb/s", fps, mbps)
    }

    private var latencyText: String? {
        guard let min = latency.values.min() else { return nil }
        return String(format: "%.0f ms", min)
    }

    private var congested: Bool { congestionStreak >= 3 }

    private func updatePower() {
        if targets.isEmpty && receiver == nil { power.release() }
        else if targets.isEmpty && receiver != nil { power.acquire("ScreenLink is receiving") }
        else { power.acquire("ScreenLink is streaming") }
    }

    // MARK: Menu

    func mi(_ title: String, _ action: Selector?, enabled: Bool = true,
            checked: Bool = false, rep: Any? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
        i.target = self
        i.state = checked ? .on : .off
        i.representedObject = rep
        return i
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // One short status line. Extra detail stays out of the top level.
        let headline: String
        if targets.isEmpty {
            headline = statusText
        } else if let ep = streaming.first {
            headline = "Sending to \(targets[ep]?.name ?? currentSendName())"
        } else {
            headline = statusText
        }
        menu.addItem(mi(headline, nil))
        if congested { menu.addItem(mi("Network is slow — lower the quality", nil)) }
        menu.addItem(.separator())

        // Receiver: one switch. Its options live one level down.
        menu.addItem(mi(receiver == nil ? "Start Receiver" : "Stop Receiver", #selector(toggleReceiver)))
        if receiver != nil {
            menu.addItem(mi("Pairing Code: \(requirePairing ? pairingCode : "Off")", #selector(copyCode)))
            menu.addItem(submenu("Receiver Options", receiverItem()))
        }
        menu.addItem(.separator())

        // Send: one line per Mac, then manual entry.
        menu.addItem(mi("Send to", nil))
        if targets.isEmpty && !lastName.isEmpty {
            menu.addItem(mi("Reconnect to \(lastName)", #selector(reconnectLast)))
        }
        let listed = peers + lanPeers
        if listed.isEmpty {
            menu.addItem(mi("No Macs Found", nil))
        }
        for p in listed {
            let active = targets[p.endpoint] != nil
            let onCable = lanPeers.contains(where: { $0.endpoint == p.endpoint })
            let item = mi(p.name, #selector(togglePeer(_:)),
                          enabled: p.online != false || onCable, rep: p.endpoint)
            item.state = active ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(mi("Send to IP Address…", #selector(sendToIP)))
        if !targets.isEmpty {
            if lastEndpoint != nil {
                menu.addItem(mi("Enter Pairing Code…", #selector(enterPairingCode)))
            }
            menu.addItem(mi("Stop Sending", #selector(stopSending)))
        }
        menu.addItem(.separator())

        // Everything else is under one Settings submenu.
        menu.addItem(submenu("Settings", settingsMenu()))
        menu.addItem(NSMenuItem(title: "Quit ScreenLink", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    /// A menu item that only opens another menu.
    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = menu
        return i
    }

    /// All stream, pointer, connection and app options in one place.
    private func settingsMenu() -> NSMenu {
        let m = NSMenu()
        let info = primaryInfo()

        // Resolution
        let resMenu = NSMenu()
        if let info = info, info.known {
            resMenu.addItem(mi("Native (\(info.title))", #selector(setResolution(_:)),
                               checked: resolutionIndex == -1, rep: -1))
        } else {
            resMenu.addItem(mi("Native (Receiver Size)", #selector(setResolution(_:)),
                               checked: resolutionIndex == -1, rep: -1))
        }
        let auto = autoSize(for: info)
        resMenu.addItem(mi("Auto (\(auto.0)x\(auto.1))", #selector(setResolution(_:)),
                           checked: resolutionIndex == -2, rep: -2))
        resMenu.addItem(.separator())
        for (i, r) in resolutions.enumerated() {
            resMenu.addItem(mi("\(r.0)x\(r.1)", #selector(setResolution(_:)),
                               checked: i == resolutionIndex, rep: i))
        }
        m.addItem(submenu(resolutionTitle, resMenu))

        // Quality
        let qMenu = NSMenu()
        for (i, q) in qualities.enumerated() {
            qMenu.addItem(mi(q.0, #selector(setQuality(_:)), checked: i == qualityIndex, rep: i))
        }
        m.addItem(submenu(qualityTitle, qMenu))

        m.addItem(mi("HiDPI", #selector(toggleHiDPI), checked: hiDPI))

        // Pointer size
        let pointerMenu = NSMenu()
        let scales: [(String, Double)] = [("Auto", 0), ("50%", 0.5), ("75%", 0.75),
                                          ("100%", 1), ("150%", 1.5), ("200%", 2), ("300%", 3)]
        for (title, value) in scales {
            pointerMenu.addItem(mi(title, #selector(setPointerScale(_:)),
                                   checked: abs(pointerScale - value) < 0.001, rep: value))
        }
        m.addItem(submenu("Pointer: \(pointerScaleTitle)", pointerMenu))
        m.addItem(.separator())

        m.addItem(mi("Prefer Ethernet", #selector(toggleEthernetFirst), checked: ethernetFirst))
        m.addItem(mi("Reconnect Automatically", #selector(toggleReconnect), checked: autoReconnect))
        m.addItem(mi("Show Speed in Menu Bar", #selector(toggleStats), checked: showStats))
        m.addItem(mi("Launch at Login", #selector(toggleLoginItem), checked: LoginItem.isEnabled))
        m.addItem(.separator())
        m.addItem(mi("Export Diagnostics…", #selector(exportDiagnostics)))
        return m
    }

    /// The receiver's pairing options, one level down so the top of the menu stays short.
    private func receiverItem() -> NSMenu {
        let m = NSMenu()
        m.addItem(mi("New Pairing Code", #selector(newCode)))
        m.addItem(mi("Require Pairing Code", #selector(togglePairing), checked: requirePairing))
        m.addItem(mi("Ask Before Accepting", #selector(toggleAsk), checked: askBeforeAccept))
        m.addItem(mi("Forget Approved Macs", #selector(forgetApproved)))
        m.addItem(.separator())
        if let ip = cableAddress() {
            m.addItem(mi("Copy This Mac's Address (\(ip.ipv4))", #selector(copyAddress)))
        } else {
            m.addItem(mi("No Network Address", nil))
        }
        return m
    }

    /// The resolution the menu should show as chosen, without opening the submenu.
    private var resolutionTitle: String {
        switch resolutionIndex {
        case -1:
            if let info = primaryInfo(), info.known { return "Resolution: Native (\(info.sizeText))" }
            return "Resolution: Native"
        case -2:
            return "Resolution: Auto"
        default:
            guard resolutions.indices.contains(resolutionIndex) else { return "Resolution" }
            let r = resolutions[resolutionIndex]
            return "Resolution: \(r.0)x\(r.1)"
        }
    }

    private var qualityTitle: String {
        guard qualities.indices.contains(qualityIndex) else { return "Quality" }
        return "Quality: \(qualities[qualityIndex].0)"
    }

    /// The receiver the resolution menu should describe.
    private func primaryInfo() -> PeerInfo? {
        if let ep = lastEndpoint, let t = targets[ep], let i = t.info { return i }
        if let first = targets.values.first, let i = first.info { return i }
        if let peer = (peers + lanPeers).first(where: { $0.info?.known == true }) { return peer.info }
        return nil
    }

    private func letterboxNote(_ r: (Int, Int), _ info: PeerInfo?) -> String {
        guard let info = info, info.known, r.1 > 0 else { return "" }
        let a = Double(r.0) / Double(r.1)
        return abs(a - info.aspect) / info.aspect > 0.02 ? " — letterboxed on \(info.sizeText)" : ""
    }

    /// Warn before connecting when the chosen size is heavier than the link managed last time.
    private func bandwidthNote(for info: PeerInfo?) -> String? {
        guard lastThroughput > 0 else { return nil }
        let (w, h) = targetSize(for: info)
        let scale = min(2.0, max(0.6, (Double(w * h) / 2_073_600.0).squareRoot()))
        let need = Double(qualities[qualityIndex].1) * scale / 1_000_000
        guard need > lastThroughput * 1.1 else { return nil }
        return String(format: "⚠︎ %dx%d needs about %.0f Mb/s; last session averaged %.1f Mb/s",
                      w, h, need, lastThroughput)
    }

    private var congestionSuggestion: String {
        let (w, h) = targetSize(for: primaryInfo())
        if let smaller = resolutions.filter({ $0.0 * $0.1 < w * h }).max(by: { $0.0 * $0.1 < $1.0 * $1.1 }) {
            return "\(smaller.0)x\(smaller.1) or a lower quality"
        }
        return "a lower quality"
    }

    private var congestionAdvice: String {
        "⚠︎ Network can't keep up at \(targetSize(for: primaryInfo()).0)x\(targetSize(for: primaryInfo()).1) — try \(congestionSuggestion)"
    }

    // MARK: Receiver actions

    @objc func toggleReceiver() {
        if let r = receiver {
            r.stop()
            receiver = nil
            if targets.isEmpty { statusText = "Idle" }
            updatePower(); updateIcon()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let r = Receiver(code: requirePairing ? pairingCode : "", askBeforeAccept: askBeforeAccept,
                         pointerScale: pointerScale, ethernetFirst: ethernetFirst)
        r.onInfo = { [weak self] info in
            guard let self = self else { return }
            for (ep, _) in self.targets { self.targets[ep]?.info = info }
            for i in self.peers.indices { self.peers[i].info = info }
            for i in self.lanPeers.indices { self.lanPeers[i].info = info }
        }
        do {
            try r.start()
            receiver = r
            statusText = "Receiver listening" + (requirePairing ? " (code \(pairingCode))" : "")
        } catch {
            statusText = "Receiver error: \(error.localizedDescription)"
            log("receiver: start failed \(error)")
        }
        updatePower(); updateIcon()
    }

    @objc func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingCode, forType: .string)
        statusText = "Pairing code \(pairingCode) copied"
    }

    @objc func newCode() {
        pairingCode = randomCode()
        saveSettings()
        restartReceiver()
        statusText = "New pairing code: \(pairingCode)"
    }

    @objc func togglePairing() {
        requirePairing.toggle()
        saveSettings()
        restartReceiver()
    }

    @objc func toggleAsk() {
        askBeforeAccept.toggle()
        saveSettings()
        restartReceiver()
    }

    @objc func forgetApproved() {
        UserDefaults.standard.set([], forKey: "approvedSenders")
        statusText = "Approved Macs cleared"
    }

    private func restartReceiver() {
        guard let r = receiver else { return }
        r.stop()
        receiver = nil
        toggleReceiver()
    }

    // MARK: Sending

    @objc func togglePeer(_ item: NSMenuItem) {
        guard let ep = item.representedObject as? NWEndpoint,
              let p = (peers + lanPeers).first(where: { $0.endpoint == ep }) else { return }
        if targets[p.endpoint] != nil { stopTarget(p.endpoint) }
        else { beginSend(to: p.endpoint, name: p.name, info: p.info) }
    }

    @objc func sendToIP() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Send to IP address"
        alert.informativeText = "Wi-Fi IP or Thunderbolt/USB bridge IP of the receiver Mac."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let host = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        let ep = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: servicePort)
        statusText = "Checking \(host)…"
        probe(ep) { [weak self] ok, info in
            guard let self = self else { return }
            if ok { self.beginSend(to: ep, name: info?.name ?? host, info: info) }
            else { self.statusText = "\(host): cannot connect" }
        }
    }

    private func beginSend(to endpoint: NWEndpoint, name: String, info: PeerInfo?) {
        targets[endpoint] = SendTarget(endpoint: endpoint, name: name, info: info)
        lastEndpoint = endpoint
        lastName = name
        saveLastReceiver()
        // Best effort: if the receiver is asleep, ask it to wake before we connect.
        if let host = hostOf(endpoint) {
            DispatchQueue.global(qos: .utility).async { wakeOnLAN(host: host) }
        }
        if let target = targets[endpoint] { launchSender(for: target) }
        updatePower()
        updateIcon()
    }

    @objc func reconnectLast() {
        let name = lastName
        guard !name.isEmpty else { return }
        // Prefer a receiver found right now, so a new cable address is used at once.
        if let p = (peers + lanPeers).first(where: { $0.name == name && $0.online != false }) {
            beginSend(to: p.endpoint, name: p.name, info: p.info)
            return
        }
        if let ep = lastEndpoint {
            let info = (peers + lanPeers).first(where: { $0.endpoint == ep })?.info
            beginSend(to: ep, name: name, info: info)
        } else {
            statusText = "\(name) was not found — pick it from Send to"
        }
    }

    private func hostOf(_ ep: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = ep else { return nil }
        return "\(host)"
    }

    private func saveLastReceiver() {
        let d = UserDefaults.standard
        d.set(lastName, forKey: "lastReceiverName")
        d.set(hostOf(lastEndpoint ?? .hostPort(host: "", port: servicePort)) ?? "", forKey: "lastReceiverHost")
    }

    private func launchSender(for target: SendTarget) {
        let ep = target.endpoint
        // A setting change replaces the stream. Let the old Sender release its virtual
        // display and capture stream first, or the new one collides with it and gets no frames.
        if let old = senders[ep] {
            old.stop()
            senders[ep] = nil
            stats[ep] = nil
            latency[ep] = nil
            streaming.remove(ep)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, let t = self.targets[ep], self.senders[ep] == nil,
                      self.reconnectWork[ep] == nil else { return }
                self.launchSender(for: t)
            }
            return
        }
        let info = target.info ?? (peers + lanPeers).first(where: { $0.endpoint == target.endpoint })?.info
        let (w, h) = targetSize(for: info)
        let scale = min(2.0, max(0.6, (Double(w * h) / 2_073_600.0).squareRoot()))
        let bitrate = Int(Double(qualities[qualityIndex].1) * scale)
        let code = codeFor(receiver: target.name)
        let s = Sender(endpoint: ep, peerName: target.name, code: code, width: w, height: h,
                       bitrate: bitrate, hiDPI: hiDPI, useNative: resolutionIndex == -1,
                       ethernetFirst: ethernetFirst)
        s.onState = { [weak self] active, message in self?.senderStateChanged(ep, active, message) }
        s.onStats = { [weak self] stats in self?.senderStats(ep, stats) }
        s.onLatency = { [weak self] ms in
            self?.latency[ep] = ms
            self?.updateIcon()
        }
        s.onInfo = { [weak self] info in
            self?.targets[ep]?.info = info
            if let i = self?.peers.firstIndex(where: { $0.endpoint == ep }) { self?.peers[i].info = info }
        }
        s.onAuthFailed = { [weak self] in self?.authFailed(ep) }
        senders[ep] = s
        statusText = "Connecting to \(target.name)…"
        s.start()
        updateIcon()
    }

    private func senderStateChanged(_ ep: NWEndpoint, _ active: Bool, _ message: String) {
        if active {
            statusText = message
            streaming.insert(ep)
            targets[ep]?.attempts = 0
            updatePower()
            updateIcon()
            return
        }
        streaming.remove(ep)
        senders[ep] = nil
        stats[ep] = nil
        latency[ep] = nil
        if targets[ep] == nil {
            if targets.isEmpty { statusText = "Idle" }
            updateIcon()
            return
        }
        statusText = message
        if message.contains("pairing code") { return }   // handled by authFailed()
        if message.contains("Screen Recording") { waitForPermission(); return }
        scheduleReconnect(ep)
        updateIcon()
    }

    private func senderStats(_ ep: NWEndpoint, _ stream: StreamStats) {
        stats[ep] = stream
        if stream.skipped > 3 {
            congestionStreak = min(congestionStreak + 1, 10)
            if congestionStreak == 3 {
                log("sender: congested at \(targetSize(for: targets[ep]?.info).0)x\(targetSize(for: targets[ep]?.info).1) — \(stream.detail)")
            }
        } else if congestionStreak > 0 {
            congestionStreak -= 1
        }
        if stream.fps > 0 {
            lastThroughput = stream.mbps
            UserDefaults.standard.set(stream.mbps, forKey: "lastThroughput")
        }
        updateIcon()
    }

    private func authFailed(_ ep: NWEndpoint) {
        guard var target = targets[ep] else { return }
        forgetCode(for: target.name)
        guard target.authRetries < 1 else {
            statusText = "\(target.name) rejected the pairing code — enter it again from the menu"
            stopTarget(ep)
            return
        }
        target.authRetries += 1
        targets[ep] = target
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let code = self.promptCode(for: target.name) else {
                self?.stopTarget(ep)
                self?.statusText = "Sending stopped — no pairing code entered"
                return
            }
            self.storeCode(code, for: target.name)
            self.launchSender(for: target)
        }
    }

    /// The receiver the pairing-code item should mention.
    private func currentSendName() -> String {
        if let ep = targets.keys.first {
            return targets[ep]?.name ?? peers.first(where: { $0.endpoint == ep })?.name ?? lastName
        }
        return lastName.isEmpty ? "receiver" : lastName
    }

    /// Manual entry, for when the receiver's code changed or the automatic prompt was missed.
    @objc func enterPairingCode() {
        guard let ep = targets.keys.first ?? lastEndpoint else { return }
        let name = targets[ep]?.name ?? peers.first(where: { $0.endpoint == ep })?.name ?? lastName
        guard let code = promptCode(for: name) else { return }
        storeCode(code, for: name)
        if var t = targets[ep] {
            t.attempts = 0
            t.authRetries = 0
            targets[ep] = t
            statusText = "Connecting to \(name)…"
            launchSender(for: t)
        } else {
            statusText = "Saved pairing code for \(name)"
        }
    }

    /// Keeps trying while the user still wants to send, so the stream comes back by itself
    /// when the cable is plugged in again or the receiver starts listening again.
    private func scheduleReconnect(_ ep: NWEndpoint) {
        guard autoReconnect, reconnectWork[ep] == nil, var target = targets[ep] else { return }
        target.attempts += 1
        targets[ep] = target
        let tries = target.attempts
        statusText = tries < 3 ? "Reconnecting to \(target.name)…" : "Waiting for \(target.name)…"
        senders[ep] = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.reconnectWork[ep] = nil
            guard let t = self.targets[ep] else { return }
            // A replug can give the receiver a new address. Find it again by name.
            if let p = (self.peers + self.lanPeers).first(where: { $0.name == t.name && $0.endpoint != t.endpoint }) {
                self.targets.removeValue(forKey: t.endpoint)
                let moved = SendTarget(endpoint: p.endpoint, name: t.name, info: p.info ?? t.info,
                                       attempts: t.attempts, authRetries: t.authRetries)
                self.targets[p.endpoint] = moved
                self.lastEndpoint = p.endpoint
                self.saveLastReceiver()
                log("sender: \(t.name) is now at \(p.endpoint.debugDescription) — reconnecting there")
                self.launchSender(for: moved)
                return
            }
            self.launchSender(for: t)
        }
        reconnectWork[ep] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The user is granting Screen Recording permission. Start sending on its own once it is on.
    private func waitForPermission() {
        guard probeTimer != nil, permissionTimer == nil else { return }
        permissionTimer = scheduledTimer(every: 1, repeats: true) { [weak self] in
            guard let self = self else { return }
            if #available(macOS 10.15, *), CGPreflightScreenCaptureAccess() {
                self.permissionTimer?.invalidate(); self.permissionTimer = nil
                log("app: Screen Recording permission granted — starting again")
                self.restartSenders()
            }
        }
    }

    /// After sleep: restore the screen first, then make every stream reconnect without delay.
    private func restartSendersAfterWake() {
        guard !targets.isEmpty else { return }
        statusText = "Woke from sleep — reconnecting…"
        for (ep, target) in targets {
            var t = target
            t.attempts = 0
            t.authRetries = 0
            targets[ep] = t
            launchSender(for: t)
        }
        updateIcon()
    }

    private func stopSender(_ ep: NWEndpoint) {
        reconnectWork[ep]?.cancel()
        reconnectWork[ep] = nil
        senders[ep]?.stop()
        senders[ep] = nil
        stats[ep] = nil
        latency[ep] = nil
        streaming.remove(ep)
    }

    private func stopTarget(_ ep: NWEndpoint) {
        targets[ep] = nil
        stopSender(ep)
        if targets.isEmpty { statusText = "Idle" }
        updatePower()
        updateIcon()
    }

    @objc func stopSending() { stopAllSending() }

    private func stopAllSending() {
        for ep in targets.keys { stopSender(ep) }
        targets.removeAll()
        stats.removeAll()
        latency.removeAll()
        streaming.removeAll()
        congestionStreak = 0
        statusText = "Idle"
        updatePower()
        updateIcon()
    }

    private func restartSenders() {
        for (ep, target) in targets {
            var t = target
            t.attempts = 0
            t.authRetries = 0
            targets[ep] = t
            launchSender(for: t)
        }
    }

    private func toggleSendingShortcut() {
        if targets.isEmpty {
            if let ep = lastEndpoint {
                beginSend(to: ep, name: lastName, info: targets[ep]?.info ?? peers.first { $0.endpoint == ep }?.info)
            } else if let p = (peers + lanPeers).first(where: { $0.online != false }) {
                beginSend(to: p.endpoint, name: p.name, info: p.info)
            } else {
                statusText = "No receiver to send to"
            }
        } else {
            stopAllSending()
        }
    }

    // MARK: Settings actions

    @objc func setResolution(_ item: NSMenuItem) {
        guard let i = item.representedObject as? Int else { return }
        resolutionIndex = i
        saveSettings()
        restartSenders()
    }

    @objc func setQuality(_ item: NSMenuItem) {
        guard let i = item.representedObject as? Int else { return }
        qualityIndex = i
        saveSettings()
        restartSenders()
    }

    @objc func toggleHiDPI() {
        hiDPI.toggle()
        saveSettings()
        restartSenders()
    }

    private var pointerScaleTitle: String {
        pointerScale <= 0 ? "Auto" : String(format: "%.0f%%", pointerScale * 100)
    }

    @objc func setPointerScale(_ item: NSMenuItem) {
        guard let v = item.representedObject as? Double else { return }
        pointerScale = v
        saveSettings()
        receiver?.overlay.pointerScale = v
        statusText = v <= 0 ? "Pointer size: automatic"
                            : String(format: "Pointer size: %.0f%%", v * 100)
    }

    @objc func toggleStats() {
        showStats.toggle()
        saveSettings()
        updateIcon()
    }

    @objc func toggleReconnect() {
        autoReconnect.toggle()
        saveSettings()
    }

    /// What the Ethernet-first item says, including whether the cable is actually up.
    private var ethernetModeTitle: String {
        if let cable = localIPv4s().first(where: { $0.wired }) {
            return "Ethernet first — \(cable.iface) \(cable.ipv4)"
        }
        return "Ethernet first (no cable up — using Wi-Fi)"
    }

    /// Applies to both directions: the listener and the outgoing connections are rebuilt.
    @objc func toggleEthernetFirst() {
        ethernetFirst.toggle()
        saveSettings()
        lanPeers = []
        restartReceiver()
        restartSenders()
        scanEthernet()
        statusText = ethernetFirst ? ethernetModeTitle : "Wi-Fi or Ethernet, whichever connects"
    }

    /// The address to type into "Send to IP address…" on the other Mac.
    @objc func copyAddress() {
        guard let ip = cableAddress() else {
            statusText = "No IPv4 address — set the Ethernet service to DHCP"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip.ipv4, forType: .string)
        let detail = ip.selfAssigned ? "self-assigned, direct cable" : ip.label
        statusText = "Copied \(ip.ipv4) (\(detail))"
    }

    private func cableAddress() -> LocalIP? {
        let all = localIPv4s()
        return (ethernetFirst ? all.first(where: { $0.wired }) : nil) ?? all.first
    }

    @objc func toggleLoginItem() {
        LoginItem.set(!LoginItem.isEnabled)
        statusText = LoginItem.isEnabled ? "Will launch at login" : "Won't launch at login"
    }

    @objc func exportDiagnostics() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ScreenLink-diagnostics.txt"
        panel.allowedFileTypes = ["txt"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var text = "ScreenLink diagnostics — \(Date())\n"
        text += "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        text += "host \(Host.current().localizedName ?? "?"), model \(machineModelName())\n"
        text += "resolution \(resolutionIndex), quality \(qualityIndex), HiDPI \(hiDPI), ethernet first \(ethernetFirst), cable \(wiredSourceAddress() ?? "none")\n"
        text += "addresses: \(localIPv4s().map { "\($0.iface) \($0.ipv4)" }.joined(separator: ", "))\n"
        text += "receivers: \(peers.map { $0.name }.joined(separator: ", "))\n"
        text += "cable: \(lanPeers.map { "\($0.name) \($0.endpoint.debugDescription)" }.joined(separator: ", "))\n"
        text += "streams: \(targets.keys.map { $0.debugDescription }.joined(separator: ", "))\n\n"
        text += Log.shared.text
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            statusText = "Diagnostics saved"
        } catch {
            statusText = "Could not save diagnostics: \(error.localizedDescription)"
        }
    }

    // MARK: Pairing codes

    private func codes() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: "codes") as? [String: String] ?? [:]
    }

    private func storeCode(_ code: String, for name: String) {
        var all = codes()
        all[name] = code
        UserDefaults.standard.set(all, forKey: "codes")
    }

    private func forgetCode(for name: String) {
        var all = codes()
        all.removeValue(forKey: name)
        UserDefaults.standard.set(all, forKey: "codes")
    }

    /// Remembered code, or nothing: a receiver with pairing off accepts that, and a receiver
    /// with pairing on rejects it once, which is when the sender asks for the code.
    private func codeFor(receiver name: String) -> String { codes()[name] ?? "" }

    private func promptCode(for name: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Pairing code for “\(name)”"
        alert.informativeText = "The receiver shows its code on screen. Ask the person at that Mac if you don't know it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = "4-digit code"
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    // MARK: Sizing

    private func targetSize(for info: PeerInfo?) -> (Int, Int) {
        switch resolutionIndex {
        case -1:
            if let info = info, info.known { return (info.w, info.h) }
            return (1920, 1080)
        case -2:
            return autoSize(for: info)
        default:
            guard resolutionIndex >= 0, resolutionIndex < resolutions.count else { return (1920, 1080) }
            return resolutions[resolutionIndex]
        }
    }

    /// Largest resolution whose scaled bitrate fits the throughput measured last time.
    private func autoSize(for info: PeerInfo?) -> (Int, Int) {
        let budget = max(6_000_000.0, lastThroughput * 1.1e6)
        var candidates = resolutions
        if let info = info, info.known {
            candidates = resolutions.filter { $0.0 <= info.w && $0.1 <= info.h }
            candidates.append((info.w, info.h))
        }
        if candidates.isEmpty { candidates = [(1280, 720)] }
        let quality = Double(qualities[qualityIndex].1)
        let fitting = candidates.sorted { $0.0 * $0.1 > $1.0 * $1.1 }.first { r in
            quality * (Double(r.0 * r.1) / 2_073_600.0).squareRoot() <= budget
        }
        return fitting ?? (1280, 720)
    }

    // MARK: Reachability

    func probeAll() {
        for p in peers + lanPeers { probePeer(p) }
    }

    private func probePeer(_ p: Peer) {
        probe(p.endpoint) { [weak self] ok, info in
            self?.setPeerState(p.endpoint, online: ok, info: info)
        }
    }

    private func setPeerState(_ ep: NWEndpoint, online: Bool, info: PeerInfo?) {
        if online { probeErrors[ep] = nil }
        if let i = peers.firstIndex(where: { $0.endpoint == ep }) {
            peers[i].online = online
            if let info = info { peers[i].info = info }
        }
        if let i = lanPeers.firstIndex(where: { $0.endpoint == ep }) {
            lanPeers[i].online = online
            if let info = info { lanPeers[i].info = info }
        }
        if let info = info { targets[ep]?.info = info }
    }

    // MARK: Cable discovery

    /// A direct cable has no DHCP server, and Bonjour over a self-assigned 169.254.x.x port is
    /// not dependable, so every few seconds we ask the wired ports who is out there.
    func scanEthernet() {
        guard !scanning else { return }
        scanning = true
        let wired = ethernetFirst
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = discoverMacs(ethernetFirst: wired)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.scanning = false
                self.apply(found: found)
            }
        }
    }

    private func apply(found: [(name: String, host: String)]) {
        var next: [Peer] = []
        for f in found {
            let ep = NWEndpoint.hostPort(host: NWEndpoint.Host(f.host), port: servicePort)
            // Already listed by Bonjour under the same name: don't show the Mac twice.
            guard !peers.contains(where: { $0.name == f.name && $0.endpoint != ep }) else { continue }
            let previous = lanPeers.first(where: { $0.endpoint == ep })
            next.append(Peer(name: f.name, endpoint: ep, online: previous?.online, info: previous?.info))
        }
        let changed = next.map { $0.endpoint } != lanPeers.map { $0.endpoint }
        lanPeers = next
        if changed {
            log("discovery: \(next.isEmpty ? "no Mac answered" : next.map { "\($0.name) \($0.endpoint.debugDescription)" }.joined(separator: ", "))")
        }
        for p in next where p.info == nil { probePeer(p) }
    }

    /// The last failure per receiver, so an unreachable cable logs one line instead of one
    /// every five seconds.
    var probeErrors: [NWEndpoint: String] = [:]

    private func noteProbeFailure(_ ep: NWEndpoint, _ error: Error) {
        let why = error.localizedDescription
        guard probeErrors[ep] != why else { return }
        probeErrors[ep] = why
        log("probe: \(ep) — \(why)")
    }

    /// Connects, reads the receiver's hello (native size), then closes. Like the stream itself,
    /// the probe tries the cable first and, if that path cannot be made, any interface once —
    /// otherwise a receiver reachable only over Wi-Fi would be listed as unreachable.
    func probe(_ ep: NWEndpoint, _ done: @escaping (Bool, PeerInfo?) -> Void) {
        var finished = false
        var ready = false
        var pinned = ethernetFirst
        var retried = false
        var generation = 0
        var current: NWConnection?

        func finish(_ ok: Bool, _ info: PeerInfo?) {
            guard !finished else { return }
            finished = true
            done(ok, info)
        }

        func attempt() {
            generation += 1
            let gen = generation
            let c = NWConnection(to: ep, using: tcpParams(ethernetFirst: pinned, to: ep))
            current = c
            func end(_ ok: Bool, _ info: PeerInfo?) {
                guard gen == generation else { return }   // superseded by the unpinned attempt
                c.cancel()
                finish(ok, info)
            }
            func retryUnpinned(_ e: NWError) -> Bool {
                guard pinned, !retried else { return false }
                pinned = false
                retried = true
                log("probe: cable path unavailable (\(e.localizedDescription)) — trying any interface")
                c.cancel()
                attempt()
                return true
            }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    ready = true
                    c.receive(minimumIncompleteLength: 5, maximumLength: 5) { d, _, _, err in
                        guard err == nil, let d = d, d.count == 5 else { return }
                        let b = [UInt8](d)
                        let len = Int(b[1]) << 24 | Int(b[2]) << 16 | Int(b[3]) << 8 | Int(b[4])
                        guard b[0] == Pkt.hello, len > 0, len < 10_000 else { end(true, nil); return }
                        c.receive(minimumIncompleteLength: len, maximumLength: len) { p, _, _, _ in
                            end(true, p.flatMap { parseHello($0) })
                        }
                    }
                case .failed(let e), .waiting(let e):
                    if retryUnpinned(e) { return }
                    self.noteProbeFailure(ep, e)
                    end(false, nil)
                case .cancelled:
                    end(false, nil)
                default:
                    break
                }
            }
            c.start(queue: .main)
        }

        attempt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            current?.cancel()
            finish(ready, nil)
        }
    }
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
