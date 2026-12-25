import AVFoundation
import Foundation

/// Turns the phone's H.264 stream (Annex B) into sample buffers and shows them at once. Runs on the link queue.
final class VideoDecoder {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()
    var needKey: () -> Void = {}
    private(set) var frames = 0

    func reset() { format = nil; sps = Data(); pps = Data(); frames = 0; layer.sampleBufferRenderer.flush(removingDisplayedImage: true) }

    func take(_ d: Data) {
        guard let flags = d.first else { return }
        var picture = Data()
        for n in Self.units(d.dropFirst()) {
            switch n[n.startIndex] & 0x1f {
            case 7: if sps != n { sps = n; format = nil }
            case 8: if pps != n { pps = n; format = nil }
            case 9: break
            default: picture.append(Data.be32(n.count)); picture.append(n)
            }
        }
        if format == nil, !sps.isEmpty, !pps.isEmpty { format = Self.describe(sps, pps) }
        guard !picture.isEmpty else { return }
        guard let format else { return needKey() }
        let r = layer.sampleBufferRenderer
        if r.status == .failed || r.requiresFlushToResumeDecoding {
            r.flush()
            if flags & 2 == 0 { return needKey() }
        }
        if let b = Self.sample(picture, format) { r.enqueue(b); frames += 1 }
    }

    /// Splits on 00 00 01 / 00 00 00 01 start codes.
    static func units(_ d: Data) -> [Data] {
        var out: [Data] = []
        d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var i = 0, start = -1
            let n = p.count
            func close(_ end: Int) {
                guard start >= 0 else { return }
                var e = end
                while e > start, p[e - 1] == 0 { e -= 1 }
                if e > start { out.append(Data(p[start..<e])) }
            }
            while i + 2 < n {
                if p[i + 2] > 1 { i += 3 }
                else if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 { close(i); start = i + 3; i += 3 }
                else { i += 1 }
            }
            close(n)
        }
        return out
    }

    private static func describe(_ sps: Data, _ pps: Data) -> CMVideoFormatDescription? {
        var f: CMFormatDescription?
        sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let sets = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!], sizes = [sps.count, pps.count]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: sets,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
            }
        }
        return f
    }

    private static func sample(_ d: Data, _ f: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: d.count, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: d.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        _ = d.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: d.count) }
        var s: CMSampleBuffer?
        var size = d.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 0,
                sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &s) == noErr, let s else { return nil }
        if let a = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true) as? [NSMutableDictionary] {
            a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return s
    }
}
