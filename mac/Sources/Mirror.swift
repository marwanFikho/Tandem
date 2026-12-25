import AppKit
import AVFoundation
import SwiftUI

/// The phone's screen in a window. Main thread, except `video`, which arrives on the link queue.
final class Mirror: NSObject, ObservableObject, NSWindowDelegate {
    enum State: Equatable { case waiting, live, ended(String) }
    @Published var state = State.waiting
    @Published var control = false     // the phone is taking taps and typing from here
    @Published var wants = false       // Control is chosen; the phone takes a moment to allow it
    @Published var canSwitch = false   // the phone can turn its control access on and off by itself
    @Published var note: String?
    private var asked = 0
    @Published var direct = false      // on the phone's private Wi-Fi
    @Published var busy: String?       // progress of a direct connection
    let decoder = VideoDecoder()
    private let model: Model
    private let wifi = DirectWiFi()
    private var window: NSWindow?
    private var size = CGSize.zero
    var videoSize: CGSize? { size == .zero ? nil : size }
    private var directForMirror = false
    private var directTimeout: DispatchWorkItem?
    private var heard = 0 // counts pictures announced by the phone

    init(_ m: Model) {
        model = m
        super.init()
        decoder.needKey = { [weak m] in m?.server.json(["t": "mirrorKey"]) }
    }

    // MARK: starting and stopping

    /// Mirror over whatever link there is; on Bluetooth, offer the fast one first.
    func open() {
        guard model.connected else { return model.banner("Phone not connected", "Connect your phone, then mirror it.") }
        if window != nil, state == .live { return show() }
        if model.via == "Bluetooth" {
            let a = NSAlert()
            a.messageText = "Use direct Wi-Fi for a sharp, smooth picture?"
            a.informativeText = "Your phone starts a private network and this Mac joins it, with no router needed. If this Mac gets its internet over Wi-Fi, it will be offline until you stop mirroring. Bluetooth keeps you online, but the picture is small and choppy."
            a.addButton(withTitle: "Use direct Wi-Fi"); a.addButton(withTitle: "Use Bluetooth"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            switch a.runModal() {
            case .alertFirstButtonReturn: return goDirect(thenMirror: true)
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        begin()
    }

    private func begin() {
        state = .waiting; reset()
        model.server.queue.async { self.decoder.reset() }
        show()
        model.server.json(["t": "mirrorStart"])
    }

    func windowWillClose(_ n: Notification) {
        window = nil; size = .zero; reset()
        model.server.json(["t": "mirrorStop"])
        if directForMirror { endDirect() }
    }

    func ended(_ why: String) {
        if why.isEmpty { return }
        state = .ended(why); reset()
    }
    /// Every session starts view only, so banking apps on the phone aren't blocked without anyone choosing it.
    private func reset() { asked += 1; wants = false; control = false; note = nil }
    func choose(control on: Bool) {
        guard canSwitch, on != wants else { return }
        asked += 1; wants = on; note = nil
        if !on { control = false }
        model.server.json(["t": "control", "on": on])
        guard on else { return }
        let mine = asked
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard mine == self.asked, !self.control else { return }
            self.choose(control: false)
            self.note = "Your phone didn't allow control."
        }
    }
    func retry() { begin() }

    // MARK: direct Wi-Fi

    func goDirect(thenMirror: Bool) {
        guard busy == nil, !direct else { return }
        directForMirror = thenMirror
        busy = "Asking your phone for a direct connection…"
        if thenMirror { state = .waiting; show() }
        model.server.json(["t": "hotspot", "on": true])
        let t = DispatchWorkItem { [weak self] in self?.directFailed("Your phone didn't answer in time.") }
        directTimeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: t)
    }

    func hotspot(ssid: String, pass: String, error: String) {
        guard busy != nil else { return }
        guard error.isEmpty, !ssid.isEmpty else { return directFailed(error) }
        busy = "Joining your phone…"
        if ProcessInfo.processInfo.environment["TANDEM_NO_JOIN"] != nil { log("hotspot offered, not joining (test)"); return directFailed("Test run: not joining.") }
        wifi.join(ssid: ssid, pass: pass) { [weak self] c in
            guard let self else { return }
            guard let c else { DispatchQueue.main.async { self.directFailed("This Mac couldn't join your phone's network.") }; return }
            let pipe = WiFiTransport(c, kind: "direct Wi-Fi")
            self.model.server.queue.async { self.model.server.adopt(pipe) }
        }
    }

    func linked(_ kind: String) {
        // Test mode: ask the phone for its hotspot, but stay on this network.
        if ProcessInfo.processInfo.environment["TANDEM_NO_JOIN"] != nil { goDirect(thenMirror: false) }
        if ProcessInfo.processInfo.environment["TANDEM_TEST_MIRROR"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.begin() } }
        if kind == "direct Wi-Fi" {
            directTimeout?.cancel(); busy = nil; direct = true
            if directForMirror, window != nil { begin() }
        } else if direct, kind != "direct Wi-Fi" { direct = false; wifi.leave() }
        if state == .live { expect(8) } // a phone that is still mirroring announces its picture again on the new link
    }
    /// The phone stops by itself after 15 seconds without a link and can't say so, which would leave a frozen picture here.
    private func expect(_ s: Double) {
        let was = heard, live = state == .live
        guard window != nil, live || state == .waiting, busy == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + s) {
            guard self.window != nil, self.heard == was, self.busy == nil, self.state == (live ? .live : .waiting) else { return }
            if live || !self.model.connected { self.ended("The connection to your phone was lost.") }
        }
    }
    func unlinked() {
        expect(20)
        guard direct else { return }
        // Give a replacement link a moment, then get this Mac back on its usual network.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if self.direct, !self.model.connected { self.direct = false; self.wifi.leave() } }
    }
    private func directFailed(_ why: String) {
        directTimeout?.cancel(); busy = nil
        model.server.json(["t": "hotspot", "on": false])
        wifi.leave()
        model.banner("No direct connection", why)
        if directForMirror { state = .ended(why) }
        directForMirror = false
    }
    func endDirect() {
        directForMirror = false
        guard direct || busy != nil else { return }
        directTimeout?.cancel(); busy = nil; direct = false
        model.server.json(["t": "hotspot", "on": false])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wifi.leave() }
    }

    // MARK: from the phone

    /// Test runs only: view, control, view, control, close.
    private func testModes() {
        guard ProcessInfo.processInfo.environment["TANDEM_TEST_MIRROR"] != nil else { return }
        func at(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        func say(_ s: String) { log("mirror test \(s): wants=\(wants) control=\(control) canSwitch=\(canSwitch) note=\(note ?? "-")"); touch("down", .init(x: 0.5, y: 0.5)) }
        at(1) { say("start"); self.choose(control: true); say("asked") }
        at(3) { say("control"); self.choose(control: false); say("view") }
        at(4) { say("view later"); self.choose(control: true) }
        at(6) { say("control again"); self.window?.close() }
        at(7) { say("closed") }
    }
    func video(_ d: Data) {
        decoder.take(d)
        if let f = d.first, f & 1 == 0 { model.server.json(["t": "mirrorAck"]) }
        if decoder.frames == 1 { DispatchQueue.main.async { if self.window != nil { self.state = .live; self.testModes() } } }
    }

    func info(w: Int, h: Int, control: Bool, canSwitch: Bool) {
        heard += 1
        self.canSwitch = canSwitch
        self.control = control && (wants || !canSwitch)
        guard w > 0, h > 0 else { return }
        if window == nil { show() } // started from the phone
        let s = CGSize(width: w, height: h)
        guard abs(s.width / s.height - (size.height > 0 ? size.width / size.height : 0)) > 0.005 else { return }
        size = s
        fit()
    }

    private func fit() {
        guard let win = window, size.width > 0, let screen = (win.screen ?? .main)?.visibleFrame else { return }
        let bar = MirrorView.barHeight, chrome = win.frame.height - win.contentLayoutRect.height
        let long = min(screen.height * 0.85 - bar - chrome, 900)
        let k = size.height >= size.width ? long / size.height : min(screen.width * 0.7, 1100) / size.width
        let c = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded() + bar)
        let top = win.frame.maxY, mid = win.frame.midX
        var f = win.frameRect(forContentRect: CGRect(origin: .zero, size: c))
        f.origin = CGPoint(x: min(max(mid - f.width / 2, screen.minX), screen.maxX - f.width), y: max(top - f.height, screen.minY))
        win.setFrame(f, display: true)
    }

    private func show() {
        if window == nil {
            let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 780), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = model.phoneName.isEmpty ? "Phone" : model.phoneName
            w.isReleasedWhenClosed = false
            w.contentMinSize = CGSize(width: 240, height: 300)
            let host = NSHostingView(rootView: MirrorView(mirror: self))
            host.sizingOptions = []
            w.contentView = host
            w.delegate = self
            w.center()
            window = w
            if size != .zero { fit() }
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: to the phone

    func touch(_ a: String, _ p: CGPoint) { if control { model.server.json(["t": "touch", "a": a, "x": p.x, "y": p.y]) } }
    func nav(_ k: String) { if control { model.server.json(["t": "nav", "k": k]) } }
    func type(text: String) { if control { model.server.json(["t": "type", "text": text]) } }
    func type(key: String) { if control { model.server.json(["t": "type", "k": key]) } }
}

struct MirrorView: View {
    static let barHeight: CGFloat = 44
    @ObservedObject var mirror: Mirror
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                Screen(mirror: mirror).opacity(mirror.state == .live ? 1 : 0)
                if mirror.state != .live {
                    VStack(spacing: 12) {
                        switch mirror.state {
                        case .ended(let why):
                            Text(why).multilineTextAlignment(.center)
                            Button("Mirror again") { mirror.retry() }
                        default:
                            ProgressView().controlSize(.small)
                            Text(mirror.busy ?? "On your phone, tap the Tandem notification and choose to share the screen.").multilineTextAlignment(.center)
                        }
                    }.foregroundStyle(.white).padding(24).environment(\.colorScheme, .dark)
                }
            }
            HStack(spacing: 8) {
                if mirror.canSwitch, mirror.state == .live {
                    Picker("Mode", selection: Binding(get: { mirror.wants }, set: { mirror.choose(control: $0) })) {
                        Text("View only").tag(false)
                        Text("Control").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Control lets this Mac tap and type on the phone. Banking apps may not open until you switch back.")
                    if mirror.control { navs }
                    else if mirror.wants { ProgressView().controlSize(.small) }
                    else if let n = mirror.note { Text(n).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                } else if mirror.control { navs }
                else if mirror.state == .live {
                    Text("View only. To control it, open Tandem on the phone and turn on Control from your Mac.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2).padding(.horizontal, 8)
                }
            }.frame(maxWidth: .infinity).frame(height: Self.barHeight).background(.bar)
        }
    }
    @ViewBuilder private var navs: some View {
        nav("Back", "chevron.backward", "back"); nav("Home", "circle", "home"); nav("Recent apps", "square.on.square", "recents")
    }
    private func nav(_ label: String, _ icon: String, _ k: String) -> some View {
        Button { mirror.nav(k) } label: { Image(systemName: icon).frame(width: 34, height: 30).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct Screen: NSViewRepresentable {
    let mirror: Mirror
    func makeNSView(context: Context) -> ScreenView { ScreenView(mirror) }
    func updateNSView(_ v: ScreenView, context: Context) {}
}

/// Shows the video and turns mouse, trackpad and keys into touches and typing.
final class ScreenView: NSView {
    private let mirror: Mirror
    private var finger: CGPoint?          // scrolling drags an imaginary finger
    private var lift: DispatchWorkItem?
    init(_ m: Mirror) {
        mirror = m
        super.init(frame: .zero)
        wantsLayer = true
        m.decoder.layer.videoGravity = .resizeAspect
        m.decoder.layer.removeFromSuperlayer()
        layer?.addSublayer(m.decoder.layer)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        mirror.decoder.layer.frame = bounds
        CATransaction.commit()
    }

    /// Position on the phone's screen, 0 to 1 each way.
    private func spot(_ p: CGPoint) -> CGPoint {
        guard let d = videoSize, d.width > 0, bounds.width > 0 else { return .zero }
        let k = min(bounds.width / d.width, bounds.height / d.height), w = d.width * k, h = d.height * k
        return CGPoint(x: min(max((p.x - (bounds.width - w) / 2) / w, 0), 1), y: min(max((p.y - (bounds.height - h) / 2) / h, 0), 1))
    }
    private var videoSize: CGSize? { mirror.videoSize }
    private func at(_ e: NSEvent) -> CGPoint { spot(convert(e.locationInWindow, from: nil)) }

    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); liftNow(); mirror.touch("down", at(e)) }
    override func mouseDragged(with e: NSEvent) { mirror.touch("move", at(e)) }
    override func mouseUp(with e: NSEvent) { mirror.touch("up", at(e)) }
    override func rightMouseDown(with e: NSEvent) { mirror.nav("back") }

    override func scrollWheel(with e: NSEvent) {
        guard mirror.control, e.momentumPhase.isEmpty else { return } // Android adds its own glide
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
        if finger == nil {
            guard e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 else { return }
            finger = convert(e.locationInWindow, from: nil)
            mirror.touch("down", spot(finger!))
        }
        finger!.x += e.scrollingDeltaX * k; finger!.y += e.scrollingDeltaY * k
        mirror.touch("move", spot(finger!))
        lift?.cancel()
        if e.phase == .ended || e.phase == .cancelled { return liftNow() }
        let w = DispatchWorkItem { [weak self] in self?.liftNow() }
        lift = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }
    private func liftNow() {
        lift?.cancel(); lift = nil
        if let f = finger { finger = nil; mirror.touch("up", spot(f)) }
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "v", window?.firstResponder === self,
           let s = NSPasteboard.general.string(forType: .string) { mirror.type(text: s); return true }
        return super.performKeyEquivalent(with: e)
    }
    override func keyDown(with e: NSEvent) {
        let keys: [UInt16: String] = [36: "enter", 76: "enter", 51: "delete", 48: "tab", 123: "left", 124: "right", 125: "down", 126: "up"]
        if let k = keys[e.keyCode] { mirror.type(key: k) }
        else if e.keyCode == 53 { mirror.nav("back") }
        else if !e.modifierFlags.contains(.command), !e.modifierFlags.contains(.control) { interpretKeyEvents([e]) } // lets accents compose
    }
    override func insertText(_ s: Any) { if let t = s as? String { mirror.type(text: t) } }
    override func doCommand(by selector: Selector) {}
}
