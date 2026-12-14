#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dlfcn.h>
#import "common.h"

bool RDCanCaptureHDR(void) {
#if defined(__arm64__) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
    if (@available(macOS 15, *)) return true;
#endif
    return false;
}

bool RDDisplayHDR(uint32_t display) {
    // The same per-display mode check as the virtual display agent. SCK can
    // produce PQ even for an SDR desktop, so the pixel format alone is not enough.
    static bool (*enabled)(uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *framework = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY | RTLD_LOCAL);
        if (framework) enabled = dlsym(framework, "CoreDisplay_Display_IsHDRModeEnabled");
    });
    return enabled && CGDisplayIsActive(display) && enabled(display);
}

// Keep the four-byte HEVC NAL sizes used by VideoToolbox. Sync samples
// additionally carry their VPS/SPS/PPS, so refreshes need no out-of-band state.
static NSData *RDHEVCPacket(CMSampleBufferRef sample, bool *key) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!block) return nil;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    *key = ![attachments.firstObject[(__bridge id)kCMSampleAttachmentKey_NotSync] boolValue];
    NSMutableData *packet = [NSMutableData data];
    if (*key) {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
        size_t count = 0;
        int header = 0;
        if (!format || CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, NULL, NULL, &count, &header)
            || count != 3 || header != 4) return nil;
        for (size_t i = 0; i < count; i++) {
            const uint8_t *nal;
            size_t size;
            if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &nal, &size, NULL, NULL)
                || size < 2 || size > UINT16_MAX || ((nal[0] >> 1) & 63) != 32 + i) return nil;
            uint32_t length = CFSwapInt32HostToBig((uint32_t)size);
            [packet appendBytes:&length length:4];
            [packet appendBytes:nal length:size];
        }
    }
    size_t offset = packet.length, length = CMBlockBufferGetDataLength(block);
    if (length == 0 || length > 16 * 1024 * 1024 - offset) return nil;
    packet.length = offset + length;
    if (CMBlockBufferCopyDataBytes(block, 0, length, (uint8_t *)packet.mutableBytes + offset)) return nil;
    return packet;
}

@interface RDHDRCapture : NSObject <SCStreamOutput, SCStreamDelegate> {
    VTCompressionSessionRef _encoder;
    SCStream *_stream;
    id _pending;
    NSData *_packet;
    int32_t _bitrate;
    int32_t _width, _height;
    BOOL _stopped;
}
@end

@implementation RDHDRCapture
- (void)dealloc {
    if (_encoder) {
        VTCompressionSessionInvalidate(_encoder);
        CFRelease(_encoder);
    }
}

- (BOOL)prepareWidth:(int32_t)width height:(int32_t)height bitrate:(int32_t)bitrate fps:(int32_t)fps {
    if (!RDValidSize(width, height)) return NO;
    NSDictionary *spec = @{(__bridge id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES};
    NSDictionary *input = @{(__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)};
    if (VTCompressionSessionCreate(NULL, width, height, kCMVideoCodecType_HEVC,
        (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)input, NULL, NULL, NULL, &_encoder)) return NO;
    NSDictionary *properties = @{
        (__bridge id)kVTCompressionPropertyKey_ProfileLevel: (__bridge id)kVTProfileLevel_HEVC_Main10_AutoLevel,
        (__bridge id)kVTCompressionPropertyKey_RealTime: @YES,
        (__bridge id)kVTCompressionPropertyKey_AllowFrameReordering: @NO,
        (__bridge id)kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: @4,
        (__bridge id)kVTCompressionPropertyKey_ExpectedFrameRate: @(fps),
        (__bridge id)kVTCompressionPropertyKey_AverageBitRate: @(bitrate),
        (__bridge id)kVTCompressionPropertyKey_ColorPrimaries: (__bridge id)kCVImageBufferColorPrimaries_ITU_R_2020,
        (__bridge id)kVTCompressionPropertyKey_TransferFunction: (__bridge id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
        (__bridge id)kVTCompressionPropertyKey_YCbCrMatrix: (__bridge id)kCVImageBufferYCbCrMatrix_ITU_R_2020,
    };
    _width = width;
    _height = height;
    _bitrate = bitrate;
    if (VTSessionSetProperties(_encoder, (__bridge CFDictionaryRef)properties)) return NO;
    return !VTCompressionSessionPrepareToEncodeFrames(_encoder);
}

- (BOOL)start:(CGDirectDisplayID)display {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
    if (@available(macOS 15, *)) {
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block SCDisplay *target;
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
            completionHandler:^(SCShareableContent *content, __unused NSError *error) {
                for (SCDisplay *item in content.displays) {
                    if (item.displayID == display) { target = item; break; }
                }
                dispatch_semaphore_signal(ready);
            }];
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) || !target) return NO;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *config = [SCStreamConfiguration streamConfigurationWithPreset:
            SCStreamConfigurationPresetCaptureHDRStreamCanonicalDisplay];
        config.pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
        config.colorSpaceName = kCGColorSpaceITUR_2100_PQ;
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
        config.width = _width;
        config.height = _height;
        config.showsCursor = NO;
        config.queueDepth = 4;
        config.minimumFrameInterval = CMTimeMake(1, 60);
        _stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
        dispatch_queue_t queue = dispatch_queue_create("rustdesk.hdr.capture", DISPATCH_QUEUE_SERIAL);
        NSError *error = nil;
        if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:&error]) return NO;
        [_stream startCaptureWithCompletionHandler:^(NSError *error) {
            if (error) { @synchronized(self) { self->_stopped = YES; } }
        }];
        return YES;
    }
#endif
    return NO;
}

- (void)stop {
    [_stream removeStreamOutput:self type:SCStreamOutputTypeScreen error:nil];
    [_stream stopCaptureWithCompletionHandler:nil];
    _stream = nil;
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    @synchronized(self) { _stopped = YES; }
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
    if (!status || !CMSampleBufferIsValid(sample)) return;
    @synchronized(self) {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        if (status.integerValue == SCFrameStatusComplete || (status.integerValue == SCFrameStatusStarted && image)) {
            if (!RDIsPQ(image) || CVPixelBufferGetWidth(image) != (size_t)_width
                || CVPixelBufferGetHeight(image) != (size_t)_height) {
                _stopped = YES;
                return;
            }
            _pending = (__bridge id)image;
        } else if (status.integerValue != SCFrameStatusIdle && status.integerValue != SCFrameStatusStarted) {
            _stopped = YES;
        }
    }
}

- (int)encode:(int64_t)pts bitrate:(int32_t)bitrate
        data:(const uint8_t **)bytes length:(size_t *)length key:(bool *)key {
    id frame;
    @synchronized(self) {
        if (_stopped) return -1;
        if (!_pending) return 0;
        frame = _pending;
        _pending = nil;
    }
    if (bitrate != _bitrate) {
        if (VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(bitrate))) return -2;
        _bitrate = bitrate;
    }
    __block NSData *packet = nil;
    __block bool sync = false;
    OSStatus result = VTCompressionSessionEncodeFrameWithOutputHandler(_encoder, (__bridge CVPixelBufferRef)frame,
        CMTimeMake(pts, 1000), kCMTimeInvalid, NULL, NULL,
        ^(OSStatus status, __unused VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
            if (!status && sample) packet = RDHEVCPacket(sample, &sync);
        });
    // A static desktop may not deliver a second frame to drain the encoder.
    if (result || VTCompressionSessionCompleteFrames(_encoder, kCMTimeInvalid) || !packet) return -3;
    _packet = packet;
    *bytes = _packet.bytes;
    *length = _packet.length;
    *key = sync;
    return 1;
}
@end

void *RDStartHDR(uint32_t display, int32_t width, int32_t height, int32_t bitrate, int32_t fps) {
    @autoreleasepool {
        RDHDRCapture *capture = [RDHDRCapture new];
        if (![capture prepareWidth:width height:height bitrate:bitrate fps:fps] || ![capture start:display]) return NULL;
        return (__bridge_retained void *)capture;
    }
}

int RDNextHDR(void *ptr, int64_t pts, int32_t bitrate, const uint8_t **data, size_t *len, bool *key) {
    @autoreleasepool {
        return [(__bridge RDHDRCapture *)ptr encode:pts bitrate:bitrate data:data length:len key:key];
    }
}

void RDStopHDR(void *ptr) {
    @autoreleasepool {
        RDHDRCapture *capture = CFBridgingRelease(ptr);
        [capture stop];
    }
}
