import CoreAudio
import Foundation
import IOKit

/// The state this Mac itself is in.
enum Machine {
    private static let env = ProcessInfo.processInfo.environment

    /// Asleep, but up for a few seconds in the background: screen off, nobody there.
    static var halfAwake: Bool {
        guard let can = power("System Capabilities") as? Int else { return false }
        return can & 1 != 0 && can & 2 == 0 // the processor runs, the screen can't
    }

    /// Calls would use the built-in mic while the lid is closed (with an external screen, say). A MacBook then cuts the mic
    /// off: it opens without an error and hears nothing at all.
    static var deaf: Bool {
        if env["TANDEM_HOME"] != nil { return env["TANDEM_TEST_LID"].map { FileManager.default.fileExists(atPath: $0) } ?? false }
        return power("AppleClamshellState") as? Bool == true && mic == "BuiltInMicrophoneDevice"
    }

    private static func power(_ key: String) -> Any? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    /// The name macOS gives the mic in use. A headset in the headphone socket has a different one from the built-in mic.
    private static var mic: String {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(0), n = UInt32(MemoryLayout<AudioObjectID>.size), uid: Unmanaged<CFString>?
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n, &id)
        a.mSelector = kAudioDevicePropertyDeviceUID
        n = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &uid) == noErr else { return "" }
        return uid?.takeRetainedValue() as String? ?? ""
    }
}
