import AppKit

/// Keeps the clipboards of the phone and this Mac the same. What is copied here is sent at once. The other way, Android doesn't tell apps when something is copied and lets
/// them look only for a moment at a time, so this asks the phone whenever the user turns to the Mac: at the first key press
/// or mouse movement after a short pause, and at clicks. Main thread.
final class PhoneClipboard {
    var ask: () -> Void = {}
    var send: (String) -> Bool = { _ in false }, sendImage: (Data) -> Bool = { _ in false } // false if not sent
    private var unsent = false
    private static let env = ProcessInfo.processInfo.environment
    /// Test runs use a clipboard of their own.
    private let board = env["TANDEM_HOME"] == nil ? NSPasteboard.general : NSPasteboard(name: .init("dev.tandem.test"))
    private var timer: Timer?, away = false, mouse: Any?, clicks: Any?, asked = Date.distantPast
    private var count = 0, copied = Date.distantPast // when something was last copied on this Mac

    func start() {
        count = board.changeCount
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // A click often comes right before pasting.
        if Self.env["TANDEM_HOME"] == nil { clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.askNow() } }
        if Self.env["TANDEM_TEST_CLIP"] != nil { test() }
    }
    private func tick() {
        notice()
        guard Self.env["TANDEM_HOME"] == nil else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle > 0.6 {
            away = true
            // Tells us at once; the timer is for the keyboard, which macOS lets nobody watch without extra access.
            if mouse == nil { mouse = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .scrollWheel]) { [weak self] _ in self?.back() } }
        } else { back() }
    }
    private func back() {
        if let m = mouse { NSEvent.removeMonitor(m); mouse = nil }
        guard away else { return }
        away = false
        askNow()
    }
    private func askNow() {
        guard Date().timeIntervalSince(asked) > 1 else { return } // each look takes the focus on the phone for a moment
        asked = Date()
        ask()
    }
    private func notice() {
        guard board.changeCount != count else { return }
        count = board.changeCount; copied = Date()
        push()
    }
    /// The phone is back: give it what was copied meanwhile.
    func linked() { if unsent, Date().timeIntervalSince(copied) < 600 { push() } }
    private func push() {
        unsent = false
        let types = board.types ?? []
        // Password managers mark what they copy; the phone's keyboard may keep a clipboard history, so that stays here.
        if ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"].contains(where: { types.contains(.init($0)) }) { return log("clipboard to phone: private, not sent") }
        if types.contains(.fileURL) { return } // files can be huge; those are sent on request
        if let s = board.string(forType: .string), !s.isEmpty {
            guard s.utf16.count <= 200_000 else { return log("clipboard to phone: too long") }
            unsent = !send(s)
            if !unsent { log("clipboard to phone: text") }
        } else if types.contains(.png) || types.contains(.tiff), let img = NSImage(pasteboard: board), let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            unsent = !sendImage(png)
            if !unsent { log("clipboard to phone: picture") }
        }
    }

    /// `age` is how many seconds ago it was copied on the phone. Whichever was copied last wins.
    private func fresh(_ age: Double) -> Bool {
        notice()
        if copied > Date().addingTimeInterval(-age) { log("clipboard from phone skipped: this Mac's is newer"); return false }
        return true
    }
    func put(text: String, secret: Bool, age: Double) {
        guard fresh(age) else { return }
        board.clearContents()
        board.setString(text, forType: .string)
        if secret { board.setString("", forType: .init("org.nspasteboard.ConcealedType")) } // clipboard managers then don't keep it
        done("text")
    }
    func put(image: URL, age: Double) {
        guard fresh(age), let img = NSImage(contentsOf: image) else { return }
        board.clearContents()
        board.writeObjects([img])
        done("picture")
    }
    private func done(_ what: String) { count = board.changeCount; copied = Date(); log("clipboard from phone: \(what), \(Int(Date().timeIntervalSince(asked) * 1000)) ms after asking") }

    private func test() {
        func at(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        func say(_ s: String) { log("test clip \(s): \(board.string(forType: .string) ?? "-"), picture \(NSImage(pasteboard: board)?.size.width ?? 0), concealed \(board.types?.contains(.init("org.nspasteboard.ConcealedType")) ?? false)") }
        at(6) { self.ask() }                                       // new text
        at(7.5) { say("new text"); self.board.clearContents(); self.board.setString("copied on Mac", forType: .string) }
        at(8.5) { self.ask() }                                     // older than what was just copied here
        at(9.5) { say("older text"); self.ask() }                  // a password
        at(10.5) { say("password"); self.ask() }                   // a picture
        at(12.5) {
            say("picture")
            let i = NSImage(size: .init(width: 30, height: 20), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
            self.board.clearContents(); self.board.writeObjects([i])
        }
        at(13.5) { self.board.clearContents(); self.board.setString("SECRET", forType: .string); self.board.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
    }
}
