// Private windowed presentation for fullscreen_toolbar.m. Keep its NSToolbar
// as the previous toolbar so AppKit restores it after the full-screen Space.
@interface RDPeerButton : NSButton
@property(nonatomic,copy) NSDictionary *peer;
@property(nonatomic,copy) NSString *caption;
@property(nonatomic,copy) NSString *suffix;
@property(nonatomic) BOOL selected;
@property(nonatomic) BOOL segmented;
@property(nonatomic) BOOL inside;
@property(nonatomic,strong) NSTrackingArea *area;
@property(nonatomic,strong) NSButton *closeButton;
@end

static NSFont *RDPeerFont(BOOL segmented, BOOL selected) {
    return [NSFont systemFontOfSize:segmented ? 13 : 15
                             weight:selected ? NSFontWeightSemibold : NSFontWeightMedium];
}

static CGFloat RDTextWidth(NSString *text, NSFont *font) {
    return ceil([text sizeWithAttributes:@{NSFontAttributeName:font}].width);
}

static CGFloat RDPeerBadgeWidth(NSDictionary *peer) {
    return ([peer[@"unread"] integerValue] ? 26 : 0) +
           ([peer[@"recording"] boolValue] ? 12 : 0) +
           ([peer[@"calling"] boolValue] ? 12 : 0);
}

static NSString *RDShield(NSDictionary *peer) {
    if (!peer[@"secure"]) return @"display";
    return [peer[@"secure"] boolValue] ? @"checkmark.shield" : @"xmark.shield";
}

static NSColor *RDShieldColor(NSDictionary *peer) {
    return peer[@"secure"] && ![peer[@"secure"] boolValue]
        ? NSColor.systemRedColor : NSColor.secondaryLabelColor;
}

@implementation RDPeerButton
- (BOOL)isFlipped { return NO; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)rightMouseDown:(NSEvent *)event {
    if (self.enclosingMenuItem) return;
    [NSApp sendAction:@selector(peerMenu:) to:self.target from:self];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.area) [self removeTrackingArea:self.area];
    self.area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingActiveInActiveApp|NSTrackingMouseEnteredAndExited|NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:self.area];
}
- (void)mouseEntered:(NSEvent *)event {
    self.inside = YES;
    self.closeButton.hidden = NO;
    self.needsDisplay = YES;
}
- (void)mouseExited:(NSEvent *)event {
    self.inside = NO;
    self.closeButton.hidden = YES;
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    NSRect r = self.bounds;
    BOOL inList = self.enclosingMenuItem != nil;
    BOOL dark = RDDark(self.effectiveAppearance);
    NSColor *ink = self.selected ? NSColor.labelColor : NSColor.secondaryLabelColor;
    if (self.segmented && self.selected) {
        RDRound(r, 15, [NSColor colorWithWhite:dark ? .39 : 1 alpha:1]);
    } else if (self.inside || self.highlighted) {
        RDRound(r, 15, [NSColor.labelColor colorWithAlphaComponent:.08]);
    }
    CGFloat cy = NSMidY(r), left = inList ? 26 : self.segmented ? 9 : 5;
    if (inList && self.selected) {
        RDDrawSymbol(RDSymbol(@"checkmark",12), NSMakeRect(7,cy-5,12,10),ink);
    }
    RDDrawSymbol(RDSymbol(RDShield(self.peer),13), NSMakeRect(left,cy-8,15,16),
                 RDShieldColor(self.peer));
    left += 20;
    CGFloat x = NSWidth(r) - (self.segmented ? 22 : 6);
    if (self.selected && !self.segmented && !inList) x -= 13;
    if (self.selected && !inList && (!self.closeButton || self.closeButton.hidden)) {
        RDDrawSymbol(RDSymbol(@"chevron.down",9), NSMakeRect(x+3,cy-3,10,6), NSColor.secondaryLabelColor);
    }
    if (self.suffix.length) {
        NSDictionary *attr = @{NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
        NSSize s = [self.suffix sizeWithAttributes:attr];
        x -= s.width + 5;
        [self.suffix drawAtPoint:NSMakePoint(x,cy-s.height/2) withAttributes:attr];
        [NSColor.separatorColor setFill];
        NSRectFill(NSMakeRect(x-6,cy-7,.6,14));
        x -= 12;
    }
    NSInteger unread = [self.peer[@"unread"] integerValue];
    if (unread > 0) {
        CGFloat size = unread < 10 ? 16 : 21;
        x -= size;
        RDRound(NSMakeRect(x,cy-8,size,16),8,NSColor.systemBlueColor);
        NSDictionary *attr = @{NSFontAttributeName:[NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName:NSColor.whiteColor};
        NSString *badge = unread > 99 ? @"99+" : [@(unread) stringValue];
        NSSize s = [badge sizeWithAttributes:attr];
        [badge drawAtPoint:NSMakePoint(x+(size-s.width)/2,cy-s.height/2) withAttributes:attr];
        x -= 5;
    }
    BOOL tight = !self.segmented && !inList &&
        NSWidth(r) < 96 + RDPeerBadgeWidth(self.peer);
    for (NSString *flag in @[@"recording",@"calling"]) {
        if (![self.peer[flag] boolValue]) continue;
        if (!tight) x -= 12;
        CGFloat dotY = tight ? cy + ([flag isEqual:@"calling"] ? -11 : 11) : cy;
        RDRound(NSMakeRect(x+3,dotY-3.5,7,7),3.5,
            [flag isEqual:@"calling"] ? NSColor.systemGreenColor : NSColor.systemRedColor);
    }
    NSFont *font = RDPeerFont(self.segmented || inList || tight, self.selected);
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{NSFontAttributeName:font,NSForegroundColorAttributeName:ink,
                             NSParagraphStyleAttributeName:style};
    CGFloat height = ceil([self.caption sizeWithAttributes:attrs].height);
    [self.caption drawInRect:NSMakeRect(left,cy-height/2,MAX(0,x-left),height) withAttributes:attrs];
}
@end

@interface RDWindowToolbar ()
@property(nonatomic,weak) RDFullscreenToolbar *host;
@property(nonatomic,strong) id<RDToolbarChannel> channel;
@property(nonatomic,strong) NSToolbar *bar;
@property(nonatomic,copy) NSDictionary *state;
@property(nonatomic,strong) NSMenu *menu;
@property(nonatomic) CGFloat inset;
@property(nonatomic,copy) NSArray *groups;
@property(nonatomic,copy) NSArray *overflow;
@property(nonatomic,strong) NSView *strip;
@property(nonatomic) BOOL showAdd;
@property(nonatomic) BOOL showRestore;
@property(nonatomic) BOOL updating;
@end

@implementation RDWindowToolbar

- (instancetype)initWithHost:(RDFullscreenToolbar *)host messenger:(id)messenger {
    if ((self = [super init])) {
        self.host = host;
        self.channel = [(Class<RDToolbarChannel>)NSClassFromString(@"FlutterMethodChannel")
            methodChannelWithName:@"rustdesk/macos/window-tabs" binaryMessenger:messenger];
        __weak RDWindowToolbar *weakSelf = self;
        [self.channel setMethodCallHandler:^(id<RDToolbarChannel> call, RDReply reply) {
            RDWindowToolbar *windowBar = weakSelf;
            if (!windowBar) { reply(nil); return; }
            if ([call.method isEqual:@"attach"]) {
                reply([windowBar attach]);
                return;
            }
            if ([call.method isEqual:@"tabs"]) {
                windowBar.state = call.arguments;
            } else if ([call.method isEqual:@"clear"] &&
                       [windowBar.state[@"selection"] isEqual:call.arguments]) {
                windowBar.state = nil;
            } else {
                reply(nil);
                return;
            }
            [windowBar cancelMenu];
            [windowBar refresh];
            reply(nil);
        }];
    }
    return self;
}

- (BOOL)active {
    return self.bar && self.host.window.toolbar == self.bar && !self.host.toolbar;
}

- (BOOL)tracking { return self.menu != nil; }

- (void)recoverFullscreen:(BOOL)fullscreen {
    if (!self.bar) return;
    if (fullscreen) [self.host install];
    [self.channel invokeMethod:@"recoverFullscreen" arguments:@(fullscreen)];
}

- (NSNumber *)attach {
    NSWindow *window = self.host.window;
    if (self.active) return @(self.inset);
    if (!window || window.delegate != self.host || window.toolbar ||
        !(window.styleMask & NSWindowStyleMaskFullSizeContentView)) return nil;
    NSToolbar *bar = [[NSToolbar alloc] initWithIdentifier:
        [NSString stringWithFormat:@"RustDesk.Window.%ld",(long)window.windowNumber]];
    bar.allowsUserCustomization = NO;
    bar.autosavesConfiguration = NO;
    bar.displayMode = NSToolbarDisplayModeIconOnly;
    bar.delegate = self;
    self.bar = bar;
    window.movable = YES;
    window.toolbarStyle = NSWindowToolbarStyleUnified;
    window.titlebarAppearsTransparent = NO;
    window.titleVisibility = NSWindowTitleHidden;
    window.toolbar = bar;
    bar.visible = YES;
    [window.contentView.superview layoutSubtreeIfNeeded];
    self.inset = [self measuredInset];
    [window addObserver:self forKeyPath:@"contentLayoutRect" options:0 context:NULL];
    [bar addObserver:self forKeyPath:@"displayMode"
        options:NSKeyValueObservingOptionOld|NSKeyValueObservingOptionNew context:NULL];
    [self refresh];
    return @(self.inset);
}

- (CGFloat)measuredInset {
    NSWindow *w = self.host.window;
    CGFloat top = NSMaxY([w.contentView convertRect:w.contentView.bounds toView:nil]);
    CGFloat height = ceil(top - NSMaxY(w.contentLayoutRect));
    return height > 0 ? height : (self.captions ? 66 : 52);
}

- (void)reportInset {
    if (!self.active || (self.host.window.styleMask & NSWindowStyleMaskFullScreen)) return;
    CGFloat height = [self measuredInset];
    if (height == self.inset) return;
    self.inset = height;
    [self.channel invokeMethod:@"inset" arguments:@(height)];
}

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object
        change:(NSDictionary *)change context:(void *)context {
    if (object == self.bar && [path isEqual:@"displayMode"]) {
        if ([change[NSKeyValueChangeOldKey] isEqual:change[NSKeyValueChangeNewKey]]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.bar.displayMode == NSToolbarDisplayModeLabelOnly) {
                self.bar.displayMode = NSToolbarDisplayModeIconAndLabel;
            } else {
                [self refresh];
            }
        });
    } else if (object == self.host.window && [path isEqual:@"contentLayoutRect"]) {
        [self reportInset];
    } else {
        [super observeValueForKeyPath:path ofObject:object change:change context:context];
    }
}

- (BOOL)captions { return self.bar.displayMode == NSToolbarDisplayModeIconAndLabel; }

- (NSDictionary *)current {
    for (NSDictionary *peer in self.state[@"tabs"]) {
        if ([peer[@"token"] isEqual:self.state[@"selection"]]) return peer;
    }
    return nil;
}

- (void)cancelMenu {
    [self.menu cancelTracking];
    self.menu = nil;
}

- (void)send:(NSString *)command peer:(NSDictionary *)peer {
    if (!self.active || !self.state || [self.current[@"locked"] boolValue]) return;
    if (peer && ![self.state[@"tabs"] containsObject:peer]) return;
    [self.channel invokeMethod:@"tab" arguments:@{@"selection":self.state[@"selection"],
        @"token":peer[@"token"] ?: @"", @"command":command}];
}

- (void)add:(id)sender { [self send:@"new" peer:nil]; }
- (void)restore:(id)sender { [self send:@"hide" peer:self.current]; }

- (void)activatePeer:(RDPeerButton *)button {
    if (!button.segmented && [self.state[@"tabs"] count] > 1) [self tabList:button];
    else if (button.selected) [self peerMenu:button];
    else [self send:@"select" peer:button.peer];
}

- (void)closePeer:(NSButton *)sender {
    RDPeerButton *button = (RDPeerButton *)sender.superview;
    [self send:@"close" peer:button.peer];
}

- (void)choosePeer:(NSMenuItem *)item {
    NSDictionary *choice = item.representedObject;
    [self send:choice[@"command"] peer:choice[@"peer"]];
}

- (void)mode:(NSMenuItem *)item {
    self.bar.displayMode = item.tag;
}

- (NSMenuItem *)styleMenuItem {
    BOOL chinese = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
    NSMenuItem *parent = [[NSMenuItem alloc] initWithTitle:chinese ? @"工具栏显示方式" : @"Toolbar appearance"
        action:nil keyEquivalent:@""];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:parent.title];
    for (NSNumber *mode in @[@(NSToolbarDisplayModeIconOnly),@(NSToolbarDisplayModeIconAndLabel)]) {
        BOOL text = mode.integerValue == NSToolbarDisplayModeIconAndLabel;
        NSString *label = chinese ? (text ? @"图标和文本" : @"仅图标") :
            (text ? @"Icon and text" : @"Icon only");
        NSMenuItem *item = [menu addItemWithTitle:label action:@selector(mode:) keyEquivalent:@""];
        item.tag = mode.integerValue;
        item.state = self.captions == text ? NSControlStateValueOn : NSControlStateValueOff;
        item.target = self;
    }
    parent.submenu = menu;
    return parent;
}

- (void)popup:(NSMenu *)menu at:(NSView *)view {
    if (!self.active || !view.window || [self.current[@"locked"] boolValue]) return;
    [self.host endTracking];
    [self.host mouseExited:nil];
    self.menu = menu;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0,-5) inView:view];
    if (self.menu == menu) self.menu = nil;
    [self.host mouseEntered:nil];
}

- (NSString *)caption:(NSDictionary *)peer {
    NSString *name = peer[@"name"];
    NSInteger count = 0, position = 0;
    for (NSDictionary *p in self.state[@"tabs"]) {
        if (![p[@"name"] isEqual:name]) continue;
        ++count;
        if ([p[@"token"] isEqual:peer[@"token"]]) position = count;
    }
    return count > 1 ? [NSString stringWithFormat:@"%ld · %@",(long)position,name] : name;
}

- (NSString *)hint:(NSDictionary *)peer {
    NSMutableArray *lines = [NSMutableArray arrayWithObject:[self caption:peer]];
    if (peer[@"route"]) [lines addObject:peer[@"route"]];
    if ([peer[@"fingerprint"] length]) {
        [lines addObject:[NSString stringWithFormat:@"%@\n%@",self.state[@"fingerprint"],peer[@"fingerprint"]]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSMenu *)details:(NSDictionary *)peer {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:[self caption:peer] action:nil keyEquivalent:@""].enabled = NO;
    if (peer[@"route"]) {
        NSMenuItem *route = [menu addItemWithTitle:peer[@"route"] action:nil keyEquivalent:@""];
        route.image = RDSymbol(RDShield(peer),14);
        route.enabled = NO;
        NSString *fp = peer[@"fingerprint"];
        NSMenuItem *identity = [menu addItemWithTitle:self.state[@"fingerprint"] action:nil keyEquivalent:@""];
        identity.submenu = [[NSMenu alloc] initWithTitle:@""];
        [identity.submenu addItemWithTitle:fp.length ? fp : @"N/A" action:nil keyEquivalent:@""];
    }
    NSDictionary *actions = peer[@"actions"];
    for (NSString *key in @[@"copy",@"hide",@"move",@"restart",@"lock",@"sas",@"close"]) {
        if (!actions[key]) continue;
        if ([@[@"hide",@"restart",@"close"] containsObject:key]) [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *item = [menu addItemWithTitle:actions[key] action:@selector(choosePeer:) keyEquivalent:@""];
        item.representedObject = @{@"peer":peer,@"command":key};
        item.target = self;
    }
    if (!self.showAdd) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:self.state[@"new"] action:@selector(add:) keyEquivalent:@""].target = self;
    }
    return menu;
}

- (void)peerMenu:(RDPeerButton *)button {
    [self popup:[self details:button.peer] at:button];
}

- (void)chooseRow:(RDPeerButton *)sender {
    [self cancelMenu];
    [self send:@"select" peer:sender.peer];
}

- (void)inspectRow:(NSButton *)sender {
    NSDictionary *peer = sender.enclosingMenuItem.representedObject[@"peer"];
    NSView *anchor = self.strip.subviews.firstObject;
    [self cancelMenu];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (anchor.window && [self.state[@"tabs"] containsObject:peer]) {
            [self popup:[self details:peer] at:anchor];
        }
    });
}

- (void)tabList:(RDPeerButton *)button {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:self.state[@"connection"]];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:self.state[@"connection"] action:nil keyEquivalent:@""].enabled = NO;
    for (NSDictionary *peer in self.state[@"tabs"]) {
        NSString *title = [self caption:peer];
        NSMenuItem *item = [menu addItemWithTitle:title action:@selector(choosePeer:) keyEquivalent:@""];
        item.representedObject = @{@"peer":peer,@"command":@"select"};
        item.target = self;
        NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0,0,240,29)];
        RDPeerButton *pick = [self peerButton:peer rect:NSMakeRect(4,0,201,29) segmented:NO suffix:nil];
        pick.action = @selector(chooseRow:);
        NSButton *info = [NSButton buttonWithImage:RDSymbol(@"info.circle",14)
            target:self action:@selector(inspectRow:)];
        info.frame = NSMakeRect(206,0,29,29);
        info.bordered = NO;
        info.toolTip = [self hint:peer];
        info.accessibilityLabel = [NSString stringWithFormat:@"%@ · %@",self.state[@"connection"],title];
        [row addSubview:pick];
        [row addSubview:info];
        item.view = row;
    }
    if (!self.showAdd) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:self.state[@"new"] action:@selector(add:) keyEquivalent:@""].target = self;
    }
    [self popup:menu at:button];
}

- (RDPeerButton *)peerButton:(NSDictionary *)peer rect:(NSRect)rect segmented:(BOOL)segmented
        suffix:(NSString *)suffix {
    RDPeerButton *b = [[RDPeerButton alloc] initWithFrame:rect];
    b.peer = peer;
    b.title = @"";
    b.caption = [self caption:peer];
    b.toolTip = [self hint:peer];
    b.selected = peer == self.current;
    b.segmented = segmented;
    b.suffix = suffix;
    b.bordered = NO;
    b.refusesFirstResponder = YES;
    b.target = self;
    b.action = @selector(activatePeer:);
    b.accessibilityLabel = suffix.length ? [b.caption stringByAppendingFormat:@" %@",suffix] : b.caption;
    b.accessibilityHelp = b.toolTip;
    b.accessibilitySelected = b.selected;
    if (segmented) {
        NSButton *close = [NSButton buttonWithImage:RDSymbol(@"xmark",10)
            target:self action:@selector(closePeer:)];
        close.frame = NSMakeRect(NSWidth(rect)-21,6,18,18);
        close.bordered = NO;
        close.refusesFirstResponder = YES;
        close.toolTip = [NSString stringWithFormat:@"%@ · %@",peer[@"actions"][@"close"],b.caption];
        close.hidden = YES;
        b.closeButton = close;
        [b addSubview:close];
    }
    return b;
}

- (CGFloat)tabWidth:(NSDictionary *)peer {
    CGFloat preferred = RDTextWidth([self caption:peer],RDPeerFont(YES,YES));
    return MIN(184,preferred + 54 + RDPeerBadgeWidth(peer));
}

- (NSView *)stripWithSpace:(CGFloat)space {
    NSArray *peers = self.state[@"tabs"];
    NSDictionary *current = self.current;
    if (!current) return [[NSView alloc] initWithFrame:NSMakeRect(0,0,12,36)];
    BOOL locked = [current[@"locked"] boolValue];
    NSMutableArray *widths = [NSMutableArray array];
    CGFloat total = 4;
    if (peers.count > 1 && !locked && peers.count*90 <= space) {
        for (NSDictionary *peer in peers) {
            CGFloat w = [self tabWidth:peer];
            total += w + 2;
            [widths addObject:@(w)];
        }
        if (total <= space) {
            RDToolbarGroup *group = [[RDToolbarGroup alloc] initWithFrame:NSMakeRect(0,0,total,36)];
            CGFloat left = 3;
            for (NSUInteger i=0;i<peers.count;++i) {
                CGFloat width = [widths[i] doubleValue];
                [group addSubview:[self peerButton:peers[i] rect:NSMakeRect(left,3,width,30)
                    segmented:YES suffix:nil]];
                left += width+2;
            }
            return group;
        }
    }
    NSString *suffix = @"";
    if (peers.count > 1 && space >= 120 + RDPeerBadgeWidth(current)) {
        suffix = [@(peers.count) stringValue];
        if (space > 145 && [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"]) {
            suffix = [suffix stringByAppendingString:@" 台"];
        }
    }
    CGFloat name = RDTextWidth([self caption:current],RDPeerFont(NO,YES));
    CGFloat trailer = suffix.length ? RDTextWidth(suffix,[NSFont systemFontOfSize:12])+18 : 0;
    CGFloat width = MIN(space,MIN(name,275)+47+RDPeerBadgeWidth(current)+trailer);
    if (locked) {
        NSTextField *label = [NSTextField labelWithString:self.state[@"relative"]];
        label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        label.textColor = NSColor.systemOrangeColor;
        [label sizeToFit];
        return label;
    }
    NSTextField *strip = [NSTextField labelWithString:@""];
    strip.frame = NSMakeRect(0,0,MAX(width,45),36);
    [strip addSubview:[self peerButton:current rect:strip.bounds segmented:NO suffix:suffix]];
    return strip;
}

// A group is the same array of button specs used by the fullscreen toolbar.
// Filter with the active session's labels before measuring any widths.
- (NSArray *)enabledButtons:(NSArray *)specs {
    NSMutableArray *items = [NSMutableArray array];
    for (NSArray *s in specs) {
        if (!s.count || self.host.config[@"labels"][s[0]]) [items addObject:s];
    }
    return items;
}

- (NSString *)label:(NSString *)key {
    return self.host.config[@"captions"][key] ?: self.host.config[@"labels"][key] ?: @"";
}

- (BOOL)showLabels {
    return self.captions && NSWidth(self.host.window.frame) >= 440;
}

- (CGFloat)cost:(NSArray *)specs {
    CGFloat width = 0;
    for (NSArray *s in specs) {
        if (!s.count) { if (!self.showLabels) ++width; continue; }
        CGFloat w = [s[2] doubleValue];
        if (self.showLabels) {
            CGFloat label = RDTextWidth([self label:s[0]],[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]);
            w = MAX(MAX(43,w),label+18)+8;
        }
        width += w;
    }
    return width && !self.showLabels ? width+8 : width;
}

- (void)layoutItems {
    NSDictionary *peer = self.current;
    NSDictionary *config = self.host.config;
    CGFloat width = NSWidth(self.host.window.frame);
    CGFloat available = MAX(88,width-115);
    BOOL locked = [peer[@"locked"] boolValue];
    self.showAdd = peer && !locked && width >= 390;
    self.showRestore = [peer[@"hidden"] boolValue] && !locked;
    if (self.showAdd) available -= 44;
    if (self.showRestore) available -= 45;
    NSMutableArray *groups = [NSMutableArray array], *overflow = [NSMutableArray array];
    if (!locked && !self.showRestore && ![config[@"hidden"] boolValue] &&
        [config[@"session"] isEqual:peer[@"token"]]) {
        NSArray *controls = [self enabledButtons:[self.host buttonsForGroup:@"rd.controls"]];
        NSArray *chat = [self enabledButtons:[self.host buttonsForGroup:@"rd.chat"]];
        NSArray *close = [self.host buttonsForGroup:@"rd.close"];
        NSArray *more = @[@[@"more",@"ellipsis",@41]];
        NSArray *monitors = @[];
        BOOL multi = [config[@"screens"] count] > 1;
        NSArray *peers = self.state[@"tabs"];
        CGFloat title = peers.count > 1 ? 154 : 125;
        // Prefer compact monitor and chat controls to losing the row of tabs
        // only because the newly selected machine has more displays.
        if (peers.count > 1 && peers.count*90 <= available) {
            CGFloat all = 4;
            for (NSDictionary *tab in peers) all += [self tabWidth:tab]+2;
            if (all+[self cost:close]+[self cost:controls]+[self cost:more] <= available) {
                title = MAX(title,all);
            }
        }
        CGFloat room = available - title - [self cost:close];
        CGFloat common = [self cost:controls] + [self cost:chat];
        if (multi) {
            BOOL direct = [config[@"direct"] boolValue];
            monitors = [self enabledButtons:[self.host monitorButtons:direct picker:NO]];
            if (direct && [self cost:monitors] + common > room) {
                monitors = [self enabledButtons:[self.host monitorButtons:NO picker:NO]];
            }
            if ([self cost:monitors] + common > room) {
                monitors = @[monitors.lastObject];
            }
            if ([self cost:monitors] + common > room) {
                if (config[@"labels"][@"cycle"]) [overflow addObject:@"cycle"];
                [overflow addObject:@"select"];
                monitors = @[];
            }
        }
        if (monitors.count) [groups addObject:monitors];
        if (common > room || overflow.count) {
            if ([self cost:controls]+[self cost:more] > room) {
                for (NSArray *s in controls) [overflow addObject:s[0]];
            } else {
                [groups addObject:controls];
            }
            for (NSArray *s in chat) [overflow addObject:s[0]];
            [groups addObject:more];
        } else {
            [groups addObject:controls];
            if (chat.count) [groups addObject:chat];
        }
        [groups addObject:close];
    }
    NSMutableArray *items = [NSMutableArray array];
    for (NSArray *group in groups) {
        available -= [self cost:group];
        if (self.showLabels) {
            for (NSArray *s in group) {
                if (s.count) [items addObject:@[@[s[0],s[1],@(MAX(43,[s[2] integerValue]))]]];
            }
        } else {
            [items addObject:group];
        }
    }
    self.strip = [self stripWithSpace:available];
    self.groups = items;
    self.overflow = overflow;
}

- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar {
    NSMutableArray *ids = [NSMutableArray arrayWithObject:@"rd.tabs"];
    if (self.showAdd) [ids addObjectsFromArray:@[NSToolbarSpaceItemIdentifier,@"rd.add"]];
    [ids addObject:NSToolbarFlexibleSpaceItemIdentifier];
    if (self.showRestore) [ids addObject:@"rd.restore"];
    for (NSArray *group in self.groups) {
        if (group != self.groups.firstObject) [ids addObject:NSToolbarSpaceItemIdentifier];
        [ids addObject:[@"rd.action." stringByAppendingString:group.firstObject[0]]];
    }
    return ids;
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar {
    return [self toolbarDefaultItemIdentifiers:toolbar];
}

- (void)populate:(NSToolbarItem *)item {
    NSString *key = item.itemIdentifier;
    NSView *view;
    item.label = @"";
    if ([key isEqual:@"rd.tabs"]) {
        view = self.strip;
    } else if ([key isEqual:@"rd.add"] || [key isEqual:@"rd.restore"]) {
        BOOL add = [key isEqual:@"rd.add"];
        RDToolbarGroup *holder = [[RDToolbarGroup alloc] initWithFrame:NSMakeRect(0,0,36,36)];
        NSButton *button = [NSButton buttonWithImage:RDSymbol(add ? @"plus" : @"eye",16)
            target:self action:add ? @selector(add:) : @selector(restore:)];
        button.bordered = NO;
        button.refusesFirstResponder = YES;
        button.frame = holder.bounds;
        button.toolTip = add ? self.state[@"new"] : self.current[@"actions"][@"hide"];
        button.accessibilityLabel = button.toolTip;
        [holder addSubview:button];
        view = holder;
    } else {
        NSString *command = key.pathExtension;
        for (NSArray *group in self.groups) {
            if (![group.firstObject[0] isEqual:command]) continue;
            view = [self.host group:group];
            for (RDSessionButton *button in view.subviews) {
                if ([button.command isEqual:@"more"]) button.overflow = self.overflow;
                if ([button.command isEqual:@"close"]) {
                    button.toolTip = [NSString stringWithFormat:@"%@ · %@",button.toolTip,[self caption:self.current]];
                    button.accessibilityLabel = button.toolTip;
                }
            }
            if (self.showLabels) item.label = [self label:command];
            break;
        }
    }
    if (!view) return;
    // Plain title fields opt out of AppKit's extra shared glass. Otherwise
    // after a width change its old hit area can swallow a neighboring button.
    if (![view isKindOfClass:NSTextField.class]) {
        NSTextField *holder = [NSTextField labelWithString:@""];
        holder.frame = view.frame;
        [holder addSubview:view];
        view = holder;
    }
    if (view.subviews.count) view.accessibilityElement = NO;
    [NSLayoutConstraint activateConstraints:@[
        [view.widthAnchor constraintEqualToConstant:NSWidth(view.frame)],
        [view.heightAnchor constraintEqualToConstant:NSHeight(view.frame)],
    ]];
    item.view = view;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar itemForItemIdentifier:(NSString *)key
        willBeInsertedIntoToolbar:(BOOL)inserted {
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:key];
    item.autovalidates = NO;
    item.visibilityPriority = NSToolbarItemVisibilityPriorityHigh;
    [self populate:item];
    return item;
}

- (void)refresh {
    if (!self.active || self.updating) return;
    self.updating = YES;
    self.host.lastWidth = NSWidth(self.host.window.frame);
    [self layoutItems];
    NSArray *ids = [self toolbarDefaultItemIdentifiers:self.bar];
    NSArray *previous = [self.bar.items valueForKey:@"itemIdentifier"];
    if (![previous isEqual:ids]) {
        for (NSUInteger i=previous.count; i>1; --i) [self.bar removeItemAtIndex:i-1];
        [self populate:self.bar.items.firstObject];
        for (NSUInteger i=1;i<ids.count;++i) [self.bar insertItemWithItemIdentifier:ids[i] atIndex:i];
    } else {
        for (NSToolbarItem *item in self.bar.items) {
            if ([item.itemIdentifier hasPrefix:@"rd."]) [self populate:item];
        }
    }
    self.updating = NO;
    [self reportInset];
}
@end
