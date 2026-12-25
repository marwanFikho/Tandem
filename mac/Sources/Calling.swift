import AppIntents
import AppKit
import CoreSpotlight

// Calling from Spotlight, Siri and Shortcuts. The build tool that describes actions to macOS comes only with Xcode, so
// mac/Metadata.appintents is written by hand: change it together with the names, parameters and phrases below.

/// Someone in the phone's contacts, or any number the user typed.
struct PhoneContact: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Contact"
    static let defaultQuery = PhoneContactQuery()
    let id: String // the number to dial
    let name: String
    var displayRepresentation: DisplayRepresentation { name.isEmpty ? .init(title: "\(id)") : .init(title: "\(name)", subtitle: "\(id)") }
    init(_ c: Contact) { id = c.number; name = c.name }
    init(number: String) { id = number; name = "" }
}

struct PhoneContactQuery: EntityStringQuery {
    @MainActor func entities(for ids: [String]) async throws -> [PhoneContact] {
        ids.map { id in Model.shared.contacts.first { $0.number == id }.map(PhoneContact.init) ?? PhoneContact(number: id) }
    }
    @MainActor func entities(matching s: String) async throws -> [PhoneContact] {
        if s.count > 1 { Model.shared.getReady() } // someone is choosing whom to call
        let found = Contacts.search(s, in: Model.shared.contacts).prefix(30).map(PhoneContact.init)
        if found.isEmpty, let n = PhoneNumber.find(in: s) { return [PhoneContact(number: n)] }
        return Array(found)
    }
    @MainActor func suggestedEntities() async throws -> [PhoneContact] { Model.shared.contacts.prefix(500).map(PhoneContact.init) }
}

struct CallIntent: AppIntent {
    static let title: LocalizedStringResource = "Call with Tandem"
    static let description = IntentDescription("Calls a contact or a phone number from your Android phone.")
    @Parameter(title: "Name or number") var contact: PhoneContact
    static var parameterSummary: some ParameterSummary { Summary("Call \(\.$contact)") }
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let n = PhoneNumber.find(in: contact.id) else { return .result(dialog: "That isn't a phone number.") }
        log("call asked for by Spotlight, Siri or Shortcuts")
        Model.shared.dialSoon(n)
        return .result(dialog: "Calling \(contact.name.isEmpty ? n : contact.name) with Tandem.")
    }
}

struct TandemShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CallIntent(), phrases: [
            "Call \(\.$contact) with \(.applicationName)", "Call \(\.$contact) using \(.applicationName)", "Call \(\.$contact) on \(.applicationName)",
            "\(.applicationName) call \(\.$contact)", "Call with \(.applicationName)", "Call someone with \(.applicationName)",
        ], shortTitle: "Call", systemImageName: "phone.fill")
    }
}

/// The phone's contacts, kept on this Mac so they can be found before the phone has connected, and listed in Spotlight.
enum Contacts {
    private static let domain = "contacts"
    private static var testing: Bool { ProcessInfo.processInfo.environment["TANDEM_HOME"] != nil }

    static func search(_ text: String, in all: [Contact]) -> [Contact] {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let digits = text.filter(\.isNumber)
        let hits = all.filter { c in
            words.allSatisfy { c.name.localizedStandardContains($0) } || digits.count >= 3 && c.number.filter(\.isNumber).contains(digits)
        }
        // "Ali" means Ali before Alice.
        return hits.filter { $0.name.localizedCaseInsensitiveCompare(text) == .orderedSame } + hits.filter { $0.name.localizedCaseInsensitiveCompare(text) != .orderedSame }
    }

    static func load(_ f: URL) -> [Contact] { (try? JSONDecoder().decode([Contact].self, from: Data(contentsOf: f))) ?? [] }
    static func save(_ all: [Contact], _ f: URL) {
        guard let d = try? JSONEncoder().encode(all) else { return }
        FileManager.default.createFile(atPath: f.path, contents: d, attributes: [.posixPermissions: 0o600])
    }

    static func index(_ all: [Contact]) {
        guard !testing else { return }
        let items = all.compactMap { c -> CSSearchableItem? in
            guard let n = PhoneNumber.find(in: c.number) else { return nil }
            let a = CSSearchableItemAttributeSet(contentType: .contact)
            a.title = "Call \(c.name)"
            a.displayName = a.title
            a.contentDescription = "\(c.number) · with Tandem"
            a.phoneNumbers = [n]
            a.keywords = ["call", "phone", n, String(n.filter(\.isNumber).suffix(10))] + c.name.split(separator: " ").map(String.init)
            let i = CSSearchableItem(uniqueIdentifier: n + "|" + c.name, domainIdentifier: domain, attributeSet: a)
            i.expirationDate = .distantFuture
            return i
        }
        let x = CSSearchableIndex.default()
        x.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            x.indexSearchableItems(items) { e in log("Spotlight: \(items.count) contacts \(e.map { "failed: \($0.localizedDescription)" } ?? "listed")") }
        }
        TandemShortcuts.updateAppShortcutParameters()
    }
    /// The contact chosen in Spotlight.
    static func number(from a: NSUserActivity) -> String? {
        guard a.activityType == CSSearchableItemActionType, let id = a.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return nil }
        return id.split(separator: "|").first.map(String.init)
    }
}
