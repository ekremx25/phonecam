// Audio bridge between the phone and the PhoneCam audio driver.
//   phone mic (s16 mono 48 kHz) -> ring -> AUHAL output on "PhoneCam Mikrofon"
//   AUHAL input on "PhoneCam Hoparlör" -> s16 mono 48 kHz -> phone loudspeaker
import Foundation
import CoreAudio
import AudioToolbox

let kMicUID = "PhoneCamMic_UID", kSpkUID = "PhoneCamSpeaker_UID"

func audioDevice(uid: String) -> AudioObjectID? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return nil }
    for id in ids {
        var u = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var s: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioObjectGetPropertyData(id, &u, 0, nil, &sz, &s) == noErr, let s, (s.takeRetainedValue() as String) == uid { return id }
    }
    return nil
}

/// "1" while an app other than PhoneCam uses the device (driver custom property 'pcac').
func audioDeviceActive(_ id: AudioObjectID) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: 0x70636163 /* 'pcac' */, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &s) == noErr, let s else { return false }
    return (s.takeRetainedValue() as String) == "1"
}

/// Single-producer single-consumer ring of mono Int16 samples.
final class SampleRing {
    private var buf: [Int16]
    private var r = 0, w = 0
    private let lock = NSLock()
    init(capacity: Int) { buf = [Int16](repeating: 0, count: capacity) }
    var count: Int { lock.lock(); defer { lock.unlock() }; return (w - r + buf.count) % buf.count }
    func write(_ p: UnsafeBufferPointer<Int16>) {
        lock.lock(); defer { lock.unlock() }
        for s in p {
            buf[w] = s; w = (w + 1) % buf.count
            if w == r { r = (r + 1) % buf.count }   // overflow: drop oldest
        }
    }
    func read(_ n: Int, into out: UnsafeMutablePointer<Int16>) -> Int {
        lock.lock(); defer { lock.unlock() }
        let avail = (w - r + buf.count) % buf.count
        let k = min(n, avail)
        for i in 0..<k { out[i] = buf[r]; r = (r + 1) % buf.count }
        return k
    }
    func drop(keeping keep: Int) {
        lock.lock(); defer { lock.unlock() }
        let avail = (w - r + buf.count) % buf.count
        if avail > keep { r = (r + avail - keep) % buf.count }
    }
    func clear() { lock.lock(); r = 0; w = 0; lock.unlock() }
}

final class AudioBridge {
    let micRing = SampleRing(capacity: 48000)       // 1 s
    private var micUnit: AudioUnit?, spkUnit: AudioUnit?
    private var micPrimed = false
    var sendToPhone: ((Data) -> Void)?
    private var spkScratch = [Float](repeating: 0, count: 8192)
    private var spkOut = [Int16](); 

    static func format() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    }

    private func makeUnit(device: AudioObjectID, input: Bool) -> AudioUnit? {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }
        var u: AudioUnit?
        guard AudioComponentInstanceNew(comp, &u) == noErr, let u else { return nil }
        var one: UInt32 = 1, zero: UInt32 = 0
        if input {
            AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
            AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)
        }
        var dev = device
        var st = AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4)
        var f = Self.format()
        st |= AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, input ? kAudioUnitScope_Output : kAudioUnitScope_Input,
                                   input ? 1 : 0, &f, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        let proc: AURenderCallback = input ? spkInputProc : micRenderProc
        var cb = AURenderCallbackStruct(inputProc: proc, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        st |= AudioUnitSetProperty(u, input ? kAudioOutputUnitProperty_SetInputCallback : kAudioUnitProperty_SetRenderCallback,
                                   kAudioUnitScope_Global, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        st |= AudioUnitInitialize(u)
        if st != noErr { L("audio unit setup failed \(st)"); AudioComponentInstanceDispose(u); return nil }
        return u
    }

    // Mic: phone -> virtual microphone
    func startMic() {
        guard micUnit == nil, let dev = audioDevice(uid: kMicUID) else { return }
        micRing.clear(); micPrimed = false
        micUnit = makeUnit(device: dev, input: false)
        if let u = micUnit { AudioOutputUnitStart(u); L("mic bridge on") }
    }
    func stopMic() {
        guard let u = micUnit else { return }
        AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); micUnit = nil; L("mic bridge off")
    }
    func phoneMic(_ d: Data) {
        d.withUnsafeBytes { micRing.write($0.bindMemory(to: Int16.self)) }
        micRing.drop(keeping: 48000 * 150 / 1000)   // cap latency at 150 ms
    }
    fileprivate func renderMic(_ frames: Int, _ out: UnsafeMutablePointer<Float>) {
        // Wait for ~40 ms of audio before playing, to ride out Wi-Fi jitter.
        if !micPrimed { if micRing.count < 48000 * 40 / 1000 { memset(out, 0, frames * 8); return }; micPrimed = true }
        let tmp = UnsafeMutablePointer<Int16>.allocate(capacity: frames); defer { tmp.deallocate() }
        let got = micRing.read(frames, into: tmp)
        if got < frames { micPrimed = false }
        for i in 0..<frames {
            let v = i < got ? Float(tmp[i]) / 32768 : 0
            out[2*i] = v; out[2*i+1] = v
        }
    }

    // Speaker: virtual loudspeaker -> phone
    func startSpeaker() {
        guard spkUnit == nil, let dev = audioDevice(uid: kSpkUID) else { return }
        spkUnit = makeUnit(device: dev, input: true)
        if let u = spkUnit { AudioOutputUnitStart(u); L("speaker bridge on") }
    }
    func stopSpeaker() {
        guard let u = spkUnit else { return }
        AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); spkUnit = nil; L("speaker bridge off")
    }
    fileprivate func captureSpeaker(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) {
        guard let u = spkUnit, Int(frames) * 2 <= spkScratch.count else { return }
        spkScratch.withUnsafeMutableBufferPointer { p in
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: frames * 8, mData: p.baseAddress))
            guard AudioUnitRender(u, flags, ts, 1, frames, &abl) == noErr else { return }
            var d = Data(count: Int(frames) * 2)
            d.withUnsafeMutableBytes { raw in
                let o = raw.bindMemory(to: Int16.self)
                for i in 0..<Int(frames) {
                    let v = max(-1, min(1, (p[2*i] + p[2*i+1]) * 0.5))
                    o[i] = Int16(v * 32767)
                }
            }
            sendToPhone?(d)
        }
    }
}

private func micRenderProc(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                           _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                           _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let me = Unmanaged<AudioBridge>.fromOpaque(ref).takeUnretainedValue()
    guard let io, let data = io.pointee.mBuffers.mData else { return noErr }
    me.renderMic(Int(frames), data.assumingMemoryBound(to: Float.self))
    return noErr
}
private func spkInputProc(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                          _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                          _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<AudioBridge>.fromOpaque(ref).takeUnretainedValue().captureSpeaker(flags, ts, frames)
    return noErr
}
