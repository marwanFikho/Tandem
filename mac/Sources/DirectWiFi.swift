import CoreWLAN
import Foundation
import Network

/// Joins the phone's private hotspot, giving Wi-Fi speed with no router. The Mac leaves its own Wi-Fi meanwhile.
final class DirectWiFi {
    private let work = DispatchQueue(label: "tandem.direct")
    private var joined: String?
    private var port: String { CWWiFiClient.shared().interface()?.interfaceName ?? "en0" }

    /// Calls `done` on `work` with a connection to the phone, or nil.
    func join(ssid: String, pass: String, done: @escaping (NWConnection?) -> Void) {
        work.async { [self] in
            let p = port
            if CWWiFiClient.shared().interface()?.powerOn() == false { _ = run("networksetup", "-setairportpower", p, "on"); sleep(2) }
            var ok = false
            for _ in 0..<4 where !ok { // the new network takes a moment to show up in scans; failures only show as text
                ok = run("networksetup", "-setairportnetwork", p, ssid, pass).isEmpty
                if !ok { sleep(2) }
            }
            guard ok else { return done(nil) }
            joined = ssid
            for _ in 0..<20 {
                // The phone hands out our address, so the DHCP server is the phone.
                let host = run("ipconfig", "getoption", p, "server_identifier")
                if !host.isEmpty, IPv4Address(host) != nil, sameNet(p, host) {
                    let params = NWParameters.tcp
                    (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
                    return done(NWConnection(host: .init(host), port: 47114, using: params))
                }
                usleep(500_000)
            }
            leaveNow()
            done(nil)
        }
    }
    func leave() { work.async { self.leaveNow() } }

    private func leaveNow() {
        guard let s = joined else { return }
        joined = nil
        _ = run("networksetup", "-removepreferredwirelessnetwork", port, s)
        // Off and on makes macOS go straight back to the usual network.
        _ = run("networksetup", "-setairportpower", port, "off"); sleep(1)
        _ = run("networksetup", "-setairportpower", port, "on")
    }
    private func sameNet(_ p: String, _ host: String) -> Bool {
        let ip = run("ipconfig", "getifaddr", p)
        return !ip.isEmpty && ip.split(separator: ".").prefix(3) == host.split(separator: ".").prefix(3)
    }
    private func run(_ tool: String, _ args: String...) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/" + tool)
        p.arguments = args; p.standardOutput = out; p.standardError = out
        guard (try? p.run()) != nil else { return "failed" }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
