// PhoneCam Camera Extension: one virtual camera device with a source stream (what
// Telegram/Zoom/OBS read) and a sink stream (fed by PhoneCam.app with decoded
// IOSurface-backed frames). Frames are passed through without copying.
import Foundation
import CoreMediaIO
import CoreMedia
import CoreVideo
import IOKit.audio
import os.log

let log = OSLog(subsystem: "com.phonecam.app.camera", category: "ext")
let kWidth: Int32 = 1920, kHeight: Int32 = 1080, kFPS: Int32 = 30
// Custom device property the app polls: "1" while some app is reading the camera.
let kInUseProperty = CMIOExtensionProperty(rawValue: "4cc_pcuz_glob_0000")

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: CMIOExtensionStream!
    private var sinkStream: CMIOExtensionStream!
    private var sourceSrc: SourceStreamSource!
    private var sinkSrc: SinkStreamSource!
    let queue = DispatchQueue(label: "phonecam.ext", qos: .userInteractive)

    var sourceRunning = false
    var sinkClient: CMIOExtensionClient?
    var sinkRunning = false
    var lastFrameNs: UInt64 = 0
    var sent = 0
    private var placeholderTimer: DispatchSourceTimer?
    private var placeholder: CVPixelBuffer?
    let videoDescription: CMFormatDescription

    init(localizedName: String) {
        var desc: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                       codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       width: kWidth, height: kHeight, extensions: nil, formatDescriptionOut: &desc)
        videoDescription = desc!
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName,
                                     deviceID: UUID(uuidString: "6F3C1A52-2B7E-4C11-9D0A-50484F4E4543")!,
                                     legacyDeviceID: "PhoneCam-0001", source: self)
        let fmt = CMIOExtensionStreamFormat(formatDescription: videoDescription,
                                            maxFrameDuration: CMTime(value: 1, timescale: kFPS),
                                            minFrameDuration: CMTime(value: 1, timescale: kFPS),
                                            validFrameDurations: nil)
        sourceSrc = SourceStreamSource(owner: self, format: fmt)
        sinkSrc = SinkStreamSource(owner: self, format: fmt)
        sourceStream = CMIOExtensionStream(localizedName: "PhoneCam Video",
                                           streamID: UUID(uuidString: "6F3C1A52-2B7E-4C11-9D0A-50484F4E4501")!,
                                           direction: .source, clockType: .hostTime, source: sourceSrc)
        sinkStream = CMIOExtensionStream(localizedName: "PhoneCam Sink",
                                         streamID: UUID(uuidString: "6F3C1A52-2B7E-4C11-9D0A-50484F4E4502")!,
                                         direction: .sink, clockType: .hostTime, source: sinkSrc)
        try? device.addStream(sourceStream)
        try? device.addStream(sinkStream)
    }

    // MARK: device properties
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel, kInUseProperty] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeWireless }
        if properties.contains(.deviceModel) { p.model = "PhoneCam" }
        if properties.contains(kInUseProperty) {
            p.setPropertyState(CMIOExtensionPropertyState(value: (sourceRunning ? "1" : "0") as NSString), forProperty: kInUseProperty)
        }
        return p
    }
    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: source side
    func startSource() {
        queue.async {
            self.sourceRunning = true
            self.notifyInUse()
            self.consume()
            os_log("source start", log: log)
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(200), leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.sendPlaceholderIfIdle() }
            t.resume()
            self.placeholderTimer = t
        }
    }
    func stopSource() {
        queue.async {
            self.sourceRunning = false
            self.notifyInUse()
            self.placeholderTimer?.cancel(); self.placeholderTimer = nil
            os_log("source stop", log: log)
        }
    }
    private func notifyInUse() {
        device.notifyPropertiesChanged([kInUseProperty: CMIOExtensionPropertyState(value: (sourceRunning ? "1" : "0") as NSString as AnyObject)])
    }
    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    private func send(_ pb: CVPixelBuffer) {
        var fd: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return }
        let t = now()
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: kFPS),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                 formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb)
        sent += 1
        if st != noErr || sent % 150 == 1 {
            os_log("send #%{public}d status %{public}d %{public}dx%{public}d fmt %{public}u surface %{public}d", log: log,
                   sent, st, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), CVPixelBufferGetPixelFormatType(pb),
                   CVPixelBufferGetIOSurface(pb) != nil ? 1 : 0)
        }
        if let sb { sourceStream.send(sb, discontinuity: [], hostTimeInNanoseconds: t) }
    }

    private func sendPlaceholderIfIdle() {
        guard sourceRunning, now() &- lastFrameNs > 400_000_000 else { return }
        if placeholder == nil {
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, Int(kWidth), Int(kHeight),
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
            if let pb {
                CVPixelBufferLockBaseAddress(pb, [])
                memset(CVPixelBufferGetBaseAddressOfPlane(pb, 0), 60, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * Int(kHeight))
                memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * Int(kHeight) / 2)
                CVPixelBufferUnlockBaseAddress(pb, [])
            }
            placeholder = pb
        }
        if let pb = placeholder { send(pb) }
    }

    // MARK: sink side
    func startSink() {
        queue.async { self.sinkRunning = true; os_log("sink start", log: log); self.consume() }
    }
    func stopSink() { queue.async { self.sinkRunning = false; self.sinkClient = nil; os_log("sink stop", log: log) } }

    private var consuming = false
    /// Pulls frames from the app only while some app reads the camera; otherwise the app's
    /// queue fills up and the app drops frames itself (no polling, no wakeups).
    private func consume() {
        guard !consuming, sinkRunning, sourceRunning, let client = sinkClient else { return }
        consuming = true
        sinkStream.consumeSampleBuffer(from: client) { [weak self] sb, seq, _, hasMore, _ in
            guard let self else { return }
            self.queue.async {
                self.consuming = false
                if let sb {
                    if self.sourceRunning, let pb = CMSampleBufferGetImageBuffer(sb) {
                        self.lastFrameNs = self.now()
                        self.send(pb)
                    }
                    let out = CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: self.now())
                    self.sinkStream.notifyScheduledOutputChanged(out)
                    self.consume()
                } else {
                    // Queue empty: try again shortly (frames arrive every ~33 ms).
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(10)) { self.consume() }
                }
            }
        }
    }
}

final class SourceStreamSource: NSObject, CMIOExtensionStreamSource {
    unowned let owner: DeviceSource
    let formats: [CMIOExtensionStreamFormat]
    init(owner: DeviceSource, format: CMIOExtensionStreamFormat) { self.owner = owner; formats = [format] }
    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: kFPS) }
        return p
    }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { owner.startSource() }
    func stopStream() throws { owner.stopSource() }
}

final class SinkStreamSource: NSObject, CMIOExtensionStreamSource {
    unowned let owner: DeviceSource
    let formats: [CMIOExtensionStreamFormat]
    init(owner: DeviceSource, format: CMIOExtensionStreamFormat) { self.owner = owner; formats = [format] }
    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: kFPS) }
        if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 2 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
        return p
    }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        owner.queue.sync { owner.sinkClient = client }
        return true
    }
    func startStream() throws { owner.startSink() }
    func stopStream() throws { owner.stopSink() }
}

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: DeviceSource!
    override init() {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: nil)
        deviceSource = DeviceSource(localizedName: "PhoneCam")
        try? provider.addDevice(deviceSource.device)
    }
    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "PhoneCam" }
        return p
    }
    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

let providerSource = ProviderSource()
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
