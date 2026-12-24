#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import "common.h"

// The service and command-line tools also link this library, without Flutter.
// Resolve only public FlutterMacOS registrar and codec methods at runtime.
@protocol RDFlutterRegistry
+ (id)typedDataWithBytes:(NSData *)data;
- (id)registrarForPlugin:(NSString *)plugin;
- (void)registerViewFactory:(NSObject *)factory withId:(NSString *)name;
+ (instancetype)sharedInstance;
@end

static bool RDReadNAL(const uint8_t **data, size_t *len, const uint8_t **nal, size_t *size) {
    if (*len < 6) return false;
    uint32_t n;
    memcpy(&n, *data, 4);
    *size = CFSwapInt32BigToHost(n);
    if (*size < 2 || *size > *len - 4) return false;
    *nal = *data + 4;
    *len -= 4 + *size;
    *data += 4 + *size;
    return true;
}

static bool RDMain10(CMVideoFormatDescriptionRef format) {
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
    NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(
        format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    NSData *config = atoms[@"hvcC"];
    const uint8_t *p = config.bytes;
    // HEVCDecoderConfigurationRecord (ISO/IEC 14496-15).
    return RDValidSize(size.width, size.height) && config.length >= 23 && p[0] == 1
        && (p[1] & 31) == 2 && (p[16] & 3) == 1 && (p[17] & 7) == 2 && (p[18] & 7) == 2;
}

@interface RDHDRDecoder : NSObject {
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _format;
}
@end

@implementation RDHDRDecoder
- (void)reset {
    if (_decoder) {
        VTDecompressionSessionInvalidate(_decoder);
        CFRelease(_decoder);
        _decoder = NULL;
    }
    if (_format) { CFRelease(_format); _format = NULL; }
}

- (void)dealloc { [self reset]; }

- (BOOL)configure:(const uint8_t **)data length:(size_t *)len {
    const uint8_t *sets[3];
    size_t sizes[3];
    for (int i = 0; i < 3; i++) {
        if (!RDReadNAL(data, len, &sets[i], &sizes[i]) || sizes[i] > UINT16_MAX
            || ((sets[i][0] >> 1) & 63) != 32 + i) return NO;
    }
    CMVideoFormatDescriptionRef format = NULL;
    if (CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, sets, sizes, 4, NULL, &format)) return NO;
    if (!RDMain10(format)) { CFRelease(format); return NO; }
    if (_decoder && CMFormatDescriptionEqual(_format, format)) {
        CFRelease(format);
        return YES;
    }
    [self reset];
    _format = format;
    NSDictionary *spec = @{(__bridge id)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES};
    NSDictionary *output = @{
        (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
        (__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    return !VTDecompressionSessionCreate(NULL, format, (__bridge CFDictionaryRef)spec,
        (__bridge CFDictionaryRef)output, NULL, &_decoder);
}

- (id)decode:(const uint8_t *)data length:(size_t)length key:(bool)key {
    if (!data || length > 16 * 1024 * 1024) return nil;
    if (key && ![self configure:&data length:&length]) return nil;
    if (!_decoder || !length) return nil;
    size_t remaining = length;
    const uint8_t *cursor = data;
    bool picture = false;
    while (remaining) {
        size_t size;
        const uint8_t *nal;
        if (!RDReadNAL(&cursor, &remaining, &nal, &size)) return nil;
        unsigned type = (nal[0] >> 1) & 63;
        if (type <= 31) picture = true;
        if (type >= 32 && type <= 34) return nil; // No in-band parameter changes.
    }
    if (!picture) return nil;
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, length, NULL, NULL, 0, length, 0, &block)) return nil;
    CMSampleBufferRef sample = NULL;
    OSStatus rc = CMBlockBufferReplaceDataBytes(data, block, 0, length);
    if (!rc) rc = CMSampleBufferCreateReady(NULL, block, _format, 1, 0, NULL, 1, &length, &sample);
    CFRelease(block);
    if (rc) return nil;
    // Without asynchronous or temporal processing the callback completes
    // before DecodeFrame returns. No network pointer survives this call.
    __block id decoded = nil;
    rc = VTDecompressionSessionDecodeFrameWithOutputHandler(_decoder, sample, 0, NULL,
        ^(OSStatus status, __unused VTDecodeInfoFlags flags, CVImageBufferRef image, __unused CMTime pts, __unused CMTime duration) {
            if (!status && RDIsPQ(image)) decoded = (__bridge id)image;
        });
    CFRelease(sample);
    return rc ? nil : decoded;
}
@end

#import "edr.h"

@class RDHDRView;
@interface RDHDRPlayer : RDHDRDecoder
@property(nonatomic) NSHashTable<RDHDRView *> *views;
@property(nonatomic) RDHDRRenderer *renderer;
@property(nonatomic) dispatch_queue_t queue;
@property(nonatomic) id latest;
@property(nonatomic) BOOL queued;
- (void)display;
@end

@interface RDHDRView : NSView
@property(nonatomic, weak) RDHDRPlayer *player;
@property(nonatomic) BOOL drawing;
@property(nonatomic) BOOL dirty;
@end

@implementation RDHDRView
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = self.player.renderer.device;
    layer.pixelFormat = MTLPixelFormatRGBA16Float;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    layer.colorspace = space;
    CGColorSpaceRelease(space);
    layer.wantsExtendedDynamicRangeContent = YES;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
    if (@available(macOS 15, *)) layer.toneMapMode = CAToneMapModeNever;
#endif
    return layer;
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [center removeObserver:self name:NSWindowDidChangeScreenNotification object:nil];
    [center removeObserver:self name:NSWindowDidChangeOcclusionStateNotification object:nil];
    if (self.window) {
        [center addObserver:self selector:@selector(screenChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
        [center addObserver:self selector:@selector(screenChanged:) name:NSWindowDidChangeScreenNotification object:self.window];
        [center addObserver:self selector:@selector(screenChanged:) name:NSWindowDidChangeOcclusionStateNotification object:self.window];
        self.needsLayout = YES;
    }
}

- (void)screenChanged:(NSNotification *)note { self.needsLayout = YES; }

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    self.needsLayout = YES;
}

- (void)layout {
    [super layout];
    [self displayLatest];
}

// AppKit owns geometry. The render queue may wait for a drawable without
// blocking Flutter. Coalesce while drawing but always keep the final frame.
- (void)displayLatest {
    RDHDRPlayer *player = self.player;
    if (!self.window.visible || self.window.miniaturized || self.hiddenOrHasHiddenAncestor
        || NSIsEmptyRect(self.bounds) || !player) return;
    if (self.drawing) { self.dirty = YES; return; }
    id frame;
    @synchronized(player) { frame = player.latest; }
    if (!frame) return;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    // Zoom can exceed Metal's texture size limit. Never allocate a drawable
    // larger than the decoded frame, even on a Retina screen.
    CVPixelBufferRef image = (__bridge CVPixelBufferRef)frame;
    CGSize pixels = [self convertRectToBacking:self.bounds].size;
    pixels.width = fmin(ceil(pixels.width), CVPixelBufferGetWidth(image));
    pixels.height = fmin(ceil(pixels.height), CVPixelBufferGetHeight(image));
    if (!CGSizeEqualToSize(layer.drawableSize, pixels)) layer.drawableSize = pixels;
    float headroom = fmax(1, self.window.screen.maximumExtendedDynamicRangeColorComponentValue);
    self.drawing = YES;
    __weak RDHDRView *weakView = self;
    dispatch_async(player.queue, ^{
        @autoreleasepool {
            BOOL ok = [player.renderer draw:frame on:layer headroom:headroom];
            dispatch_async(dispatch_get_main_queue(), ^{
                RDHDRView *view = weakView;
                if (!ok && (view.window.occlusionState & NSWindowOcclusionStateVisible)) {
                    player.renderer.failed = YES;
                }
                view.drawing = NO;
                if (view.dirty) { view.dirty = NO; [view displayLatest]; }
            });
        }
    });
}
@end

@implementation RDHDRPlayer
- (BOOL)push:(id)decoded {
    if (!decoded || self.renderer.failed) return NO;
    @synchronized(self) {
        self.latest = decoded;
        if (self.queued) return YES;
        self.queued = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self display]; });
    return YES;
}

- (void)display {
    @synchronized(self) { self.queued = NO; }
    for (RDHDRView *view in self.views) [view displayLatest];
}
@end

// Main queue only. The Rust video thread owns the player, the Flutter engine
// owns the view. A locally generated stream key binds them across window moves.
static NSMapTable<NSString *, id> *players;

@interface RDHDRViewFactory : NSObject
@end

@implementation RDHDRViewFactory
+ (NSArray *)frameSizeForToken:(NSString *)token {
    // The view itself may still be getting recreated at the time of a keyframe.
    RDHDRPlayer *player = [players objectForKey:token];
    id frame;
    @synchronized(player) { frame = player.latest; }
    if (!frame) return nil;
    CVPixelBufferRef buffer = (__bridge CVPixelBufferRef)frame;
    return @[@(CVPixelBufferGetWidth(buffer)), @(CVPixelBufferGetHeight(buffer))];
}

// Flutter cannot read the Metal surface of an AppKitView. Pin just the last
// decoded frame of this window and render a bounded SDR still off the UI
// thread. Do not capture the screen, the system toolbar or any other window.
+ (void)snapshotForToken:(NSString *)token window:(NSWindow *)window reply:(void (^)(id))reply {
    RDHDRPlayer *player = [players objectForKey:token];
    id frame = nil;
    for (RDHDRView *view in player.views) {
        if (view.window == window && !view.hiddenOrHasHiddenAncestor) {
            @synchronized(player) { frame = player.latest; }
            break;
        }
    }
    if (!frame) { reply(nil); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CVPixelBufferRef buffer = (__bridge CVPixelBufferRef)frame;
            const size_t w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer);
            const double scale = MIN(1.0, 2048.0 / MAX(w,h));
            const size_t width = MAX(1, lrint(w * scale)), height = MAX(1, lrint(h * scale));
            NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
            CIImage *image = [CIImage imageWithCVPixelBuffer:buffer
                options:@{kCIImageToneMapHDRtoSDR: @YES}];
            static CIContext *context;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
            });
            if (image && context && pixels) {
                CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                image = [image imageByApplyingTransform:CGAffineTransformMakeScale(
                    (CGFloat)width / w, (CGFloat)height / h)];
                [context render:image toBitmap:pixels.mutableBytes rowBytes:width * 4
                    bounds:CGRectMake(0,0,width,height) format:kCIFormatBGRA8 colorSpace:space];
                CGColorSpaceRelease(space);
            } else {
                pixels = nil;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                id bytes = pixels ? [(Class<RDFlutterRegistry>)NSClassFromString(@"FlutterStandardTypedData")
                    typedDataWithBytes:pixels] : nil;
                reply(bytes ? @[@(width), @(height), bytes] : nil);
            });
        }
    });
}

- (id)createArgsCodec {
    return [(Class<RDFlutterRegistry>)NSClassFromString(@"FlutterStringCodec") sharedInstance];
}

- (NSView *)createWithViewIdentifier:(int64_t)viewId arguments:(id)args {
    RDHDRView *view = [RDHDRView new];
    RDHDRPlayer *player = [args isKindOfClass:NSString.class] ? [players objectForKey:args] : nil;
    view.player = player;
    view.wantsLayer = YES;
    [player.views addObject:view];
    return view;
}
@end

static bool RDRegisterViews(void) {
    static NSHashTable *registered;
    if (!registered) registered = [NSHashTable weakObjectsHashTable];
    bool found = false;
    for (NSWindow *window in NSApp.windows) {
        id controller = window.contentViewController;
        if (![controller isKindOfClass:NSClassFromString(@"FlutterViewController")]) continue;
        if (![registered containsObject:controller]) {
            id registrar = [controller registrarForPlugin:@"RustDeskHDRVideo"];
            if (![registrar respondsToSelector:@selector(registerViewFactory:withId:)]) continue;
            [registrar registerViewFactory:[RDHDRViewFactory new] withId:@"rustdesk/hdr-pq"];
            [registered addObject:controller];
        }
        found = true;
    }
    return found;
}

bool RDCanPlayHDR(void) {
#if defined(__arm64__) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
    if (@available(macOS 15, *)) {
        return NSClassFromString(@"FlutterStringCodec") != Nil && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);
    }
#endif
    return false;
}

void *RDStartHDRPlayer(const char *token) {
    @autoreleasepool {
        if (@available(macOS 15, *)) {
            RDHDRPlayer *player = [RDHDRPlayer new];
            player.renderer = [RDHDRRenderer new];
            if (!player.renderer) return NULL;
            player.views = [NSHashTable weakObjectsHashTable];
            player.queue = dispatch_queue_create("rustdesk.hdr.render", DISPATCH_QUEUE_SERIAL);
            NSString *name = [NSString stringWithUTF8String:token];
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block bool ready = false;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!players) players = [NSMapTable strongToWeakObjectsMapTable];
                [players setObject:player forKey:name];
                ready = RDRegisterViews();
                dispatch_semaphore_signal(done);
            });
            if (!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) && ready) {
                return (__bridge_retained void *)player;
            }
        }
        return NULL;
    }
}

bool RDPlayHDR(void *ptr, const uint8_t *data, size_t len, bool key) {
    @autoreleasepool {
        if (@available(macOS 15, *)) {
            RDHDRPlayer *player = (__bridge RDHDRPlayer *)ptr;
            if (key) dispatch_async(dispatch_get_main_queue(), ^{ RDRegisterViews(); });
            return [player push:[player decode:data length:len key:key]];
        }
        return false;
    }
}

void RDStopHDRPlayer(void *ptr) {
    @autoreleasepool { (void)CFBridgingRelease(ptr); }
}
