import AVFoundation
import CoreAudio
import Foundation

/// First in, first out sample store shared with the audio thread.
private final class Ring {
    private var b: [Float], head = 0
    private(set) var count = 0
    private let lock = NSLock()
    init(_ n: Int) { b = .init(repeating: 0, count: n) }
    func push(_ p: UnsafePointer<Float>, _ n: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<n { b[(head + count) % b.count] = p[i]; if count < b.count { count += 1 } else { head = (head + 1) % b.count } }
    }
    func pull(_ p: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let k = min(n, count)
        for i in 0..<k { p[i] = b[(head + i) % b.count] }
        head = (head + k) % b.count; count -= k
        return k
    }
    func drop(to n: Int) { lock.lock(); defer { lock.unlock() }; if count > n { head = (head + count - n) % b.count; count = n } }
    func clear() { drop(to: 0) }
}

/// Phone calls arrive quiet with a few loud peaks, so plain amplification would crackle. This raises everything by up to
/// `most`, eases off for louder moments, and rounds the peaks that are left. `push` trades clean peaks for loudness: at 2 it is
/// barely louder than at 1.5 but sounds rough. Near silence is left alone, so the line's hiss isn't raised too.
struct Louder {
    static let most: Float = 8, top: Float = 0.95, push: Float = 1.5, bend: Float = 0.6 // 8 times is 18 dB
    private static let fall: Float = exp(-1 / (0.04 * Float(CallAudio.rate)))
    private var level: Float = 0 // jumps up with a peak, sinks over a few hundredths of a second
    mutating func raise(_ p: UnsafeMutablePointer<Float>, _ n: Int) {
        for i in 0..<n {
            level = max(abs(p[i]), level * Self.fall)
            let speech = min(max((level - 0.003) / 0.007, 0), 1)
            let y = p[i] * min(1 + (Self.most - 1) * speech, Self.top * Self.push / max(level, 0.001)), a = abs(y), room = Self.top - Self.bend
            p[i] = a <= Self.bend ? y : (y < 0 ? -1 : 1) * (Self.bend + room * tanh((a - Self.bend) / room))
        }
    }
}

/// The Mac's mic and speakers for a call: 16 kHz mu-law blocks of 20 ms each way, with echo cancellation.
final class CallAudio {
    static let rate = 16000.0, block = 320
    var send: (Data) -> Void = { _ in }
    var muted = false // set by Model, also while starting
    var lost: () -> Void = {} // the mic or speakers changed and couldn't be opened again; called on main
    private var session = 0 // on `work`: counts starts and stops, so a late retry can tell it's out of date
    private var live = false // on `work`: the call's sound is here, rather than only being got ready
    private let work = DispatchQueue(label: "tandem.audio", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var headset: HeadsetMic? // instead of the engine's own mic, see there
    private var sour = false // on `work`: getting ready failed during this call, so leave it to start()
    private var timer: DispatchSourceTimer?
    private var watch: NSObjectProtocol?
    private let heard = Ring(16000), mic = Ring(48000)
    // Playback starts once `cushion` samples wait, and the cushion grows when the network proves uneven.
    private var cushion = 960, primed = false
    private(set) var peak: Float = 0
    private var louder = Louder(), before: Float = 0, after: Float = 0, voiced = 0 // the last three: how much louder, for the log
    private var gaps = 0, received = 0, sent = 0, opens = 0, second: Float = 0, micPeak: Float = 0
    static let probing = ProcessInfo.processInfo.environment["TANDEM_PROBE_MIC"] != nil // test runs only: the real mic with no call
    private let quietTest = ProcessInfo.processInfo.environment["TANDEM_HOME"] != nil && !CallAudio.probing // plays nothing, never opens the mic

    /// Opens the mic and speakers while the call is still being set up, because that takes over a second. Until start()
    /// what the mic hears is thrown away. Anything that goes wrong here is left for start() to find and report.
    func prepare() {
        guard quietTest || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        work.async {
            guard self.engine == nil, !self.sour else { return }
            self.session += 1; self.live = false; self.opens = 0
            do { try self.open() } catch { self.close(); self.sour = true; return log("audio not ready early: \(error.localizedDescription)") }
            let mine = self.session
            self.work.asyncAfter(deadline: .now() + 25) { if self.session == mine, !self.live, self.engine != nil { log("call sound never came; mic closed"); self.close() } }
        }
    }

    /// Calls `done` on main with nil or what went wrong.
    func start(_ done: @escaping (String?) -> Void) {
        func go(_ ok: Bool) {
            work.async {
                var why: String? = ok ? nil : "Tandem isn't allowed to use this Mac's microphone."
                self.session += 1
                if ok {
                    self.heard.clear(); self.mic.clear()
                    self.cushion = 960; self.primed = false; self.gaps = 0; self.received = 0; self.peak = 0; self.sent = 0; self.micPeak = 0
                    self.louder = Louder(); self.before = 0; self.after = 0; self.voiced = 0
                    self.live = true
                    if self.resume() { log("call audio was ready") }
                    else { self.opens = 0; do { try self.open() } catch { self.close(); self.live = false; why = "This Mac's audio couldn't start: \(error.localizedDescription)" } }
                    self.sour = why != nil
                    if let why { log("call audio failed: \(why)") }
                }
                DispatchQueue.main.async { done(why) }
            }
        }
        if quietTest { go(true) } else { AVCaptureDevice.requestAccess(for: .audio) { go($0) } }
    }
    func stop() {
        work.async {
            self.session += 1
            self.live = false; self.sour = false
            guard self.engine != nil || self.headset != nil else { return }
            log("call audio off: \(self.received) blocks in, \(self.gaps) gaps, cushion \(self.cushion / 16) ms, peak \(self.peak), voice level \(self.level(self.before)) raised to \(self.level(self.after)) dB; \(self.sent) blocks out, mic peak \(self.micPeak), opened \(self.opens) times, mic mode \(AVCaptureDevice.activeMicrophoneMode.rawValue)")
            self.close()
        }
    }

    private func level(_ sum: Float) -> Int { voiced > 0 ? Int(10 * log10(max(sum / Float(voiced), 1e-9))) : -90 }

    /// Test runs only: stops the engine and announces a change, as macOS does.
    func upset() { work.async { if let e = self.engine { e.stop(); NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: e) } } }

    /// Whether the engine opened by prepare() is running. macOS stops it for a moment just after opening (see changed);
    /// carrying on takes no time, opening a new one takes seconds.
    private func resume() -> Bool {
        guard let e = engine else { return false }
        if e.isRunning { return true }
        e.prepare()
        do { try e.start(); return true } catch { log("audio couldn't carry on: \(error.localizedDescription)"); return false }
    }
    /// Test runs only: stops the engine without a word.
    func pause() { work.async { self.engine?.stop() } }

    /// A headset's mic can stay open while the rest is opened anew: every time it closes, the headset changes modes.
    private func close(mic: Bool = true) {
        timer?.cancel(); timer = nil
        if let w = watch { NotificationCenter.default.removeObserver(w); watch = nil }
        engine?.stop(); engine = nil
        if mic { headset?.stop(); headset = nil }
    }

    /// macOS stops the engine when headphones are plugged in, but also when echo cancellation switches the built-in mic's
    /// mode, which happens shortly after opening and again after closing. Building a new engine for that would only set off
    /// the next switch, over and over, so carry on with the same one unless the mic or speakers are different ones.
    private func changed(_ e: AVAudioEngine, _ was: [AudioObjectID]) {
        let same = Sound.devices() == was
        log("audio interrupted, \(same ? "same" : "other") mic and speakers")
        if same {
            if e.isRunning { return }
            e.prepare()
            do { return try e.start() } catch { log("audio couldn't carry on: \(error.localizedDescription)") }
        } else if Sound.devices().contains(where: Sound.isBluetooth) { usleep(500_000) } // its mic and speaker arrive one after the other
        reopen(8)
    }
    /// Headphones that were just connected or taken off can take a moment to be usable. Few, slow tries for Bluetooth ones:
    /// each can make them change modes.
    private func reopen(_ tries: Int) {
        do { return try open() } catch { close(mic: !live || tries == 0); log("audio restart failed: \(error.localizedDescription)") }
        guard live else { return } // start() will try again
        guard tries > 0 else { return DispatchQueue.main.async { self.lost() } }
        let mine = session, slow = HeadsetMic.inUse != nil
        work.asyncAfter(deadline: .now() + (slow ? 1.5 : 0.4)) { if self.session == mine { self.reopen(slow ? min(tries - 1, 1) : tries - 1) } }
    }
    private func open() throws {
        let direct = quietTest ? nil : HeadsetMic.inUse
        close(mic: direct == nil || headset?.id != direct)
        opens += 1
        if let direct, headset == nil { headset = try HeadsetMic(direct) { [mic] p, n in mic.push(p, n) } }
        let e = AVAudioEngine()
        engine = e
        let voice = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1)!
        if !quietTest, headset == nil {
            do {
                try e.inputNode.setVoiceProcessingEnabled(true) // removes the caller's voice from what the mic picks up
                if Self.probing { e.inputNode.isVoiceProcessingBypassed = true } // so that room noise shows the mic is live
                e.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch { log("no echo cancellation: \(error.localizedDescription)") }
        }
        let source = AVAudioSourceNode(format: voice) { [unowned self] _, _, n, list in
            let p = UnsafeMutableAudioBufferListPointer(list)[0].mData!.assumingMemoryBound(to: Float.self)
            self.render(p, Int(n))
            return noErr
        }
        e.attach(source)
        e.connect(source, to: e.mainMixerNode, format: voice)
        if let headset { pump(from: headset.rate, to: voice) } else if quietTest { e.mainMixerNode.outputVolume = 0 } else {
            let f = e.inputNode.outputFormat(forBus: 0)
            guard f.sampleRate > 0, f.channelCount > 0 else { throw NSError(domain: "Tandem", code: 1, userInfo: [NSLocalizedDescriptionKey: "no microphone found"]) }
            let sink = AVAudioSinkNode { [mic] _, n, list in
                if let p = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))[0].mData { mic.push(p.assumingMemoryBound(to: Float.self), Int(n)) }
                return noErr
            }
            e.attach(sink)
            e.connect(e.inputNode, to: sink, format: f)
            pump(from: f.sampleRate, to: voice)
        }
        let using = Sound.devices()
        e.prepare()
        try e.start()
        watch = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in
            self?.work.async { if let self, self.engine === e { self.changed(e, using) } }
        }
        log("call audio on, \(headset == nil ? "" : "Bluetooth headset, ")mic at \(quietTest ? 0 : headset?.rate ?? e.inputNode.outputFormat(forBus: 0).sampleRate) Hz")
    }

    private func render(_ p: UnsafeMutablePointer<Float>, _ n: Int) {
        if !primed, heard.count >= cushion { primed = true }
        var k = 0
        if primed {
            if heard.count > cushion + 2400 { heard.drop(to: cushion) } // fell behind: skip ahead rather than stay late
            k = heard.pull(p, n)
            if k < n { primed = false; gaps += 1; cushion = min(cushion + 320, 3200) }
        }
        func power() -> Float { var s: Float = 0; for i in 0..<k { s += p[i] * p[i] }; return s }
        for i in 0..<k { peak = max(peak, abs(p[i])) }
        let was = power()
        louder.raise(p, k)
        if was > 0.0001 * Float(k) { before += was; after += power(); voiced += k } // someone is talking
        for i in k..<n { p[i] = 0 }
    }

    /// Sends mic sound in 20 ms blocks.
    private func pump(from rate: Double, to voice: AVAudioFormat) {
        let raw = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        guard let conv = AVAudioConverter(from: raw, to: voice) else { return }
        let input = AVAudioPCMBuffer(pcmFormat: raw, frameCapacity: 9600)!, output = AVAudioPCMBuffer(pcmFormat: voice, frameCapacity: 9600)!
        var left = Data()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: work)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [unowned self] in
            guard live else { return mic.clear() }
            input.frameLength = AVAudioFrameCount(mic.pull(input.floatChannelData![0], 9600))
            guard input.frameLength > 0 else { return }
            var given = false
            output.frameLength = 0
            conv.convert(to: output, error: nil) { _, s in
                if given { s.pointee = .noDataNow; return nil }
                given = true; s.pointee = .haveData; return input
            }
            let p = output.floatChannelData![0]
            for i in 0..<Int(output.frameLength) { micPeak = max(micPeak, abs(p[i])); second = max(second, abs(p[i])); left.append(muted ? 0xff : Self.encode(p[i])) }
            while left.count >= Self.block { sent += 1; if Self.probing, sent % 50 == 0 { log("probe: mic level \(second)"); second = 0 }; send(Data(left.prefix(Self.block))); left = Data(left.dropFirst(Self.block)) }
        }
        timer = t
        t.resume()
    }

    /// Any thread.
    func receive(_ d: Data) {
        received += 1
        let s = d.map(Self.decode)
        heard.push(s, s.count)
    }

    // G.711 mu-law, as in CallBridge.java.
    static func encode(_ f: Float) -> UInt8 {
        var v = Int(max(-1, min(1, f)) * 32767), sign = 0
        if v < 0 { v = -v; sign = 0x80 }
        v = min(v, 32635) + 132
        var e = 7, m = 0x4000
        while v & m == 0, e > 0 { e -= 1; m >>= 1 }
        return ~UInt8(sign | e << 4 | (v >> (e + 3)) & 15)
    }
    static func decode(_ b: UInt8) -> Float {
        let u = Int(~b), v = ((((u & 15) << 3) + 132) << (u >> 4 & 7)) - 132
        return Float(u & 0x80 != 0 ? -v : v) / 32768
    }
}
