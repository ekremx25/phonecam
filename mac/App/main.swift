// PhoneCam.app: receives H.264 from the Android app over TCP (Bonjour _phonecam._tcp,
// port 52700), decodes it with VideoToolbox into IOSurface-backed NV12 buffers, hands
// those to the PhoneCam camera extension through its CMIO sink stream (no copy), and
// shows a GPU-composited preview (AVSampleBufferDisplayLayer, no CoreGraphics drawing).
import AppKit
import AVFoundation
import Network
import VideoToolbox
import CoreMediaIO
import SystemExtensions

let kPort: UInt16 = 52700
let kExtensionID = "com.phonecam.app.camera"
let kCameraNames = ["PhoneCam"]
let kOutW = 1920, kOutH = 1080

import os.log
let appLog = OSLog(subsystem: "com.phonecam.app", category: "app")
func L(_ s: String) { os_log("%{public}@", log: appLog, s) }

// MARK: - H.264 decoding

final class H264Decoder {
    private var sps: Data?, pps: Data?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onNeedKeyframe: (() -> Void)?
    private(set) var hardware = false

    /// Splits Annex-B into NAL payloads (without start codes).
    static func nals(_ d: Data) -> [Data] {
        var out: [Data] = []
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self); let n = p.count
            var i = 0, start = -1
            while i + 2 < n {
                if p[i] == 0 && p[i+1] == 0 && p[i+2] == 1 {
                    if start >= 0 {
                        var end = i; if end > start && p[end-1] == 0 { end -= 1 }
                        out.append(Data(bytes: p.baseAddress! + start, count: end - start))
                    }
                    i += 3; start = i
                } else { i += 1 }
            }
            if start >= 0 && start < n { out.append(Data(bytes: p.baseAddress! + start, count: n - start)) }
        }
        return out
    }

    func handle(_ data: Data) {
        var avcc = Data(); var paramsChanged = false
        for nal in Self.nals(data) {
            guard let h = nal.first else { continue }
            switch h & 0x1f {
            case 7: if sps != nal { sps = nal; paramsChanged = true }
            case 8: if pps != nal { pps = nal; paramsChanged = true }
            case 9: continue // access unit delimiter
            default:
                var len = UInt32(nal.count).bigEndian
                avcc.append(Data(bytes: &len, count: 4)); avcc.append(nal)
            }
        }
        if paramsChanged || format == nil { makeFormat() }
        guard !avcc.isEmpty else { return }
        guard let format, let session else { onNeedKeyframe?(); return }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sb: CMSampleBuffer?; var size = avcc.count
        CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                  sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard let sb else { return }
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
                                                   infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard status == noErr, let image else { return }
            self?.onFrame?(image)
        }
        if st != noErr { L("decode error \(st)"); if st == kVTInvalidSessionErr { self.session = nil; self.format = nil }; onNeedKeyframe?() }
    }

    private func makeFormat() {
        guard let sps, let pps else { return }
        var fd: CMVideoFormatDescription?
        let st = sps.withUnsafeBytes { s in pps.withUnsafeBytes { p -> OSStatus in
            let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
            let sizes = [sps.count, pps.count]
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        } }
        guard st == noErr, let fd else { L("bad SPS/PPS \(st)"); return }
        if let old = format, let s = session, VTDecompressionSessionCanAcceptFormatDescription(s, formatDescription: fd) {
            _ = old; format = fd; return
        }
        if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s) }
        session = nil; format = fd
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        if sps.count > 3 { L("H.264 profile_idc \(sps[sps.startIndex+1]) level \(sps[sps.startIndex+3])") }
        let dest: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferWidthKey: kOutW, kCVPixelBufferHeightKey: kOutH,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        var s: VTDecompressionSession?
        let r = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd,
                                             decoderSpecification: spec as CFDictionary,
                                             imageBufferAttributes: dest as CFDictionary,
                                             outputCallback: nil, decompressionSessionOut: &s)
        guard r == noErr, let s else { L("VTDecompressionSessionCreate \(r)"); return }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hw: CFTypeRef?
        _ = withUnsafeMutablePointer(to: &hw) { VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: $0) }
        hardware = (hw as? Bool) ?? false
        L("decoder \(dims.width)x\(dims.height) -> \(kOutW)x\(kOutH), hardware=\(hardware)")
        session = s
    }

    func reset() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil; format = nil; sps = nil; pps = nil
    }
}

// MARK: - FFmpeg H.264 decoding (default: ~30 % less CPU than VideoToolbox's software decoder here)

protocol VideoDecoder: AnyObject {
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    var onNeedKeyframe: (() -> Void)? { get set }
    var hardware: Bool { get }
    var name: String { get }
    func handle(_ data: Data)
    func reset()
}
extension H264Decoder: VideoDecoder { var name: String { "VideoToolbox" } }

final class FFH264Decoder: VideoDecoder {
    private var dec: OpaquePointer?
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onNeedKeyframe: (() -> Void)?
    let hardware = false
    let name = "FFmpeg"
    private var errors = 0
    init() { dec = ffdec_create() }
    deinit { ffdec_destroy(dec) }
    func handle(_ data: Data) {
        guard let dec else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        let r = data.withUnsafeBytes { raw in
            ffdec_decode(dec, raw.bindMemory(to: UInt8.self).baseAddress, Int32(data.count), { ctx, pb in
                guard let ctx, let pb else { return }
                Unmanaged<FFH264Decoder>.fromOpaque(ctx).takeUnretainedValue().onFrame?(pb)
            }, me)
        }
        if r < 0 { errors += 1; if errors % 30 == 1 { L("ffmpeg decode error \(r)"); onNeedKeyframe?() } }
    }
    func reset() { ffdec_destroy(dec); dec = ffdec_create() }
}

// MARK: - CMIO sink client (feeds the virtual camera)

final class CameraSink {
    private(set) var deviceID: CMIOObjectID = 0
    private var streamID: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private(set) var name: String?

    private func prop(_ sel: Int, _ scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(sel), mScope: CMIOObjectPropertyScope(scope),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }
    private func ids(_ obj: CMIOObjectID, _ sel: Int) -> [CMIOObjectID] {
        var a = prop(sel); var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size); var used: UInt32 = 0
        CMIOObjectGetPropertyData(obj, &a, 0, nil, size, &used, &out)
        return out
    }
    private func string(_ obj: CMIOObjectID, _ sel: Int) -> String? {
        var a = prop(sel); var v: Unmanaged<CFString>?; var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(obj, &a, 0, nil, size, &used, &v) == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }
    private func uint(_ obj: CMIOObjectID, _ sel: Int) -> UInt32? {
        var a = prop(sel); var v: UInt32 = 0; var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(obj, &a, 0, nil, 4, &used, &v) == noErr else { return nil }
        return v
    }

    var connected: Bool { queue != nil }

    func connect() {
        if connected {
            if ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).contains(deviceID) { return }
            L("camera device went away"); queue = nil; name = nil
        }
        for dev in ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices) {
            guard let n = string(dev, kCMIOObjectPropertyName), kCameraNames.contains(n) else { continue }
            let streams = ids(dev, kCMIODevicePropertyStreams)
            // Sink = the stream whose direction is 0 (output from the computer's point of view).
            guard let sink = streams.first(where: { uint($0, kCMIOStreamPropertyDirection) == 0 }) ?? (streams.count > 1 ? streams[1] : nil) else { continue }
            var q: Unmanaged<CMSimpleQueue>?
            let r = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &q)
            guard r == noErr, let q else { L("CMIOStreamCopyBufferQueue \(r)"); continue }
            let s = CMIODeviceStartStream(dev, sink)
            guard s == noErr else { L("CMIODeviceStartStream \(s)"); continue }
            deviceID = dev; streamID = sink; queue = q.takeRetainedValue(); name = n
            L("connected to camera '\(n)' device \(dev) sink \(sink)")
            return
        }
    }

    /// True while any app (Telegram, Zoom, ...) reads the PhoneCam camera.
    func inUse() -> Bool {
        guard connected else { return false }
        var a = CMIOObjectPropertyAddress(mSelector: 0x7063757a /* 'pcuz' */, mScope: 0x676c6f62 /* 'glob' */, mElement: 0)
        var v: Unmanaged<CFString>?; var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &a, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &v) == noErr,
              let v else { return true } // unknown -> keep streaming
        return (v.takeRetainedValue() as String) == "1"
    }

    func send(_ pb: CVPixelBuffer) {
        guard let queue else { return }
        if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) { return } // drop, never block
        var fd: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fd,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        CMSimpleQueueEnqueue(queue, element: UnsafeRawPointer(Unmanaged.passRetained(sb).toOpaque()))
    }
}

// MARK: - Network server

/// Wire format, phone -> Mac: [u32 BE payloadLen][u8 type][u8 flags][u64 BE ptsUs][payload]
///   type 1 = codec config (SPS/PPS, Annex-B), 2 = frame (Annex-B), 3 = hello (UTF-8 "model|WxH")
///   type 4 = microphone audio (s16le mono 48 kHz)
/// Mac -> phone: one byte: 'S' start, 'P' pause, 'K' keyframe, 'M'/'m' mic on/off, 'H'/'h' loudspeaker on/off,
///   or 'A' + u16 BE length + s16le mono 48 kHz audio for the loudspeaker.
final class PhoneServer {
    private var listener: NWListener?
    private var conn: NWConnection?
    private let q = DispatchQueue(label: "phonecam.net", qos: .userInteractive)
    var onPayload: ((UInt8, Data) -> Void)?
    var onState: ((String?) -> Void)?
    var onConnect: (() -> Void)?
    private(set) var phoneName: String?
    var wantStream = false { didSet { if wantStream != oldValue { L("phone \(wantStream ? "start" : "pause")"); sendCmd(wantStream ? "S" : "P") } } }

    func start() {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        params.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: kPort)!) }
        catch { L("listen failed \(error)"); return }
        listener?.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: "_phonecam._tcp")
        listener?.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener?.stateUpdateHandler = { s in L("listener \(s)") }
        listener?.start(queue: q)
    }

    private func accept(_ c: NWConnection) {
        conn?.cancel()
        conn = c
        c.stateUpdateHandler = { [weak self, weak c] s in
            guard let self, let c else { return }
            switch s {
            case .ready:
                L("phone connected \(c.endpoint)")
                self.sendCmd(self.wantStream ? "S" : "P")
                DispatchQueue.main.async { self.onConnect?() }
                self.readHeader(c)
            case .failed, .cancelled:
                if self.conn === c { self.conn = nil; self.phoneName = nil; DispatchQueue.main.async { self.onState?(nil) } }
            default: break
            }
        }
        c.start(queue: q)
    }

    /// Mac -> phone audio: 'A' + u16 BE length + s16le mono 48 kHz samples.
    func sendAudio(_ pcm: Data) {
        var d = Data([UInt8(ascii: "A"), UInt8(pcm.count >> 8), UInt8(pcm.count & 0xff)]); d.append(pcm)
        q.async { self.conn?.send(content: d, completion: .contentProcessed { _ in }) }
    }
    var connected: Bool { conn != nil }
    func sendRaw(_ d: Data) { q.async { self.conn?.send(content: d, completion: .contentProcessed { _ in }) } }

    func sendCmd(_ ch: Character) {
        q.async { self.conn?.send(content: Data([ch.asciiValue!]), completion: .contentProcessed { _ in }) }
    }

    private func readHeader(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 14, maximumLength: 14) { [weak self] data, _, done, err in
            guard let self, let data, data.count == 14, err == nil else { c.cancel(); return }
            let len = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            let type = data[data.startIndex + 4]
            guard len > 0, len < 16 << 20 else { if len == 0 { self.readHeader(c) } else { c.cancel() }; return }
            c.receive(minimumIncompleteLength: len, maximumLength: len) { body, _, _, err2 in
                guard let body, body.count == len, err2 == nil else { c.cancel(); return }
                if type == 5 { L("phone encoder: \(String(data: body, encoding: .utf8) ?? "?")"); self.readHeader(c); return }
                if type == 3 {
                    self.phoneName = String(data: body, encoding: .utf8); L("phone hello: \(self.phoneName ?? "?")")
                    let n = self.phoneName; DispatchQueue.main.async { self.onState?(n) }
                } else { self.onPayload?(type, body) }
                self.readHeader(c)
            }
            if done { c.cancel() }
        }
    }
}

// MARK: - App

final class PreviewView: NSView {
    let display = AVSampleBufferDisplayLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer(); layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        display.frame = bounds; display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(display)
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, OSSystemExtensionRequestDelegate {
    var window: NSWindow!
    let preview = PreviewView(frame: NSRect(x: 0, y: 60, width: 640, height: 360))
    let status = NSTextField(labelWithString: "Başlıyor…")
    let server = PhoneServer()
    // Hardware (GPU VCN through VideoToolbox) when this process may use it; else FFmpeg.
    // `defaults write com.phonecam.app decoder vt|ff` forces one.
    let decoder: VideoDecoder = {
        let force = UserDefaults.standard.string(forKey: "decoder")
        let hw = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
        L("H.264 hardware decode available: \(hw)")
        if force == "vt" || (force != "ff" && hw) { return H264Decoder() }
        return FFH264Decoder()
    }()
    let sink = CameraSink()
    let decodeQ = DispatchQueue(label: "phonecam.decode", qos: .userInteractive)
    var frames = 0, lastFrames = 0
    var previewVisible = true
    var inUse = false
    let audio = AudioBridge()
    var micOn = false, spkOn = false
    var rxVideoBytes = 0
    // Debug: `defaults write com.phonecam.app dump /path/file.h264` records the incoming stream.
    lazy var dumpHandle: FileHandle? = {
        guard let p = UserDefaults.standard.string(forKey: "dump") else { return nil }
        FileManager.default.createFile(atPath: p, contents: nil); return FileHandle(forWritingAtPath: p)
    }()
    var micDevCache: AudioObjectID?, spkDevCache: AudioObjectID?, ticks = 0
    // Keep running at full speed while minimized/hidden (no App Nap throttling of decode/network).
    let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                         reason: "PhoneCam camera stream")

    func applicationDidFinishLaunching(_ n: Notification) {
        // Listening for device-list changes makes CoreMediaIO keep this process's device list
        // current, so a new or updated camera extension shows up without restarting the app.
        var devAddr = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &devAddr, .main) { [weak self] _, _ in
            L("camera device list changed"); self?.tick()
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "PhoneCam"; window.delegate = self; window.isReleasedWhenClosed = false; window.center()
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        preview.autoresizingMask = [.width, .height]
        content.addSubview(preview)
        status.frame = NSRect(x: 12, y: 30, width: 616, height: 22); status.autoresizingMask = [.width]
        content.addSubview(status)
        let install = NSButton(title: "Kamera uzantısını kur", target: self, action: #selector(installExtension))
        install.frame = NSRect(x: 8, y: 2, width: 200, height: 28)
        content.addSubview(install)
        window.contentView = content
        window.makeKeyAndOrderFront(nil)

        decoder.onFrame = { [weak self] pb in self?.gotFrame(pb) }
        decoder.onNeedKeyframe = { [weak self] in self?.server.sendCmd("K") }
        server.onPayload = { [weak self] type, data in
            guard let self else { return }
            if type == 4 { self.audio.phoneMic(data); return }
            self.rxVideoBytes += data.count
            if let dump = self.dumpHandle { dump.write(data) }
            self.decodeQ.async { self.decoder.handle(data) }
        }
        server.onState = { [weak self] _ in self?.decodeQ.async { self?.decoder.reset() } }
        audio.sendToPhone = { [weak self] d in self?.server.sendAudio(d) }
        server.onConnect = { [weak self] in
            guard let self else { return }
            self.server.sendCmd(self.micOn ? "M" : "m"); self.server.sendCmd(self.spkOn ? "H" : "h")
            // Encoder settings (defaults write com.phonecam.app profile/bitrate): profile 0 = phone default.
            let ud = UserDefaults.standard
            // 6 Mbit/s: Telegram/Zoom re-encode to ~1-2.5 Mbit/s anyway; decode costs ~20 % less than at 10-11 Mbit/s.
            let br = UInt32(ud.integer(forKey: "bitrate") > 0 ? ud.integer(forKey: "bitrate") : 6_000_000)
            self.server.sendRaw(Data([UInt8(ascii: "C"), UInt8(ud.integer(forKey: "profile")),
                                      UInt8(br >> 24), UInt8(br >> 16 & 0xff), UInt8(br >> 8 & 0xff), UInt8(br & 0xff)]))
            // Bitrate mode: 2 = CBR (default; the phone's VBR overshoots the bitrate 2-3x), 1 = VBR, 0 = phone default.
            let mode = ud.object(forKey: "bitratemode") == nil ? 2 : ud.integer(forKey: "bitratemode")
            self.server.sendRaw(Data([UInt8(ascii: "D"), UInt8(mode)]))
        }
        server.start()

        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        if CommandLine.arguments.contains("--install") { installExtension() }
    }

    private func gotFrame(_ pb: CVPixelBuffer) {
        sink.send(pb)
        frames += 1
        if previewVisible {
            var fd: CMFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            if let fd { CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb) }
            if let sb {
                if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(att) > 0 {
                    let d = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
                    CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                }
                let layer = preview.display
                DispatchQueue.main.async {
                    if layer.status == .failed { layer.flush() }
                    layer.enqueue(sb)
                }
            }
        }
    }

    private func tick() {
        sink.connect()
        inUse = sink.inUse()
        previewVisible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        server.wantStream = inUse || previewVisible
        // Audio: follow whether another app uses PhoneCam Mikrofon / PhoneCam Hoparlör.
        ticks += 1
        if ticks % 10 == 1 || micDevCache == nil || spkDevCache == nil {
            micDevCache = audioDevice(uid: kMicUID); spkDevCache = audioDevice(uid: kSpkUID)
        }
        let micDev = micDevCache, spkDev = spkDevCache
        let wantMic = micDev.map(audioDeviceActive) ?? false
        let wantSpk = spkDev.map(audioDeviceActive) ?? false
        if wantMic != micOn {
            micOn = wantMic; server.sendCmd(micOn ? "M" : "m")
            if micOn { audio.startMic() } else { audio.stopMic() }
        }
        if wantSpk != spkOn {
            spkOn = wantSpk; server.sendCmd(spkOn ? "H" : "h")
            if spkOn { audio.startSpeaker() } else { audio.stopSpeaker() }
        }
        let fps = frames - lastFrames; lastFrames = frames
        if ticks % 5 == 0, rxVideoBytes > 0 { L("video rx \(rxVideoBytes * 8 / 5000) kbit/s"); rxVideoBytes = 0 }
        var s = server.phoneName.map { "Telefon: \($0.split(separator: "|").first ?? "")" } ?? "Telefon bekleniyor (aynı Wi-Fi, port \(kPort))"
        s += " · " + (sink.connected ? "Kamera: \(sink.name!)\(inUse ? " (kullanımda)" : "")" : "Kamera uzantısı yok")
        if fps > 0 { s += " · \(fps) fps (\(decoder.hardware ? "donanım" : decoder.name))" }
        if micDev == nil { s += " · Ses sürücüsü yok" } else { s += (micOn ? " · Mikrofon açık" : "") + (spkOn ? " · Hoparlör açık" : "") }
        status.stringValue = s
    }

    func windowDidChangeOcclusionState(_ n: Notification) { tick() }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { window.makeKeyAndOrderFront(nil); return true }

    // MARK: system extension
    @objc func installExtension() {
        let r = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: kExtensionID, queue: .main)
        r.delegate = self
        OSSystemExtensionManager.shared.submitRequest(r)
        status.stringValue = "Uzantı kuruluyor…"
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        L("needs user approval"); status.stringValue = "Sistem Ayarları > Genel > Giriş Öğeleri ve Uzantılar: PhoneCam'e izin ver"
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        L("extension result \(result.rawValue)"); status.stringValue = "Uzantı kuruldu"
        // CoreMediaIO does not show a camera extension that (re)started after this process did:
        // relaunch so this app (the feeder of the camera) sees the new device.
        let path = Bundle.main.bundlePath
        let p = Process(); p.launchPath = "/bin/sh"; p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"\(path)\""]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        L("extension failed \(error)"); status.stringValue = "Uzantı hatası: \(error.localizedDescription)"
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
