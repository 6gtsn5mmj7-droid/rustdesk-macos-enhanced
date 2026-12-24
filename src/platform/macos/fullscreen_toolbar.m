// Only remote Flutter engines use this channel. The service also links this
// library, so resolve public FlutterMacOS methods when the engine is present.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>

typedef void (^RDReply)(id value);
@protocol RDToolbarChannel
+ (instancetype)methodChannelWithName:(NSString *)name binaryMessenger:(id)messenger;
- (void)setMethodCallHandler:(void (^)(id call, RDReply reply))handler;
- (void)invokeMethod:(NSString *)name arguments:(id)args;
- (void)invokeMethod:(NSString *)name arguments:(id)args result:(RDReply)result;
- (id)engine;
- (id)binaryMessenger;
- (NSString *)method;
- (id)arguments;
@end

// Optional: the HDR player is linked only in hardware-codec builds.
@protocol RDFrameSnapshot <NSObject>
+ (void)snapshotForToken:(NSString *)token window:(NSWindow *)window reply:(RDReply)reply;
+ (NSArray *)frameSizeForToken:(NSString *)token;
@end

static NSImage *RDSymbol(NSString *name, CGFloat points) {
    if (@available(macOS 11.0, *)) {
        if (!name.length) return nil;
        NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
            configurationWithPointSize:points weight:NSFontWeightRegular];
        return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]
            imageWithSymbolConfiguration:config];
    }
    return nil;
}

static BOOL RDDark(NSAppearance *appearance) {
    return [[appearance bestMatchFromAppearancesWithNames:
        @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
}

static void RDDrawSymbol(NSImage *symbol, NSRect rect, NSColor *color) {
    if (!symbol) return;
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextBeginTransparencyLayer(ctx, NULL);
    [symbol drawInRect:rect];
    [color setFill];
    NSRectFillUsingOperation(rect,NSCompositingOperationSourceIn);
    CGContextEndTransparencyLayer(ctx);
}

static void RDRound(NSRect rect, CGFloat radius, NSColor *color) {
    [color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
}

static void RDNumber(NSInteger index, NSRect rect, CGFloat size, NSColor *ink) {
    NSString *text = index < 0 ? @"∗" : [@(index + 1) stringValue];
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightBold],
        NSForegroundColorAttributeName: ink,
    };
    NSSize measured = [text sizeWithAttributes:attrs];
    [text drawAtPoint:NSMakePoint(NSMidX(rect) - measured.width / 2,
                                  NSMidY(rect) - measured.height / 2)
        withAttributes:attrs];
}

// Coordinates are the same scaled desktop coordinates as globalDisplaysRect.
// Bound the thumbnail even with large gaps, portrait layouts or many displays.
static NSRect RDScreenFrame(NSArray *v) {
    return NSMakeRect([v[0] doubleValue], [v[1] doubleValue],
                      MAX(1, [v[2] doubleValue]), MAX(1, [v[3] doubleValue]));
}

static NSRect RDLayoutBounds(NSArray *screens) {
    NSRect box = NSZeroRect;
    for (NSArray *screen in screens) box = NSUnionRect(box, RDScreenFrame(screen));
    return box;
}

static NSSize RDLayoutSize(NSArray *screens) {
    NSRect box = RDLayoutBounds(screens);
    CGFloat scale = MIN(81 / MAX(box.size.width, 1), 18 / MAX(box.size.height, 1));
    return NSMakeSize(ceil(box.size.width * scale), ceil(box.size.height * scale));
}

static void RDDrawLayout(NSArray *screens, NSRect area, NSInteger current, BOOL menu) {
    NSRect box = RDLayoutBounds(screens);
    CGFloat scale = MIN(area.size.width / MAX(1, box.size.width),
                        area.size.height / MAX(1, box.size.height));
    for (NSUInteger i = 0; i < screens.count; ++i) {
        NSRect screen = RDScreenFrame(screens[i]);
        NSRect r = NSMakeRect(NSMinX(area) + (NSMinX(screen) - NSMinX(box)) * scale,
                              NSMaxY(area) - (NSMaxY(screen) - NSMinY(box)) * scale,
                              screen.size.width * scale, screen.size.height * scale);
        if (r.size.width < 2 || r.size.height < 2) continue;
        r = NSInsetRect(r, .65, .65);
        BOOL selected = current == -1 || (menu && current == (NSInteger)i);
        NSColor *ink = selected ? NSColor.whiteColor : NSColor.labelColor;
        if (selected) {
            RDRound(r, 1.6, [NSColor colorWithSRGBRed:0.025 green:.41 blue:.86 alpha:1]);
        } else {
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r,.5,.5)
                                                            xRadius:1.2 yRadius:1.2];
            p.lineWidth = 1.1;
            [ink setStroke];
            [p stroke];
        }
        CGFloat size = MIN(9.2, MIN(r.size.height * .8, r.size.width * (i < 9 ? .95 : .55)));
        if (size >= 6) RDNumber(i, r, size, ink);
    }
}

@interface RDSessionButton : NSButton
@property(nonatomic,copy) NSArray *overflow;
@property(nonatomic,copy) NSString *command;
@property(nonatomic,strong) NSDictionary *config;
@property(nonatomic) BOOL inside;
@property(nonatomic) BOOL trackingMenu;
@property(nonatomic,strong) NSTrackingArea *area;
@end

@implementation RDSessionButton

- (BOOL)isFlipped { return NO; }

- (instancetype)initWithCommand:(NSString *)command config:(NSDictionary *)config
                         symbol:(NSString *)symbol width:(CGFloat)width {
    if ((self = [super initWithFrame:NSMakeRect(0,0,width,36)])) {
        self.command = command;
        self.config = config;
        self.title = @"";
        self.bordered = NO;
        self.enabled = ![config[@"blocked"] boolValue];
        self.toolTip = config[@"labels"][command];
        self.accessibilityLabel = self.toolTip;
        self.image = RDSymbol(symbol, [command isEqual:@"close"] ? 16 : 17);
        if (symbol.length && !self.image) {
            self.image = RDSymbol([command isEqual:@"chat"] ? @"message" : @"ellipsis.circle", 17);
        }
        self.imagePosition = NSImageOnly;
        self.refusesFirstResponder = YES;
    }
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.area) [self removeTrackingArea:self.area];
    self.area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingActiveInActiveApp | NSTrackingMouseEnteredAndExited | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:self.area];
}

- (void)mouseEntered:(NSEvent *)event { self.inside = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)event { self.inside = NO; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty {
    NSRect bounds = self.bounds;
    BOOL dark = RDDark(self.effectiveAppearance);
    NSColor *ink = [NSColor colorWithWhite:dark ? .88 : .15 alpha:1];
    if (self.enabled && (self.inside || self.highlighted || self.trackingMenu)) {
        CGFloat opacity = self.highlighted || self.trackingMenu ? .15 : .08;
        RDRound(NSInsetRect(bounds, 1.5, 1.5), 16.5, [ink colorWithAlphaComponent:opacity]);
    }
    CGFloat cx = NSMidX(bounds), cy = NSMidY(bounds);
    NSInteger current = [self.config[@"current"] integerValue];
    NSColor *inverse = dark ? NSColor.blackColor : NSColor.whiteColor;
    BOOL isCycle = [self.command isEqual:@"cycle"];
    BOOL isMenu = [self.command isEqual:@"select"];
    if (isCycle) {
        NSRect monitor = NSMakeRect(cx-18,cy-5.5,21,14);
        RDRound(monitor,2.6,ink);
        RDRound(NSMakeRect(cx-9,cy-8,3,3),.5,ink);
        RDRound(NSMakeRect(cx-13,cy-9,11,2),1,ink);
        RDNumber(current,monitor,11.5,inverse);
        RDDrawSymbol(RDSymbol(@"arrow.triangle.2.circlepath",10),NSMakeRect(cx+5,cy-5,13,11),ink);
    } else if ([self.command hasPrefix:@"screen"]) {
        NSInteger n = [[self.command substringFromIndex:6] integerValue];
        BOOL selected = current == n;
        NSRect rect = NSMakeRect(cx-10.5,cy-8.5,21,17);
        if (selected) {
            RDRound(rect,3.4,[NSColor colorWithSRGBRed:.025 green:.41 blue:.86 alpha:1]);
        } else {
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect,.7,.7)
                                                              xRadius:2.7 yRadius:2.7];
            [ink setStroke];
            p.lineWidth = 1.4;
            [p stroke];
        }
        RDNumber(n,rect,11.3,selected ? NSColor.whiteColor : ink);
    } else if (isMenu || [self.command isEqual:@"all"]) {
        NSArray *screens = self.config[@"screens"];
        NSSize size = RDLayoutSize(screens);
        RDDrawLayout(screens, NSMakeRect(cx-size.width/2-(isMenu?7:0),cy-size.height/2,
                                        size.width,size.height), current, isMenu);
        if (isMenu) RDDrawSymbol(RDSymbol(@"chevron.down",9),NSMakeRect(NSMaxX(bounds)-17,cy-3,9,6),ink);
    } else {
        NSColor *color = ink;
        if ([self.command isEqual:@"close"] || [self.command isEqual:@"waiting"] ||
            ([self.command isEqual:@"record"] && [self.config[@"recording"] boolValue])) {
            color = dark ? [NSColor colorWithSRGBRed:1 green:.39 blue:.37 alpha:1] :
                           [NSColor colorWithSRGBRed:.88 green:.14 blue:.16 alpha:1];
        } else if ([self.command isEqual:@"voice"]) {
            color = NSColor.systemGreenColor;
        }
        NSImage *symbol = self.image;
        NSSize s = symbol.size;
        RDDrawSymbol(symbol,NSMakeRect(cx-s.width/2,cy-s.height/2,s.width,s.height),color);
    }
    if (!self.enabled) RDRound(NSInsetRect(bounds,2,2),16,[inverse colorWithAlphaComponent:.56]);
}
@end

@interface RDToolbarGroup : NSView
@property(nonatomic,strong) NSMutableArray<NSNumber *> *dividers;
@end

@implementation RDToolbarGroup
- (void)drawRect:(NSRect)dirty {
    BOOL dark = RDDark(self.effectiveAppearance);
    NSRect rect = NSInsetRect(self.bounds,.4,.4);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:18 yRadius:18];
    NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:
        [NSColor colorWithWhite:dark ? .25 : .98 alpha:1]
        endingColor:[NSColor colorWithWhite:dark ? .18 : .94 alpha:1]];
    [gradient drawInBezierPath:shape angle:90];
    [[NSColor colorWithWhite:dark ? .6 : .42 alpha:dark ? .54 : .31] setStroke];
    shape.lineWidth = .6;
    [shape stroke];
    [NSColor.separatorColor setFill];
    for (NSNumber *x in self.dividers) {
        NSRectFillUsingOperation(NSMakeRect(x.doubleValue,9,.65,18), NSCompositingOperationSourceOver);
    }
}
@end

@class RDFullscreenToolbar;
@interface RDWindowToolbar : NSObject <NSToolbarDelegate>
- (instancetype)initWithHost:(RDFullscreenToolbar *)host messenger:(id)messenger;
- (void)refresh;
- (void)cancelMenu;
- (BOOL)tracking;
- (void)recoverFullscreen:(BOOL)fullscreen;
- (NSMenuItem *)styleMenuItem;
- (BOOL)active;
@end

// One such object is associated with each Flutter view controller, not with
// NSApp.keyWindow. A Space switch must never retarget a pending menu response.
@interface RDFullscreenToolbar : NSObject <NSToolbarDelegate, NSWindowDelegate>
@property(nonatomic,weak) NSWindow *window;
@property(nonatomic,weak) id<NSWindowDelegate> windowDelegate;
@property(nonatomic,strong) id<RDToolbarChannel> channel;
@property(nonatomic,strong) id<RDToolbarChannel> pointerChannel;
@property(nonatomic,strong) id<RDToolbarChannel> transitionChannel;
@property(nonatomic,strong) RDWindowToolbar *windowBar;
@property(nonatomic,strong) NSTrackingArea *pointerArea;
@property(nonatomic) BOOL pointerOutside;
@property(nonatomic,strong) NSDictionary *config;
@property(nonatomic,strong) NSToolbar *toolbar;
@property(nonatomic,strong) NSToolbar *previous;
@property(nonatomic) BOOL transparent;
@property(nonatomic) NSWindowTitleVisibility titleVisibility;
@property(nonatomic) NSWindowToolbarStyle style;
@property(nonatomic,strong) NSMenu *activeMenu;
@property(nonatomic,strong) NSDictionary *request;
@property(nonatomic) NSUInteger sequence;
@property(nonatomic) CGFloat lastWidth;
@end

@implementation RDFullscreenToolbar

// In fullscreen the system menu and the revealed toolbar live in other
// windows. A key window can therefore retain focus with no pointer over it.
- (NSArray *)pointerLocation {
    NSWindow *w = self.window;
    if (!w.keyWindow || !w.visible || !NSApp.active || !w.onActiveSpace) return nil;
    NSPoint screenPoint = NSEvent.mouseLocation;
    if ([NSWindow windowNumberAtPoint:screenPoint belowWindowWithWindowNumber:0] != w.windowNumber) return nil;
    if ([self overSystemBar:screenPoint]) return nil;
    NSView *view = w.contentView;
    NSPoint p = [view convertPoint:[w convertPointFromScreen:screenPoint] fromView:nil];
    if (!NSPointInRect(p,view.bounds)) return nil;
    return @[@(p.x - NSMinX(view.bounds)), @(view.flipped ? p.y - NSMinY(view.bounds)
                                                         : NSMaxY(view.bounds) - p.y)];
}

- (BOOL)overSystemBar:(NSPoint)p {
    if (self.windowBar.tracking) return YES;
    NSWindow *w = self.window;
    if (!self.toolbar) {
        return self.windowBar.active && !NSPointInRect([w convertPointFromScreen:p], w.contentLayoutRect);
    }
    NSWindow *strip = self.toolbar.items.firstObject.view.window;
    if (strip && strip != w && strip.visible && NSPointInRect(p,strip.frame)) return YES;
    // Release on the triggering row, before AppKit finishes the slide.
    NSScreen *screen = w.screen;
    return screen && p.y >= NSMaxY(screen.frame) - 1.0 / screen.backingScaleFactor;
}

- (void)mouseExited:(NSEvent *)event {
    if (self.pointerOutside) return;
    self.pointerOutside = YES;
    [self.pointerChannel invokeMethod:@"boundary" arguments:nil];
}

- (void)mouseEntered:(NSEvent *)event {
    NSArray *location = [self pointerLocation];
    if (!location && self.pointerOutside) return;
    self.pointerOutside = !location;
    [self.pointerChannel invokeMethod:@"boundary" arguments:location];
}

- (void)mouseMoved:(NSEvent *)event {
    // No global event monitor and no per-move messages to Flutter.
    if (self.pointerOutside) {
        if (![self overSystemBar:NSEvent.mouseLocation]) [self mouseEntered:event];
    } else if ([self overSystemBar:NSEvent.mouseLocation]) {
        [self mouseExited:event];
    }
}

- (void)trackPointer {
    if (self.pointerArea) return;
    id<RDToolbarChannel> controller = (id)self.window.contentViewController;
    self.windowBar = [[RDWindowToolbar alloc] initWithHost:self
        messenger:[(id<RDToolbarChannel>)controller.engine binaryMessenger]];
    self.pointerChannel = [(Class<RDToolbarChannel>)NSClassFromString(@"FlutterMethodChannel")
        methodChannelWithName:@"rustdesk/macos/remote-pointer"
        binaryMessenger:[(id<RDToolbarChannel>)controller.engine binaryMessenger]];
    __weak RDFullscreenToolbar *weakSelf = self;
    [self.pointerChannel setMethodCallHandler:^(id<RDToolbarChannel> call, RDReply reply) {
        if (![call.method isEqual:@"location"]) { reply(nil); return; }
        NSArray *location = [weakSelf pointerLocation];
        weakSelf.pointerOutside = !location;
        reply(location);
    }];
    self.pointerArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingActiveInKeyWindow | NSTrackingMouseEnteredAndExited |
                NSTrackingMouseMoved | NSTrackingInVisibleRect | NSTrackingEnabledDuringMouseDrag
        owner:self userInfo:nil];
    [self.window.contentView addTrackingArea:self.pointerArea];
}

- (void)trackPresentation {
    if (self.transitionChannel) return;
    id<RDToolbarChannel> controller = (id)self.window.contentViewController;
    self.transitionChannel = [(Class<RDToolbarChannel>)NSClassFromString(@"FlutterMethodChannel")
        methodChannelWithName:@"rustdesk/macos/desktop-transition"
        binaryMessenger:[(id<RDToolbarChannel>)controller.engine binaryMessenger]];
    __weak RDFullscreenToolbar *weakSelf = self;
    [self.transitionChannel setMethodCallHandler:^(id<RDToolbarChannel> call, RDReply reply) {
        NSWindow *window = weakSelf.window;
        Class<RDFrameSnapshot> factory = (Class<RDFrameSnapshot>)NSClassFromString(@"RDHDRViewFactory");
        if (window && [call.method isEqual:@"snapshot"] && [call.arguments isKindOfClass:NSString.class]
            && [factory respondsToSelector:@selector(snapshotForToken:window:reply:)]) {
            [factory snapshotForToken:call.arguments window:window reply:reply];
        } else if (window && [call.method isEqual:@"frameSize"] &&
                   [call.arguments isKindOfClass:NSString.class] &&
                   [factory respondsToSelector:@selector(frameSizeForToken:)]) {
            reply([factory frameSizeForToken:call.arguments]);
        } else {
            reply(nil);
        }
    }];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in @[NSWindowWillEnterFullScreenNotification, NSWindowWillExitFullScreenNotification,
                             NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification]) {
        [center addObserver:self selector:@selector(presentationChanged:) name:name object:self.window];
    }
}

- (void)presentationChanged:(NSNotification *)note {
    BOOL moving = [note.name isEqual:NSWindowWillEnterFullScreenNotification] ||
                  [note.name isEqual:NSWindowWillExitFullScreenNotification];
    [self.transitionChannel invokeMethod:@"fullscreen" arguments:@(moving)];
}

// AppKit chooses fullscreen presentation before windowDidEnterFullScreen:.
// Keep desktop_multi_window in charge of the normal window delegate calls.
- (BOOL)respondsToSelector:(SEL)sel {
    return [super respondsToSelector:sel] || [_windowDelegate respondsToSelector:sel];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    if ([_windowDelegate respondsToSelector:selector]) return _windowDelegate;
    return [super forwardingTargetForSelector:selector];
}

- (NSApplicationPresentationOptions)window:(NSWindow *)window
        willUseFullScreenPresentationOptions:(NSApplicationPresentationOptions)proposed {
    if ([self.windowDelegate respondsToSelector:_cmd]) {
        proposed = [self.windowDelegate window:window willUseFullScreenPresentationOptions:proposed];
    }
    // Attach before the transition. Inserting a toolbar after entering
    // fullscreen leaves its buttons outside the detached titlebar on macOS 27.
    [self.windowBar cancelMenu];
    [self endTracking];
    [self install];
    return proposed | NSApplicationPresentationAutoHideToolbar;
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    [self.transitionChannel invokeMethod:@"fullscreen" arguments:@NO];
    [self detach];
    [self.windowBar recoverFullscreen:NO];
    if ([self.windowDelegate respondsToSelector:_cmd]) {
        [self.windowDelegate windowDidFailToEnterFullScreen:window];
    }
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    [self.transitionChannel invokeMethod:@"fullscreen" arguments:@NO];
    [self.windowBar recoverFullscreen:YES];
    if ([self.windowDelegate respondsToSelector:_cmd]) {
        [self.windowDelegate windowDidFailToExitFullScreen:window];
    }
}

- (RDSessionButton *)button:(NSString *)key symbol:(NSString *)name width:(CGFloat)width {
    RDSessionButton *button = [[RDSessionButton alloc] initWithCommand:key
        config:self.config symbol:name width:width];
    button.target = self;
    button.action = @selector(activate:);
    return button;
}

- (RDToolbarGroup *)group:(NSArray<NSArray *> *)spec {
    RDToolbarGroup *group = [[RDToolbarGroup alloc] initWithFrame:NSZeroRect];
    group.dividers = [NSMutableArray array];
    CGFloat x = 0;
    for (NSArray *s in spec) {
        if (!s.count) {
            if (x > 0) [group.dividers addObject:@(x)];
            continue;
        }
        if (!self.config[@"labels"][s[0]]) continue;
        RDSessionButton *b = [self button:s[0] symbol:s[1] width:[s[2] doubleValue]];
        [b setFrameOrigin:NSMakePoint(x,0)];
        x += NSWidth(b.frame);
        [group addSubview:b];
    }
    [group setFrameSize:NSMakeSize(x,36)];
    return group;
}

- (NSArray *)monitorButtons:(BOOL)direct picker:(BOOL)picker {
    NSArray *screens = self.config[@"screens"];
    CGFloat layout = RDLayoutSize(screens).width;
    NSMutableArray *spec = [NSMutableArray array];
    if (!picker && self.config[@"labels"][@"cycle"]) [spec addObjectsFromArray:@[@[@"cycle",@"",@55],@[]]];
    if (direct) {
        for (NSUInteger i=0; i<screens.count; ++i) {
            [spec addObject:@[[NSString stringWithFormat:@"screen%lu",(unsigned long)i],@"",@33]];
        }
        if (self.config[@"labels"][@"all"]) [spec addObjectsFromArray:@[@[],@[@"all",@"",@(layout+20)]]];
    } else {
        [spec addObject:@[@"select",@"",@(layout+32)]];
    }
    return spec;
}

// A caption belongs to one NSToolbarItem. In icon-only mode the same buttons
// share an item with their neighbors. Keep the commands and hit targets intact.
- (NSArray *)buttonsForGroup:(NSString *)key {
    if ([key isEqual:@"rd.monitors"]) {
        BOOL captions = self.toolbar.displayMode == NSToolbarDisplayModeIconAndLabel;
        NSUInteger count = [self.config[@"screens"] count];
        BOOL direct = [self.config[@"direct"] boolValue] &&
            (captions ? count * 90 + 835 : count * 33 + 655) < NSWidth(self.window.frame);
        return [self monitorButtons:direct picker:NO];
    }
    if ([key isEqual:@"rd.controls"]) {
        return @[@[@"mobile",@"iphone",@41],@[@"control",@"bolt",@41],
                 @[@"display",@"display",@41],@[@"keyboard",@"keyboard",@41]];
    }
    if ([key isEqual:@"rd.chat"]) {
        BOOL recording = [self.config[@"recording"] boolValue];
        return @[@[@"chat",@"phone.bubble",@41],@[@"text",@"message",@41],
                 @[@"voice",@"phone.fill",@41],@[@"waiting",@"phone.arrow.up.right",@41],
                 @[@"record",recording ? @"stop.circle.fill" : @"record.circle",@41]];
    }
    if ([key isEqual:@"rd.close"]) return @[@[@"close",@"xmark",@37]];
    return nil;
}

// An AppKit fixed space separates native glass backgrounds. Insetting the
// buttons inside a single item still draws one long outline across the gaps.
- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar {
    NSMutableArray *ids = [@[@"rd.title", NSToolbarFlexibleSpaceItemIdentifier] mutableCopy];
    if (!self.config || [self.config[@"hidden"] boolValue]) return ids;
    for (NSString *key in @[@"rd.monitors", @"rd.controls", @"rd.chat", @"rd.close"]) {
        if ([key isEqual:@"rd.monitors"] && [self.config[@"screens"] count] < 2) continue;
        if (toolbar.displayMode == NSToolbarDisplayModeIconAndLabel) {
            for (NSArray *spec in [self buttonsForGroup:key]) {
                if (!spec.count || !self.config[@"labels"][spec[0]]) continue;
                if (ids.count > 2) [ids addObject:NSToolbarSpaceItemIdentifier];
                [ids addObject:[key stringByAppendingFormat:@".%@",spec[0]]];
            }
        } else {
            if (ids.count > 2) [ids addObject:NSToolbarSpaceItemIdentifier];
            [ids addObject:key];
        }
    }
    return ids;
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar {
    return [self toolbarDefaultItemIdentifiers:toolbar];
}

- (NSView *)controlsForItem:(NSToolbarItem *)item {
    NSString *key = item.itemIdentifier;
    NSArray *parts = [key componentsSeparatedByString:@"."];
    NSArray *buttons;
    if (parts.count == 3) {
        NSString *command = parts.lastObject;
        NSString *section = [key substringToIndex:key.length - command.length - 1];
        for (NSArray *s in [self buttonsForGroup:section]) {
            if (!s.count || ![s[0] isEqual:command]) continue;
            buttons = @[@[command, s[1], @(MAX(43, [s[2] integerValue]))]];
            break;
        }
        item.label = self.config[@"captions"][command] ?: self.config[@"labels"][command] ?: @"";
    } else {
        buttons = [self buttonsForGroup:key];
        item.label = @"";
    }
    if (!buttons) return nil;
    RDToolbarGroup *group = [self group:buttons];
    [NSLayoutConstraint activateConstraints:@[
        [group.widthAnchor constraintEqualToConstant:NSWidth(group.frame)],
        [group.heightAnchor constraintEqualToConstant:36],
    ]];
    return group;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar itemForItemIdentifier:(NSString *)key
     willBeInsertedIntoToolbar:(BOOL)inserted {
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:key];
    item.label = @"";
    item.autovalidates = NO;
    if ([key isEqual:@"rd.title"]) {
        NSTextField *label = [NSTextField labelWithString:self.config[@"title"] ?: @""];
        label.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
        label.textColor = NSColor.labelColor;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.maximumNumberOfLines = 1;
        label.toolTip = label.stringValue;
        [label.widthAnchor constraintLessThanOrEqualToConstant:320].active = YES;
        item.view = label;
        item.visibilityPriority = NSToolbarItemVisibilityPriorityLow;
    } else {
        item.view = [self controlsForItem:item];
        if (!item.view) return nil;
        item.visibilityPriority = NSToolbarItemVisibilityPriorityHigh;
    }
    return item;
}

- (void)sendIndex:(NSNumber *)index value:(id)value {
    if (!self.request || !index) return;
    NSMutableDictionary *args = self.request.mutableCopy;
    args[@"index"] = index;
    if (value) args[@"value"] = value;
    [self.channel invokeMethod:@"action" arguments:args];
}

- (void)choose:(NSMenuItem *)sender {
    NSDictionary *entry = sender.representedObject;
    NSArray *size = entry[@"editSize"];
    if (!size) {
        [self sendIndex:entry[@"index"] value:nil];
        return;
    }
    NSAlert *dialog = [[NSAlert alloc] init];
    dialog.messageText = sender.title;
    [dialog addButtonWithTitle:size[2]];
    [dialog addButtonWithTitle:size[3]];
    NSTextField *width = [NSTextField textFieldWithString:[size[0] stringValue]];
    NSTextField *height = [NSTextField textFieldWithString:[size[1] stringValue]];
    for (NSTextField *field in @[width,height]) {
        [field.widthAnchor constraintEqualToConstant:92].active = YES;
    }
    NSStackView *fields = [NSStackView stackViewWithViews:@[
        width, [NSTextField labelWithString:@"×"], height]];
    fields.frame = NSMakeRect(0,0,238,32);
    dialog.accessoryView = fields;
    dialog.window.initialFirstResponder = width;
    if ([dialog runModal] == NSAlertFirstButtonReturn && width.intValue > 0 &&
        height.intValue > 0 && width.intValue <= 9999 && height.intValue <= 9999) {
        [self sendIndex:entry[@"index"] value:@[@(width.intValue), @(height.intValue)]];
    }
}

- (void)sliderChanged:(NSControl *)sender {
    NSView *row = sender.superview;
    NSSlider *slider = (NSSlider *)[row viewWithTag:10];
    NSTextField *label = (NSTextField *)[row viewWithTag:11];
    NSDictionary *info = [row enclosingMenuItem].representedObject;
    if (!slider || !label || !info) return;
    if (sender != slider) slider.doubleValue += sender.tag;
    int value = (int)round(slider.doubleValue);
    label.stringValue = [NSString stringWithFormat:@"%d%@", value,info[@"unit"]];
    [self sendIndex:info[@"index"] value:@(value)];
}

- (NSView *)sliderFor:(NSDictionary *)info {
    NSArray *range = info[@"range"];
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0,0,250,32)];
    NSSlider *slider = [NSSlider sliderWithValue:[range[1] doubleValue]
        minValue:[range[0] doubleValue] maxValue:[range[2] doubleValue]
        target:self action:@selector(sliderChanged:)];
    slider.accessibilityLabel = info[@"label"];
    slider.tag = 10;
    slider.continuous = NO;
    slider.frame = NSMakeRect(35,5,122,22);
    [row addSubview:slider];
    NSTextField *label = [NSTextField labelWithString:
        [NSString stringWithFormat:@"%@%@",range[1],info[@"unit"]]];
    label.frame = NSMakeRect(191,7,56,18);
    label.tag = 11;
    label.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    [row addSubview:label];
    for (int sign = -1; sign <= 1; sign+=2) {
        NSButton *b = [NSButton buttonWithTitle:sign<0 ? @"−" : @"+"
            target:self action:@selector(sliderChanged:)];
        b.bordered = NO;
        b.frame = NSMakeRect(sign<0 ? 6 : 158,4,28,24);
        b.tag = sign;
        [row addSubview:b];
    }
    return row;
}

- (NSMenu *)menuWithEntries:(NSArray *)entries {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    for (NSDictionary *info in entries) {
        if (info[@"windowStyle"]) {
            if (self.windowBar.active) [menu addItem:[self.windowBar styleMenuItem]];
            continue;
        }
        if (!info.count) {
            if (menu.numberOfItems && !menu.itemArray.lastObject.separatorItem) {
                [menu addItem:NSMenuItem.separatorItem];
            }
            continue;
        }
        NSString *name = info[@"label"] ?: @"";
        if (info[@"hint"]) name = [NSString stringWithFormat:@"%@    %@",name,info[@"hint"]];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name action:@selector(choose:)
                                              keyEquivalent:@""];
        item.target = self;
        item.representedObject = info;
        item.enabled = info[@"index"] != nil;
        if ([info[@"checked"] boolValue]) item.state = NSControlStateValueOn;
        if (info[@"symbol"]) item.image = RDSymbol(info[@"symbol"],14);
        if (info[@"items"]) {
            item.enabled = YES;
            item.submenu = [self menuWithEntries:info[@"items"]];
        } else if (info[@"picker"]) {
            item.enabled = YES;
            RDToolbarGroup *chooser = [self group:[self monitorButtons:YES picker:YES]];
            NSView *pad = [[NSView alloc] initWithFrame:NSMakeRect(0,0,NSWidth(chooser.frame)+24,46)];
            [chooser setFrameOrigin:NSMakePoint(12,5)];
            [pad addSubview:chooser];
            item.view = pad;
        } else if (info[@"range"]) {
            item.view = [self sliderFor:info];
        }
        [menu addItem:item];
    }
    if (menu.itemArray.lastObject.separatorItem) [menu removeItemAtIndex:menu.numberOfItems-1];
    return menu;
}

- (void)endTracking {
    if (!self.request) return;
    NSDictionary *request = self.request;
    self.request = nil;
    [self.activeMenu cancelTracking];
    self.activeMenu = nil;
    [self.channel invokeMethod:@"dismiss" arguments:request];
}

- (void)activate:(RDSessionButton *)sender {
    if ((!self.toolbar && !self.windowBar.active) || self.config != sender.config ||
        [self.config[@"blocked"] boolValue] || !self.window.visible) return;
    NSString *key = sender.command;
    NSNumber *owner = self.config[@"owner"];
    if (![@[@"select",@"control",@"display",@"keyboard",@"chat",@"voice",@"more"] containsObject:key]) {
        BOOL picker = sender.enclosingMenuItem != nil;
        if (picker) [self.activeMenu cancelTracking];
        [self.channel invokeMethod:@"button" arguments:@{@"owner":owner,@"command":key,@"picker":@(picker)}];
        return;
    }
    [self endTracking];
    NSDictionary *request = @{@"owner":owner,@"command":key,@"request":@(++_sequence),
                              @"overflow":sender.overflow ?: @[]};
    self.request = request;
    __weak RDFullscreenToolbar *weakSelf = self;
    [self.channel invokeMethod:@"menu" arguments:request result:^(id entries) {
        // Do not start a nested AppKit menu event loop inside a Flutter message callback.
        dispatch_async(dispatch_get_main_queue(), ^{
            RDFullscreenToolbar *bar = weakSelf;
            if (!bar || bar.request != request) return;
            if ([entries isKindOfClass:NSArray.class] && [entries count] &&
                    sender.window && bar.window.isOnActiveSpace && NSApp.active &&
                    (bar.window.keyWindow || bar.window.mainWindow) &&
                    sender.config == bar.config) {
                bar.activeMenu = [bar menuWithEntries:entries];
                sender.trackingMenu = YES;
                sender.needsDisplay = YES;
                NSPoint pos = NSMakePoint(round(NSMidX(sender.bounds)-bar.activeMenu.size.width/2),-5);
                [bar.activeMenu popUpMenuPositioningItem:nil atLocation:pos inView:sender];
                sender.trackingMenu = NO;
                sender.needsDisplay = YES;
            }
            if (bar.request == request) [bar endTracking];
        });
    }];
}

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (object == self.toolbar && [path isEqual:@"displayMode"]) {
        // AppKit also notifies while inserting an item and reapplying the
        // current mode. Only rebuild after an actual mode change has finished.
        if ([change[NSKeyValueChangeOldKey] isEqual:change[NSKeyValueChangeNewKey]]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object == self.toolbar) [self apply];
        });
    } else {
        [super observeValueForKeyPath:path ofObject:object change:change context:context];
    }
}

- (void)detach {
    [self.toolbar removeObserver:self forKeyPath:@"displayMode"];
    [self endTracking];
    NSWindow *window = self.window;
    if (self.toolbar && window.toolbar == self.toolbar) {
        window.toolbar = self.previous;
        window.titlebarAppearsTransparent = self.transparent;
        window.titleVisibility = self.titleVisibility;
        if (@available(macOS 11.0,*)) window.toolbarStyle = self.style;
    }
    self.toolbar.delegate = nil;
    self.toolbar = nil;
    self.previous = nil;
    [self.windowBar refresh];
}

- (void)install {
    NSWindow *window = self.window;
    if (self.toolbar) return;
    self.lastWidth = NSWidth(window.frame);
    self.previous = window.toolbar;
    self.transparent = window.titlebarAppearsTransparent;
    self.titleVisibility = window.titleVisibility;
    if (@available(macOS 11.0,*)) {
        self.style = window.toolbarStyle;
        window.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    window.titlebarAppearsTransparent = NO;
    window.titleVisibility = NSWindowTitleHidden;
    NSToolbar *bar = [[NSToolbar alloc] initWithIdentifier:
        [NSString stringWithFormat:@"RustDesk.Session.%ld",(long)window.windowNumber]];
    bar.allowsUserCustomization = NO;
    bar.autosavesConfiguration = NO;
    bar.displayMode = NSToolbarDisplayModeIconOnly;
    bar.delegate = self;
    self.toolbar = bar;
    window.toolbar = bar;
    bar.visible = YES;
    [bar addObserver:self forKeyPath:@"displayMode"
             options:NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew context:NULL];
}

- (void)apply {
    if (!self.toolbar) {
        [self.windowBar refresh];
        return;
    }
    self.lastWidth = NSWidth(self.window.frame);
    NSArray *ids = [self toolbarDefaultItemIdentifiers:self.toolbar];
    NSArray *current = [self.toolbar.items valueForKey:@"itemIdentifier"];
    if (current.count < 2 || ![current.firstObject isEqual:@"rd.title"]) return;
    NSToolbarItem *title = self.toolbar.items.firstObject;
    ((NSTextField *)title.view).stringValue = self.config[@"title"] ?: @"";
    title.view.toolTip = self.config[@"title"];
    if (![current isEqual:ids]) {
        // Keep the detached toolbar and its title in place during a tab or
        // display change. Only the right-hand items depend on the session.
        while (self.toolbar.items.count > 2) {
            [self.toolbar removeItemAtIndex:self.toolbar.items.count - 1];
        }
        for (NSUInteger i = 2; i < ids.count; ++i) {
            [self.toolbar insertItemWithItemIdentifier:ids[i] atIndex:i];
        }
    } else {
        for (NSToolbarItem *item in self.toolbar.items) {
            if ([item.view isKindOfClass:RDToolbarGroup.class]) {
                item.view = [self controlsForItem:item];
            }
        }
    }
}

- (void)received:(id<RDToolbarChannel>)call reply:(RDReply)reply {
    if (!self.window) { reply(@NO); return; }
    NSDictionary *data = call.arguments;
    if ([call.method isEqual:@"prepare"]) {
        [self trackPresentation];
        [self trackPointer];
        if (self.window.delegate != self) {
            self.windowDelegate = self.window.delegate;
            self.window.delegate = self;
        }
    } else if ([call.method isEqual:@"update"]) {
        if (self.window.delegate != self) { reply(@NO); return; }
        if (![self.config isEqual:data]) {
            [self endTracking];
            self.config = data;
            [self apply];
        }
    } else if ([call.method isEqual:@"remove"] &&
               [self.config[@"owner"] isEqual:data[@"owner"]]) {
        [self endTracking];
        self.config = nil;
        [self apply];
    }
    reply(@YES);
}

- (void)entered:(NSNotification *)note { [self apply]; }

- (void)leaving:(NSNotification *)note { [self detach]; }

- (void)resize:(NSNotification *)note {
    if (self.lastWidth != NSWidth(self.window.frame)) [self apply];
}

- (instancetype)initWithWindow:(NSWindow *)window channel:(id<RDToolbarChannel>)channel {
    if ((self = [super init])) {
        self.window = window;
        self.channel = channel;
        __weak RDFullscreenToolbar *weakSelf = self;
        [channel setMethodCallHandler:^(id call, RDReply reply) {
            RDFullscreenToolbar *bar = weakSelf;
            if (bar) [bar received:call reply:reply];
            else reply(@NO);
        }];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(entered:) name:NSWindowDidEnterFullScreenNotification object:window];
        [nc addObserver:self selector:@selector(entered:) name:NSWindowDidExitFullScreenNotification object:window];
        [nc addObserver:self selector:@selector(leaving:) name:NSWindowWillExitFullScreenNotification object:window];
        [nc addObserver:self selector:@selector(leaving:) name:NSWindowWillCloseNotification object:window];
        [nc addObserver:self selector:@selector(resize:) name:NSWindowDidResizeNotification object:window];
    }
    return self;
}
@end

#import "window_toolbar.inc"

void RDRegisterFullscreenToolbar(void) {
    void (^registerChannels)(void) = ^{
        static char registration;
        Class channelClass = NSClassFromString(@"FlutterMethodChannel");
        Class flutter = NSClassFromString(@"FlutterViewController");
        if (!channelClass || !flutter) return;
        for (NSWindow *window in NSApp.windows) {
            id controller = window.contentViewController;
            if (![controller isKindOfClass:flutter] ||
                objc_getAssociatedObject(controller,&registration)) continue;
            id<RDToolbarChannel> engine = [(id<RDToolbarChannel>)controller engine];
            id<RDToolbarChannel> channel = [(Class<RDToolbarChannel>)channelClass
                methodChannelWithName:@"rustdesk/macos/fullscreen-toolbar"
                binaryMessenger:engine.binaryMessenger];
            if (!channel) continue;
            RDFullscreenToolbar *bar = [[RDFullscreenToolbar alloc] initWithWindow:window channel:channel];
            objc_setAssociatedObject(controller,&registration,bar,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    };
    if (@available(macOS 11.0, *)) {
        if (NSThread.isMainThread) registerChannels();
        else dispatch_async(dispatch_get_main_queue(),registerChannels);
    }
}
