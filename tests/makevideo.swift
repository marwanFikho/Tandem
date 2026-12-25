// Writes a 5 second H.264 test clip: swift makevideo.swift out.h264
import AppKit
import VideoToolbox
let W = 540, H = 1170
var out = Data()
var s: VTCompressionSession?
VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
VTSessionSetProperty(s!, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(s!, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
let sc: [UInt8] = [0, 0, 0, 1]
for i in 0..<300 {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_32BGRA, [kCVPixelBufferCGBitmapContextCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    CVPixelBufferLockBaseAddress(pb!, [])
    let c = CGContext(data: CVPixelBufferGetBaseAddress(pb!), width: W, height: H, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.setFillColor(NSColor(red: 0.07, green: 0.24, blue: 0.27, alpha: 1).cgColor); c.fill(CGRect(x: 0, y: 0, width: W, height: H))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    ("TOP" as NSString).draw(at: .init(x: 20, y: H - 90), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 60), .foregroundColor: NSColor.white])
    ("\(i)" as NSString).draw(at: .init(x: 180, y: 540), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 100, weight: .bold), .foregroundColor: NSColor.systemYellow])
    c.setFillColor(NSColor.systemRed.cgColor); c.fill(CGRect(x: i * 440 / 300, y: 200, width: 100, height: 100))
    CVPixelBufferUnlockBaseAddress(pb!, [])
    VTCompressionSessionEncodeFrame(s!, imageBuffer: pb!, presentationTimeStamp: CMTime(value: Int64(i), timescale: 60), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, b in
        guard let b else { return }
        out += sc + [9, 0xf0]
        let key = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        if key { for k in 0..<2 {
            var p: UnsafePointer<UInt8>?, n = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(CMSampleBufferGetFormatDescription(b)!, parameterSetIndex: k, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            out += sc; out.append(p!, count: n)
        } }
        let d = try! CMSampleBufferGetDataBuffer(b)!.dataBytes()
        var o = 0
        while o + 4 < d.count { let n = d[o..<o + 4].reduce(0) { $0 << 8 | Int($1) }; out += sc; out += d[o + 4..<o + 4 + n]; o += 4 + n }
    }
}
VTCompressionSessionCompleteFrames(s!, untilPresentationTimeStamp: .invalid)
try! out.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
