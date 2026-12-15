#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <stdatomic.h>

// Keep PCM ahead of the renderer's deadlines, including after a seek or route change.
static const int32_t ChunkMilliseconds = 20;
static const int32_t PrerollMilliseconds = 240;
static const int32_t QueueMilliseconds = 400;

@interface YTMSpatialRenderer : NSObject {
@public
    AVSampleBufferAudioRenderer *renderer;
    AVSampleBufferRenderSynchronizer *clock;
    CMAudioFormatDescriptionRef format;
    int32_t sampleRate;
    int64_t nextFrame;
    BOOL started;
    atomic_bool needsFlush;
    id flushObserver;
    id configurationObserver;
}
@end

@implementation YTMSpatialRenderer
- (void)dealloc {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (flushObserver) [center removeObserver:flushObserver];
    if (configurationObserver) [center removeObserver:configurationObserver];
    if (format) CFRelease(format);
}
@end

static NSString *DefaultBluetoothOutputUID(void) {
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device) ||
        device == kAudioObjectUnknown) return nil;

    address.mSelector = kAudioDevicePropertyTransportType;
    UInt32 transport = 0;
    size = sizeof(transport);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &transport) ||
        (transport != kAudioDeviceTransportTypeBluetooth &&
         transport != kAudioDeviceTransportTypeBluetoothLE)) return nil;

    address.mSelector = kAudioDevicePropertyDeviceUID;
    CFStringRef uid = NULL;
    size = sizeof(uid);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &uid)) return nil;
    return CFBridgingRelease(uid);
}

static OSStatus CreateStereoFormat(int32_t rate, CMAudioFormatDescriptionRef *format) {
    AudioStreamBasicDescription pcm = {
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 2 * sizeof(float),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2 * sizeof(float),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 8 * sizeof(float)
    };
    AudioChannelLayout layout = { .mChannelLayoutTag = kAudioChannelLayoutTag_Stereo };
    return CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &pcm,
        offsetof(AudioChannelLayout, mChannelDescriptions), &layout, 0, NULL, NULL, format);
}

static CMSampleBufferRef CreateStereoBuffer(CMAudioFormatDescriptionRef format, const float *samples,
                                            uint32_t frames, CMTime timestamp) {
    size_t bytes = (size_t)frames * 2 * sizeof(float);
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef buffer = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes,
        kCFAllocatorDefault, NULL, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (!status) status = CMBlockBufferReplaceDataBytes(samples, block, 0, bytes);
    if (!status) status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, block, format, frames, timestamp, NULL, &buffer);
    if (block) CFRelease(block);
    return status ? NULL : buffer;
}

void *ytm_spatial_open(int32_t sampleRate) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            NSString *uid = DefaultBluetoothOutputUID();
            if (!uid || sampleRate < 1000) return NULL;

            YTMSpatialRenderer *output = [YTMSpatialRenderer new];
            atomic_init(&output->needsFlush, false);
            output->sampleRate = sampleRate;
            if (CreateStereoFormat(sampleRate, &output->format)) return NULL;

            output->renderer = [AVSampleBufferAudioRenderer new];
            output->clock = [AVSampleBufferRenderSynchronizer new];
            if (!output->renderer || !output->clock) return NULL;

            output->renderer.allowedAudioSpatializationFormats = AVAudioSpatializationFormatMonoAndStereo;
            output->renderer.audioOutputDeviceUniqueID = uid;
            output->clock.delaysRateChangeUntilHasSufficientMediaData = YES;
            [output->clock addRenderer:output->renderer];

            __weak YTMSpatialRenderer *weakOutput = output;
            void (^markFlush)(NSNotification *) = ^(NSNotification *notification) {
                (void)notification;
                YTMSpatialRenderer *liveOutput = weakOutput;
                if (liveOutput) atomic_store(&liveOutput->needsFlush, true);
            };
            NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
            output->flushObserver = [center addObserverForName:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
                object:output->renderer queue:nil usingBlock:markFlush];
            output->configurationObserver = [center addObserverForName:AVSampleBufferAudioRendererOutputConfigurationDidChangeNotification
                object:output->renderer queue:nil usingBlock:markFlush];
            return (__bridge_retained void *)output;
        }
        return NULL;
    }
}

static int64_t CurrentFrame(YTMSpatialRenderer *output) {
    CMTime now = output->clock.currentTime;
    if (!CMTIME_IS_NUMERIC(now)) return 0;
    return CMTimeConvertScale(now, output->sampleRate, kCMTimeRoundingMethod_RoundTowardZero).value;
}

static void Flush(YTMSpatialRenderer *output) {
    [output->clock setRate:0.0 time:kCMTimeZero];
    [output->renderer flush];
    output->nextFrame = 0;
    output->started = NO;
}

void ytm_spatial_flush(void *handle) {
    @autoreleasepool {
        YTMSpatialRenderer *output = (__bridge YTMSpatialRenderer *)handle;
        atomic_exchange(&output->needsFlush, false);
        Flush(output);
    }
}

// Returns -1 on a terminal error, 0 when enough is queued, or one PCM chunk in frames.
int32_t ytm_spatial_capacity(void *handle) {
    @autoreleasepool {
        YTMSpatialRenderer *output = (__bridge YTMSpatialRenderer *)handle;
        if (output->renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            NSLog(@"ytm-rs spatial renderer: %@", output->renderer.error);
            return -1;
        }
        int64_t now = output->started ? CurrentFrame(output) : 0;
        BOOL needsFlush = atomic_exchange(&output->needsFlush, false);
        if (output->started && (needsFlush || output->nextFrame <= now)) {
            Flush(output);
            now = 0;
        }
        if (!output->renderer.readyForMoreMediaData) return 0;

        int32_t chunk = output->sampleRate * ChunkMilliseconds / 1000;
        int64_t queueLimit = (int64_t)output->sampleRate * QueueMilliseconds / 1000;
        return output->nextFrame - now + chunk <= queueLimit ? chunk : 0;
    }
}

bool ytm_spatial_enqueue(void *handle, const float *samples, uint32_t frames) {
    @autoreleasepool {
        YTMSpatialRenderer *output = (__bridge YTMSpatialRenderer *)handle;
        CMSampleBufferRef buffer = CreateStereoBuffer(output->format, samples, frames,
            CMTimeMake(output->nextFrame, output->sampleRate));
        if (!buffer) return false;

        [output->renderer enqueueSampleBuffer:buffer];
        CFRelease(buffer);
        output->nextFrame += frames;
        int64_t preroll = (int64_t)output->sampleRate * PrerollMilliseconds / 1000;
        if (!output->started && output->nextFrame >= preroll) {
            [output->clock setRate:1.0 time:kCMTimeZero];
            output->started = YES;
        }
        return true;
    }
}

void ytm_spatial_close(void *handle) {
    @autoreleasepool {
        YTMSpatialRenderer *output = (__bridge_transfer YTMSpatialRenderer *)handle;
        [output->clock setRate:0.0 time:kCMTimeInvalid];
        [output->renderer flush];
    }
}
