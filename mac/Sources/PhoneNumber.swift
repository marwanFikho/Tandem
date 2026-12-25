import AppKit

enum PhoneNumber {
    /// The first phone number in some selected text, ready to dial, or nil.
    static func find(in text: String) -> String? {
        // Arabic-Indic and other digits become 0-9; invisible direction marks are dropped.
        let t = String(String.UnicodeScalarView((text.applyingTransform(.toLatin, reverse: false) ?? text).unicodeScalars.filter {
            $0.properties.generalCategory != .format
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count < 2000 else { return nil }
        let bare = t.filter { !" -.()/\u{a0}\u{2011}\u{2013}".contains($0) }
        if bare.range(of: #"^[+]?[0-9*#]{3,20}$"#, options: .regularExpression) != nil { return bare }
        let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue)
        guard let n = d?.firstMatch(in: t, range: NSRange(t.startIndex..., in: t))?.phoneNumber else { return nil }
        let clean = n.filter { "0123456789+*#".contains($0) }
        return clean.count >= 3 ? clean : nil
    }
}

/// Right-click > Services > Call via Tandem.
final class CallService: NSObject {
    @objc func callNumber(_ pb: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let text = pb.string(forType: .string) ?? ""
        DispatchQueue.main.async {
            if let n = PhoneNumber.find(in: text) { Model.shared.dialSoon(n) }
            else { Model.shared.banner("No phone number found", "Select a phone number, then choose Call via Tandem.") }
        }
    }
}
