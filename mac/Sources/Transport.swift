import CoreBluetooth
import Foundation
import IOBluetooth
import Network
import os

/// A byte pipe to the phone. Callbacks arrive on the queue given to `start`.
protocol Transport: AnyObject {
    var kind: String { get }
    var onData: (Data) -> Void { get set }
    var onClose: () -> Void { get set }
    func start(_ queue: DispatchQueue)
    func write(_ d: Data, done: @escaping (Bool) -> Void)
    func cancel()
}

final class WiFiTransport: Transport {
    let kind: String
    var onData: (Data) -> Void = { _ in }
    var onClose: () -> Void = {}
    private let conn: NWConnection
    private var lost: DispatchWorkItem?
    init(_ c: NWConnection, kind: String = "Wi-Fi") { conn = c; self.kind = kind }

    func start(_ queue: DispatchQueue) {
        conn.stateUpdateHandler = { [weak self] s in
            switch s { case .failed, .cancelled: self?.onClose(); default: break }
        }
        // TCP would wait minutes after Wi-Fi goes away. A short grace period rides out roaming between access points.
        conn.viabilityUpdateHandler = { [weak self] ok in
            guard let self else { return }
            self.lost?.cancel(); self.lost = nil
            if ok { return }
            let w = DispatchWorkItem { [weak self] in self?.onClose() }
            self.lost = w
            queue.asyncAfter(deadline: .now() + 1.5, execute: w)
        }
        conn.start(queue: queue)
        read()
    }
    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { [weak self] d, _, end, e in
            guard let self else { return }
            if let d, !d.isEmpty { self.onData(d) }
            if end || e != nil { self.onClose() } else { self.read() }
        }
    }
    func write(_ d: Data, done: @escaping (Bool) -> Void) {
        conn.send(content: d, completion: .contentProcessed { done($0 == nil) })
    }
    func cancel() { lost?.cancel(); conn.cancel() }
}

/// Bluetooth serial channel. IOBluetooth only works on the main thread, so this hops between main and the link queue.
final class BluetoothTransport: NSObject, Transport, IOBluetoothRFCOMMChannelDelegate {
    let kind = "Bluetooth"
    var onData: (Data) -> Void = { _ in }
    var onClose: () -> Void = {}
    private var queue = DispatchQueue.main
    private let channel: IOBluetoothRFCOMMChannel
    private struct Piece { let bytes: NSMutableData; let done: ((Bool) -> Void)? }
    // Main thread only.
    private var waiting: [Piece] = [], flying: [Piece] = []
    private var closed = false, early: [Data] = [], started = false

    init(_ c: IOBluetoothRFCOMMChannel) { channel = c }

    func start(_ q: DispatchQueue) {
        DispatchQueue.main.async { [self] in
            queue = q; started = true
            for d in early { q.async { self.onData(d) } }
            early = []
            if closed { q.async { self.onClose() } }
        }
    }
    func write(_ d: Data, done: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [self] in
            guard !closed else { return queue.async { done(false) } }
            let mtu = max(Int(channel.getMTU()), 64)
            var i = 0
            while i < d.count {
                let n = min(mtu, d.count - i)
                let part = NSMutableData(data: d.subdata(in: d.startIndex + i ..< d.startIndex + i + n))
                i += n
                waiting.append(Piece(bytes: part, done: i == d.count ? done : nil))
            }
            pump()
        }
    }
    private func pump() {
        while !closed, flying.count < 4, !waiting.isEmpty {
            let p = waiting.removeFirst()
            flying.append(p) // keeps the buffer alive until the write completes
            if channel.writeAsync(p.bytes.mutableBytes, length: UInt16(p.bytes.length), refcon: nil) != kIOReturnSuccess { return shut() }
        }
    }
    func cancel() { DispatchQueue.main.async { self.shut() } }

    private func shut() {
        guard !closed else { return }
        closed = true
        channel.close()
        let lost = flying + waiting
        flying = []; waiting = []
        queue.async { lost.forEach { $0.done?(false) }; self.onClose() }
    }

    func rfcommChannelData(_ c: IOBluetoothRFCOMMChannel!, data p: UnsafeMutableRawPointer!, length n: Int) {
        let d = Data(bytes: p, count: n)
        if started { queue.async { self.onData(d) } } else { early.append(d) }
    }
    func rfcommChannelWriteComplete(_ c: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        guard !closed, !flying.isEmpty else { return }
        guard status == kIOReturnSuccess else { return shut() }
        let p = flying.removeFirst() // completions arrive in order
        if let done = p.done { queue.async { done(true) } }
        pump()
    }
    func rfcommChannelClosed(_ c: IOBluetoothRFCOMMChannel!) { shut() }
}

/// Finds Tandem on the paired phone and opens a channel to it. Main thread only.
/// It connects even when Wi-Fi is up, and that link then waits in reserve.
final class BluetoothDialer: NSObject, IOBluetoothRFCOMMChannelDelegate, CBCentralManagerDelegate {
    static let service: [UInt8] = [0x7a, 0x4e, 0x1c, 0x52, 0x9b, 0x0d, 0x4f, 0x6a, 0x8e, 0x35, 0xd1, 0x6c, 0x20, 0xb7, 0x43, 0xf9]
    var wanted: () -> Bool = { false }
    /// True when there is no link at all, so finding the phone is worth frequent tries.
    var urgent: () -> Bool = { true }
    var address: () -> String? = { nil }
    var opened: (BluetoothTransport) -> Void = { _ in }
    private var device: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var pipe: BluetoothTransport?
    private var napping = false
    private var attempt = 0, busy = false, distrust = false, asked = false, tries = 0, strangers = 0
    private var watching: IOBluetoothUserNotification?
    private var central: CBCentralManager?
    /// Permission given and Bluetooth on. IOBluetooth blocks the calling thread until permission is decided, so it must not be touched before.
    private(set) var ready = false
    var onState: (CBManagerState) -> Void = { _ in }
    private var timer: Timer?

    /// Try soon and go back to quick retries.
    func kick(after s: Double = 0.5) {
        guard address() != nil else { return }
        guard ready else { return prepare() }
        tries = 0
        schedule(s)
        if watching == nil { watching = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(appeared)) }
    }
    /// Asks for permission if needed; `kick` follows once Bluetooth is usable.
    func prepare() {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        ready = c.state == .poweredOn
        log("bluetooth state \(c.state.rawValue)")
        onState(c.state)
        if ready { kick(after: 0.1) }
    }
    /// The phone just came into range or turned its Bluetooth on.
    @objc private func appeared(_ n: IOBluetoothUserNotification!, device d: IOBluetoothDevice!) {
        guard !busy, let a = address(), d?.addressString == a, wanted() else { return }
        schedule(0.3)
    }

    private func schedule(_ s: Double) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in self?.go() }
    }

    private func go() {
        guard ready, !busy, wanted(), let a = address(), let d = IOBluetoothDevice(addressString: a) else { return }
        // A sleeping Mac gets up for a few seconds now and then. Calling the phone then is no use to anyone, and if the phone is
        // away the Mac is asleep again before "no answer" arrives, which wakes it for the next try: every 10 seconds, all night.
        let nap = Machine.halfAwake
        if nap != napping { napping = nap; log("Bluetooth link: \(nap ? "waiting for this Mac to wake up" : "this Mac is awake")") }
        guard !nap else { return schedule(15) }
        busy = true; asked = false; attempt += 1; device = d
        let mine = attempt
        if d.isConnected() { connected() } else {
            // Nothing below works on an unconnected device, and some of it fails silently.
            let r = d.openConnection(self)
            guard r == kIOReturnSuccess else { return failed("connect not started (\(String(r, radix: 16)))") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            if let self, self.busy, self.attempt == mine { self.failed("timed out") }
        }
    }

    /// The phone reports its channel over any link it has. Only if that is missing or wrong is it looked up.
    private func connected() {
        let known = settings.integer(forKey: "btChannel")
        if known > 0, !distrust { open(BluetoothRFCOMMChannelID(known)) } else { query() }
    }
    private func open(_ id: BluetoothRFCOMMChannelID) {
        guard let device else { return }
        log("Bluetooth link: opening channel \(id)")
        var c: IOBluetoothRFCOMMChannel?
        guard device.openRFCOMMChannelAsync(&c, withChannelID: id, delegate: self) == kIOReturnSuccess, let c else { return refused() }
        channel = c
        let mine = attempt
        // macOS doesn't report a refusal, so silence has to stand for one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let self, self.busy, self.attempt == mine { self.refused() }
        }
    }
    private func refused() {
        // macOS caches the phone's services for as long as the two stay connected, so a wrong channel needs a new connection.
        let first = !distrust
        distrust = true
        let d = device
        failed("channel refused")
        d?.closeConnection()
        if first { timer?.invalidate(); reconnect(d, 20) }
    }
    /// The channel opened, but whatever answered wasn't Tandem. The phone hands out channels anew when its Bluetooth restarts,
    /// so the remembered one can belong to another app, which accepts the connection and says nothing. Look it up again.
    func stranger() {
        guard !busy, wanted() else { return }
        log("Bluetooth link: Tandem didn't answer on channel \(settings.integer(forKey: "btChannel"))")
        distrust = true; strangers += 1
        device?.closeConnection()
        // The lookup normally settles it. If not (a wrong pairing code, say), don't keep hammering.
        if strangers == 1 { timer?.invalidate(); reconnect(device, 20) } else { schedule(min(15 * pow(2, Double(min(strangers, 5) - 1)), 300)) }
    }
    /// Tandem answered.
    func met() { strangers = 0 }
    /// A lookup on a connection that is still closing is never answered, so wait until it's gone (at most 5 seconds).
    private func reconnect(_ d: IOBluetoothDevice?, _ left: Int) {
        if left > 0, d?.isConnected() == true { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.reconnect(d, left - 1) } }
        schedule(0.3)
    }

    private func failed(_ why: String) {
        guard busy else { return }
        log("Bluetooth link: \(why)")
        busy = false
        pipe = nil
        channel?.close(); channel = nil
        // Paging an absent phone can disturb Bluetooth headphones, so back off, and much sooner while some are in use.
        tries += 1
        let worn = tries > 3 && Sound.devices().contains(where: Sound.isBluetooth)
        schedule(urgent() ? (worn ? 60 : tries < 20 ? 3 : 15) : min(15 * pow(2, Double(min(tries, 5))), 300))
    }

    @objc func connectionComplete(_ d: IOBluetoothDevice!, status: IOReturn) {
        DispatchQueue.main.async { [self] in
            // Looking the phone's services up reports the connection again. Answering that with another lookup never ends.
            guard busy, channel == nil, !asked else { return }
            guard status == kIOReturnSuccess else { return failed("phone not reachable (\(String(status, radix: 16)))") }
            connected()
        }
    }
    /// Android picks a new channel number each time the service starts, so always ask.
    private func query() {
        guard let device else { return }
        asked = true
        log("Bluetooth link: asking for Tandem")
        let r = device.performSDPQuery(self)
        guard r == kIOReturnSuccess else { return failed("query not started (\(String(r, radix: 16)))") }
        // Some lookups are never answered. Asking more often than this seems to start them over: with 2 seconds, one of two tries got no answer at all.
        let mine = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let self, self.busy, self.attempt == mine, self.channel == nil { self.query() }
        }
    }

    @objc func sdpQueryComplete(_ d: IOBluetoothDevice!, status: IOReturn) {
        DispatchQueue.main.async { [self] in
            guard busy, channel == nil, let device else { return }
            guard status == kIOReturnSuccess else { return failed("phone not reachable (\(String(status, radix: 16)))") }
            let uuid = Self.service.withUnsafeBytes { IOBluetoothSDPUUID(bytes: $0.baseAddress!, length: 16) }
            var id: BluetoothRFCOMMChannelID = 0
            guard let r = device.getServiceRecord(for: uuid), r.getRFCOMMChannelID(&id) == kIOReturnSuccess else {
                return failed("Tandem isn't running on the phone")
            }
            settings.set(Int(id), forKey: "btChannel")
            distrust = false
            open(id)
        }
    }

    func rfcommChannelOpenComplete(_ c: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard busy else { c.close(); return }
        guard status == kIOReturnSuccess else { return refused() }
        let t = pipe ?? BluetoothTransport(c)
        c.setDelegate(t)
        busy = false; pipe = nil; channel = nil; tries = 0; distrust = false
        log("Bluetooth link: channel open")
        opened(t)
    }
    // The phone speaks first and may do so before the delegate is swapped.
    func rfcommChannelData(_ c: IOBluetoothRFCOMMChannel!, data p: UnsafeMutableRawPointer!, length n: Int) {
        if pipe == nil { pipe = BluetoothTransport(c) }
        pipe?.rfcommChannelData(c, data: p, length: n)
    }
    func rfcommChannelClosed(_ c: IOBluetoothRFCOMMChannel!) { failed("closed while opening") }
}

/// Phones paired with this Mac in Bluetooth settings.
func pairedPhones() -> [(name: String, address: String)] {
    ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [])
        .filter { $0.deviceClassMajor == 2 || $0.isHandsFreeAudioGateway }
        .map { ($0.name ?? "Phone", $0.addressString) }
}

private let logger = Logger(subsystem: "dev.tandem.desktop", category: "app")
/// Never pass numbers, names or message text here: these lines are readable in Console.
func log(_ s: String) { logger.notice("\(s, privacy: .public)"); fputs("Tandem: \(s)\n", stderr) }
