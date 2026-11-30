// Test sender: acts like the phone (moving test pattern, H.264, PhoneCam wire format).
// Usage: testsender [host] [seconds]
import Foundation
import VideoToolbox
import Network

let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "127.0.0.1"
let seconds = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2])! : 30
let W = 1920, H = 1080
let q = DispatchQueue(label: "send")
let conn = NWConnection(host: NWEndpoint.Host(host), port: 52700, using: .tcp)
var streaming = false
func msg(_ type: UInt8, _ flags: UInt8, _ payload: Data) {
    var d = Data(); var len = UInt32(payload.count).bigEndian
    d.append(Data(bytes: &len, count: 4)); d.append(type); d.append(flags); d.append(Data(count: 8)); d.append(payload)
    conn.send(content: d, completion: .contentProcessed { _ in })
}
func readCmd() {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, done, _ in
        rxBytes += d?.count ?? 0
        for b in d ?? Data() where b >= 65 && b <= 122 && b != 65 {
            if b == 83 { streaming = true } else if b == 80 { streaming = false } else if b == 75 { forceKey = true }
            else if b == 77 { micOn = true; print("cmd M") } else if b == 109 { micOn = false; print("cmd m") }
        }
        if !done { readCmd() }
    }
}
var forceKey = true
var micOn = false
var rxBytes = 0
var phase = 0.0
// 440 Hz test tone as phone microphone audio (type 4), 10 ms chunks.
Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
    guard micOn else { return }
    var d = Data(count: 960)
    d.withUnsafeMutableBytes { r in let o = r.bindMemory(to: Int16.self); for i in 0..<480 { o[i] = Int16(sin(phase) * 8000); phase += 2 * .pi * 440 / 48000 } }
    msg(4, 0, d)
}
conn.stateUpdateHandler = { s in print("conn", s); if case .ready = s { msg(3, 0, "TestSender|1920x1080".data(using: .utf8)!); readCmd() } }
conn.start(queue: q)

var session: VTCompressionSession?
VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_H264,
                           encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                           outputCallback: nil, refcon: nil, compressionSessionOut: &session)
let s = session!
VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: 8_000_000 as CFNumber)
VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 60 as CFNumber)
VTCompressionSessionPrepareToEncodeFrames(s)

var pool: CVPixelBufferPool?
CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferWidthKey: W, kCVPixelBufferHeightKey: H, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)

let start = Date(); var n: Int64 = 0
let startCode = Data([0, 0, 0, 1])
Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { t in
    if Date().timeIntervalSince(start) > seconds { print("received from Mac: \(rxBytes) bytes"); exit(0) }
    guard streaming else { return }
    var pb: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &pb); guard let pb else { return }
    CVPixelBufferLockBaseAddress(pb, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self); let yb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let x0 = Int(n * 16) % W
    for row in 0..<H { let r = y + row * yb; memset(r, Int32(40 + row * 180 / H), W); memset(r + x0, 235, min(120, W - x0)) }
    let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!; memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * H / 2)
    CVPixelBufferUnlockBaseAddress(pb, [])
    let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    forceKey = false
    VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: CMTime(value: n, timescale: 30), duration: .invalid,
                                    frameProperties: props, infoFlagsOut: nil) { st, _, sb in
        guard st == noErr, let sb, let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if key, let fd = CMSampleBufferGetFormatDescription(sb) {
            var cfg = Data()
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?; var sz = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &sz, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { cfg.append(startCode); cfg.append(p, count: sz) }
            }
            msg(1, 0, cfg)
        }
        var len = 0; var ptr: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
        var out = Data(); var o = 0
        while o + 4 <= len, let ptr {
            let l = ptr.withMemoryRebound(to: UInt8.self, capacity: len) { b in Int(b[o]) << 24 | Int(b[o+1]) << 16 | Int(b[o+2]) << 8 | Int(b[o+3]) }
            out.append(startCode); out.append(Data(bytes: ptr + o + 4, count: l)); o += 4 + l
        }
        msg(2, key ? 1 : 0, out)
    }
    n += 1
}
RunLoop.main.run()
