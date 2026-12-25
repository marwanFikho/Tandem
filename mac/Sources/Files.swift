import CryptoKit
import Foundation

struct Transfer: Identifiable {
    enum State { case running, done, failed }
    let id: String
    let name: String
    let incoming: Bool
    var size: Int64
    var moved: Int64 = 0
    var state = State.running
    var url: URL?
}

/// Sends and receives files over the encrypted link. Runs on the server queue; `report` hops to main.
final class FileMover {
    private final class Incoming {
        let t: Transfer, handle: FileHandle, part: URL
        var hash = SHA256(), moved: Int64 = 0
        var clipAge: Double? // copied on the phone this many seconds ago: goes to the clipboard, not to Downloads
        init(t: Transfer, handle: FileHandle, part: URL) { self.t = t; self.handle = handle; self.part = part }
    }
    private let server: Server
    private var incoming: [Int: Incoming] = [:]
    private var nextId = 1
    private var waiting: [(URL, Int, Transfer, Bool, Bool)] = []
    private var sending = false
    var report: (Transfer) -> Void = { _ in }
    var copied: (URL, Double) -> Void = { _, _ in } // a picture copied on the phone; called on main, the file is deleted afterwards
    static let folder = ProcessInfo.processInfo.environment["TANDEM_DOWNLOADS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("Tandem")

    init(server: Server) { self.server = server }

    // MARK: sending

    /// `clip` puts a picture on the phone's clipboard; the file is deleted afterwards and not listed as a transfer.
    /// `temporary` files are deleted once sent.
    func send(_ url: URL, clip: Bool = false, temporary: Bool = false) {
        server.queue.async { [self] in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
            let id = nextId; nextId += 1
            let t = Transfer(id: "out\(id)-\(UUID().uuidString)", name: url.lastPathComponent, incoming: false, size: size)
            if !clip { report(t) }
            waiting.append((url, id, t, clip, temporary))
            pump()
        }
    }

    private func pump() {
        guard !sending, !waiting.isEmpty else { return }
        let (url, id, t0, clip, temporary) = waiting.removeFirst()
        func report(_ t: Transfer) {
            if !clip { self.report(t) }
            if clip || temporary, t.state != .running { try? FileManager.default.removeItem(at: url) }
        }
        guard let peer = server.active, let h = try? FileHandle(forReadingFrom: url) else {
            var t = t0; t.state = .failed; report(t); return pump()
        }
        sending = true
        var t = t0, hash = SHA256(), lastReport = Date()
        func finish(_ ok: Bool) {
            try? h.close()
            t.state = ok ? .done : .failed
            report(t); sending = false; pump()
        }
        // Everything goes to the link the file started on: after a switch, the new one must not hear about half a file.
        func tell(_ o: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: o) { peer.send(0, d) } }
        func step() {
            let chunk: Data
            do { chunk = try h.read(upToCount: peer.pipe.kind == "Bluetooth" ? 8 << 10 : 64 << 10) ?? Data() } catch {
                tell(["t": "fileCancel", "id": id]); return finish(false)
            }
            if chunk.isEmpty {
                tell(["t": "fileEnd", "id": id, "sha": hash.finalize().hex])
                return finish(true)
            }
            hash.update(data: chunk)
            peer.send(1, Data.be32(id) + chunk) { ok in
                guard ok else { return finish(false) }
                t.moved += Int64(chunk.count)
                if Date().timeIntervalSince(lastReport) > 0.2 { lastReport = Date(); report(t) }
                step()
            }
        }
        tell(["t": "fileStart", "id": id, "name": t.name, "size": t.size, "clip": clip])
        step()
    }

    // MARK: receiving

    static func safeName(_ raw: String) -> String {
        var n = raw.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).last ?? ""
        while n.hasPrefix(".") { n.removeFirst() }
        n = String(n.prefix(150))
        return n.isEmpty ? "file" : n
    }

    static func free(_ name: String) -> URL {
        let base = folder.appendingPathComponent(name)
        var u = base, i = 2
        while FileManager.default.fileExists(atPath: u.path) {
            let ext = base.pathExtension, stem = base.deletingPathExtension().lastPathComponent
            u = folder.appendingPathComponent("\(stem) \(i)" + (ext.isEmpty ? "" : ".\(ext)")); i += 1
        }
        return u
    }

    func start(id: Int, name: String, size: Int64, clipAge: Double? = nil) {
        var t = Transfer(id: "in\(id)-\(UUID().uuidString)", name: Self.safeName(name), incoming: true, size: size)
        let part = Self.folder.appendingPathComponent(".\(UUID().uuidString).part")
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: part.path, contents: nil),
              let h = try? FileHandle(forWritingTo: part) else { t.state = .failed; return report(t) }
        let f = Incoming(t: t, handle: h, part: part)
        f.clipAge = clipAge
        incoming[id] = f
        if clipAge == nil { report(t) }
    }

    func chunk(_ d: Data) {
        guard d.count > 4, let f = incoming[d.prefix(4).be32] else { return }
        let body = d.dropFirst(4)
        do { try f.handle.write(contentsOf: body) } catch { return drop(d.prefix(4).be32) }
        f.hash.update(data: body)
        let before = f.moved
        f.moved += Int64(body.count)
        if f.clipAge == nil, before >> 17 != f.moved >> 17 { var t = f.t; t.moved = f.moved; report(t) }
    }

    func end(id: Int, sha: String) {
        guard let f = incoming[id] else { return }
        guard f.hash.finalize().hex == sha else { return drop(id) }
        incoming[id] = nil
        try? f.handle.close()
        if let age = f.clipAge {
            return DispatchQueue.main.async { self.copied(f.part, age); try? FileManager.default.removeItem(at: f.part) }
        }
        var t = f.t
        t.moved = f.moved; t.size = f.moved
        let dest = Self.free(t.name)
        do {
            try FileManager.default.moveItem(at: f.part, to: dest)
            t.url = dest; t.state = .done
        } catch { try? FileManager.default.removeItem(at: f.part); t.state = .failed }
        report(t)
    }

    func drop(_ id: Int) {
        guard let f = incoming.removeValue(forKey: id) else { return }
        try? f.handle.close()
        try? FileManager.default.removeItem(at: f.part)
        guard f.clipAge == nil else { return }
        var t = f.t; t.moved = f.moved; t.state = .failed
        report(t)
    }

    func dropAll() { incoming.keys.forEach(drop) }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
