import AppKit
import CoreBluetooth
import SwiftUI
import UserNotifications

/// Settings. Test runs keep their own so they never touch the real ones.
let settings = ProcessInfo.processInfo.environment["TANDEM_HOME"] == nil ? UserDefaults.standard : UserDefaults(suiteName: "dev.tandem.test")!

struct PhoneNote: Identifiable, Equatable {
    struct Action: Equatable { let index: Int; let title: String; let reply: Bool }
    let id: String
    let pkg, app, title, text: String
    let time: Date
    let actions: [Action]
}
struct Contact: Identifiable, Hashable, Codable {
    let name, number: String
    var id: String { name + number }
}
struct Call: Equatable {
    enum Phase { case ringing, dialing, active }
    var phase: Phase
    var number = "", name = ""
    var since: Date?
    var handledHere = false   // answered or dialled from the Mac
    var audioHere = false     // talking on this Mac
    var muted = false
    var toMac = false         // on this Mac or moving to it: the phone's mic is off and Mute means this Mac's mic
    var note: String?
    var canControl: Bool { audioHere || control }
    var control = false       // the phone app can mute, switch speaker and send tones
    var speaker = false       // phone's loudspeaker
    var title: String { !name.isEmpty ? name : !number.isEmpty ? number : "Unknown number" }
}

final class Model: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Model()

    @Published var connected = false
    @Published var asking: Contact? // a number from a link, waiting for a yes
    @Published var via = ""
    @Published var phoneName = settings.string(forKey: "phoneName") ?? "" {
        didSet { settings.set(phoneName, forKey: "phoneName") }
    }
    @Published var battery: Int?
    @Published var charging = false
    @Published var phoneVersion = ""
    @Published var notes: [PhoneNote] = []
    /// Master switch and per-app switches. Calls don't pass through here, so they are never affected.
    @Published var notesOn = !settings.bool(forKey: "notesOff") {
        didSet { settings.set(!notesOn, forKey: "notesOff"); clearHiddenBanners() }
    }
    @Published var mutedApps = Set(settings.stringArray(forKey: "mutedApps") ?? []) {
        didSet { settings.set(Array(mutedApps), forKey: "mutedApps"); clearHiddenBanners() }
    }
    /// Every app that has sent something, package to name.
    @Published var knownApps = settings.dictionary(forKey: "knownApps") as? [String: String] ?? [:] {
        didSet { settings.set(knownApps, forKey: "knownApps") }
    }
    var shownNotes: [PhoneNote] { notes.filter(isShown) }
    @Published var icons: [String: NSImage] = [:]
    @Published var contacts: [Contact] = []
    @Published var transfers: [Transfer] = []
    @Published var call: Call? { didSet { callChanged(oldValue) } }
    @Published var problem: String?
    @Published var code: String
    /// The Bluetooth address of the phone, once chosen.
    @Published var btAddress = settings.string(forKey: "btAddress") { didSet { settings.set(btAddress, forKey: "btAddress") } }
    /// The direct Bluetooth link is up, in use or in reserve.
    @Published var bluetoothUp = false
    @Published var bluetoothState = CBManagerState.unknown

    /// Opens the main window. Set by the menu bar item, which exists for as long as the app runs.
    var showWindow: () -> Void = {}

    let server: Server
    let files: FileMover
    let radio = BluetoothDialer()
    let audio = CallAudio()
    private let phoneClip = PhoneClipboard()
    /// Things copied on the phone or here reach the other by themselves.
    @Published var clipOn = !settings.bool(forKey: "clipOff") { didSet { settings.set(!clipOn, forKey: "clipOff") } }
    /// The phone lets Tandem read what was copied; nil if its Tandem is too old to say.
    @Published var phoneClipAllowed: Bool?
    private var clipProblem = ""
    /// The phone's call audio helper is running, so calls can use this Mac's mic and speakers.
    @Published var macAudio = false
    @Published var starting = false
    @Published var callsOnMac = !settings.bool(forKey: "callsOnPhone") { didSet { settings.set(!callsOnMac, forKey: "callsOnPhone") } }
    /// Over Bluetooth this Mac only controls calls: the call sound helper can't be started without Wi-Fi.
    var overBluetooth: Bool { via == "Bluetooth" }
    var links: String { via.prefix(1).uppercased() + via.dropFirst() + (bluetoothUp && !overBluetooth ? " + Bluetooth" : "") }
    private var canTalkHere: Bool { !overBluetooth && (macAudio || wireless) }
    private var wantMac = false
    private var touchAccess: Bool?
    private var wireless = false // the phone can turn wireless debugging on by itself for a call
    private var waiting: [(Bool) -> Void] = [], startCount = 0
    private(set) lazy var mirror = Mirror(self)
    private var categories: [String: UNNotificationCategory] = [:]
    private var ringer: Timer?
    private var offhook = false
    private var started: [String: Date] = [:] // when each call of this conversation was picked up, by number
    private var askedAt = Date() // when the current call was dialled or answered here, for the log
    private var startedAt = Date.distantPast // when the helper was last asked for
    private var readied = Date.distantPast
    private var offs = 0 // times this Mac gave the call to the phone and the phone hasn't confirmed yet
    private var dials = 0
    private var before: [PhoneNote] = [], lostAt = Date.distantPast // what was shown when the link last dropped
    private var gotContacts = false // since Tandem was opened; a quick switch of links can lose them
    private var held: [URL] = [], holds = 0
    private var forgotten = false // the phone was reached but didn't accept this Mac
    private var micWatch: Timer?
    private static let home = ProcessInfo.processInfo.environment["TANDEM_HOME"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Tandem")
    private static var contactsFile: URL { home.appendingPathComponent("contacts.json") }
    private static var codeFile: URL { home.appendingPathComponent("pairing-code") }
    private static var iconDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("tandem-icons") }

    override init() {
        let saved = (try? String(contentsOf: Self.codeFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = saved?.count == 20 ? saved! : Pairing.newCode()
        code = c
        server = Server(code: c)
        files = FileMover(server: server)
        super.init()
        if saved != c { Self.store(c) }
        contacts = Contacts.load(Self.contactsFile)
    }

    private static func store(_ code: String) {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: codeFile.path, contents: Data(code.utf8), attributes: [.posixPermissions: 0o600])
    }

    func start() {
        _ = mirror // created here so other threads never race to do it
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        // Test runs must not ask: macOS remembers a refusal for the app's ID.
        if CallAudio.probing {
            let how = ProcessInfo.processInfo.environment["TANDEM_PROBE_MIC"]
            if how == "early" || how == "unused" || how == "paused" { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log("probe: getting ready"); self.audio.prepare() } }
            if how != "unused" { DispatchQueue.main.asyncAfter(deadline: .now() + (how == "early" || how == "paused" ? 3.5 : 1)) { log("probe: starting"); if how == "paused" { self.audio.pause() }; self.audio.start { log("probe: mic \($0 ?? "open")") } } }
            if how != "unused" { DispatchQueue.main.asyncAfter(deadline: .now() + 11) { self.audio.stop() } }
            if how == "upset" { for t in [4.0, 6, 8] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.audio.upset() } } }
        }
        if ProcessInfo.processInfo.environment["TANDEM_HOME"] == nil { c.requestAuthorization(options: [.alert, .sound]) { ok, e in if !ok { log("notifications not allowed: \(String(describing: e))") } } }

        if ProcessInfo.processInfo.environment["TANDEM_HOME"] == nil { runBridge("fresh") { } }
        if ProcessInfo.processInfo.environment["TANDEM_TEST_CALL"] == "dial" { DispatchQueue.main.asyncAfter(deadline: .now() + 7) { self.dial("+1 555 010 0188") } }
        server.standbyOK = settings.bool(forKey: "phoneStandby")
        server.onConnect = { [weak self] kind, switched in
            log("linked over \(kind)\(switched ? " (switched)" : "")")
            self?.server.now(["t": "hello", "name": Host.current().localizedName ?? "Mac", "resume": switched && (self?.gotContacts ?? false)])
            if switched { self?.files.linkChanged() } // after the greeting: the phone ignores anything that comes before it
            DispatchQueue.main.async {
                guard let self else { return }
                self.connected = true; self.via = ProcessInfo.processInfo.environment["TANDEM_TEST_VIA"] ?? kind; self.before = self.notes; self.notes = []
                self.mirror.linked(kind)
                self.phoneClip.linked()
                let files = self.held
                self.held = []
                if !files.isEmpty { self.send(files) }
                if !self.bluetoothUp { self.radio.kick(after: 3) }
            }
        }
        server.onDisconnect = { [weak self] in
            log("no link")
            self?.files.linkChanged()
            DispatchQueue.main.async {
                guard let self else { return }
                self.connected = false; self.lostAt = Date(); self.battery = nil; self.offhook = false; self.call = nil
                self.radio.kick(after: 0.1)
                self.mirror.unlinked()
            }
        }
        server.onError = { [weak self] m in DispatchQueue.main.async { self?.problem = m } }
        server.onFrame = { [weak self] type, d in
            guard let self else { return }
            if type == 1 { return self.files.chunk(d) }
            if type == 2 { return self.mirror.video(d) }
            if type == 3 { return self.audio.receive(d) }
            guard type == 0, let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let t = o["t"] as? String else { return }
            let id = o["id"] as? Int ?? 0
            switch t { // file messages stay on this queue so they remain ordered with their chunks
            case "fileStart": self.files.start(id: id, name: o["name"] as? String ?? "file", size: (o["size"] as? NSNumber)?.int64Value ?? 0,
                                                clipAge: (o["clipAge"] as? NSNumber).flatMap { $0.doubleValue < 0 ? nil : $0.doubleValue / 1000 })
            case "fileEnd": self.files.end(id: id, sha: o["sha"] as? String ?? "")
            case "fileCancel": self.files.drop(id)
            case "fileSaved": self.files.answer(id: id, ok: o["ok"] as? Bool ?? false)
            default: DispatchQueue.main.async { self.handle(t, o) }
            }
        }
        files.report = { [weak self] t in DispatchQueue.main.async { self?.show(t) } }
        files.copied = { [weak self] u, age in if let self, self.clipOn { self.phoneClip.put(image: u, age: age) } }
        phoneClip.ask = { [weak self] in
            guard let self, self.connected, self.clipOn, self.phoneClipAllowed == true else { return }
            self.server.json(["t": "clipAsk"])
        }
        phoneClip.send = { [weak self] s in
            guard let self, self.clipOn else { return true }
            guard self.connected else { return false }
            self.server.json(["t": "clip", "text": s, "auto": true])
            return true
        }
        phoneClip.sendImage = { [weak self] png in
            guard let self, self.clipOn else { return true }
            guard self.connected else { return false }
            guard png.count < (self.overBluetooth ? 1 << 20 : 20 << 20) else { log("clipboard to phone: picture too big"); return true }
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-clip-\(UUID().uuidString).png")
            if (try? png.write(to: u)) != nil { self.files.send(u, clip: true) }
            return true
        }
        phoneClip.start()
        audio.lost = { [weak self] in
            guard let self, self.call?.toMac == true else { return }
            self.moveAudio(toMac: false)
            self.fellBack("This Mac's mic or speakers stopped working.", during: true)
        }
        audio.send = { [weak self] d in guard let s = self?.server else { return }; s.queue.async { s.active?.send(3, d) } }
        server.onBluetooth = { [weak self] up in
            DispatchQueue.main.async {
                guard let self, self.bluetoothUp != up else { return }
                log("bluetooth link \(up ? "up" : "down")")
                self.bluetoothUp = up
                if up { self.radio.met() } else { self.radio.kick(after: 0.5) }
            }
        }
        server.onStranger = { [weak self] in DispatchQueue.main.async { self?.radio.stranger() } }
        server.start()

        radio.wanted = { [weak self] in self.map { !$0.bluetoothUp && (!$0.connected || settings.bool(forKey: "phoneStandby")) } ?? false }
        radio.urgent = { [weak self] in self?.connected != true }
        radio.address = { [weak self] in self?.btAddress }
        radio.opened = { [weak self] pipe in
            guard let s = self?.server else { return }
            s.queue.async { s.adopt(pipe) }
        }
        radio.onState = { [weak self] in self?.bluetoothState = $0 }
        radio.kick(after: 1)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.radio.kick(after: 1)
        }
    }

    func usePhone(_ address: String) {
        btAddress = address
        radio.kick()
    }

    func resetPairing() {
        code = Pairing.newCode()
        Self.store(code)
        server.rotate(code: code)
        phoneName = ""; notes = []; contacts = []
        try? FileManager.default.removeItem(at: Self.contactsFile); Contacts.index([])
    }

    // MARK: messages from the phone

    private func handle(_ t: String, _ o: [String: Any]) {
        func s(_ k: String) -> String { o[k] as? String ?? "" }
        switch t {
        case "info", "pong":
            let version = o["app"] as? String ?? (o["btChannel"] != nil ? "0.8" : "0.7 or older")
            if phoneVersion != version { phoneVersion = version; log("phone app \(version)") }
            if !s("name").isEmpty { phoneName = s("name") }
            battery = o["battery"] as? Int
            charging = o["charging"] as? Bool ?? false
            if let n = o["btChannel"] as? Int, n > 0, n != settings.integer(forKey: "btChannel") {
                settings.set(n, forKey: "btChannel")
                if !bluetoothUp { radio.kick(after: 0.5) }
            }
            wireless = o["wireless"] as? Bool ?? false
            if let on = o["touch"] as? Bool, on != touchAccess { touchAccess = on; log("phone's control access \(on ? "on" : "off")") }
            let clip = o["clip"] as? Bool
            if clip != phoneClipAllowed { phoneClipAllowed = clip; log("phone clipboard \(clip == nil ? "not supported" : clip! ? "allowed" : "not allowed")") }
            if let up = o["bridge"] as? Bool { bridge(up, first: t == "info") }
            if t == "info", wireless, !macAudio, ProcessInfo.processInfo.environment["TANDEM_PROBE_HELPER"] != nil {
                let t0 = Date() // test runs only: start the helper with no call
                startHelper { log("probe: helper \($0 ? "up" : "not up") after \(String(format: "%.1f", Date().timeIntervalSince(t0))) s") }
            }
            if t == "info" {
                let confirms = o["v"] as? Int ?? 0 >= 7
                settings.set(confirms, forKey: "phoneConfirms")
                server.queue.async { self.files.confirms = confirms }
            }
            let standby = o["v"] as? Int ?? 0 >= 6
            if t == "info", settings.bool(forKey: "phoneStandby") != standby {
                settings.set(standby, forKey: "phoneStandby")
                server.queue.async { self.server.standbyOK = standby }
                if standby { radio.kick(after: 1) }
            }
        case "icon":
            guard let d = Data(base64Encoded: s("png")), let img = NSImage(data: d) else { return }
            icons[s("pkg")] = img
            try? FileManager.default.createDirectory(at: Self.iconDir, withIntermediateDirectories: true)
            try? d.write(to: iconFile(s("pkg")))
        case "notif":
            let acts = (o["actions"] as? [[String: Any]] ?? []).map {
                PhoneNote.Action(index: $0["i"] as? Int ?? 0, title: $0["title"] as? String ?? "", reply: $0["reply"] as? Bool ?? false)
            }
            let n = PhoneNote(id: s("key"), pkg: s("pkg"), app: s("app"), title: s("title"), text: s("text"),
                              time: Date(timeIntervalSince1970: (o["time"] as? Double ?? 0) / 1000), actions: acts)
            notes.removeAll { $0.id == n.id }
            notes.insert(n, at: notes.firstIndex { $0.time <= n.time } ?? notes.endIndex)
            if notes.count > 200 { notes.removeLast() }
            if knownApps[n.pkg] != n.app { knownApps[n.pkg] = n.app }
            // Everything is sent again on each new link. Announce only what came in while the two were apart for a moment.
            let known = o["sync"] as? Bool ?? false
                && (n.time < lostAt || Date().timeIntervalSince(lostAt) > 300 || before.contains { $0.id == n.id && $0.title == n.title && $0.text == n.text })
            if isShown(n), !known { post(n, silent: o["silent"] as? Bool ?? false) }
        case "synced": // what was dismissed on the phone while it was away must not stay in this Mac's Notification Center
            UNUserNotificationCenter.current().getDeliveredNotifications { all in
                DispatchQueue.main.async {
                    let here = Set(self.notes.map(\.id))
                    let old = all.map(\.request.identifier).filter { UUID(uuidString: $0) == nil && !here.contains($0) } // Tandem's own have UUIDs
                    guard !old.isEmpty else { return }
                    log("\(old.count) outdated notifications removed")
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: old)
                }
            }
        case "notifRemoved":
            notes.removeAll { $0.id == s("key") }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [s("key")])
        case "contacts":
            let fresh: [Contact] = (o["list"] as? [[String: Any]] ?? []).compactMap {
                guard let n = $0["n"] as? String, let p = $0["p"] as? String else { return nil }
                return Contact(name: n, number: p)
            }
            gotContacts = true
            if fresh != contacts || !settings.bool(forKey: "inSpotlight") {
                contacts = fresh
                Contacts.save(fresh, Self.contactsFile)
                Contacts.index(fresh)
                settings.set(true, forKey: "inSpotlight")
            }
        case "clipProblem":
            if s("why") != clipProblem { clipProblem = s("why"); log("phone clipboard: \(clipProblem)") }
        case "clip" where o["auto"] as? Bool == true:
            if clipOn { phoneClip.put(text: s("text"), secret: o["secret"] as? Bool ?? false, age: (o["age"] as? Double ?? 0) / 1000) }
        case "clip":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s("text"), forType: .string)
            banner("Copied from your phone", String(s("text").prefix(120)))
        case "call": phoneCall(s("state"), o)
        case "crash": log("phone app crashed earlier: \(s("text").prefix(3000))")
        case "bridge": bridge(o["up"] as? Bool ?? false, first: false)
        case "adb": debugReady(s("host"), o["port"] as? Int ?? 0)
        case "callTaken":
            guard call?.toMac == true else { return }
            log("call taken on the phone")
            onPhone()
            call?.note = "Continued on your phone."
        case "callAudio": audioAnswer(o["on"] as? Bool ?? false, s("why"))
        case "mirrorInfo": mirror.info(w: o["w"] as? Int ?? 0, h: o["h"] as? Int ?? 0, control: o["control"] as? Bool ?? false, canSwitch: o["canSwitch"] as? Bool ?? false)
        case "mirrorEnd": mirror.ended(s("why"))
        case "hotspot": mirror.hotspot(ssid: s("ssid"), pass: s("pass"), error: s("error"))
        case "error": banner("Phone", s("text"))
        default: break
        }
    }

    // MARK: notifications

    private func isShown(_ n: PhoneNote) -> Bool { notesOn && !mutedApps.contains(n.pkg) }

    func setApp(_ pkg: String, on: Bool) {
        if on { mutedApps.remove(pkg) } else { mutedApps.insert(pkg) }
    }
    private func clearHiddenBanners() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: notes.filter { !isShown($0) }.map(\.id))
    }
    func icon(_ pkg: String) -> NSImage? { icons[pkg] ?? NSImage(contentsOf: iconFile(pkg)) }

    private func iconFile(_ pkg: String) -> URL {
        Self.iconDir.appendingPathComponent(FileMover.safeName(pkg) + ".png")
    }

    private func attachment(copyOf u: URL) -> UNNotificationAttachment? {
        // The system moves attachment files, so hand it a throwaway copy.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + u.pathExtension)
        guard (try? FileManager.default.copyItem(at: u, to: tmp)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "", url: tmp)
    }

    private func post(_ n: PhoneNote, silent: Bool) {
        let c = UNMutableNotificationContent()
        c.title = n.title.isEmpty ? n.app : n.title
        if !n.title.isEmpty { c.subtitle = n.app }
        c.body = n.text
        c.threadIdentifier = n.pkg
        if !silent { c.sound = .default }
        if let a = attachment(copyOf: iconFile(n.pkg)) { c.attachments = [a] }
        let catId = "n:" + n.actions.map { "\($0.index)\($0.reply ? "r" : "a")\($0.title)" }.joined(separator: "|")
        c.categoryIdentifier = catId
        let fresh = categories[catId] == nil
        if fresh {
            categories[catId] = UNNotificationCategory(identifier: catId, actions: n.actions.map { a in
                a.reply ? UNTextInputNotificationAction(identifier: "act\(a.index)", title: a.title)
                        : UNNotificationAction(identifier: "act\(a.index)", title: a.title)
            }, intentIdentifiers: [], options: .customDismissAction)
            UNUserNotificationCenter.current().setNotificationCategories(Set(categories.values))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (fresh ? 0.15 : 0)) {
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: n.id, content: c, trigger: nil))
        }
    }

    func banner(_ title: String, _ text: String, file: URL? = nil) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = text
        if let file {
            c.userInfo = ["file": file.path]
            if ["png", "jpg", "jpeg", "gif", "heic"].contains(file.pathExtension.lowercased()) {
                c.attachments = attachment(copyOf: file).map { [$0] } ?? []
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let key = r.notification.request.identifier, path = r.notification.request.content.userInfo["file"] as? String
        let id = r.actionIdentifier, text = (r as? UNTextInputNotificationResponse)?.userText
        DispatchQueue.main.async {
            if id == UNNotificationDismissActionIdentifier { self.dismiss(key) }
            else if id.hasPrefix("act"), let i = Int(id.dropFirst(3)) { self.act(key, i, text: text) }
            else if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            else { self.showWindow() }
            done()
        }
    }

    func dismiss(_ key: String) {
        notes.removeAll { $0.id == key }
        server.json(["t": "notifDismiss", "key": key])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
    }
    func dismissAll() { shownNotes.map(\.id).forEach(dismiss) }
    func act(_ key: String, _ index: Int, text: String?) {
        var m: [String: Any] = ["t": "notifAction", "key": key, "i": index]
        if let text { m["text"] = text }
        server.json(m)
    }

    // MARK: sharing

    private func show(_ t: Transfer) {
        if let i = transfers.firstIndex(where: { $0.id == t.id }) { transfers[i] = t } else { transfers.insert(t, at: 0) }
        if transfers.count > 30 { transfers.removeLast() }
        if t.incoming, t.state == .done, let u = t.url { banner("Received from your phone", t.name, file: u) }
        if !t.incoming, t.state == .failed, !t.told { banner("Not sent", "\(t.name) did not reach your phone.") }
    }

    func send(_ urls: [URL]) {
        guard connected else {
            // Often a file opened with Tandem while the app is still starting: wait for the phone a little.
            held += urls; holds += 1
            let mine = holds // files added later get their own 30 s
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                guard self.holds == mine, !self.connected, !self.held.isEmpty else { return }
                self.held = []
                self.banner("Phone not connected", "Files were not sent.")
            }
            return
        }
        for u in urls {
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                banner("Folders can't be sent", "Compress \(u.lastPathComponent) first, then send the zip.")
            } else { files.send(u) }
        }
    }

    func sendClipboard() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            send(urls)
        } else if let s = pb.string(forType: .string), !s.isEmpty {
            server.json(["t": "clip", "text": s])
        } else if let img = NSImage(pasteboard: pb), let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("Mac clipboard \(Int(Date().timeIntervalSince1970)).png")
            if (try? png.write(to: u)) != nil { files.send(u, temporary: true) }
        }
    }

    func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.prompt = "Send to phone"
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK { send(p.urls) }
    }

    // MARK: calls

    /// Call state as the phone reports it.
    private func phoneCall(_ state: String, _ o: [String: Any]) {
        let number = o["number"] as? String ?? "", name = o["name"] as? String ?? "", control = o["control"] as? Bool ?? false
        guard ["ringing", "dialing", "offhook"].contains(state) else {
            offhook = false; started = [:]
            call = nil
            return
        }
        let first = call == nil, ringing = state == "ringing"
        var c = call ?? Call(phase: ringing ? .ringing : state == "dialing" ? .dialing : .active)
        // A second call: don't leave the first one's name, time or used-up Answer button on it.
        if control, !first, (ringing && c.phase != .ringing) || (!number.isEmpty && !c.number.isEmpty && !Self.sameNumber(number, c.number)) {
            c.number = ""; c.name = ""; c.since = nil
            if ringing { c.handledHere = false }
        }
        if !number.isEmpty { c.number = number }
        if !name.isEmpty { c.name = name }
        if first, ringing, callsOnMac, canTalkHere, Machine.deaf { c.note = Self.lidShut } // in time to open it
        if !ringing, c.note == Self.lidShut { c.note = nil }
        switch state {
        case "ringing": if control { c.phase = .ringing }
        case "dialing": offhook = true
        default:
            offhook = true
            // After a short dropout the phone may still think this Mac has the call, which would leave both mics off.
            if first, !wantMac { server.json(["t": "callAudio", "on": false]) }
            c.phase = .active
            if c.since == nil { c.since = started[c.number] ?? Date(); started[c.number] = c.since }
        }
        c.control = control
        c.speaker = o["speaker"] as? Bool ?? false
        if !c.toMac { c.muted = o["muted"] as? Bool ?? false } // while the Mac has the call the phone's own mic is always off
        call = c
        if wantMac, offhook, !ringing { wantMac = false; moveAudio(toMac: true, auto: true) }
    }

    // MARK: call audio on this Mac

    private func bridge(_ up: Bool, first: Bool) {
        // Test runs only: ask for call sound with no call, to check that both ends fail politely.
        if up, !macAudio, ProcessInfo.processInfo.environment["TANDEM_PROBE_AUDIO"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { log("probe: asking for call sound"); self.server.json(["t": "callAudio", "on": true]) }
        }
        if up { settings.set(true, forKey: "helperUsed") }
        if macAudio != up { macAudio = up; log("call audio helper \(up ? "up" : "down")") }
        if up, starting { helperDone(true) }
        if !up { offs = 0 }
        if !up, call?.toMac == true {
            onPhone()
            fellBack("The link to the call was lost.", during: true)
        }
        // The helper stops when the phone restarts. If the phone happens to be plugged in, bring it back quietly.
        if first, !up, !starting, settings.bool(forKey: "helperUsed") { runBridge(nil) { } }
    }
    private let adb = DispatchQueue(label: "tandem.adb", qos: .userInitiated)
    /// Runs bridge.sh: through wireless debugging if given an address, else through the cable. "ready" only gets adb going, "fresh" restarts it.
    private func runBridge(_ at: String?, _ done: @escaping () -> Void) {
        guard let script = Bundle.main.url(forResource: "bridge", withExtension: "sh") else { return done() }
        adb.async { // one at a time, so adb is running before it is needed
            let p = Process()
            p.executableURL = script
            if let at { p.arguments = [at] }
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            let ok = (try? p.run()) != nil
            if ok { DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if p.isRunning { p.terminate() } }; p.waitUntilExit() }
            let why = !ok ? "failed, couldn't run" : [0: "ok", 2: "failed, no connection", 3: "failed, macOS keeps adb off the local network", 4: "failed, the phone no longer accepts this Mac"][p.terminationStatus] ?? "failed"
            if at != "ready", at != "fresh" { log("call audio helper start by \(at == nil ? "cable" : "Wi-Fi"): \(why)") }
            DispatchQueue.main.async { if at?.contains(":") == true { self.forgotten = ok && p.terminationStatus == 4 }; done() }
        }
    }
    /// Starts the helper. If the phone can, it turns wireless debugging on for the length of the call and says where
    /// (see debugReady); otherwise this needs the cable. Everyone waiting is told as soon as the helper is up.
    func startHelper(_ done: @escaping (Bool) -> Void) {
        if macAudio { return done(true) }
        waiting.append(done)
        // Asked for a while ago with no result: ask again rather than make this call wait for the first request to run out.
        guard !starting || wireless && Date().timeIntervalSince(startedAt) > 5 else { return }
        starting = true
        startedAt = Date()
        startCount += 1
        let mine = startCount
        if wireless { server.json(["t": "helper", "on": true]); runBridge("ready") { } } else { runBridge(nil) { self.giveUp(mine, after: 3) } }
        giveUp(mine, after: wireless ? 14 : 20)
    }
    /// A call looks likely: someone is typing a number or being asked whether to call. Starting the phone's helper now means
    /// sound is there as soon as the call is. The phone turns it all off again after 30 s if there is no call.
    func getReady() {
        guard call == nil, callsOnMac, canTalkHere, !Machine.deaf, wireless, !starting, Date().timeIntervalSince(readied) > 15 else { return }
        if macAudio, Date().timeIntervalSince(readied) > 40 { return } // running anyway, by cable
        readied = Date()
        log("getting ready for a call")
        if macAudio { server.json(["t": "helper", "on": true]) } else { startHelper { _ in } } // the first starts the 30 s again
    }
    private func giveUp(_ mine: Int, after s: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { if self.starting, self.startCount == mine { self.helperDone(false) } }
    }
    private func helperDone(_ ok: Bool) {
        starting = false
        let w = waiting
        waiting = []
        w.forEach { $0(ok) }
    }
    private func debugReady(_ host: String, _ port: Int) {
        guard starting, !host.isEmpty, port > 0 else { return }
        runBridge("\(host):\(port)") { if self.forgotten, self.starting { self.helperDone(false) } } // no use waiting
    }
    /// `auto` means the call was meant for this Mac from the start (see fellBack).
    func moveAudio(toMac: Bool, auto: Bool = false) {
        guard call != nil else { return }
        guard toMac else {
            if call?.toMac == true { offs += 1 }
            onPhone()
            return server.json(["t": "callAudio", "on": false])
        }
        if let why = overBluetooth ? "Talking on this Mac needs Wi-Fi." : Machine.deaf ? Self.lidShut : nil {
            log("call kept on the phone: \(overBluetooth ? "no Wi-Fi" : "the lid is closed, so this Mac's mic is off")")
            audio.stop()
            if auto { return fellBack(why) }
            call?.note = why + " The call is on your phone."
            return
        }
        audio.prepare()
        guard macAudio else {
            call?.note = "Starting call audio…"
            return startHelper { ok in
                guard self.call != nil else { return }
                if ok { return self.moveAudio(toMac: true) }
                self.audio.stop() // it was only being got ready
                if auto, self.overBluetooth { return self.fellBack("Talking on this Mac needs Wi-Fi.") }
                self.call?.note = self.forgotten ? "Your phone no longer accepts this Mac for calls (it forgets after 7 days without one). Plug it in by USB with USB debugging on, tap Allow, then try again."
                    : self.wireless ? "Couldn't start call audio, so the call is on your phone. Are both on the same Wi-Fi?"
                    : "To talk on this Mac, put the phone on the same Wi-Fi, or plug it in by USB once, then try again."
            }
        }
        call?.toMac = true; call?.muted = false; audio.muted = false
        call?.note = "Moving the call to this Mac…"
        server.json(["t": "callAudio", "on": true])
    }
    /// Whether a call started here should be on the phone's speaker: over Bluetooth, or with the lid closed and no headset,
    /// talking on this Mac isn't possible, and nobody is holding the phone to their ear.
    private var outLoud: Bool { overBluetooth || Machine.deaf }
    /// The call was meant for this Mac but is on the phone. Where talking on this Mac could have worked, the phone's speaker
    /// would be a surprise, so that is left to the user; so is a private talk on a headset that broke off (`during` the call).
    private func fellBack(_ why: String, during: Bool = false) {
        let loud = during ? overBluetooth : outLoud
        if loud { server.json(["t": "speaker", "on": true]) }
        call?.note = why + (loud ? " The call is on your phone's speaker." : " The call is on your phone; press Speaker to hear it out loud.")
    }
    /// Closes this Mac's mic: the call is using the phone's.
    private func onPhone() {
        audio.stop()
        call?.toMac = false; call?.audioHere = false; call?.muted = false; call?.note = nil
    }
    /// The phone's reply: call sound is flowing, or why it isn't.
    private func audioAnswer(_ on: Bool, _ why: String) {
        guard call != nil else {
            if on { server.json(["t": "callAudio", "on": false]) } // or the phone keeps its mic off for a call that's over
            return log("call sound \(on ? "on" : "off") with no call here \(why)")
        }
        guard on else {
            if why.isEmpty {
                // The answer to "to phone" can arrive after the call was already sent back here.
                if offs > 0 { offs -= 1; return }
                // Our own earlier request being confirmed, unless the call was really here.
                if call?.audioHere == true { onPhone() }
                return
            }
            onPhone()
            log("call audio refused: \(why)")
            return fellBack("Your phone couldn't pass the call over.")
        }
        guard call?.toMac == true else { return log("call stayed on the phone; this Mac's mic not opened") }
        audio.start { why in
            guard self.call?.toMac == true else { return self.audio.stop() } // ended or went to the phone meanwhile
            if let why { self.moveAudio(toMac: false); self.fellBack(why) }
            else {
                self.call?.audioHere = true; self.call?.note = nil
                self.watchMic()
                log("sound on this Mac \(String(format: "%.1f", Date().timeIntervalSince(self.askedAt))) s after dialing or answering")
            }
        }
    }

    private static let lidShut = "This MacBook's lid is closed, which turns its mic off. Open it, or use a headset."
    /// Closing the lid during a call cuts the mic off without a sign, and the other person hears nothing.
    private func watchMic() {
        micWatch?.invalidate()
        micWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self, self.call?.audioHere == true else { return t.invalidate() }
            let why = "They can't hear you. " + Self.lidShut, deaf = Machine.deaf
            if deaf, self.call?.note == nil { log("the lid was closed during the call"); self.call?.note = why }
            if !deaf, self.call?.note == why { self.call?.note = nil }
        }
    }

    /// Decides where a call being dialled or answered here will be.
    private func aim() {
        let here = callsOnMac && canTalkHere
        wantMac = here && !Machine.deaf
        if here, !wantMac { call?.note = "The lid is closed, so this call is on your phone's speaker." }
    }
    func dial(_ raw: String, name: String = "") {
        let number = raw.filter { "0123456789+*#".contains($0) }
        guard !number.isEmpty, call == nil else { return }
        guard connected else { return banner("Can't call", "Your phone isn't connected.") }
        call = Call(phase: .dialing, number: number, name: name, handledHere: true)
        aim()
        log("dialing over \(via), to talk on \(wantMac ? "this Mac" : outLoud ? "the phone's speaker" : "the phone"): default \(callsOnMac ? "Mac" : "phone"), helper \(macAudio ? "up" : "down"), wireless \(wireless), lid closed \(Machine.deaf)")
        if wantMac, macAudio, Date().timeIntervalSince(readied) < 40 { server.json(["t": "helper", "on": true]) } // or it could stop just as the call starts
        server.json(["t": "dial", "number": number, "speaker": outLoud])
        askedAt = Date()
        if wantMac { audio.prepare() }
        // If the phone refuses, nothing ever goes off-hook; don't leave the panel up.
        dials += 1
        let mine = dials
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if self.dials == mine, self.call?.phase == .dialing, !self.offhook { self.call = nil } }
    }

    func answer() {
        call?.handledHere = true
        stopRinging()
        aim()
        server.json(["t": "answer", "speaker": outLoud])
        askedAt = Date()
        if wantMac, call != nil { audio.prepare() }
    }
    func hangUp() {
        server.json(["t": "hangup"])
        if call?.phase == .dialing, !offhook { call = nil }
    }
    // The phone reports back what it did, which is what updates the panel.
    func toggleMute() {
        if call?.toMac == true { audio.muted.toggle(); call?.muted = audio.muted; return }
        if let c = call { server.json(["t": "mute", "on": !c.muted]) }
    }
    func toggleSpeaker() { if let c = call { server.json(["t": "speaker", "on": !c.speaker]) } }
    func tone(_ digit: String) { server.json(["t": "tone", "digit": digit]) }

    /// Dials, first giving the phone a few seconds to connect if Tandem has only just been started.
    func dialSoon(_ number: String, tries: Int = 30) {
        if settings.bool(forKey: "testDial") { return log("test: would dial \(number.count) characters, \(contactName(number).isEmpty ? "no contact" : "a contact")") }
        if call != nil { return banner("Already in a call", "End it before calling \(number).") }
        if connected { return dial(number, name: contactName(number)) }
        guard tries > 0 else { return banner("Can't call", "Your phone isn't connected.") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.dialSoon(number, tries: tries - 1) }
    }
    /// The phone may add or leave out the country code.
    private static func sameNumber(_ a: String, _ b: String) -> Bool {
        let x = a.filter(\.isNumber), y = b.filter(\.isNumber)
        return x == y || min(x.count, y.count) >= 7 && x.suffix(9) == y.suffix(9)
    }
    private func contactName(_ number: String) -> String {
        let d = String(number.filter(\.isNumber).suffix(9))
        guard d.count >= 7 else { return "" }
        return contacts.first { $0.number.filter(\.isNumber).hasSuffix(d) }?.name ?? ""
    }

    /// tel: links can come from any web page, so ask before dialling.
    func confirmDial(_ number: String) {
        guard call == nil else { return dialSoon(number) } // says why it can't
        let a = Contact(name: contactName(number), number: number)
        asking = a
        getReady()
        CallPanel.shared.show(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { if self.asking == a { self.answerAsk(false) } }
    }
    func answerAsk(_ yes: Bool) {
        guard let a = asking else { return }
        asking = nil
        if yes { dialSoon(a.number) }
        if call == nil { CallPanel.shared.show(false) }
    }

    func silence() { stopRinging(); server.json(["t": "silence"]) }

    private func callChanged(_ old: Call?) {
        if call?.phase == .ringing, old?.phase != .ringing { startRinging() }
        if ProcessInfo.processInfo.environment["TANDEM_TEST_CALL"] != nil, old == nil, call != nil { testCall(dialled: call?.phase == .dialing) }
        if call?.phase != .ringing { stopRinging() }
        // Get ready while it rings. With the lid closed there's no use, unless it's opened to answer.
        if old == nil, call != nil, callsOnMac, canTalkHere, !macAudio, call?.phase == .ringing || !Machine.deaf { startHelper { _ in } }
        if call == nil, old != nil { offs = 0; wantMac = false; audio.stop() }
        if call?.phase == .ringing, let old, old.phase != .ringing { CallPanel.shared.show(true) } // a second call, perhaps with the banner hidden
        if call != nil { asking = nil } // a call that comes in replaces the question
        if (call == nil) != (old == nil) { CallPanel.shared.show(call != nil, after: 0.8) }
    }
    /// Test runs only: answer here, hand to the phone, take back, mute, hang up.
    private func testCall(dialled: Bool) {
        func at(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        func say(_ s: String) { log("test \(s): toMac=\(call?.toMac ?? false) audioHere=\(call?.audioHere ?? false) muted=\(call?.muted ?? false) note=\(call?.note ?? "-")") }
        if dialled {
            at(7) { say("dialled, phone speaker \(self.call?.speaker ?? false)"); self.hangUp() }
            return at(9) { log("test ended: call gone=\(self.call == nil)") }
        }
        at(1) { self.answer() }
        at(2) { say("moving"); self.toggleMute(); say("muted early") }
        at(7) { say("arrived"); self.toggleMute() }
        at(9) { say("answered"); self.toggleMute(); say("muted"); self.moveAudio(toMac: false) }
        at(11) { say("on phone"); self.toggleMute() }
        at(12) { say("phone muted"); self.toggleMute(); self.moveAudio(toMac: true) }
        at(12.5) { self.moveAudio(toMac: false) }
        at(15) { say("changed mind"); self.moveAudio(toMac: true) }
        at(15.2) { self.moveAudio(toMac: false); self.moveAudio(toMac: true) }
        at(18.5) { say("back"); self.tone("9") } // the simulated phone takes the call when it hears a 9
        at(19.5) { say("taken by phone"); self.hangUp() }
        at(21) { log("test ended: call gone=\(self.call == nil)") }
    }
    private func startRinging() {
        stopRinging()
        func beep() { NSSound(named: "Glass")?.play() }
        beep()
        ringer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in beep() }
    }
    private func stopRinging() { ringer?.invalidate(); ringer = nil }
}
