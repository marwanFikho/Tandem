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
    var told = false // it failed and the phone has already said why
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
    private struct Job { let url: URL; var t: Transfer; let clip, temporary: Bool; var tries = 0 }
    private var waiting: [Job] = []
    private var sending = false
    /// The file being sent: what to do when the phone answers, and when the link changes.
    private var current: (id: Int, answer: (Bool) -> Void, moved: () -> Void)?
    /// The phone says when it has saved a file, so only then is it done. Versions of Tandem before 0.23 don't.
    var confirms = settings.bool(forKey: "phoneConfirms")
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
            let t = Transfer(id: "out-\(UUID().uuidString)", name: url.lastPathComponent, incoming: false, size: size)
            if !clip { report(t) }
            waiting.append(Job(url: url, t: t, clip: clip, temporary: temporary))
            pump()
        }
    }

    private func pump() {
        guard !sending, !waiting.isEmpty else { return }
        var job = waiting.removeFirst()
        func report(_ t: Transfer) {
            if !job.clip { self.report(t) }
            if job.clip || job.temporary, t.state != .running { try? FileManager.default.removeItem(at: job.url) }
        }
        guard let peer = server.active, let h = try? FileHandle(forReadingFrom: job.url) else {
            job.t.state = .failed; report(job.t); return pump()
        }
        sending = true
        let id = nextId; nextId += 1 // a new one for each try, so a late answer to an earlier one is ignored
        var hash = SHA256(), lastReport = Date(), over = false
        job.t.moved = 0
        func finish(_ ok: Bool, told: Bool = false) {
            guard !over else { return }
            over = true; current = nil
            try? h.close()
            job.t.state = ok ? .done : .failed; job.t.told = told
            log("file to phone: \(ok ? confirms ? "saved there" : "sent" : "failed")")
            report(job.t); sending = false; pump()
        }
        /// The phone has dropped what it had of this file. If there is another link, start over on it.
        func moved() {
            guard !over else { return }
            guard job.tries < 3, server.active != nil else { return finish(false) }
            over = true; current = nil
            try? h.close()
            log("link changed while sending a file; starting it again")
            job.tries += 1
            waiting.insert(job, at: 0)
            sending = false; pump()
        }
        /// A link that breaks is replaced a moment later, and then `moved` is called.
        func broken() { server.queue.asyncAfter(deadline: .now() + 1) { finish(false) } }
        current = (id, { ok in finish(ok, told: !ok) }, moved)
        func tell(_ o: [String: Any], _ done: @escaping (Bool) -> Void = { _ in }) { if let d = try? JSONSerialization.data(withJSONObject: o) { peer.send(0, d, done: done) } }
        func step() {
            guard !over else { return }
            let chunk: Data
            do { chunk = try h.read(upToCount: peer.pipe.kind == "Bluetooth" ? 8 << 10 : 64 << 10) ?? Data() } catch {
                tell(["t": "fileCancel", "id": id]); return finish(false)
            }
            if chunk.isEmpty {
                return tell(["t": "fileEnd", "id": id, "sha": hash.finalize().hex]) { [self] ok in
                    guard ok else { return broken() }
                    guard confirms else { return finish(true) }
                    server.queue.asyncAfter(deadline: .now() + 60) { finish(false) }
                }
            }
            hash.update(data: chunk)
            peer.send(1, Data.be32(id) + chunk) { ok in
                guard !over else { return }
                guard ok else { return broken() }
                job.t.moved += Int64(chunk.count)
                if Date().timeIntervalSince(lastReport) > 0.2 { lastReport = Date(); report(job.t) }
                step()
            }
        }
        tell(["t": "fileStart", "id": id, "name": job.t.name, "size": job.t.size, "clip": job.clip])
        step()
    }
    /// The phone saved the file, or couldn't.
    func answer(id: Int, ok: Bool) { if let c = current, c.id == id { c.answer(ok) } }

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
        _ = tidied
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

    /// Another link is in use, or none: neither side carries on with half a file. Call after the new link has been greeted.
    func linkChanged() { incoming.keys.forEach(drop); current?.moved() }

    /// Halves of files from an earlier run that ended in the middle of one. Only touches names that Tandem gives them.
    private lazy var tidied: Void = {
        for u in (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        where u.pathExtension == "part" && UUID(uuidString: String(u.deletingPathExtension().lastPathComponent.dropFirst())) != nil && u.lastPathComponent.hasPrefix(".") {
            try? FileManager.default.removeItem(at: u)
        }
    }()
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
