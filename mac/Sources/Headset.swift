import CoreAudio
import Foundation

/// A Bluetooth headset's mic, read directly. Such a headset plays music or takes calls, never both, and using its mic switches
/// it over, which stops its sound for a moment. macOS's voice processing (see CallAudio) switches it back and forth as it
/// opens, and then often fails because the sound format changed underneath it; a few rounds of that and some headsets stop
/// answering and drop off. This switches once when the call starts and once when it ends. Nothing is lost by it: in calls,
/// Bluetooth headsets cancel their own echo.
final class HeadsetMic {
    let id: AudioObjectID
    private(set) var rate = 0.0
    private var proc: AudioDeviceIOProcID?
    private let beat = DispatchSemaphore(value: 0)

    /// The mic to read this way: both the Mac's mic and its speakers are a Bluetooth headset. Otherwise the speakers could be
    /// heard by the mic, and echo cancellation is needed.
    static var inUse: AudioObjectID? {
        let d = Sound.devices()
        return test ? d[0] : d.allSatisfy { Sound.isBluetooth($0) } ? d[0] : nil
    }
    /// Test runs only: treats the Mac's own mic as a headset.
    private static let test = ProcessInfo.processInfo.environment["TANDEM_PROBE_HEADSET"] != nil

    /// Returns once sound arrives, which takes a headset a second or two. `heard` runs on the audio thread.
    init(_ id: AudioObjectID, _ heard: @escaping (UnsafePointer<Float>, Int) -> Void) throws {
        self.id = id
        let beat = beat
        var mono = [Float](repeating: 0, count: 8192), started = false
        let r = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { _, list, _, _, _ in
            guard let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list)).first, let p = b.mData, b.mNumberChannels > 0 else { return }
            let s = p.assumingMemoryBound(to: Float.self), step = Int(b.mNumberChannels), n = min(Int(b.mDataByteSize) / 4 / step, mono.count)
            if step == 1 { heard(s, n) } else { for i in 0..<n { mono[i] = s[i * step] }; heard(mono, n) }
            if !started { started = true; beat.signal() }
        }
        guard r == noErr, let proc else { throw Self.failure("the headset's mic couldn't be used (\(r))") }
        let s = AudioDeviceStart(id, proc)
        guard s == noErr, beat.wait(timeout: .now() + 5) == .success else { stop(); throw Self.failure("the headset's mic stayed silent (\(s))") }
        rate = Sound.rate(id)
        guard rate > 0 else { stop(); throw Self.failure("the headset's mic is gone") }
        // The other half of the switch: the headset's speaker moves to the call's format too.
        let out = Sound.devices()[1]
        for _ in 0..<30 where Sound.isBluetooth(out) && Sound.rate(out) > 32000 { usleep(50_000) }
    }
    deinit { stop() }
    func stop() {
        guard let p = proc else { return }
        proc = nil
        AudioDeviceStop(id, p)
        AudioDeviceDestroyIOProcID(id, p)
    }
    private static func failure(_ s: String) -> NSError { NSError(domain: "Tandem", code: 2, userInfo: [NSLocalizedDescriptionKey: s]) }
}

/// Questions about the Mac's sound devices.
enum Sound {
    /// The current mic and speakers.
    static func devices() -> [AudioObjectID] {
        [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice].map { get(AudioObjectID(kAudioObjectSystemObject), $0, AudioObjectID(0)) }
    }
    static func rate(_ d: AudioObjectID) -> Double { get(d, kAudioDevicePropertyNominalSampleRate, 0.0) }
    static func isBluetooth(_ d: AudioObjectID) -> Bool {
        [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(get(d, kAudioDevicePropertyTransportType, UInt32(0)))
    }
    private static func get<T: BitwiseCopyable>(_ o: AudioObjectID, _ what: AudioObjectPropertySelector, _ none: T) -> T {
        var a = AudioObjectPropertyAddress(mSelector: what, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = none, n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : none
    }
}
