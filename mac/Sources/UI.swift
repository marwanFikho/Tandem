import AVFoundation
import ServiceManagement
import SwiftUI

/// In recent SDKs `@State` is a macro whose plugin ships only with full Xcode. The underlying type works with just the command line tools.
typealias Local<T> = SwiftUI.State<T>

struct MainView: View {
    @EnvironmentObject var m: Model
    @Local private var sheet: Sheet?
    @Local private var dropping = false
    enum Sheet: String, Identifiable { case pair, audio, notes; var id: String { rawValue } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                PhoneHeader(sheet: $sheet)
                Dialer(sheet: $sheet)
                Spacer(minLength: 0)
                SharePane()
            }
            .padding(16)
            .frame(width: 270)
            .background(.background.secondary)
            Divider()
            NotesPane(sheet: $sheet).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 480)
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.tint, lineWidth: 3).padding(4).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in m.send(urls.filter(\.isFileURL)); return true } isTargeted: { dropping = $0 }
        .sheet(item: $sheet) { s in
            switch s { case .pair: PairSheet(); case .audio: BluetoothSheet(); case .notes: NotesSheet() }
        }
    }
}

struct PhoneHeader: View {
    @EnvironmentObject var m: Model
    @Binding var sheet: MainView.Sheet?
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.phoneName.isEmpty ? "No phone yet" : m.phoneName).font(.title3.weight(.semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(m.connected ? .green : .secondary).frame(width: 8, height: 8)
                    Text(m.connected ? m.links : "Not connected")
                    if let b = m.battery { Text("· \(b)%\(m.charging ? " charging" : "")") }
                }.font(.callout).foregroundStyle(.secondary)
                Button("Mirror phone") { m.mirror.open() }.disabled(!m.connected).padding(.top, 4)
                if let p = m.problem { Text(p).font(.caption).foregroundStyle(.red) }
            }
            Spacer()
            Menu {
                Button("Pair a phone…") { sheet = .pair }
                Button("Set up Bluetooth…") { sheet = .audio }
                Button("Choose notifications…") { sheet = .notes }
                if !m.connected, m.btAddress != nil { Button("Connect now") { m.radio.kick() } }
                Toggle("Talk on this Mac by default", isOn: $m.callsOnMac)
                Toggle("Share what I copy with my phone", isOn: $m.clipOn)
                if m.clipOn, m.phoneClipAllowed == false { Text("To get copies from your phone, allow it in Tandem there") }
                DirectButton(mirror: m.mirror)
                Button("Ring my phone") { m.server.json(["t": "ring"]) }.disabled(!m.connected)
            } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Phone options") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }
}

struct DirectButton: View {
    @EnvironmentObject var m: Model
    @ObservedObject var mirror: Mirror
    var body: some View {
        if mirror.direct { Button("Leave direct Wi-Fi") { mirror.endDirect() } }
        else { Button("Connect by direct Wi-Fi…") { ask() }.disabled(!m.connected || mirror.busy != nil) }
    }
    private func ask() {
        let a = NSAlert()
        a.messageText = "Connect straight to your phone?"
        a.informativeText = "Your phone starts a private network and this Mac joins it, with no router needed. If this Mac gets its internet over Wi-Fi, it will be offline until you choose Leave direct Wi-Fi."
        a.addButton(withTitle: "Connect"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { mirror.goDirect(thenMirror: false) }
    }
}

struct Dialer: View {
    @EnvironmentObject var m: Model
    @Binding var sheet: MainView.Sheet?
    @Local private var text = ""

    private var matches: [Contact] {
        guard !text.isEmpty else { return [] }
        let digits = text.filter(\.isNumber)
        return Array(m.contacts.filter {
            $0.name.localizedCaseInsensitiveContains(text) || (digits.count > 2 && $0.number.filter(\.isNumber).contains(digits))
        }.prefix(6))
    }
    private var isNumber: Bool { text.contains(where: \.isNumber) && !text.contains(where: \.isLetter) }
    private var canCall: Bool { m.connected && m.call == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Call").font(.headline)
            HStack {
                TextField("Name or number", text: $text).textFieldStyle(.roundedBorder).onSubmit { if isNumber { call(text, "") } }
                    .onChange(of: text) { _, t in if t.count > 1 { m.getReady() } }
                Button { call(text, "") } label: { Image(systemName: "phone.fill").accessibilityLabel("Call") }
                    .disabled(!isNumber || !canCall)
            }
            ForEach(matches) { c in
                Button { call(c.number, c.name) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(c.name).lineLimit(1)
                            Text(c.number).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "phone").foregroundStyle(.tint)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!canCall)
            }
            if m.btAddress == nil {
                Button("Set up Bluetooth") { sheet = .audio }.buttonStyle(.link).font(.callout)
            }
        }
    }
    private func call(_ n: String, _ name: String) { m.dial(n, name: name); text = "" }
}

struct SharePane: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Share").font(.headline)
                Spacer()
                Button("Open folder") {
                    try? FileManager.default.createDirectory(at: FileMover.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(FileMover.folder)
                }.buttonStyle(.link).font(.callout)
            }
            ForEach(m.transfers.prefix(4)) { t in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: t.incoming ? "arrow.down" : "arrow.up").foregroundStyle(.secondary)
                            .accessibilityLabel(t.incoming ? "From phone" : "To phone")
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if t.state != .running { Text(t.state == .done ? "Done" : "Failed").foregroundStyle(t.state == .done ? Color.secondary : .red) }
                    }.font(.callout)
                    if t.state == .running { ProgressView(value: Double(t.moved), total: Double(max(t.size, t.moved, 1))) }
                }
                .contentShape(Rectangle())
                .onTapGesture { if let u = t.url { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
            }
            HStack {
                Button("Send files…") { m.chooseFiles() }
                Button("Send clipboard") { m.sendClipboard() }
            }.disabled(!m.connected)
            Text("Or drop files anywhere in this window.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct NotesPane: View {
    @EnvironmentObject var m: Model
    @Binding var sheet: MainView.Sheet?
    var body: some View {
        if m.phoneName.isEmpty && !m.connected {
            VStack(spacing: 12) {
                Text("Link your phone").font(.title2.weight(.semibold))
                Text("Install Tandem on your phone, then enter the pairing code once.").foregroundStyle(.secondary)
                Button("Show pairing code") { sheet = .pair }.buttonStyle(.borderedProminent)
            }.padding()
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("Notifications").font(.headline)
                    Spacer()
                    Button("Choose apps…") { sheet = .notes }
                    Button("Clear all") { m.dismissAll() }.disabled(!m.connected || m.shownNotes.isEmpty)
                }.padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                if m.shownNotes.isEmpty {
                    VStack(spacing: 10) {
                        Text(emptyText).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        if !m.notesOn { Button("Turn on") { m.notesOn = true } }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(m.shownNotes) { n in NoteRow(n: n) { sheet = .notes } }.listStyle(.plain)
                }
            }
        }
    }
    private var emptyText: String {
        if !m.notesOn { return "Phone notifications are off. Calls still show here." }
        if m.connected { return "Nothing new from your phone" }
        return m.btAddress != nil ? "Looking for your phone. Bring it near this Mac and check that its Bluetooth is on."
            : "Looking for your phone on this Wi-Fi. Set up Bluetooth to connect without Wi-Fi."
    }
}

struct NotesSheet: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    private var apps: [(pkg: String, name: String)] {
        m.knownApps.map { (pkg: $0.key, name: $0.value) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Phone notifications").font(.title2.weight(.semibold))
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show notifications from my phone")
                    Text("Calls always come through.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Show notifications from my phone", isOn: $m.notesOn).toggleStyle(.switch).labelsHidden()
            }.padding(.trailing, 14)
            Divider()
            if apps.isEmpty {
                Text("Apps appear here after they send their first notification.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(apps, id: \.pkg) { a in
                            HStack(spacing: 10) {
                                AppIcon(pkg: a.pkg).frame(width: 24, height: 24)
                                Text(a.name).lineLimit(1)
                                Spacer()
                                Toggle(a.name, isOn: Binding(get: { !m.mutedApps.contains(a.pkg) }, set: { m.setApp(a.pkg, on: $0) }))
                                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                            }
                        }
                    }.padding(.trailing, 14)
                }.frame(height: 260).disabled(!m.notesOn).opacity(m.notesOn ? 1 : 0.5)
                Text("New apps are added after their first notification. Turning an app off here changes nothing on your phone.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22).frame(width: 400)
    }
}

struct AppIcon: View {
    @EnvironmentObject var m: Model
    let pkg: String
    var body: some View {
        Group {
            if let i = m.icon(pkg) { Image(nsImage: i).resizable() } else { Image(systemName: "app.fill").resizable().foregroundStyle(.tertiary) }
        }.accessibilityHidden(true)
    }
}

struct NoteRow: View {
    @EnvironmentObject var m: Model
    let n: PhoneNote
    let chooseApps: () -> Void
    @Local private var replying: PhoneNote.Action?
    @Local private var reply = ""
    @Local private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AppIcon(pkg: n.pkg).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(n.app).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(n.time, style: .time).font(.caption).foregroundStyle(.secondary)
                    Button { m.dismiss(n.id) } label: { Image(systemName: "xmark").font(.caption).accessibilityLabel("Dismiss") }
                        .buttonStyle(.plain).opacity(hover ? 1 : 0.3)
                }
                if !n.title.isEmpty { Text(n.title).fontWeight(.semibold) }
                if !n.text.isEmpty { Text(n.text).lineLimit(5).textSelection(.enabled) }
                if !n.actions.isEmpty {
                    HStack {
                        ForEach(n.actions, id: \.index) { a in
                            Button(a.title) { if a.reply { replying = a } else { m.act(n.id, a.index, text: nil) } }
                        }
                    }.buttonStyle(.link).font(.callout)
                }
                if let a = replying {
                    HStack {
                        TextField(a.title, text: $reply).textFieldStyle(.roundedBorder).onSubmit { send(a) }
                        Button("Send") { send(a) }.disabled(reply.isEmpty)
                        Button("Cancel") { replying = nil }
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Turn off notifications from \(n.app)") { m.setApp(n.pkg, on: false) }
            Button("Choose apps…") { chooseApps() }
        }
    }
    private func send(_ a: PhoneNote.Action) {
        guard !reply.isEmpty else { return }
        m.act(n.id, a.index, text: reply)
        reply = ""; replying = nil
    }
}

struct PairSheet: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    @Local private var confirmReset = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair your phone").font(.title2.weight(.semibold))
            Text("Open Tandem on your phone and type this code. Keep it private: anyone on your Wi-Fi who has it can link to this Mac.")
                .fixedSize(horizontal: false, vertical: true)
            Text(Pairing.pretty(m.code)).font(.system(.title2, design: .monospaced).weight(.medium)).textSelection(.enabled)
                .frame(maxWidth: .infinity).padding(14).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Text("If the phone doesn't find this Mac, enter this address too: \(localAddress() ?? "no network")").font(.callout).foregroundStyle(.secondary)
                .textSelection(.enabled)
            if m.connected { Label("\(m.phoneName) is connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            HStack {
                Button("New code…") { confirmReset = true }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 430)
        .confirmationDialog("Make a new code?", isPresented: $confirmReset) {
            Button("Make new code", role: .destructive) { m.resetPairing() }
        } message: { Text("Your phone disconnects until you enter the new code.") }
    }
}

struct BluetoothSheet: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    @Local private var phones: [(name: String, address: String)] = []
    @Local private var chosen = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bluetooth").font(.title2.weight(.semibold))
            Text("Links your phone straight to this Mac, so you can control calls and see notifications with no Wi-Fi. Talking through this Mac needs Wi-Fi. Pair them first: open Bluetooth settings here and leave it open, then on the phone open Settings, Connections, Bluetooth and tap this Mac.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Bluetooth settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
            }
            if m.bluetoothState == .unauthorized {
                Text("Tandem isn't allowed to use Bluetooth. Turn it on in System Settings, Privacy & Security, Bluetooth.").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if m.bluetoothState == .poweredOff {
                Text("Bluetooth is off on this Mac.").foregroundStyle(.red)
            } else if phones.isEmpty {
                Text("No paired phones found.").foregroundStyle(.secondary)
            } else {
                Picker("Phone", selection: $chosen) { ForEach(phones, id: \.address) { Text($0.name).tag($0.address) } }
            }
            if m.btAddress != nil, m.btAddress == chosen {
                HStack(spacing: 8) {
                    if m.bluetoothUp { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) } else { ProgressView().controlSize(.small) }
                    Text(m.bluetoothUp ? (m.via == "Bluetooth" ? "Connected over Bluetooth." : "Connected. Bluetooth takes over if Wi-Fi drops.")
                                       : "Connecting. Check that Bluetooth is on and Tandem is running on the phone.")
                        .fixedSize(horizontal: false, vertical: true)
                }.font(.callout)
            }
            HStack {
                Button("Look again", action: refresh)
                Spacer()
                Button("Close") { dismiss() }
                Button("Use this phone") { m.usePhone(chosen) }.buttonStyle(.borderedProminent)
                    .disabled(chosen.isEmpty || (m.btAddress == chosen && m.bluetoothUp))
            }
        }
        .padding(22).frame(width: 460).onAppear { m.radio.prepare(); refresh() }.onChange(of: m.bluetoothState) { refresh() }
    }
    private func refresh() {
        guard m.radio.ready else { return }
        phones = pairedPhones()
        if !phones.contains(where: { $0.address == chosen }) { chosen = m.btAddress ?? phones.first?.address ?? "" }
    }
}

func localAddress() -> String? {
    var p: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&p) == 0 else { return nil }
    defer { freeifaddrs(p) }
    var found: [(String, String)] = []
    for i in sequence(first: p, next: { $0?.pointee.ifa_next }) {
        guard let a = i?.pointee, let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: a.ifa_name)
        guard name.hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            found.append((name, String(cString: host)))
        }
    }
    return found.filter { !$0.1.hasPrefix("169.254") }.min { $0.0 < $1.0 }?.1
}

// MARK: call banner

/// A slim banner at the top right, like the Mac's own for calls: one row, with the rest behind the arrow.
/// The window never changes size. The banner grows and shrinks inside it, and draws its own shadow: resizing a window with
/// a system shadow many times a second stutters and leaves marks. Clicks go through the clear part.
final class CallPanel: NSObject {
    static let shared = CallPanel()
    static let width: CGFloat = 360
    private static let edge: CGFloat = 32, radius: CGFloat = 22, tallest: CGFloat = 480 // room for the shadow; roundness; window height
    private var panel: NSPanel?
    private var turn = 0
    private let back = NSVisualEffectView(), shade = CALayer(), cut = CAShapeLayer()
    private var height: CGFloat = 64, shown: CGFloat = 64, speed: CGFloat = 0 // where the lower edge is going, is, and how fast
    private var clock: CADisplayLink?, tick: CFTimeInterval = 0

    /// SwiftUI buttons ignore the first click in a window that isn't active unless told otherwise.
    private final class Host<V: View>: NSHostingView<V> { override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true } }
    private final class TopDown: NSView { override var isFlipped: Bool { true } }

    private func make() -> NSPanel {
        let size = NSSize(width: Self.width + 2 * Self.edge, height: Self.tallest + 2 * Self.edge)
        let p = NSPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.title = "Call"
        p.level = .statusBar; p.isMovableByWindowBackground = true; p.hidesOnDeactivate = false; p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let root = TopDown(frame: .init(origin: .zero, size: size))
        root.wantsLayer = true
        let under = TopDown(frame: root.bounds)
        under.wantsLayer = true
        shade.shadowColor = .black; shade.shadowOpacity = 0.32; shade.shadowRadius = 11; shade.shadowOffset = .init(width: 0, height: 5)
        cut.fillRule = .evenOdd // the shadow must not darken the see-through banner from below
        shade.mask = cut
        under.layer?.addSublayer(shade)
        root.addSubview(under)
        back.material = .popover; back.blendingMode = .behindWindow; back.state = .active
        let r = Self.radius
        let mask = NSImage(size: .init(width: 2 * r + 1, height: 2 * r + 1), flipped: false) { NSColor.black.set(); NSBezierPath(roundedRect: $0, xRadius: r, yRadius: r).fill(); return true }
        mask.capInsets = .init(top: r, left: r, bottom: r, right: r); mask.resizingMode = .stretch
        back.maskImage = mask
        let clip = TopDown(frame: back.bounds)
        clip.autoresizingMask = [.width, .height]; clip.wantsLayer = true
        clip.layer?.cornerRadius = r; clip.layer?.masksToBounds = true
        clip.layer?.borderWidth = 0.5; clip.layer?.borderColor = NSColor.gray.withAlphaComponent(0.45).cgColor
        // Sized by hand: letting SwiftUI drive this panel's size makes AppKit loop and throw. Always full height, so nothing
        // inside is laid out again while the lower edge moves over it.
        let host = Host(rootView: CallView { [weak self] h in DispatchQueue.main.async { self?.fit(h) } }.environmentObject(Model.shared))
        host.sizingOptions = []
        host.frame = .init(x: 0, y: 0, width: Self.width, height: Self.tallest)
        clip.addSubview(host)
        back.addSubview(clip)
        root.addSubview(back)
        p.contentView = root
        draw()
        return p
    }
    private func draw() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = NSRect(x: Self.edge, y: Self.edge, width: Self.width, height: max(shown, 2 * Self.radius))
        back.frame = r
        let all = NSRect(x: 0, y: 0, width: Self.width + 2 * Self.edge, height: Self.tallest + 2 * Self.edge)
        let shape = CGPath(roundedRect: r, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        let around = CGMutablePath(); around.addRect(all); around.addPath(shape)
        shade.frame = all; cut.frame = all
        shade.shadowPath = shape; cut.path = around
        CATransaction.commit()
    }

    func show(_ on: Bool, after wait: Double = 0) {
        turn += 1
        let mine = turn
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if on {
            let p = panel ?? make()
            panel = p
            guard let s = NSScreen.main?.visibleFrame else { return p.orderFrontRegardless() }
            let rest = NSPoint(x: s.maxX - Self.width - 12 - Self.edge, y: s.maxY - 12 + Self.edge - p.frame.height)
            if !p.isVisible {
                p.alphaValue = 0
                p.setFrameOrigin(.init(x: rest.x + (still ? 0 : Self.width / 2), y: rest.y))
            }
            p.orderFrontRegardless()
            if p.alphaValue == 1, !sliding { return } // already there: the question turning into its call
            // The content reports its height first, so the banner arrives at its final size.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard self.turn == mine else { return }
                self.slide(p, to: rest, alpha: 1, mine) { }
            }
        } else if let p = panel, p.isVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                guard self.turn == mine else { return }
                self.slide(p, to: .init(x: p.frame.minX + (still ? 0 : Self.width / 2), y: p.frame.minY), alpha: 0, mine) { p.orderOut(nil) }
            }
        }
    }
    private var sliding = false
    private func slide(_ p: NSPanel, to o: NSPoint, alpha: CGFloat, _ mine: Int, _ done: @escaping () -> Void) {
        sliding = true
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.28; c.timingFunction = CAMediaTimingFunction(name: alpha > 0 ? .easeOut : .easeIn)
            p.animator().setFrame(.init(origin: o, size: p.frame.size), display: true); p.animator().alphaValue = alpha
        }, completionHandler: {
            guard self.turn == mine else { return }
            self.sliding = false; done()
        })
    }

    /// The content has a new height: move the lower edge there on a spring. A change on the way only redirects it.
    private func fit(_ h: CGFloat) {
        guard h > 0, h != height || shown != h else { return }
        height = min(h, Self.tallest)
        guard let p = panel, p.isVisible, p.alphaValue > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return settle() }
        guard clock == nil else { return }
        tick = 0
        clock = back.displayLink(target: self, selector: #selector(step))
        clock?.add(to: .main, forMode: .common)
    }
    private func settle() {
        clock?.invalidate(); clock = nil
        shown = height; speed = 0
        draw()
    }
    @objc private func step(_ l: CADisplayLink) {
        let dt = tick == 0 ? l.duration : min(l.targetTimestamp - tick, 1.0 / 30)
        tick = l.targetTimestamp
        // CallView.spring is the same spring, for what fades and moves inside.
        let w = 2 * Double.pi / CallView.response, n = 8
        for _ in 0..<n {
            speed += CGFloat((w * w * Double(height - shown) - 2 * CallView.damping * w * Double(speed)) * dt / Double(n))
            shown += speed * CGFloat(dt) / CGFloat(n)
        }
        if abs(height - shown) < 0.2, abs(speed) < 4 { settle() } else { draw() }
    }
}

struct CallView: View {
    static let response = 0.36, damping = 0.8
    static let spring = Animation.spring(response: response, dampingFraction: damping)
    private static let unfold = AnyTransition.asymmetric(insertion: .opacity.combined(with: .offset(y: -14)).combined(with: .scale(scale: 0.94, anchor: .top)),
                                                         removal: .opacity.animation(.easeOut(duration: 0.13)))
    let onHeight: (CGFloat) -> Void
    @EnvironmentObject var m: Model
    @Local private var keypad = false
    @Local private var more = false
    @Local private var last: Call? // still shown while the banner slides away
    @Local private var asked: Contact?
    var body: some View {
        VStack(spacing: 10) {
            if let c = m.call { call(c) }
            else if let a = m.asking { ask(a) }
            else if let c = last { row(c.title, Text("Call ended")) { } }
            else if let a = asked { row(a.name.isEmpty ? a.number : a.name, Text("Call from your phone?")) { } }
        }
        .padding(12).frame(width: CallPanel.width).fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { onHeight(g.size.height) }.onChange(of: g.size.height) { _, h in onHeight(h) }
        })
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear { last = m.call; asked = m.asking }
        .onChange(of: m.call) { old, c in
            if let c { last = c; asked = nil }
            if old == nil || c == nil || old?.phase != c?.phase { keypad = false; if old == nil || c == nil { more = false } }
        }
        .onChange(of: m.asking) { _, a in if let a { asked = a; last = nil } }
    }

    private func ask(_ a: Contact) -> some View {
        row(a.name.isEmpty ? a.number : a.name, Text(a.name.isEmpty ? "Call from your phone?" : a.number)) {
            RoundButton("Cancel", "xmark", nil) { m.answerAsk(false) }
            RoundButton("Call", "phone.fill", .pickUp) { m.answerAsk(true) }
        }
    }

    @ViewBuilder private func call(_ c: Call) -> some View {
        row(c.title, status(c)) {
            if c.phase == .ringing {
                RoundButton("Silence", "bell.slash.fill", nil, size: 30) { m.silence() }
                RoundButton("Decline", "phone.down.fill", .hangUp) { m.hangUp() }
                RoundButton("Answer", "phone.fill", .pickUp) { m.answer() }.disabled(c.handledHere)
            } else {
                RoundButton(c.muted ? "Unmute" : "Mute", c.muted ? "mic.slash.fill" : "mic.fill", c.muted ? .white : nil) { m.toggleMute() }.disabled(!c.canControl)
                RoundButton("End", "phone.down.fill", .hangUp) { m.hangUp() }
                Button { withAnimation(Self.spring) { more.toggle(); if !more { keypad = false } } } label: {
                    Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).rotationEffect(.degrees(more ? 180 : 0))
                        .frame(width: 22, height: 36).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(more ? "Fewer controls" : "More controls").help(more ? "Fewer controls" : "More controls")
            }
        }
        if let n = c.note { small(n).transition(Self.unfold) }
        if more, c.phase != .ringing {
            HStack(alignment: .top, spacing: 0) {
                control("Keypad", "circle.grid.3x3.fill", on: keypad) { withAnimation(Self.spring) { keypad.toggle() } }.disabled(!c.control)
                control("Speaker", "speaker.wave.3.fill", on: c.speaker && !c.toMac) { m.toggleSpeaker() }.disabled(!c.control || c.toMac)
                if c.toMac { control("To phone", "iphone", on: false) { m.moveAudio(toMac: false) } }
                else { control("This Mac", "laptopcomputer", on: false) { m.moveAudio(toMac: true) }.disabled(!c.control || m.starting || m.overBluetooth) }
                if c.phase == .active {
                    control("Hide", "eye.slash", on: false) { CallPanel.shared.show(false) }.help("The call continues. To see it again, choose Show call in Tandem's menu.")
                }
            }.transition(Self.unfold)
            if m.overBluetooth, !c.toMac { small("Connected over Bluetooth: talk on your phone. Talking on this Mac needs Wi-Fi.").transition(Self.unfold) }
            if keypad, c.control {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(60)), count: 3), spacing: 6) {
                    ForEach(["1","2","3","4","5","6","7","8","9","*","0","#"], id: \.self) { k in
                        Button { m.tone(k) } label: {
                            Text(k).font(.title3).frame(width: 60, height: 30).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.transition(Self.unfold)
            }
        }
    }

    private func row(_ title: String, _ sub: some View, @ViewBuilder _ buttons: () -> some View) -> some View {
        HStack(spacing: 8) {
            Avatar(name: title)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85).help(title)
                sub.font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            buttons()
        }
    }
    private func small(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
    }
    @ViewBuilder private func status(_ c: Call) -> some View {
        switch c.phase {
        case .ringing: Text(c.name.isEmpty || c.number.isEmpty ? "Incoming call" : c.number)
        case .dialing: Text("Calling…")
        case .active:
            HStack(spacing: 4) {
                if let s = c.since { Text(s, style: .timer).monospacedDigit().fixedSize(); Text("·") }
                Text(c.audioHere ? "This Mac" : c.speaker ? "Phone speaker" : "Your phone")
            }
        }
    }
    private func control(_ label: String, _ icon: String, on: Bool, _ f: @escaping () -> Void) -> some View {
        ControlButton(label: label, icon: icon, on: on, action: f)
    }
}

/// Initials, or a person when there is only a number.
struct Avatar: View {
    let name: String
    private var initials: String {
        let w = name.split(separator: " ").filter { $0.first?.isLetter == true }
        return (w.count > 1 ? [w.first!, w.last!] : w).compactMap { $0.first.map(String.init) }.joined(separator: "\u{200c}").uppercased()
    }
    var body: some View {
        Group {
            if initials.isEmpty { Image(systemName: "person.fill").font(.system(size: 18)) }
            else { Text(initials).font(.system(size: 15, weight: .semibold)) }
        }
        .foregroundStyle(.white).frame(width: 40, height: 40)
        .background(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.42)], startPoint: .top, endPoint: .bottom), in: Circle())
        .accessibilityHidden(true)
    }
}

/// Drawn by hand: system button tints turn grey in a panel that never takes focus.
struct RoundButton: View {
    let label, icon: String
    let color: Color?
    let size: CGFloat
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ label: String, _ icon: String, _ color: Color?, size: CGFloat = 36, _ action: @escaping () -> Void) {
        self.label = label; self.icon = icon; self.color = color; self.size = size; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size * 0.42, weight: .semibold)).frame(width: size, height: size)
                .foregroundStyle(color == nil ? Color.primary : color == .white ? .black : .white)
                .background(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.quaternary), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).opacity(enabled ? 1 : 0.4).accessibilityLabel(label).help(label)
    }
}

struct ControlButton: View {
    let label, icon: String
    let on: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 15)).frame(width: 36, height: 36)
                    .foregroundStyle(on ? Color.black : Color.primary)
                    .background(on ? AnyShapeStyle(Color.white) : AnyShapeStyle(.quaternary), in: Circle())
                Text(label).font(.caption)
            }.frame(maxWidth: .infinity).contentShape(Rectangle()).opacity(enabled ? 1 : 0.35)
        }.buttonStyle(.plain).accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension Color { // dark enough for white text
    static let hangUp = Color(red: 0.78, green: 0.16, blue: 0.16)
    static let pickUp = Color(red: 0.11, green: 0.50, blue: 0.24)
}

// MARK: app

final class Delegate: NSObject, NSApplicationDelegate {
    private let service = CallService()
    func applicationDidFinishLaunching(_ n: Notification) {
        Model.shared.start()
        NSApp.servicesProvider = service
        NSUpdateDynamicServices()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    // Opening Tandem again from Finder or Spotlight while it runs.
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { Model.shared.showWindow(); return false }
    /// A contact chosen in Spotlight.
    func application(_ a: NSApplication, continue activity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let n = Contacts.number(from: activity) else { return false }
        log("call chosen in Spotlight")
        Model.shared.dialSoon(n)
        return true
    }
    func application(_ a: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { Model.shared.send(files) }
        if let u = urls.first(where: { $0.scheme?.lowercased() == "tel" }),
           let n = PhoneNumber.find(in: String(u.absoluteString.dropFirst(4)).removingPercentEncoding ?? "") { Model.shared.confirmDial(n) }
    } // Finder > Open With
}

@main
struct TandemApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @ObservedObject private var m = Model.shared
    var body: some Scene {
        Window("Tandem", id: "main") { MainView().environmentObject(m) }.defaultSize(width: 820, height: 600)
            .defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)
            .handlesExternalEvents(matching: []) // links and files go to the Delegate; they needn't open the window
        MenuBarExtra { MenuItems().environmentObject(m) } label: { MenuIcon().environmentObject(m) }
    }
}

struct MenuIcon: View {
    private enum Look { case off, bluetooth, wifi }
    @EnvironmentObject var m: Model
    @Local private var look = Look.off
    /// A phone beside the Bluetooth mark, which Apple's symbols don't include.
    static let bluetooth: NSImage = {
        let phone = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))!
        let w = phone.size.width, h = max(phone.size.height, 16)
        let i = NSImage(size: .init(width: w + 9, height: h), flipped: false) { _ in
            phone.draw(in: .init(x: 0, y: (h - phone.size.height) / 2, width: w, height: phone.size.height))
            let l = w + 1.5, c = l + 3, r = l + 6, y = h / 2 // left, middle and right of the mark
            let b = NSBezierPath()
            b.move(to: .init(x: l, y: y + 2.7)); b.line(to: .init(x: r, y: y - 2.7)); b.line(to: .init(x: c, y: y - 5.6))
            b.line(to: .init(x: c, y: y + 5.6)); b.line(to: .init(x: r, y: y + 2.7)); b.line(to: .init(x: l, y: y - 2.7))
            b.lineWidth = 1.3; b.lineCapStyle = .round; b.lineJoinStyle = .round
            NSColor.black.set(); b.stroke()
            return true
        }
        i.isTemplate = true // macOS colours it to suit the menu bar
        return i
    }()
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let now: Look = !m.connected ? .off : m.overBluetooth ? .bluetooth : .wifi
        Group {
            switch look {
            case .wifi: Image(systemName: "iphone.radiowaves.left.and.right")
            case .bluetooth: Image(nsImage: Self.bluetooth)
            case .off: Image(systemName: "iphone.slash")
            }
        }
            .accessibilityLabel(look == .off ? "Tandem, phone not connected" : "Tandem, phone connected over \(look == .wifi ? "Wi-Fi" : "Bluetooth only")")
            .task(id: now) {
                // Links often drop and return within a second; don't flicker. Getting better shows at once.
                if now != .wifi, look != .off { try? await Task.sleep(for: .seconds(2)) }
                if !Task.isCancelled { look = now }
            }
            .onAppear {
                m.showWindow = { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
                if m.phoneName.isEmpty { m.showWindow() } // first run: show the pairing code
            }
    }
}

struct MenuItems: View {
    @EnvironmentObject var m: Model
    @Local private var atLogin = SMAppService.mainApp.status == .enabled
    var body: some View {
        Text(m.connected ? "\(m.phoneName)\(m.battery.map { " · \($0)%" } ?? "")" : "Phone not connected")
        if m.connected { Text("Connected over \(m.links)") }
        Divider()
        if m.call != nil { Button("Show call") { CallPanel.shared.show(true) } } // after Hide
        // Voice Isolation takes most of the energy of a call. Only the user can change it, and only while the mic is on.
        if m.call?.audioHere == true, AVCaptureDevice.preferredMicrophoneMode == .voiceIsolation {
            Button("Use less energy: set mic to Standard…") { AVCaptureDevice.showSystemUserInterface(.microphoneModes) }
        }
        Button("Open Tandem") { m.showWindow() }
        Button("Mirror phone") { m.mirror.open() }.disabled(!m.connected)
        Button("Send files…") { m.chooseFiles() }.disabled(!m.connected)
        Button("Send clipboard") { m.sendClipboard() }.disabled(!m.connected)
        Divider()
        Toggle("Show phone notifications", isOn: $m.notesOn)
        Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { m.banner("Couldn't change Open at login", error.localizedDescription) }
            atLogin = SMAppService.mainApp.status == .enabled
            if on, SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }))
        Divider()
        Button("Quit Tandem") { NSApp.terminate(nil) }
    }
}
