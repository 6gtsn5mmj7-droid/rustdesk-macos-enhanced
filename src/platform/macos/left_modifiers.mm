// Controller-side transport for native Mac chords and opt-in Karabiner carriers.
// All input state is confined to the main run loop and the owning canvas.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <IOKit/hidsystem/ev_keymap.h>
#include <algorithm>
#include <atomic>
#include <map>

using LeftKeySender = bool (*)(uint16_t, uint32_t, uint8_t, bool, bool);
static LeftKeySender sender;
static bool useCarriers;
static uint8_t held;
static constexpr uint8_t control = 1, option = 2, command = 4, shift = 8;
static constexpr uint8_t physicalCode = 16; // Select stock Map encoding on both key edges.
static constexpr uint8_t globeCode = physicalCode | 32; // Also track keys held under Fn.
enum class Globe { up, tapCandidate, held, forwarded };
static Globe globe = Globe::up;
static bool volumeF11;
static CGEventTimestamp globeDownAt;
static constexpr CGEventTimestamp globeTapInterval = 250 * NSEC_PER_MSEC;
// macOS dispatches its configured standalone Globe action on this virtual key.
static constexpr CGKeyCode globeActionKey = 0xb3;
struct KeyDown {
    uint32_t character;
    bool released = false;
    uint8_t encoding = 0;
};
static std::map<CGKeyCode, KeyDown> keys;
static std::atomic<int> desired{-1};

static void setKarabinerVariable(bool active) {
    if (desired.exchange(active) == active) return;
    static dispatch_queue_t queue = dispatch_queue_create("rustdesk.left-modifiers", DISPATCH_QUEUE_SERIAL);
    dispatch_async(queue, ^{
        @autoreleasepool {
            static int applied = -1; // accessed only on this serial queue
            if (desired.load() != active || applied == active) return;
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *cli = @"/Library/Application Support/org.pqrs/Karabiner-Elements/bin/karabiner_cli";
            if (![fm isExecutableFileAtPath:cli])
                cli = @"/Applications/Karabiner-Elements.app/Contents/Helpers/karabiner_cli";
            if (![fm isExecutableFileAtPath:cli]) return;
            NSTask *task = [[[NSTask alloc] init] autorelease];
            task.executableURL = [NSURL fileURLWithPath:cli];
            task.arguments = @[@"--set-variables", active ? @"{\"rustdesk_remote_left_modifiers\":1,\"rustdesk_remote_globe\":1}" :
                                                          @"{\"rustdesk_remote_left_modifiers\":0,\"rustdesk_remote_globe\":0}"];
            NSError *error = nil;
            if ([task launchAndReturnError:&error]) {
                [task waitUntilExit];
                if (task.terminationStatus == 0) applied = active;
                else NSLog(@"RustDesk: Karabiner variable update failed (%d)", task.terminationStatus);
            } else {
                NSLog(@"RustDesk: cannot update Karabiner variable: %@", error.localizedDescription);
            }
        }
    });
}

extern "C" void MacInitLeftModifiers() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskForwardLeftModifiers"])
            setKarabinerVariable(false);
    });
}

static uint8_t modifierBit(CGKeyCode code) {
    switch (code) {
        case kVK_F17: return control;
        case kVK_F18: return option;
        case kVK_F19: return command;
        default: return 0;
    }
}

static CGKeyCode modifierKey(uint8_t bit) {
    return bit == control ? kVK_Control : bit == option ? kVK_Option : kVK_Command;
}

static CGEventTimestamp eventTime(CGEventRef event) {
    const auto timestamp = CGEventGetTimestamp(event);
    return timestamp ? timestamp : clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static uint8_t realModifiers(CGEventFlags flags) {
    return ((flags & kCGEventFlagMaskControl) ? control : 0) |
           ((flags & kCGEventFlagMaskAlternate) ? option : 0) |
           ((flags & kCGEventFlagMaskCommand) ? command : 0) |
           ((flags & kCGEventFlagMaskShift) ? shift : 0);
}

// At the HID tap a remapper may supply just the left/right device bits.
// F11 itself often carries SecondaryFn, including on the MacBook top row.
static uint8_t f11Modifiers(CGEventFlags flags) {
    return realModifiers(flags) |
           ((flags & (NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK)) ? control : 0) |
           ((flags & (NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)) ? option : 0) |
           ((flags & (NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)) ? command : 0) |
           ((flags & (NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK)) ? shift : 0);
}

static void finishKeys(uint8_t mask, bool globeOnly = false) {
    for (auto &entry : keys) {
        if (!entry.second.released && (!globeOnly || entry.second.encoding == globeCode)) {
            sender(entry.first, entry.second.character, mask | entry.second.encoding, false, true);
            entry.second.released = true;
        }
    }
}

// Legacy modifier edges replace the remote Quartz flags. End the current Fn
// chord first; a following main key will assert Fn with the new modifiers.
static void endGlobeChord(uint8_t mask) {
    if (globe == Globe::forwarded) {
        finishKeys(mask, true);
        sender(kVK_Function, 0, physicalCode | mask, false, true);
    }
    globe = Globe::held;
}

extern "C" void MacResetLeftModifiers() {
    if (!sender) return;
    volumeF11 = false;
    finishKeys(held);
    if (globe == Globe::forwarded) sender(kVK_Function, 0, physicalCode | held, false, true);
    globe = Globe::up;
    keys.clear();
    for (uint8_t bit : {control,option,command}) {
        if (held & bit) {
            held &= ~bit;
            sender(modifierKey(bit), 0, held, false, true);
        }
    }
}

extern "C" void MacStopLeftModifiers() {
    if (!sender) return;
    if (useCarriers) setKarabinerVariable(false);
    MacResetLeftModifiers();
    sender = nullptr;
}

extern "C" void MacStartLeftModifiers(LeftKeySender callback) {
    if (sender) return;
    sender = callback;
    useCarriers = [NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskForwardLeftModifiers"];
    if (useCarriers) setKarabinerVariable(true);
}

// Only the main keyboard block (through Escape) has an unambiguous Fn
// modifier. Function and navigation keys carry SecondaryFn intrinsically.
static bool nativeFn(CGKeyCode code, CGEventFlags flags) {
    return code <= kVK_Escape && (flags & kCGEventFlagMaskSecondaryFn);
}

extern "C" bool MacSessionShortcut(CGKeyCode code, CGEventFlags flags) {
    return code == kVK_F11 || nativeFn(code, flags) || (code <= kVK_Escape && keys.count(code));
}

// Karabiner replaces Globe with F20 before macOS interprets the top row.
// With media keys enabled the F11 position can therefore arrive as volume
// down. Only a held Globe carrier disambiguates it from normal volume use.
static bool consumeVolumeF11(bool down, bool repeat, CGEventFlags flags) {
    if (!down) {
        bool consumed = volumeF11;
        volumeF11 = false;
        return consumed;
    }
    if (repeat) return volumeF11;
    volumeF11 = false;
    if (globe == Globe::up) return false;
    const uint8_t mods = held | f11Modifiers(flags);
    if (globe == Globe::tapCandidate) globe = Globe::held;
    if (mods && mods != (control | option)) return false;
    // A media key can outlive Fn or lose its release. Complete one F11 tap
    // now and keep only ownership of the local repeats and release.
    if (!sender(kVK_F11, 0, physicalCode | mods, true, false)) return false;
    sender(kVK_F11, 0, physicalCode | held, false, true);
    volumeF11 = true;
    return true;
}

// A Session tap timeout must not drop the HID tap's Karabiner carriers.
extern "C" void MacResetSessionShortcuts() {
    for (auto it = keys.begin(); it != keys.end();) {
        if (it->second.encoding == physicalCode && (it->first <= kVK_Escape || it->first == kVK_F11)) {
            if (!it->second.released) sender(it->first, 0, held | physicalCode, false, true);
            it = keys.erase(it);
        } else {
            ++it;
        }
    }
}

extern "C" bool MacConsumeLeftKey(CGEventType type, CGEventRef event) {
    if (!sender) return false;
    if (useCarriers && type == NX_SYSDEFINED) {
        NSEvent *key = [NSEvent eventWithCGEvent:event];
        if (key.subtype == NX_SUBTYPE_AUX_CONTROL_BUTTONS &&
            ((key.data1 >> 16) & 0xffff) == NX_KEYTYPE_SOUND_DOWN) {
            const int edge = (key.data1 >> 8) & 0xff;
            if (edge == NX_KEYDOWN || edge == NX_KEYUP)
                return consumeVolumeF11(edge == NX_KEYDOWN, key.data1 & 1, CGEventGetFlags(event));
        }
    }
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) {
        if (type == kCGEventFlagsChanged && globe != Globe::up)
            endGlobeChord(held | realModifiers(CGEventGetFlags(event)));
        else if (globe == Globe::tapCandidate)
            globe = Globe::held;
        return false;
    }
    const auto code = static_cast<CGKeyCode>(CGEventGetIntegerValueField(event,kCGKeyboardEventKeycode));
    const bool down = type == kCGEventKeyDown;
    const auto flags = CGEventGetFlags(event);
    const uint8_t real = code == kVK_F11 ? f11Modifiers(flags) : realModifiers(flags);
    if (useCarriers && code == kVK_F20) {
        if (down) {
            if (globe == Globe::up && !CGEventGetIntegerValueField(event,kCGKeyboardEventAutorepeat)) {
                globeDownAt = eventTime(event);
                globe = !held && !real && keys.empty() ? Globe::tapCandidate : Globe::held;
            }
        } else if (globe != Globe::up) {
            const auto releasedAt = eventTime(event);
            if (globe == Globe::tapCandidate && !held && !real && releasedAt >= globeDownAt &&
                releasedAt - globeDownAt <= globeTapInterval) {
                if (sender(globeActionKey, 0, physicalCode, true, false))
                    sender(globeActionKey, 0, physicalCode, false, true);
            } else {
                endGlobeChord(held | real);
            }
            globe = Globe::up;
        }
        return true;
    }
    if (!down && globe == Globe::tapCandidate) globe = Globe::held;
    const uint8_t bit = useCarriers ? modifierBit(code) : 0;
    if (bit && ((held & bit) || !(real & (control|option|command)))) {
        if (down == !!(held & bit)) return true;
        if (down && CGEventGetIntegerValueField(event,kCGKeyboardEventAutorepeat)) return true;
        if (globe != Globe::up) endGlobeChord(held | real);
        uint8_t next = down ? held | bit : held & ~bit;
        // Stock Legacy ignores an unmodified printable key-up. Finish held
        // shortcut keys before lifting the last shortcut modifier.
        if (!down && (!next || ((held & (control|command)) && !(next & (control|command)))))
            finishKeys(held | real);
        if (!sender(modifierKey(bit),0,next | real,down,!down)) return false;
        held = next;
        return true;
    }
    auto existing = keys.find(code);
    if (!down && existing != keys.end()) {
        const auto &key = existing->second;
        // A driver can repeat its synthetic Control/Option flags even on up.
        // Retain only independently held modifiers for this gesture.
        uint8_t remaining = real;
        if (code == kVK_F11 && key.encoding == physicalCode) {
            const auto hid = kCGEventSourceStateHIDSystemState;
            if (!CGEventSourceKeyState(hid,kVK_Control) && !CGEventSourceKeyState(hid,kVK_RightControl))
                remaining &= ~control;
            if (!CGEventSourceKeyState(hid,kVK_Option) && !CGEventSourceKeyState(hid,kVK_RightOption))
                remaining &= ~option;
        }
        if (!key.released) sender(code,key.character,held|remaining|key.encoding,false,true);
        keys.erase(existing);
        // Stock rdev clears SecondaryFn on navigation/function key-up. Reassert
        // Fn for the next chord even if the operator keeps holding Globe.
        if (globe == Globe::forwarded && std::none_of(keys.begin(), keys.end(), [](const std::pair<const CGKeyCode, KeyDown> &key) {
                return key.second.encoding == globeCode && !key.second.released;
            })) endGlobeChord(held | real);
        return true;
    }
    if (existing != keys.end() && existing->second.released) return true;
    const bool fn = nativeFn(code, flags);
    const bool controlOptionF11 = code == kVK_F11 && (held | real) == (control | option);
    const bool native = fn || controlOptionF11;
    // A repeat belongs to the path that took the initial press. Do not
    // switch paths or type a bare character if the modifier is lifted first.
    if (down && (code <= kVK_Escape || code == kVK_F11) &&
        CGEventGetIntegerValueField(event,kCGKeyboardEventAutorepeat)) {
        if (existing == keys.end()) return false;
        if (code == kVK_F11 && (controlOptionF11 || existing->second.encoding == physicalCode))
            return true;
        if (existing->second.encoding == physicalCode && !native) return true;
    }
    if (!down || (!held && globe == Globe::up && !native)) return false;
    const bool controlArrow = ((held | real) & control) &&
        (code == kVK_UpArrow || code == kVK_DownArrow || code == kVK_LeftArrow || code == kVK_RightArrow);
    uint8_t encoding = (controlArrow || native) ? physicalCode : 0;
    if (globe != Globe::up) encoding = globeCode;
    if (existing != keys.end()) encoding = existing->second.encoding;
    if (encoding == globeCode && globe != Globe::forwarded) {
        globe = Globe::held;
        if (!sender(kVK_Function, 0, globeCode | held | real, true, false)) return false;
        globe = Globe::forwarded;
    }
    uint32_t character = 0;
    if (existing != keys.end()) {
        character = existing->second.character;
    } else if (!encoding) {
        NSString *text = [[NSEvent eventWithCGEvent:event] charactersByApplyingModifiers:0];
        // Printable Option-only keys use the stock physical Map path.
        // Keep that choice on key-up even if Ctrl is pressed meanwhile.
        if (((held|real) & (control|command)) && text.length == 1) character = [text characterAtIndex:0];
    }
    // Native Fn belongs to this key-down. Unlike F20, it does not require
    // synthesizing another Fn press or waiting for a separate Fn release.
    if (!sender(code,character,held|real|encoding|(fn ? 32 : 0),true,false)) return false;
    keys[code] = {character,false,encoding};
    return true;
}
