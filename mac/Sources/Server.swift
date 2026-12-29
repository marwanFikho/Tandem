import Foundation
import Network

/// One phone connection. Every method runs on `queue`.
final class Peer {
    static let maxFrame = 8 << 20
    let pipe: Transport
    let queue: DispatchQueue
    var onReady: () -> Void = {}
    var onFrame: (UInt8, Data) -> Void = { _, _ in }
    var onClose: () -> Void = {}
    private(set) var ready = false
    private var handshake: ServerHandshake
    private var greeted = false
    private var rx: Sealer?, tx: Sealer?
    private var closed = false
    private var buffer = Data()
    var lastHeard = Date()

    init(_ pipe: Transport, handshake: ServerHandshake, queue: DispatchQueue) {
        self.pipe = pipe; self.handshake = handshake; self.queue = queue
    }

    func start() {
        pipe.onClose = { [weak self] in self?.close() }
        pipe.onData = { [weak self] in self?.take($0) }
        pipe.start(queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in if let s = self, !s.ready { s.close() } }
    }

    func close() {
        guard !closed else { return }
        closed = true; ready = false
        pipe.cancel()
        onClose()
    }

    private func take(_ d: Data) {
        buffer.append(d)
        lastHeard = Date()
        while !closed, buffer.count >= 4 {
            let n = buffer.prefix(4).be32
            guard n > 0, n <= (ready ? Self.maxFrame : 256) else { return close() }
            guard buffer.count >= 4 + n else { return }
            let frame = Data(buffer.dropFirst(4).prefix(n))
            buffer = Data(buffer.dropFirst(4 + n))
            if !handle(frame) { return close() }
        }
    }

    private func handle(_ b: Data) -> Bool {
        if ready {
            guard let p = rx?.open(b), let type = p.first else { return false }
            onFrame(type, Data(p.dropFirst()))
            return true
        }
        if !greeted {
            guard let r = handshake.reply(toHello: b) else { return false }
            greeted = true
            raw(r)
            return true
        }
        guard let k = handshake.finish(b) else { return false }
        rx = Sealer(key: k.rx); tx = Sealer(key: k.tx)
        ready = true; lastHeard = Date()
        onReady()
        return true
    }

    private func raw(_ d: Data, done: @escaping (Bool) -> Void = { _ in }) {
        pipe.write(Data.be32(d.count) + d, done: done)
    }

    func send(_ type: UInt8, _ body: Data, done: @escaping (Bool) -> Void = { _ in }) {
        guard ready, let sealed = tx?.seal(Data([type]) + body) else { return done(false) }
        raw(sealed, done: done)
    }
}

/// Listens on the local network and keeps at most one authenticated phone.
/// While that link is Wi-Fi, a Bluetooth link to the same phone may wait as `spare`, so losing Wi-Fi costs no reconnect.
final class Server {
    static let port = NWEndpoint.Port(rawValue: UInt16(ProcessInfo.processInfo.environment["TANDEM_PORT"] ?? "") ?? 47113)!
    let queue = DispatchQueue(label: "tandem.link")
    private var listener: NWListener?, fakeRadio: NWListener?
    private var pending: [ObjectIdentifier: Peer] = [:]
    private(set) var active: Peer?
    private var spare: Peer?
    /// Whether the phone's version of Tandem understands a waiting link. Older ones would treat it as the main one.
    var standbyOK = false
    private var timer: DispatchSourceTimer?
    private let network = NWPathMonitor()
    var code: String

    // Called on `queue`.
    /// The second value is true when this link took over from another without a gap.
    var onConnect: (String, Bool) -> Void = { _, _ in }
    var onDisconnect: () -> Void = {}
    var onBluetooth: (Bool) -> Void = { _ in }
    /// A Bluetooth connection ended before the phone proved to be Tandem.
    var onStranger: () -> Void = {}
    var onFrame: (UInt8, Data) -> Void = { _, _ in }
    var onError: (String?) -> Void = { _ in }

    init(code: String) { self.code = code }

    func start() {
        let env = ProcessInfo.processInfo.environment
        if env["TANDEM_NO_WIFI"] == nil { queue.async { self.listen() } }
        // Tests stand in for the radio with a second local port.
        if env["TANDEM_HOME"] != nil, let port = NWEndpoint.Port(rawValue: Self.port.rawValue + 1), let l = try? NWListener(using: .tcp, on: port) {
            l.newConnectionHandler = { [weak self] c in self?.adopt(WiFiTransport(c, kind: "Bluetooth")) }
            l.start(queue: queue)
            fakeRadio = l
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 20, repeating: 20)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            for p in [self.active, self.spare].compactMap({ $0 }) { self.check(p) }
        }
        t.resume(); timer = t
        network.pathUpdateHandler = { [weak self] p in if p.status == .satisfied { self?.tellNetwork() } }
        network.start(queue: queue)
    }

    private func check(_ p: Peer) {
        if Date().timeIntervalSince(p.lastHeard) > 45 { return p.close() }
        let sent = Date()
        say(p, "ping")
        // With Bluetooth waiting there is no reason to sit out a silent link.
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak p] in
            if let self, let p, self.active === p, self.spare != nil, p.lastHeard < sent { p.close() }
        }
    }
    private func say(_ p: Peer, _ t: String) { p.send(0, Data("{\"t\":\"\(t)\"}".utf8)) }
    private func tellBluetooth() { onBluetooth(spare != nil || active?.pipe.kind == "Bluetooth") }

    /// On Bluetooth, lets the phone know where to find this Mac now that it is on a network, so it needn't keep looking.
    private func tellNetwork() {
        guard let p = active, p.pipe.kind == "Bluetooth", let host = localAddress() else { return }
        p.send(0, Data("{\"t\":\"wifi\",\"host\":\"\(host)\"}".utf8))
    }

    private func listen() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: Self.port) else { return retry("Could not open the network port.") }
        l.service = .init(name: Host.current().localizedName ?? "Mac", type: "_tandem._tcp")
        l.stateUpdateHandler = { [weak self, weak l] s in
            switch s {
            case .ready: self?.onError(nil)
            case .failed(let e): l?.cancel(); self?.retry("Network listener stopped: \(e.localizedDescription)")
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.adopt(WiFiTransport(c)) }
        l.start(queue: queue)
        listener = l
    }

    private func retry(_ message: String) {
        onError(message)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.listen() }
    }

    /// Runs the handshake on a new pipe. Once it succeeds, it replaces any current link. Call on `queue`.
    func adopt(_ c: Transport) {
        guard pending.count < 8 else { return c.cancel() }
        let p = Peer(c, handshake: ServerHandshake(psk: Pairing.psk(code)), queue: queue)
        let id = ObjectIdentifier(p)
        pending[id] = p
        p.onReady = { [weak self, weak p] in
            guard let self, let p else { return }
            self.pending[id] = nil
            let radio = p.pipe.kind == "Bluetooth", old = self.active
            if radio, let old, old.pipe.kind != "Bluetooth" {
                guard self.standbyOK else { return p.close() }
                let was = self.spare
                self.spare = p
                was?.close()
                self.say(p, "standby")
                return self.tellBluetooth()
            }
            self.active = p
            if let old {
                if !radio, self.standbyOK, old.pipe.kind == "Bluetooth" { self.spare = old; self.say(old, "standby") } else { old.close() }
            }
            self.onConnect(p.pipe.kind, old != nil)
            self.tellBluetooth()
        }
        p.onClose = { [weak self, weak p] in
            guard let self else { return }
            let stranger = self.pending.removeValue(forKey: id) != nil // still waiting for the handshake
            guard let p else { return }
            if stranger, p.pipe.kind == "Bluetooth" { self.onStranger() }
            if self.spare === p { self.spare = nil; self.tellBluetooth() }
            guard self.active === p else { return }
            self.active = self.spare
            self.spare = nil
            if let next = self.active { self.onConnect(next.pipe.kind, true) } else { self.onDisconnect() }
            self.tellBluetooth()
        }
        p.onFrame = { [weak self, weak p] t, d in
            guard let self, let p else { return }
            if self.active === p { return self.onFrame(t, d) }
            // The phone knows at once when it leaves Wi-Fi; this Mac would only notice the silence.
            if self.spare === p, t == 0, (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["t"] as? String == "wifiLost" { self.active?.close() }
        }
        p.start()
    }

    func json(_ o: [String: Any]) { queue.async { self.now(o) } }
    /// On `queue`: before anything that is waiting there.
    func now(_ o: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: o) { active?.send(0, d) } }

    func rotate(code: String) {
        queue.async { self.code = code; self.spare?.close(); self.active?.close() }
    }
}
