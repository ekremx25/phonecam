// PhoneCam audio: an AudioServerPlugIn with two loopback devices.
//   "PhoneCam Mikrofon": PhoneCam.app plays the phone's microphone into its output side,
//                         Telegram/Zoom read it from its input side.
//   "PhoneCam Hoparlör": Telegram/Zoom play into its output side, PhoneCam.app reads its
//                         input side and sends the sound to the phone's loudspeaker.
// Each device keeps a ring buffer indexed by sample time. A custom property 'pcac'
// ("1"/"0") tells PhoneCam.app whether another app is using the device right now.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>

#define kPlugIn          kAudioObjectPlugInObject   // 1
#define kSampleRate      48000.0
#define kChannels        2
#define kRingFrames      16384
#define kZeroPeriod      16384
#define kCustomActive    'pcac'
#define kNumDevices      2

typedef struct {
    AudioObjectID dev, inStream, outStream;
    const char *name, *uid;
    int isMic;                       // 1: mic device (app writes), 0: speaker device (app reads)
    float ring[kRingFrames * kChannels];
    Float64 lastWriteEnd;            // sample time just after the last written frame
    _Atomic UInt64 lastClientIO;     // host time of the last IO by a non-PhoneCam client
    UInt32 ioCount;
    UInt64 anchorHost, numStamps;
    pid_t clientPids[64]; UInt32 clientIDs[64]; int nClients;
    pthread_mutex_t lock;
    CFStringRef cfName, cfUID;
} Dev;

static Dev gDevs[kNumDevices] = {
    { 2, 3, 4, "PhoneCam Mikrofon", "PhoneCamMic_UID", 1 },
    { 5, 6, 7, "PhoneCam Hoparl\xC3\xB6r", "PhoneCamSpeaker_UID", 0 },
};
static AudioServerPlugInHostRef gHost;
static __thread int gSizing;   // set while GetSize probes GetData: don't hand out references
static UInt32 gRef = 1;
static Float64 gTicksPerFrame;
static pid_t gAppPid = -1;          // PhoneCam.app's pid (its IO is not "another app")

static Dev *devFor(AudioObjectID o) {
    for (int i = 0; i < kNumDevices; i++)
        if (gDevs[i].dev == o || gDevs[i].inStream == o || gDevs[i].outStream == o) return &gDevs[i];
    return NULL;
}
static int isStream(AudioObjectID o) { Dev *d = devFor(o); return d && o != d->dev; }
static int isInputStream(AudioObjectID o) { Dev *d = devFor(o); return d && o == d->inStream; }

static AudioStreamBasicDescription fmt(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kSampleRate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * kChannels; f.mFramesPerPacket = 1; f.mBytesPerFrame = 4 * kChannels;
    f.mChannelsPerFrame = kChannels; f.mBitsPerChannel = 32;
    return f;
}

// ---- COM boilerplate ------------------------------------------------------
static HRESULT QueryInterface(void *, REFIID, LPVOID *);
static ULONG AddRef(void *); static ULONG Release(void *);
static OSStatus Initialize(AudioServerPlugInDriverRef, AudioServerPlugInHostRef);
static OSStatus CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus PerformConfig(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *) { return 0; }
static OSStatus AbortConfig(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *) { return 0; }
static Boolean HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
static OSStatus IsSettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
static OSStatus GetSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
static OSStatus GetData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
static OSStatus SetData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
static OSStatus StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
static OSStatus WillDoIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
static OSStatus BeginIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *) { return 0; }
static OSStatus DoIO(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
static OSStatus EndIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *) { return 0; }

static AudioServerPlugInDriverInterface gIface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice,
    AddDeviceClient, RemoveDeviceClient, PerformConfig, AbortConfig,
    HasProperty, IsSettable, GetSize, GetData, SetData,
    StartIO, StopIO, GetZeroTimeStamp, WillDoIO, BeginIO, DoIO, EndIO
};
static AudioServerPlugInDriverInterface *gIfacePtr = &gIface;
static AudioServerPlugInDriverRef gDriver = &gIfacePtr;

void *PhoneCamAudio_Create(CFAllocatorRef alloc, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriver;
}
static HRESULT QueryInterface(void *drv, REFIID iid, LPVOID *out) {
    CFUUIDRef u = CFUUIDCreateFromUUIDBytes(NULL, iid);
    HRESULT r = E_NOINTERFACE;
    if (CFEqual(u, IUnknownUUID) || CFEqual(u, kAudioServerPlugInDriverInterfaceUUID)) { gRef++; *out = gDriver; r = S_OK; }
    CFRelease(u);
    return r;
}
static ULONG AddRef(void *d) { return ++gRef; }
static ULONG Release(void *d) { return gRef > 0 ? --gRef : 0; }

static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    gHost = host;
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    gTicksPerFrame = ((Float64)tb.denom / (Float64)tb.numer * 1e9) / kSampleRate;
    for (int i = 0; i < kNumDevices; i++) {
        pthread_mutex_init(&gDevs[i].lock, NULL);
        gDevs[i].cfName = CFStringCreateWithCString(NULL, gDevs[i].name, kCFStringEncodingUTF8);
        gDevs[i].cfUID = CFStringCreateWithCString(NULL, gDevs[i].uid, kCFStringEncodingUTF8);
    }
    return 0;
}

static int clientIsApp(const AudioServerPlugInClientInfo *ci) {
    if (!ci || !ci->mBundleID) return 0;
    return CFStringCompare(ci->mBundleID, CFSTR("com.phonecam.app"), 0) == kCFCompareEqualTo;
}
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef dr, AudioObjectID o, const AudioServerPlugInClientInfo *ci) {
    Dev *d = devFor(o); if (!d) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&d->lock);
    if (d->nClients < 64) { d->clientIDs[d->nClients] = ci->mClientID; d->clientPids[d->nClients] = ci->mProcessID; d->nClients++; }
    if (clientIsApp(ci)) gAppPid = ci->mProcessID;
    pthread_mutex_unlock(&d->lock);
    return 0;
}
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef dr, AudioObjectID o, const AudioServerPlugInClientInfo *ci) {
    Dev *d = devFor(o); if (!d) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&d->lock);
    for (int i = 0; i < d->nClients; i++) if (d->clientIDs[i] == ci->mClientID) {
        d->clientIDs[i] = d->clientIDs[d->nClients-1]; d->clientPids[i] = d->clientPids[d->nClients-1]; d->nClients--; break; }
    pthread_mutex_unlock(&d->lock);
    return 0;
}
static pid_t pidOf(Dev *d, UInt32 client) {
    for (int i = 0; i < d->nClients; i++) if (d->clientIDs[i] == client) return d->clientPids[i];
    return -1;
}

// ---- properties -------------------------------------------------------------
#define S(x) (sizeof(x))
static Boolean HasProperty(AudioServerPlugInDriverRef dr, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a) {
    UInt32 size = 0;
    return GetSize(dr, o, pid, a, 0, NULL, &size) == 0;
}
static OSStatus IsSettable(AudioServerPlugInDriverRef dr, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    *out = 0;
    if (isStream(o) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) *out = 1;
    if (o != kPlugIn && !isStream(o) && a->mSelector == kAudioDevicePropertyNominalSampleRate) *out = 1;
    return 0;
}
static OSStatus SetData(AudioServerPlugInDriverRef dr, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    return 0; // single fixed format: accept and ignore
}

static OSStatus GetSize(AudioServerPlugInDriverRef dr, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    UInt32 buf[64]; UInt32 used = 0;
    // Reuse GetData with a scratch buffer to learn the size.
    gSizing = 1;
    OSStatus r = GetData(dr, o, pid, a, qs, q, sizeof(buf), &used, buf);
    gSizing = 0;
    if (r == 0) *out = used;
    return r;
}

static OSStatus putStr(CFStringRef s, UInt32 in, UInt32 *used, void *out) {
    if (in < S(CFStringRef)) return kAudioHardwareBadPropertySizeError;
    *(CFStringRef *)out = gSizing ? s : (CFStringRef)CFRetain(s); *used = S(CFStringRef); return 0;
}
static OSStatus putU32(UInt32 v, UInt32 in, UInt32 *used, void *out) {
    if (in < 4) return kAudioHardwareBadPropertySizeError;
    *(UInt32 *)out = v; *used = 4; return 0;
}
static OSStatus putIDs(const AudioObjectID *ids, UInt32 n, UInt32 in, UInt32 *used, void *out) {
    UInt32 k = in / S(AudioObjectID); if (k > n) k = n;
    memcpy(out, ids, k * S(AudioObjectID)); *used = k * S(AudioObjectID); return 0;
}

static OSStatus GetData(AudioServerPlugInDriverRef dr, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 in, UInt32 *used, void *out) {
    UInt32 sel = a->mSelector;
    if (o == kPlugIn) {
        switch (sel) {
        case kAudioObjectPropertyBaseClass: return putU32(kAudioObjectClassID, in, used, out);
        case kAudioObjectPropertyClass: return putU32(kAudioPlugInClassID, in, used, out);
        case kAudioObjectPropertyOwner: return putU32(kAudioObjectUnknown, in, used, out);
        case kAudioObjectPropertyManufacturer: return putStr(CFSTR("PhoneCam"), in, used, out);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: { AudioObjectID ids[2] = { gDevs[0].dev, gDevs[1].dev }; return putIDs(ids, 2, in, used, out); }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (in < 4) return kAudioHardwareBadPropertySizeError;
            AudioObjectID r = kAudioObjectUnknown;
            if (qs == S(CFStringRef) && q) for (int i = 0; i < kNumDevices; i++)
                if (CFEqual(*(CFStringRef *)q, gDevs[i].cfUID)) r = gDevs[i].dev;
            *(AudioObjectID *)out = r; *used = 4; return 0;
        }
        case kAudioPlugInPropertyResourceBundle: return putStr(CFSTR(""), in, used, out);
        }
        return kAudioHardwareUnknownPropertyError;
    }
    Dev *d = devFor(o);
    if (!d) return kAudioHardwareBadObjectError;
    if (o == d->dev) {
        switch (sel) {
        case kAudioObjectPropertyBaseClass: return putU32(kAudioObjectClassID, in, used, out);
        case kAudioObjectPropertyClass: return putU32(kAudioDeviceClassID, in, used, out);
        case kAudioObjectPropertyOwner: return putU32(kPlugIn, in, used, out);
        case kAudioObjectPropertyName: return putStr(d->cfName, in, used, out);
        case kAudioObjectPropertyManufacturer: return putStr(CFSTR("PhoneCam"), in, used, out);
        case kAudioDevicePropertyDeviceUID: return putStr(d->cfUID, in, used, out);
        case kAudioDevicePropertyModelUID: return putStr(CFSTR("PhoneCamAudio_Model"), in, used, out);
        case kAudioDevicePropertyTransportType: return putU32(kAudioDeviceTransportTypeVirtual, in, used, out);
        case kAudioDevicePropertyRelatedDevices: { AudioObjectID id = d->dev; return putIDs(&id, 1, in, used, out); }
        case kAudioDevicePropertyClockDomain: return putU32(0, in, used, out);
        case kAudioDevicePropertyDeviceIsAlive: return putU32(1, in, used, out);
        case kAudioDevicePropertyDeviceIsRunning: return putU32(d->ioCount > 0, in, used, out);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            // Mic device: may be default input. Speaker device: may be default output.
            return putU32(a->mScope == kAudioObjectPropertyScopeInput ? d->isMic : !d->isMic, in, used, out);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return putU32(0, in, used, out);
        case kAudioDevicePropertyLatency: return putU32(0, in, used, out);
        case kAudioDevicePropertySafetyOffset: return putU32(0, in, used, out);
        case kAudioDevicePropertyClockIsStable: return putU32(1, in, used, out);
        case kAudioDevicePropertyIsHidden: return putU32(0, in, used, out);
        case kAudioDevicePropertyZeroTimeStampPeriod: return putU32(kZeroPeriod, in, used, out);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[2]; UInt32 n = 0;
            if (a->mScope != kAudioObjectPropertyScopeOutput) ids[n++] = d->inStream;
            if (a->mScope != kAudioObjectPropertyScopeInput) ids[n++] = d->outStream;
            return putIDs(ids, n, in, used, out);
        }
        case kAudioObjectPropertyControlList: *used = 0; return 0;
        case kAudioDevicePropertyNominalSampleRate: {
            if (in < 8) return kAudioHardwareBadPropertySizeError;
            *(Float64 *)out = kSampleRate; *used = 8; return 0;
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (in < S(AudioValueRange)) { *used = 0; return 0; }
            AudioValueRange r = { kSampleRate, kSampleRate }; *(AudioValueRange *)out = r; *used = S(r); return 0;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (in < 8) return kAudioHardwareBadPropertySizeError;
            ((UInt32 *)out)[0] = 1; ((UInt32 *)out)[1] = 2; *used = 8; return 0;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 sz = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * S(AudioChannelDescription));
            if (in < sz) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *l = out; memset(l, 0, sz);
            l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions; l->mNumberChannelDescriptions = kChannels;
            l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            l->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *used = sz; return 0;
        }
        case kAudioObjectPropertyCustomPropertyInfoList: {
            if (in < S(AudioServerPlugInCustomPropertyInfo)) { *used = 0; return 0; }
            AudioServerPlugInCustomPropertyInfo *ci = out;
            ci->mSelector = kCustomActive; ci->mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFString;
            ci->mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            *used = S(*ci); return 0;
        }
        case kCustomActive: {
            UInt64 last = atomic_load(&d->lastClientIO);
            int active = last && (mach_absolute_time() - last) < (UInt64)(gTicksPerFrame * kSampleRate * 0.5);
            return putStr(active ? CFSTR("1") : CFSTR("0"), in, used, out);
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }
    // stream
    int input = isInputStream(o);
    switch (sel) {
    case kAudioObjectPropertyBaseClass: return putU32(kAudioObjectClassID, in, used, out);
    case kAudioObjectPropertyClass: return putU32(kAudioStreamClassID, in, used, out);
    case kAudioObjectPropertyOwner: return putU32(d->dev, in, used, out);
    case kAudioObjectPropertyOwnedObjects: *used = 0; return 0;
    case kAudioObjectPropertyName: return putStr(input ? CFSTR("Input") : CFSTR("Output"), in, used, out);
    case kAudioStreamPropertyIsActive: return putU32(1, in, used, out);
    case kAudioStreamPropertyDirection: return putU32(input ? 1 : 0, in, used, out);
    case kAudioStreamPropertyTerminalType:
        return putU32(input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker, in, used, out);
    case kAudioStreamPropertyStartingChannel: return putU32(1, in, used, out);
    case kAudioStreamPropertyLatency: return putU32(0, in, used, out);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: {
        if (in < S(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        *(AudioStreamBasicDescription *)out = fmt(); *used = S(AudioStreamBasicDescription); return 0;
    }
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        if (in < S(AudioStreamRangedDescription)) { *used = 0; return 0; }
        AudioStreamRangedDescription r; r.mFormat = fmt(); r.mSampleRateRange.mMinimum = r.mSampleRateRange.mMaximum = kSampleRate;
        *(AudioStreamRangedDescription *)out = r; *used = S(r); return 0;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---- IO -----------------------------------------------------------------------
static OSStatus StartIO(AudioServerPlugInDriverRef dr, AudioObjectID o, UInt32 client) {
    Dev *d = devFor(o); if (!d) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&d->lock);
    if (d->ioCount++ == 0) {
        d->anchorHost = mach_absolute_time(); d->numStamps = 0;
        memset(d->ring, 0, sizeof(d->ring)); d->lastWriteEnd = 0;
    }
    pthread_mutex_unlock(&d->lock);
    return 0;
}
static OSStatus StopIO(AudioServerPlugInDriverRef dr, AudioObjectID o, UInt32 client) {
    Dev *d = devFor(o); if (!d) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&d->lock);
    if (d->ioCount > 0) d->ioCount--;
    pthread_mutex_unlock(&d->lock);
    return 0;
}
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef dr, AudioObjectID o, UInt32 client, Float64 *st, UInt64 *ht, UInt64 *seed) {
    Dev *d = devFor(o); if (!d) return kAudioHardwareBadObjectError;
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gTicksPerFrame * kZeroPeriod;
    UInt64 next = d->anchorHost + (UInt64)((d->numStamps + 1) * ticksPerRing);
    if (next <= now) d->numStamps++;
    *st = (Float64)(d->numStamps * kZeroPeriod);
    *ht = d->anchorHost + (UInt64)(d->numStamps * ticksPerRing);
    *seed = 1;
    return 0;
}
static OSStatus WillDoIO(AudioServerPlugInDriverRef dr, AudioObjectID o, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    *will = (op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix);
    *inPlace = 1;
    return 0;
}
static OSStatus DoIO(AudioServerPlugInDriverRef dr, AudioObjectID o, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames,
                     const AudioServerPlugInIOCycleInfo *cy, void *main, void *second) {
    Dev *d = devFor(o); if (!d || !main) return 0;
    float *buf = main;
    // "Another app is using this device": the mic device is read by someone other than
    // PhoneCam.app, or the speaker device gets sound written by someone else.
    if ((d->isMic && op == kAudioServerPlugInIOOperationReadInput) || (!d->isMic && op == kAudioServerPlugInIOOperationWriteMix)) {
        if (pidOf(d, client) != gAppPid) atomic_store(&d->lastClientIO, mach_absolute_time());
    }
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        Float64 t = cy->mOutputTime.mSampleTime;
        for (UInt32 i = 0; i < frames; i++) {
            UInt64 idx = ((UInt64)(t + i) % kRingFrames) * kChannels;
            for (int c = 0; c < kChannels; c++) d->ring[idx + c] = buf[i * kChannels + c];
        }
        d->lastWriteEnd = t + frames;
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        Float64 t = cy->mInputTime.mSampleTime, end = d->lastWriteEnd;
        for (UInt32 i = 0; i < frames; i++) {
            Float64 ft = t + i;
            if (ft < end && ft >= end - kRingFrames / 2) {
                UInt64 idx = ((UInt64)ft % kRingFrames) * kChannels;
                for (int c = 0; c < kChannels; c++) buf[i * kChannels + c] = d->ring[idx + c];
            } else for (int c = 0; c < kChannels; c++) buf[i * kChannels + c] = 0;
        }
    }
    return 0;
}
