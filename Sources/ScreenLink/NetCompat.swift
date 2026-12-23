// Network.framework needs macOS 10.14/10.15, so this file provides the small part of its API
// that ScreenLink uses (NWEndpoint, NWConnection, NWListener, NWBrowser, NWParameters) on top
// of BSD sockets and the dns_sd Bonjour API. It compiles for macOS 10.10 and later.
import Foundation
import Darwin
import dnssd

// MARK: - Basic types

enum NWError: Error, LocalizedError {
    case posix(Int32)
    case dns(String)

    var errorDescription: String? {
        switch self {
        case .posix(let code):
            return "\(String(cString: strerror(code))) (\(code))"
        case .dns(let message):
            return message
        }
    }
}

enum NWEndpoint: Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    struct Host: Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
        let name: String
        init(_ string: String) { name = string }
        init(stringLiteral value: String) { name = value }
        var description: String { name }
    }

    struct Port: Hashable, ExpressibleByIntegerLiteral {
        let rawValue: UInt16
        init?(rawValue: UInt16) { self.rawValue = rawValue }
        init(integerLiteral value: UInt16) { rawValue = value }
        static let any = Port(rawValue: 0)!
    }

    struct Interface: Hashable {
        let name: String
    }

    case hostPort(host: Host, port: Port)
    case service(name: String, type: String, domain: String, interface: Interface?)

    var description: String {
        switch self {
        case let .hostPort(host, port):
            return "\(host):\(port.rawValue)"
        case let .service(name, _, _, _):
            return name
        }
    }

    var debugDescription: String { description }
}

final class NWProtocolTCP {
    final class Options {
        var noDelay = false
        var connectionTimeout = 10
    }
}

final class NWParameters {
    enum ServiceClass {
        case interactiveVideo
    }

    var serviceClass: ServiceClass = .interactiveVideo
    var requiredLocalEndpoint: NWEndpoint?
    let tcpOptions: NWProtocolTCP.Options?

    init(tls: Any? = nil, tcp: NWProtocolTCP.Options? = nil) {
        self.tcpOptions = tcp
    }

    static let tcp: NWParameters = {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        return NWParameters(tls: nil, tcp: options)
    }()
}

// MARK: - Socket helpers

private let sockaddrInSize = socklen_t(MemoryLayout<sockaddr_in>.size)

private func ipv4Sockaddr(_ host: String, _ port: UInt16) -> sockaddr_in? {
    var address = sockaddr_in()
    address.sin_len = UInt8(sockaddrInSize)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return nil }
    return address
}

private func resolveIPv4(_ host: String, port: UInt16) -> sockaddr_in? {
    if let direct = ipv4Sockaddr(host, port) { return direct }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var list: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return nil }
    defer { freeaddrinfo(first) }
    var out = sockaddr_in()
    memcpy(&out, first.pointee.ai_addr, Int(sockaddrInSize))
    out.sin_port = port.bigEndian
    return out
}

private func ipString(_ address: sockaddr_in) -> String {
    var a = address.sin_addr
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &a, &buffer, socklen_t(buffer.count))
    return String(cString: buffer)
}

private func portOf(_ address: sockaddr_in) -> NWEndpoint.Port {
    NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)) ?? .any
}

private func socketAddress(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, sockaddrInSize)
        }
    }
}

private func prepareSocket(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
}

// MARK: - Bonjour lookup for outgoing connections

private enum BonjourLookup {
    final class Box {
        var done = false
        var host: String?
        var port: UInt16 = 0
    }

    private static let callback: DNSServiceResolveReply = { _, _, _, error, _, host, port, _, _, context in
        guard let context = context else { return }
        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
        if error == kDNSServiceErr_NoError, let host = host {
            box.host = String(cString: host)
            box.port = UInt16(bigEndian: port)
        }
        box.done = true
    }

    static func resolve(name: String, type: String, domain: String?) -> (host: String, port: UInt16)? {
        // The browser caches what it resolved; this is the fallback when a connection is made
        // to a service name that was not browsed (or before the browse callback arrived).
        if let cached = BonjourCache.shared.hostPort(for: name) { return cached }
        let box = Box()
        var ref: DNSServiceRef?
        let regtype = type.hasSuffix(".") ? type : type + "."
        let replyDomain = (domain?.isEmpty == false) ? domain! : "local."
        let err = DNSServiceResolve(&ref, 0, 0, name, regtype, replyDomain, callback,
                                    Unmanaged.passUnretained(box).toOpaque())
        guard err == kDNSServiceErr_NoError, let serviceRef = ref else { return nil }
        defer { DNSServiceRefDeallocate(serviceRef) }
        let fd = DNSServiceRefSockFD(serviceRef)
        let deadline = Date().addingTimeInterval(3)
        while !box.done && Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 200) > 0 {
                DNSServiceProcessResult(serviceRef)
            }
        }
        guard let host = box.host, box.port != 0 else { return nil }
        BonjourCache.shared.store(name: name, host: host, port: box.port)
        return (host, box.port)
    }
}

final class BonjourCache {
    static let shared = BonjourCache()
    private let lock = NSLock()
    private var entries: [String: (host: String, port: UInt16)] = [:]

    func store(name: String, host: String, port: UInt16) {
        lock.lock(); entries[name] = (host, port); lock.unlock()
    }

    func hostPort(for name: String) -> (host: String, port: UInt16)? {
        lock.lock(); defer { lock.unlock() }
        return entries[name]
    }
}

private func decodeTXT(txtLen: UInt16, txtRecord: UnsafePointer<UInt8>?) -> [String: String] {
    guard let record = txtRecord, txtLen > 0 else { return [:] }
    let count = TXTRecordGetCount(txtLen, record)
    var out: [String: String] = [:]
    for index in 0..<Int(count) {
        var keyBuffer = [CChar](repeating: 0, count: 256)
        var valueLength: UInt8 = 0
        var valuePointer: UnsafeRawPointer?
        let err = TXTRecordGetItemAtIndex(txtLen, record, UInt16(index), 256, &keyBuffer,
                                          &valueLength, &valuePointer)
        guard err == kDNSServiceErr_NoError else { continue }
        let key = String(cString: keyBuffer)
        if let pointer = valuePointer, valueLength > 0 {
            let data = Data(bytes: pointer, count: Int(valueLength))
            out[key] = String(decoding: data, as: UTF8.self)
        } else {
            out[key] = ""
        }
    }
    return out
}

// MARK: - NWConnection

final class NWConnection {
    enum State {
        case setup
        case ready
        case waiting(NWError)
        case failed(NWError)
        case cancelled
    }

    enum SendCompletion {
        case contentProcessed((NWError?) -> Void)
    }

    final class ContentContext {}
    final class Path {
        var localEndpoint: NWEndpoint?
        var remoteEndpoint: NWEndpoint?
    }

    let endpoint: NWEndpoint
    private let params: NWParameters
    private let io = DispatchQueue(label: "screenlink.net.connection")
    /// Reads run on their own queue: `readSome` waits for data while it is on the queue, so
    /// sharing one queue with writes would stop every send until the next packet arrives from
    /// the peer. Both sides wait on the other, and no video ever leaves the sender.
    private let readQ = DispatchQueue(label: "screenlink.net.connection.read")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var userQueue: DispatchQueue?
    private var handler: ((State) -> Void)?
    private var cancelled = false
    private var finished = false
    private var acceptedLocal: sockaddr_in?
    var currentPath: Path?

    var stateUpdateHandler: ((State) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return handler }
        set { lock.lock(); handler = newValue; lock.unlock() }
    }

    init(to endpoint: NWEndpoint, using params: NWParameters) {
        self.endpoint = endpoint
        self.params = params
    }

    init(accepted fd: Int32, remote: sockaddr_in, local: sockaddr_in, params: NWParameters) {
        self.endpoint = .hostPort(host: .init(ipString(remote)), port: portOf(remote))
        self.params = params
        self.fd = fd
        self.acceptedLocal = local
    }


    // MARK: Lifecycle

    func start(queue: DispatchQueue) {
        lock.lock()
        userQueue = queue
        lock.unlock()
        if fd >= 0, let local = acceptedLocal {
            acceptedLocal = nil
            let path = Path()
            path.localEndpoint = .hostPort(host: .init(ipString(local)), port: portOf(local))
            path.remoteEndpoint = endpoint
            currentPath = path
            emit(.ready)
            return
        }
        io.async { [weak self] in self?.openConnection() }
    }

    func cancel() {
        lock.lock()
        if cancelled { lock.unlock(); return }
        cancelled = true
        let f = fd
        fd = -1
        lock.unlock()
        if f >= 0 {
            shutdown(f, SHUT_RDWR)
            close(f)
        }
        emit(.cancelled)
    }

    private func isCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    private func emit(_ state: State) {
        lock.lock()
        switch state {
        case .failed, .cancelled:
            if finished { lock.unlock(); return }
            finished = true
        default:
            break
        }
        let h = handler
        let q = userQueue
        lock.unlock()
        guard let handler = h, let queue = q else { return }
        queue.async { handler(state) }
    }

    private func fail(_ error: NWError) {
        lock.lock()
        let f = fd
        fd = -1
        let alreadyFinished = finished
        lock.unlock()
        if f >= 0 {
            shutdown(f, SHUT_RDWR)
            close(f)
        }
        if !alreadyFinished { emit(.failed(error)) }
    }

    // MARK: Connect

    private func openConnection() {
        guard !isCancelled() else { return }
        var target: sockaddr_in?
        switch endpoint {
        case let .hostPort(host, port):
            target = resolveIPv4(host.name, port: port.rawValue)
        case let .service(name, type, domain, _):
            if let resolved = BonjourLookup.resolve(name: name, type: type, domain: domain) {
                target = resolveIPv4(resolved.host, port: resolved.port)
            }
        }
        guard let address = target else {
            fail(.dns("Could not resolve \(endpoint)"))
            return
        }
        let f = socket(AF_INET, SOCK_STREAM, 0)
        guard f >= 0 else {
            fail(.posix(errno))
            return
        }
        prepareSocket(f)

        if let source = params.requiredLocalEndpoint,
           case let .hostPort(host, _) = source,
           var local = ipv4Sockaddr(host.name, 0) {
            _ = socketAddress(&local) { bind(f, $0, $1) }
        }

        lock.lock()
        if cancelled { lock.unlock(); close(f); return }
        fd = f
        lock.unlock()

        let timeout = max(1, params.tcpOptions?.connectionTimeout ?? 8)
        let flags = fcntl(f, F_GETFL, 0)
        _ = fcntl(f, F_SETFL, flags | O_NONBLOCK)
        var remote = address
        let result = socketAddress(&remote) { connect(f, $0, $1) }
        if result != 0 && errno != EINPROGRESS {
            let code = errno
            if isCancelled() { return }
            fail(.posix(code))
            return
        }
        if result != 0 {
            var pfd = pollfd(fd: f, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            if ready <= 0 {
                if isCancelled() { return }
                fail(.posix(ready == 0 ? ETIMEDOUT : errno))
                return
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(f, SOL_SOCKET, SO_ERROR, &soError, &length)
            if soError != 0 {
                if isCancelled() { return }
                fail(.posix(soError))
                return
            }
        }
        _ = fcntl(f, F_SETFL, flags)
        if isCancelled() { return }

        var local = sockaddr_in()
        var localLen = sockaddrInSize
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(f, $0, &localLen) }
        }
        let path = Path()
        path.localEndpoint = .hostPort(host: .init(ipString(local)), port: portOf(local))
        path.remoteEndpoint = endpoint
        currentPath = path
        emit(.ready)
    }

    // MARK: Send / receive

    func send(content: Data, completion: SendCompletion) {
        let done: (NWError?) -> Void
        switch completion {
        case .contentProcessed(let block): done = block
        }
        io.async { [weak self] in
            guard let self = self else { return }
            let error = self.writeAll(content)
            if let error = error, !self.isCancelled() { self.fail(error) }
            self.callOnUser { done(error) }
        }
    }

    private func writeAll(_ data: Data) -> NWError? {
        lock.lock()
        let f = fd
        let c = cancelled
        lock.unlock()
        if c { return .posix(ECANCELED) }
        guard f >= 0 else { return .posix(EBADF) }
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return Darwin.send(f, base + sent, data.count - sent, 0)
            }
            if n > 0 {
                sent += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if isCancelled() { return .posix(ECANCELED) }
                var pfd = pollfd(fd: f, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, 200) > 0 { continue }
                continue
            }
            return .posix(errno)
        }
        return nil
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int,
                 completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        readQ.async { [weak self] in
            guard let self = self else { return }
            let (data, error) = self.readSome(minimum: minimumIncompleteLength, maximum: maximumLength)
            // A closed or broken connection is a state change too: report it so the owner
            // knows the peer went away, instead of waiting for a state event that never comes.
            if let error = error, !self.isCancelled() { self.fail(error) }
            self.callOnUser { completion(data, nil, false, error) }
        }
    }

    private func readSome(minimum: Int, maximum: Int) -> (Data?, NWError?) {
        lock.lock()
        let f = fd
        lock.unlock()
        guard f >= 0 else { return (nil, nil) }
        let wanted = max(minimum, 1)
        let cap = max(maximum, wanted)
        var out = Data(capacity: min(cap, 65536))
        while out.count < wanted {
            if isCancelled() { break }
            var pfd = pollfd(fd: f, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                return (out.isEmpty ? nil : out, .posix(errno))
            }
            if ready == 0 { continue }
            if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) == 0 { continue }
            let chunkSize = min(65536, cap - out.count)
            var chunk = [UInt8](repeating: 0, count: max(chunkSize, 1))
            let n = Darwin.recv(f, &chunk, chunk.count, 0)
            if n > 0 {
                out.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                // Peer closed the connection.
                return (out.isEmpty ? nil : out, .posix(ECONNRESET))
            } else {
                if errno == EINTR || errno == EAGAIN { continue }
                return (out.isEmpty ? nil : out, .posix(errno))
            }
        }
        return (out.isEmpty ? nil : out, nil)
    }

    private func callOnUser(_ block: @escaping () -> Void) {
        lock.lock()
        let q = userQueue
        lock.unlock()
        if let q = q { q.async(execute: block) } else { DispatchQueue.main.async(execute: block) }
    }
}

// MARK: - NWListener

private let noopRegisterReply: DNSServiceRegisterReply = { _, _, _, _, _, _, _ in }

final class NWListener {
    struct Service {
        let name: String
        let type: String
        let domain: String?
        let txtRecord: Data

        init(name: String, type: String, domain: String? = nil, txtRecord: Data = Data()) {
            self.name = name
            self.type = type
            self.domain = domain
            self.txtRecord = txtRecord
        }
    }

    enum State {
        case setup
        case ready
        case waiting(NWError)
        case failed(NWError)
        case cancelled
    }

    var stateUpdateHandler: ((State) -> Void)?
    var newConnectionHandler: ((NWConnection) -> Void)?

    var service: Service? {
        didSet { updateAdvertisement() }
    }

    private let params: NWParameters
    private let port: NWEndpoint.Port
    private let io = DispatchQueue(label: "screenlink.net.listener")
    private let serviceQueue = DispatchQueue(label: "screenlink.net.listener.bonjour")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var userQueue: DispatchQueue?
    private var started = false
    private var cancelled = false
    private var serviceRef: DNSServiceRef?

    init(using params: NWParameters, on port: NWEndpoint.Port) throws {
        self.params = params
        self.port = port
        let f = socket(AF_INET, SOCK_STREAM, 0)
        guard f >= 0 else { throw NWError.posix(errno) }
        var one: Int32 = 1
        setsockopt(f, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = ipv4Sockaddr("0.0.0.0", port.rawValue)!
        guard socketAddress(&address, { bind(f, $0, $1) }) == 0, listen(f, 128) == 0 else {
            let code = errno
            close(f)
            throw NWError.posix(code)
        }
        self.fd = f
    }

    func start(queue: DispatchQueue) {
        lock.lock()
        userQueue = queue
        started = true
        lock.unlock()
        io.async { [weak self] in
            guard let self = self else { return }
            self.emit(.ready)
            self.acceptLoop()
        }
        updateAdvertisement()
    }

    func cancel() {
        lock.lock()
        if cancelled { lock.unlock(); return }
        cancelled = true
        let f = fd
        fd = -1
        lock.unlock()
        if f >= 0 { close(f) }
        serviceQueue.async { [weak self] in
            guard let self = self else { return }
            if let ref = self.serviceRef {
                DNSServiceRefDeallocate(ref)
                self.serviceRef = nil
            }
        }
    }

    private func emit(_ state: State) {
        lock.lock()
        let h = stateUpdateHandler
        let q = userQueue
        lock.unlock()
        guard let handler = h, let queue = q else { return }
        queue.async { handler(state) }
    }

    private func callOnUser(_ block: @escaping () -> Void) {
        lock.lock()
        let q = userQueue
        lock.unlock()
        if let q = q { q.async(execute: block) } else { DispatchQueue.main.async(execute: block) }
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let f = fd
            let stop = cancelled
            lock.unlock()
            if stop || f < 0 { return }
            var pfd = pollfd(fd: f, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 200) <= 0 { continue }
            var remote = sockaddr_in()
            var remoteLen = sockaddrInSize
            let client = withUnsafeMutablePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(f, $0, &remoteLen) }
            }
            guard client >= 0 else { continue }
            prepareSocket(client)
            var local = sockaddr_in()
            var localLen = sockaddrInSize
            _ = withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(client, $0, &localLen) }
            }
            let connection = NWConnection(accepted: client, remote: remote, local: local, params: params)
            callOnUser { [weak self] in self?.newConnectionHandler?(connection) }
        }
    }

    private func updateAdvertisement() {
        serviceQueue.async { [weak self] in
            guard let self = self else { return }
            if let ref = self.serviceRef {
                DNSServiceRefDeallocate(ref)
                self.serviceRef = nil
            }
            guard self.started, !self.cancelled, let s = self.service else { return }
            let regtype = s.type.hasSuffix(".") ? s.type : s.type + "."
            let name = s.name.isEmpty ? nil : s.name
            var ref: DNSServiceRef?
            let txt = s.txtRecord
            let txtLen = UInt16(clamping: txt.count)
            let err: DNSServiceErrorType = txt.withUnsafeBytes { buffer in
                DNSServiceRegister(&ref, 0, 0, name, regtype, nil, nil, self.port.rawValue.bigEndian,
                                   txtLen, txt.isEmpty ? nil : buffer.baseAddress,
                                   noopRegisterReply, nil)
            }
            guard err == kDNSServiceErr_NoError, let registered = ref else {
                log("bonjour: register failed (\(err))")
                return
            }
            if DNSServiceSetDispatchQueue(registered, self.serviceQueue) == kDNSServiceErr_NoError {
                self.serviceRef = registered
            } else {
                DNSServiceRefDeallocate(registered)
            }
        }
    }
}

// MARK: - NWBrowser

final class NWBrowser {
    enum Descriptor {
        case bonjour(type: String, domain: String?)
    }

    enum Change: Hashable {
        case resultsChanged
    }

    struct NWTXTRecord: Hashable {
        let dictionary: [String: String]
    }

    enum Metadata: Hashable {
        case bonjour(NWTXTRecord)
    }

    struct Result: Hashable {
        let endpoint: NWEndpoint
        let metadata: Metadata
    }

    var browseResultsChangedHandler: ((Set<Result>, Set<Change>) -> Void)?

    private let type: String
    private let domain: String
    private let dnsQueue = DispatchQueue(label: "screenlink.net.browser")
    private let lock = NSLock()
    private var userQueue: DispatchQueue?
    private var browseRef: DNSServiceRef?
    private var resolveRefs: [String: DNSServiceRef] = [:]
    private var contexts: [String: ResolveContext] = [:]
    private var activeNames: Set<String> = []
    private var entries: [String: [String: String]] = [:]
    private var currentResults: Set<Result> = []
    private var timer: DispatchSourceTimer?
    private var cancelled = false

    fileprivate final class ResolveContext {
        weak var browser: NWBrowser?
        let name: String
        init(browser: NWBrowser, name: String) {
            self.browser = browser
            self.name = name
        }
    }

    init(for descriptor: Descriptor, using parameters: NWParameters) {
        switch descriptor {
        case let .bonjour(type, domain):
            self.type = type
            self.domain = domain ?? ""
        }
    }

    func start(queue: DispatchQueue) {
        lock.lock()
        userQueue = queue
        lock.unlock()
        dnsQueue.async { [weak self] in
            guard let self = self else { return }
            let regtype = self.type.hasSuffix(".") ? self.type : self.type + "."
            let replyDomain = self.domain.isEmpty ? "local." : self.domain
            var ref: DNSServiceRef?
            let err = DNSServiceBrowse(&ref, 0, 0, regtype, replyDomain, browseCallback,
                                       Unmanaged.passUnretained(self).toOpaque())
            guard err == kDNSServiceErr_NoError, let browse = ref else {
                log("bonjour: browse failed (\(err))")
                return
            }
            if DNSServiceSetDispatchQueue(browse, self.dnsQueue) == kDNSServiceErr_NoError {
                self.browseRef = browse
            } else {
                DNSServiceRefDeallocate(browse)
            }
            // The receiver's TXT record changes when its display changes; re-resolve now and
            // then so the "Send to" list keeps the current size.
            let t = DispatchSource.makeTimerSource(queue: self.dnsQueue)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                guard let self = self else { return }
                for name in self.activeNames { self.resolve(name) }
            }
            t.resume()
            self.timer = t
        }
    }

    func cancel() {
        lock.lock()
        if cancelled { lock.unlock(); return }
        cancelled = true
        lock.unlock()
        dnsQueue.async { [weak self] in
            guard let self = self else { return }
            self.timer?.cancel(); self.timer = nil
            for ref in self.resolveRefs.values { DNSServiceRefDeallocate(ref) }
            self.resolveRefs.removeAll()
            if let ref = self.browseRef {
                DNSServiceRefDeallocate(ref)
                self.browseRef = nil
            }
        }
    }

    fileprivate func serviceAdded(_ name: String) {
        activeNames.insert(name)
        resolve(name)
    }

    fileprivate func serviceRemoved(_ name: String) {
        activeNames.remove(name)
        if let ref = resolveRefs.removeValue(forKey: name) { DNSServiceRefDeallocate(ref) }
        contexts.removeValue(forKey: name)
        entries.removeValue(forKey: name)
        publish()
    }

    fileprivate func resolved(name: String, error: DNSServiceErrorType, host: String?, port: UInt16,
                              txtLen: UInt16, txtRecord: UnsafePointer<UInt8>?) {
        guard error == kDNSServiceErr_NoError, let host = host, port != 0 else { return }
        let dictionary = decodeTXT(txtLen: txtLen, txtRecord: txtRecord)
        BonjourCache.shared.store(name: name, host: host, port: UInt16(bigEndian: port))
        entries[name] = dictionary
        publish()
    }

    private func resolve(_ name: String) {
        let regtype = type.hasSuffix(".") ? type : type + "."
        let replyDomain = domain.isEmpty ? "local." : domain
        let context = ResolveContext(browser: self, name: name)
        contexts[name] = context
        var ref: DNSServiceRef?
        let err = DNSServiceResolve(&ref, 0, 0, name, regtype, replyDomain, resolveCallback,
                                    Unmanaged.passUnretained(context).toOpaque())
        guard err == kDNSServiceErr_NoError, let resolve = ref else { return }
        if let old = resolveRefs.removeValue(forKey: name) { DNSServiceRefDeallocate(old) }
        if DNSServiceSetDispatchQueue(resolve, dnsQueue) == kDNSServiceErr_NoError {
            resolveRefs[name] = resolve
        } else {
            DNSServiceRefDeallocate(resolve)
        }
    }

    private func publish() {
        var next: Set<Result> = []
        for name in activeNames {
            guard let entry = entries[name] else { continue }
            let endpoint = NWEndpoint.service(name: name, type: type,
                                              domain: domain.isEmpty ? "local." : domain, interface: nil)
            next.insert(Result(endpoint: endpoint, metadata: .bonjour(NWTXTRecord(dictionary: entry))))
        }
        guard next != currentResults else { return }
        currentResults = next
        lock.lock()
        let q = userQueue
        let h = browseResultsChangedHandler
        lock.unlock()
        guard let queue = q else { return }
        queue.async { h?(next, [.resultsChanged]) }
    }
}

private let browseCallback: DNSServiceBrowseReply = { _, flags, _, error, name, _, _, context in
    guard error == kDNSServiceErr_NoError, let name = name, let context = context else { return }
    let browser = Unmanaged<NWBrowser>.fromOpaque(context).takeUnretainedValue()
    let serviceName = String(cString: name)
    if (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0 {
        browser.serviceAdded(serviceName)
    } else {
        browser.serviceRemoved(serviceName)
    }
}

private let resolveCallback: DNSServiceResolveReply = { _, _, _, error, _, host, port, txtLen, txtRecord, context in
    guard let context = context else { return }
    let box = Unmanaged<NWBrowser.ResolveContext>.fromOpaque(context).takeUnretainedValue()
    guard let browser = box.browser else { return }
    browser.resolved(name: box.name, error: error, host: host.map { String(cString: $0) },
                     port: port, txtLen: txtLen, txtRecord: txtRecord)
}
