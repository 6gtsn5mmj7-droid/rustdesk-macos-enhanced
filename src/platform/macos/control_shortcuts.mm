#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include <algorithm>
#include <bitset>
#include <set>
#include <unistd.h>

// All state and callbacks belong to the main run loop and one remote window.
using Sender = bool (*)(uint16_t, bool);
using LeftKeySender = bool (*)(uint16_t,uint32_t,uint8_t,bool,bool);
using LogiF11Sender = bool (*)(bool, bool);
extern "C" void MacStartLeftModifiers(LeftKeySender);
extern "C" void MacStopLeftModifiers();
extern "C" void MacResetLeftModifiers();
extern "C" bool MacConsumeLeftKey(CGEventType,CGEventRef);
extern "C" bool MacSessionShortcut(CGKeyCode,CGEventFlags);
extern "C" void MacResetSessionShortcuts();
struct Shortcut {
    CGKeyCode key, modifier;
    CGEventFlags flag;
    int heldKey = -1;
    bool remoteModifierDown = false;
};
static Shortcut inputSource{kVK_Space, kVK_Control, kCGEventFlagMaskControl};
static Shortcut switchApp{kVK_Tab, kVK_Command, kCGEventFlagMaskCommand};
static std::bitset<kVK_UpArrow - kVK_LeftArrow + 1> controlArrows;
static Sender sendKey;
static LogiF11Sender sendLogiF11;
static NSInteger windowNumber;
static CFMachPortRef tap, arrowTap;
static CFRunLoopSourceRef source;
static NSTimer *hidCheck;
static std::set<uint32_t> keyboardFilters;
static id localMonitor, resignObserver;
static EventHotKeyRef spaceHotKey;
static EventHandlerRef spaceHandler;
static void *symbolicMode;
static bool remappedFunctionKeys;
static constexpr UInt32 hotKeySignature = 'RdSk';

static bool focused() {
    NSWindow *w = NSApp.keyWindow;
    return sendKey && NSApp.active && w && w.windowNumber == windowNumber &&
           !NSApp.modalWindow && !w.attachedSheet;
}

static void finish(Shortcut &shortcut) {
    if (shortcut.remoteModifierDown) {
        shortcut.remoteModifierDown = false;
        sendKey(shortcut.modifier, false);
    }
}

static bool press(Shortcut &s, CGKeyCode physicalKey) {
    if (!sendKey(s.key, !s.remoteModifierDown)) return false;
    s.remoteModifierDown = true;
    s.heldKey = physicalKey;
    return true;
}

static bool isArrow(int64_t code) {
    return code >= kVK_LeftArrow && code <= kVK_UpArrow;
}

// On the two-button Options+ profile both HID events are bare F11. Only
// the Control+Option one has a trailing flags reset from the driver.
// With BetterTouchTool running the click may not reach Session at all.
static pid_t logiF11Owner;
static NSTimer *logiF11Release;
static bool logiF11Modified;

static void finishLogiF11(bool deliver, bool reset = false) {
    const bool modified = logiF11Modified || reset;
    [logiF11Release invalidate];
    logiF11Release = nil;
    logiF11Owner = 0;
    logiF11Modified = false;
    if (deliver && sendLogiF11 && focused()) sendLogiF11(true, modified);
}

static CGEventFlags logiModifiers() {
    const auto hid = kCGEventSourceStateHIDSystemState;
    auto flags = CGEventSourceFlagsState(hid);
    if (CGEventSourceKeyState(hid, kVK_Control) || CGEventSourceKeyState(hid, kVK_RightControl))
        flags |= kCGEventFlagMaskControl;
    if (CGEventSourceKeyState(hid, kVK_Option) || CGEventSourceKeyState(hid, kVK_RightOption))
        flags |= kCGEventFlagMaskAlternate;
    return flags;
}

static bool consumeLogiF11(CGEventType type, CGEventRef event) {
    if (!sendLogiF11 || !event) return false;
    if (type == kCGEventFlagsChanged) {
        if (!logiF11Release) return false;
    } else if ((type != kCGEventKeyDown && type != kCGEventKeyUp) ||
               CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) != kVK_F11) return false;
    const auto pid = (pid_t)CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID);
    if (pid <= 0 || CGEventGetIntegerValueField(event, kCGEventSourceUserData) == 100) return false;
    const auto flags = CGEventGetFlags(event);
    constexpr auto chord = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate;
    constexpr auto mask = chord | kCGEventFlagMaskShift | kCGEventFlagMaskCommand;
    constexpr auto device = NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK |
        NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK | NX_DEVICELCMDKEYMASK |
        NX_DEVICERCMDKEYMASK | NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK;
    if (type == kCGEventFlagsChanged) {
        const auto code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (pid == logiF11Owner && !(flags & (mask | device | kCGEventFlagMaskSecondaryFn)) &&
            (code < kVK_RightCommand || code > kVK_Function))
            finishLogiF11(true, true);
        return false;
    }
    if (type == kCGEventKeyUp) {
        if (pid != logiF11Owner || logiF11Release) return false;
        if (logiF11Modified || (flags & mask) == chord || (logiModifiers() & mask) == chord) {
            finishLogiF11(true, true);
        } else {
            // The driver's flags-up followed F11-up by 20 ms on the MacBook.
            logiF11Release = [NSTimer timerWithTimeInterval:0.060 repeats:NO block:^(NSTimer *) {
                finishLogiF11(true);
            }];
            [NSRunLoop.mainRunLoop addTimer:logiF11Release forMode:NSRunLoopCommonModes];
        }
        return true;
    }
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat))
        return logiF11Owner == pid && !logiF11Release;
    if ((flags & (mask | device)) ||
        !(flags & kCGEventFlagMaskSecondaryFn) ||
        CGEventGetIntegerValueField(event, kCGEventSourceUserData) != 0 ||
        CGEventGetIntegerValueField(event, kCGEventSourceStateID) != kCGEventSourceStateHIDSystemState)
        return false;
    const auto mods = logiModifiers() & mask;
    if (mods && mods != chord) return false;
    auto app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (![app.bundleIdentifier hasPrefix:@"com.logi."] || !focused() ||
        ![NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.hegenberg.BetterTouchTool"].count ||
        !sendLogiF11(false, false)) return false;
    if (logiF11Owner) finishLogiF11(logiF11Release != nil);
    logiF11Owner = pid;
    logiF11Modified = mods == chord;
    return true;
}

static bool consume(CGEventType type, CGEventRef event) {
    if (!event || !focused()) return false;
    // Local RustDesk server injection carries enigo::ENIGO_INPUT_EXTRA_VALUE.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == 100) return false;
    if (MacConsumeLeftKey(type,event)) return true;
    if (type != kCGEventKeyDown && type != kCGEventKeyUp && type != kCGEventFlagsChanged) return false;
    const auto flags = CGEventGetFlags(event);
    if (!(flags & inputSource.flag)) finish(inputSource);
    if (!(flags & switchApp.flag)) finish(switchApp);
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) return false;
    const auto code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    // Gesture software can put Control only on the arrow, with no modifier
    // edges. A successful press already sent both edges to the remote Mac.
    if (isArrow(code)) {
        const auto index = code - kVK_LeftArrow;
        if (type == kCGEventKeyUp) {
            const bool consumed = controlArrows[index];
            controlArrows.reset(index);
            return consumed;
        }
        if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) return controlArrows[index];
        const auto mask = kCGEventFlagMaskControl | kCGEventFlagMaskCommand |
            kCGEventFlagMaskShift | kCGEventFlagMaskAlternate;
        controlArrows.reset(index);
        if ((flags & mask) != kCGEventFlagMaskControl) return false;
        // Keep hardware key holds and repeats on the normal keyboard path.
        if (!CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) &&
            (CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, kVK_Control) ||
             CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, kVK_RightControl))) return false;
        controlArrows[index] = sendKey(code, true);
        return controlArrows[index];
    }
    // Optional app-specific remappers can use non-reserved keys while leaving
    // the physical modifiers down. Apple function-key events can include Fn.
    const bool alias = remappedFunctionKeys && (code == kVK_F18 || code == kVK_F19);
    if (!alias && code != inputSource.key && code != switchApp.key) return false;
    auto &s = (code == inputSource.key || code == kVK_F18) ? inputSource : switchApp;
    if (type == kCGEventKeyUp) {
        if (s.heldKey != code) return false;
        s.heldKey = -1;
        return true;
    }
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) return s.heldKey == code;
    const CGEventFlags mask = kCGEventFlagMaskControl | kCGEventFlagMaskCommand |
        kCGEventFlagMaskShift | kCGEventFlagMaskAlternate | (alias ? 0 : kCGEventFlagMaskSecondaryFn);
    return (flags & mask) == s.flag && press(s, code);
}

static void resetHIDKeys() {
    finishLogiF11(false);
    controlArrows.reset();
    MacResetLeftModifiers();
    finish(inputSource);
    finish(switchApp);
    inputSource.heldKey = switchApp.heldKey = -1;
}

static CGEventRef onTap(CGEventTapProxy, CGEventType type, CGEventRef event, void *context) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (context == &arrowTap) {
            controlArrows.reset();
            MacResetSessionShortcuts();
            if (arrowTap) CGEventTapEnable(arrowTap, true);
            return event;
        }
        resetHIDKeys();
        if (tap) CGEventTapEnable(tap, true);
        return event;
    }
    if (!context && logiF11Owner && event) {
        if (type == kCGEventKeyDown &&
            CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) == kVK_F11 &&
            CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) == logiF11Owner &&
            CGEventGetIntegerValueField(event, kCGEventSourceUserData) != 100 &&
            !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
            finishLogiF11(logiF11Release != nil);
        } else if (type != kCGEventKeyDown && consumeLogiF11(type, event)) {
            return nullptr;
        }
    }
    if (context == &arrowTap) {
        if (!event) return event;
        if (type == (CGEventType)NSEventTypeSystemDefined)
            return consume(type, event) ? nullptr : event;
        const auto code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (!isArrow(code) && !MacSessionShortcut(code, CGEventGetFlags(event))) return event;
    }
    if (consume(type, event)) return nullptr;
    if (!context && type == kCGEventKeyDown && consumeLogiF11(type, event)) return nullptr;
    return event;
}

// Drivers can post directly to the session, after the HID tap but before
// AppKit. Intercept shortcuts before the input source 1 grab drops their flags.
static void startArrowTap() {
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskForwardLeftModifiers"])
        mask |= NSEventMaskSystemDefined;
    arrowTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
        mask, onTap, &arrowTap);
    if (!arrowTap) return;
    auto runLoopSource = CFMachPortCreateRunLoopSource(nullptr, arrowTap, 0);
    if (runLoopSource) {
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, kCFRunLoopCommonModes);
        CFRelease(runLoopSource);
    } else {
        CFMachPortInvalidate(arrowTap);
        CFRelease(arrowTap);
        arrowTap = nullptr;
    }
}

static void stopHIDTap() {
    if (!tap) return;
    CFMachPortInvalidate(tap);
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    CFRelease(tap);
    tap = nullptr;
    source = nullptr;
}

static NSEventMask shortcutMask() {
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskForwardLeftModifiers"])
        mask |= NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
                NSEventMaskSystemDefined;
    return mask;
}

static bool installHIDTap(CGEventTapPlacement place) {
    auto next = CGEventTapCreate(kCGHIDEventTap, place, kCGEventTapOptionDefault,
        shortcutMask(), onTap, nullptr);
    if (!next) return false;
    auto nextSource = CFMachPortCreateRunLoopSource(nullptr, next, 0);
    if (!nextSource) {
        CFMachPortInvalidate(next);
        CFRelease(next);
        return false;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), nextSource, kCFRunLoopCommonModes);
    CGEventTapEnable(next, true);
    stopHIDTap();
    tap = next;
    source = nextSource;
    return true;
}

struct HIDState {
    bool keyboard = false, blockingInput = false;
    std::set<uint32_t> filters;
};

// A new global hotkey filter can consume F11 before the Session tap and
// AppKit. CGGetEventTapList does not guarantee filter execution order.
static HIDState inspectHIDTap() {
    constexpr auto keys = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    constexpr auto required = keys | CGEventMaskBit(kCGEventFlagsChanged);
    constexpr auto keyboardOnly = required | NSEventMaskSystemDefined;
    CGEventTapInformation list[128];
    uint32_t count = 0;
    HIDState state;
    if (CGGetEventTapList(128, list, &count) != kCGErrorSuccess || count > 128) {
        state.keyboard = AXIsProcessTrusted();
        return state;
    }
    const auto self = getpid();
    for (uint32_t i = 0; i < count; ++i) {
        const auto &t = list[i];
        if (t.tapPoint != kCGHIDEventTap || !t.enabled || t.options != kCGEventTapOptionDefault ||
            !(t.eventsOfInterest & keys)) continue;
        if (t.tappingProcess == self) {
            state.keyboard |= (t.eventsOfInterest & required) == required;
        } else if (!(t.eventsOfInterest & ~keyboardOnly)) {
            state.filters.insert(t.eventTapID);
        }
        // The receiver's privacy filter blocks mouse motion and keys, but
        // does not monitor flags changes. Keep it ahead during recovery.
        if ((t.eventsOfInterest & (NSEventMaskMouseMoved | NSEventMaskFlagsChanged)) == NSEventMaskMouseMoved)
            state.blockingInput = true;
    }
    if (state.blockingInput) state.filters.clear();
    return state;
}

static bool refreshHIDTap(bool entering) {
    const bool active = tap && CFMachPortIsValid(tap) && CGEventTapIsEnabled(tap);
    if (tap && !active) {
        // The timer can run before the queued timeout notification.
        resetHIDKeys();
        stopHIDTap();
    }
    if (!active && !entering && !AXIsProcessTrusted()) return false;
    auto state = inspectHIDTap();
    const bool added = std::any_of(state.filters.begin(), state.filters.end(),
        [](uint32_t id) { return !keyboardFilters.count(id); });
    // macOS can silently strip key events while keeping a flags-only tap.
    if (!active || (state.keyboard ? added : AXIsProcessTrusted())) {
        if (!installHIDTap(state.blockingInput ? kCGTailAppendEventTap : kCGHeadInsertEventTap))
            return false;
        // Keep the pre-install set. A filter registered during installation
        // must still count as new on the next check.
        state.keyboard = inspectHIDTap().keyboard;
    }
    keyboardFilters.swap(state.filters);
    if (state.keyboard && !arrowTap) startArrowTap();
    return state.keyboard;
}

static OSStatus onHotKey(EventHandlerCallRef, EventRef e, void *) {
    EventHotKeyID id{};
    if (!focused() || GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID,
            nullptr, sizeof(id), nullptr, &id) != noErr || id.signature != hotKeySignature || id.id != 1)
        return eventNotHandledErr;
    if (GetEventKind(e) == kEventHotKeyPressed) {
        if (inputSource.heldKey != kVK_Space && !press(inputSource, kVK_Space)) return eventNotHandledErr;
    } else {
        if (inputSource.heldKey != kVK_Space) return eventNotHandledErr;
        inputSource.heldKey = -1;
        // Carbon reports the main key's release, which can precede Control-up.
        if (!(NSEvent.modifierFlags & NSEventModifierFlagControl)) finish(inputSource);
    }
    return noErr;
}

static void stopCapture() {
    finishLogiF11(false);
    sendLogiF11 = nullptr;
    [hidCheck invalidate];
    hidCheck = nil;
    keyboardFilters.clear();
    MacStopLeftModifiers();
    controlArrows.reset();
    if (arrowTap) {
        CFMachPortInvalidate(arrowTap);
        CFRelease(arrowTap);
        arrowTap = nullptr;
    }
    if (spaceHotKey) { UnregisterEventHotKey(spaceHotKey); spaceHotKey = nullptr; }
    if (spaceHandler) { RemoveEventHandler(spaceHandler); spaceHandler = nullptr; }
    if (localMonitor) { [NSEvent removeMonitor:localMonitor]; localMonitor = nil; }
    if (resignObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:resignObserver];
        resignObserver = nil;
    }
    stopHIDTap();
    if (symbolicMode) { PopSymbolicHotKeyMode(symbolicMode); symbolicMode = nullptr; }
    finish(inputSource);
    finish(switchApp);
    inputSource.heldKey = switchApp.heldKey = -1;
    sendKey = nullptr;
}

extern "C" int MacSetRemoteShortcuts(Sender send, bool reserveSpace, bool rearm, LeftKeySender leftSender,
                                     LogiF11Sender logiSender = nullptr) {
    if (!send) { stopCapture(); windowNumber = 0; return 0; }
    NSWindow *window = NSApp.keyWindow;
    if (!NSApp.active) return -1;
    if (!window || NSApp.modalWindow || window.attachedSheet) return -2;
    if ((sendKey || rearm) && windowNumber != window.windowNumber) return -3;
    if (!sendKey) {
        sendKey = send;
        sendLogiF11 = logiSender;
        windowNumber = window.windowNumber;
        remappedFunctionKeys = [NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskRemappedSystemShortcuts"];
        resignObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSWindowDidResignKeyNotification object:window queue:nil
            usingBlock:^(NSNotification *) { stopCapture(); }];
        symbolicMode = PushSymbolicHotKeyMode(kHIHotKeyModeAllDisabled);
        localMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:shortcutMask()
            handler:^NSEvent *(NSEvent *e) {
                if (e.window && e.window != NSApp.keyWindow) return e;
                CGEventRef cg = e.CGEvent;
                return cg && consume(CGEventGetType(cg), cg) ? nil : e;
            }];
        startArrowTap();
        hidCheck = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *) {
            if (focused()) refreshHIDTap(false);
        }];
        [NSRunLoop.mainRunLoop addTimer:hidCheck forMode:NSRunLoopCommonModes];
    }
    const bool hid = refreshHIDTap(true);
    if (tap || localMonitor) MacStartLeftModifiers(leftSender);
    if (reserveSpace && !spaceHandler) {
        const EventTypeSpec types[] = {{kEventClassKeyboard, kEventHotKeyPressed},
                                       {kEventClassKeyboard, kEventHotKeyReleased}};
        if (InstallEventHandler(GetApplicationEventTarget(), onHotKey, 2, types, nullptr, &spaceHandler) == noErr)
            RegisterEventHotKey(kVK_Space, controlKey, {hotKeySignature, 1},
                                GetApplicationEventTarget(), kEventHotKeyExclusive, &spaceHotKey);
    } else if (!reserveSpace && spaceHandler) {
        if (spaceHotKey) { UnregisterEventHotKey(spaceHotKey); spaceHotKey = nullptr; }
        RemoveEventHandler(spaceHandler);
        spaceHandler = nullptr;
    }
    return (hid ? 1 : 0) | (localMonitor ? 2 : 0) | (spaceHotKey ? 4 : 0) |
           (AXIsProcessTrusted() ? 8 : 0);
}
