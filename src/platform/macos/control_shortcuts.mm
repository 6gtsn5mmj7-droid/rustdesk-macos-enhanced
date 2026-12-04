#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

// Owned by the main run loop, for the duration of a focused remote surface.
using SendShortcut = bool (*)(uint16_t, bool);
static CFMachPortRef tap;
static CFRunLoopSourceRef source;
static NSInteger windowNumber;
static unsigned held;
static SendShortcut sendShortcut;
static bool remoteControlDown;

static void finishControl() {
    if (remoteControlDown) {
        remoteControlDown = false;
        sendShortcut(kVK_Control, false);
    }
}

static CGEventRef onKey(CGEventTapProxy, CGEventType type, CGEventRef event, void *) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        finishControl();
        held = 0;
        if (tap) CGEventTapEnable(tap, true);
        return event;
    }
    NSWindow *window = NSApp.keyWindow;
    if (!event || !NSApp.active || NSApp.modalWindow || !window || window.attachedSheet ||
        window.windowNumber != windowNumber) {
        finishControl();
        return event;
    }
    const int64_t key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    const unsigned bit = key == kVK_Space ? 1 : key == kVK_Tab ? 2 : 0;
    // A local RustDesk server may also be posting remote input in this login session.
    // enigo::ENIGO_INPUT_EXTRA_VALUE marks those events on macOS.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == 100) return event;
    const CGEventFlags flags = CGEventGetFlags(event);
    if (!(flags & kCGEventFlagMaskControl)) finishControl();
    if (!bit || type == kCGEventFlagsChanged) return event;
    if (type == kCGEventKeyUp) {
        if (!(held & bit)) return event;
        held &= ~bit;
        return nullptr;
    }
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat))
        return (held & bit) ? nullptr : event;
    held &= ~bit;
    const CGEventFlags mask = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate |
                              kCGEventFlagMaskCommand | kCGEventFlagMaskShift |
                              kCGEventFlagMaskSecondaryFn;
    if ((flags & mask) != kCGEventFlagMaskControl || !sendShortcut(key, !remoteControlDown))
        return event;
    // A RustDesk press packet includes the matching remote key-up even on focus loss.
    remoteControlDown = true;
    held |= bit;
    return nullptr;
}

extern "C" bool MacSetControlShortcuts(SendShortcut send) {
    NSWindow *window = NSApp.keyWindow;
    if (!send || !window || !NSApp.active) {
        finishControl();
        if (tap) {
            CFMachPortInvalidate(tap);
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            CFRelease(source);
            CFRelease(tap);
            tap = nullptr;
        }
        held = 0;
        sendShortcut = nullptr;
        return !send;
    }
    if (tap) return windowNumber == window.windowNumber;
    windowNumber = window.windowNumber;
    sendShortcut = send;
    tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                           CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                           CGEventMaskBit(kCGEventFlagsChanged),
                           onKey, nullptr);
    if (!tap) return false;
    source = CFMachPortCreateRunLoopSource(nullptr, tap, 0);
    if (!source) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        tap = nullptr;
        return false;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    return true;
}
