#import "NativeDisplay.h"
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>

// These CoreGraphics classes have no public SDK declarations. Resolve them only
// when an authorized connection requests a temporary screen.
@protocol RDDescriptor
@property dispatch_queue_t queue;
@property(copy) NSString *name;
@property uint32_t vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@end

@protocol RDScreen
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (uint32_t)displayID;
@end

@protocol RDSettings
@property uint32_t hiDPI;
@property(copy) NSArray *modes;
@end

@protocol RDMode
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)hz;
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height
                   refreshRate:(double)hz transferFunction:(uint32_t)transfer;
@end

// Only read the resulting mode. Never set HDR on an existing display.
typedef bool (*RDReadHDR)(CGDirectDisplayID);
static RDReadHDR RDGetHDRReader(void) {
    static dispatch_once_t once;
    static RDReadHDR reader;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
                               RTLD_LAZY | RTLD_LOCAL);
        if (library) reader = (RDReadHDR)dlsym(library, "CoreDisplay_Display_IsHDRModeEnabled");
    });
    return reader;
}

bool RDCanRequestHDR(void) {
    return RDGetHDRReader() && [NSClassFromString(@"CGVirtualDisplayMode") instancesRespondToSelector:
        @selector(initWithWidth:height:refreshRate:transferFunction:)];
}

int32_t RDDisplayHDRState(uint32_t displayID) {
    RDReadHDR read = RDGetHDRReader();
    return read ? (read(displayID) ? 1 : 0) : -1;
}

void *RDCreateDisplay(uint32_t slot, uint32_t serial, uint32_t *displayID) {
    @try {
        Class screen = NSClassFromString(@"CGVirtualDisplay");
        if (![screen instancesRespondToSelector:@selector(initWithDescriptor:)] ||
            ![screen instancesRespondToSelector:@selector(applySettings:)] ||
            ![screen instancesRespondToSelector:@selector(displayID)]) return NULL;
        id<RDDescriptor> desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        if (!desc) return NULL;
        desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        desc.name = [NSString stringWithFormat:@"RustDesk %u", slot];
        desc.vendorID = 0xf0ed;
        desc.productID = 0x5244;
        desc.serialNum = serial;
        desc.maxPixelsWide = 6144;
        desc.maxPixelsHigh = 3840;
        desc.sizeInMillimeters = CGSizeMake(345, 216);
        // Display P3, D65. Browsers clip wide colors to the advertised gamut
        // before capture. Primaries stay fixed across live HDR mode changes.
        desc.redPrimary = CGPointMake(.68, .32);
        desc.greenPrimary = CGPointMake(.265, .69);
        desc.bluePrimary = CGPointMake(.15, .06);
        desc.whitePoint = CGPointMake(.3127, .3290);
        id<RDScreen> result = [(id<RDScreen>)[screen alloc] initWithDescriptor:desc];
        *displayID = result.displayID;
        if (!*displayID) return NULL;
        return (__bridge_retained void *)result;
    } @catch (NSException *exception) {
        NSLog(@"Cannot create a virtual display (%@)", exception.name);
        return NULL;
    }
}

bool RDApplyMode(void *handle, uint32_t width, uint32_t height, bool retina, uint32_t hz, bool hdr) {
    @try {
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        id<RDMode> mode;
        if (hdr) {
            if (!RDCanRequestHDR()) return false;
            // WindowServer uses EOTF 1 for HDR virtual display modes.
            mode = [(id<RDMode>)[modeClass alloc] initWithWidth:width height:height
                                                    refreshRate:hz transferFunction:1];
        } else {
            mode = [(id<RDMode>)[modeClass alloc] initWithWidth:width height:height refreshRate:hz];
        }
        id<RDSettings> settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        if (!mode || !settings) return false;
        settings.hiDPI = retina ? 1 : 0;
        settings.modes = @[mode];
        return [(__bridge id<RDScreen>)handle applySettings:settings];
    } @catch (NSException *exception) {
        NSLog(@"Cannot set the virtual display mode (%@)", exception.name);
        return false;
    }
}

void RDReleaseDisplay(void *handle) {
    CFRelease(handle);
}
