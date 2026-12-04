// Controller-side transport for Karabiner's opt-in left modifier rule.
// All input state is confined to the main run loop and the owning canvas.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <algorithm>
#include <atomic>
#include <map>

using LeftKeySender = bool (*)(uint16_t, uint32_t, uint8_t, bool, bool);
static LeftKeySender sender;
static uint8_t held;
static constexpr uint8_t control = 1, option = 2, command = 4, shift = 8;
static constexpr uint8_t physicalCode = 16; // Select stock Map encoding on both key edges.
static constexpr uint8_t globeCode = physicalCode | 32; // Also track keys held under Fn.
enum class Globe { up, tapCandidate, held, forwarded };
static Globe globe = Globe::up;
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
    setKarabinerVariable(false);
    MacResetLeftModifiers();
    sender = nullptr;
}

extern "C" void MacStartLeftModifiers(LeftKeySender callback) {
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"RustDeskForwardLeftModifiers"]) return;
    sender = callback;
    setKarabinerVariable(true);
}

extern "C" bool MacConsumeLeftKey(CGEventType type, CGEventRef event) {
    if (!sender) return false;
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) {
        if (type == kCGEventFlagsChanged && globe != Globe::up)
            endGlobeChord(held | realModifiers(CGEventGetFlags(event)));
        else if (globe == Globe::tapCandidate)
            globe = Globe::held;
        return false;
    }
    const auto code = static_cast<CGKeyCode>(CGEventGetIntegerValueField(event,kCGKeyboardEventKeycode));
    const bool down = type == kCGEventKeyDown;
    const uint8_t real = realModifiers(CGEventGetFlags(event));
    if (code == kVK_F20) {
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
    const uint8_t bit = modifierBit(code);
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
        if (!existing->second.released) sender(code,existing->second.character,held|real|existing->second.encoding,false,true);
        keys.erase(existing);
        // Stock rdev clears SecondaryFn on navigation/function key-up. Reassert
        // Fn for the next chord even if the operator keeps holding Globe.
        if (globe == Globe::forwarded && std::none_of(keys.begin(), keys.end(), [](const std::pair<const CGKeyCode, KeyDown> &key) {
                return key.second.encoding == globeCode && !key.second.released;
            })) endGlobeChord(held | real);
        return true;
    }
    if (existing != keys.end() && existing->second.released) return true;
    if (!down || (!held && globe == Globe::up)) return false;
    const bool controlArrow = ((held | real) & control) &&
        (code == kVK_UpArrow || code == kVK_DownArrow || code == kVK_LeftArrow || code == kVK_RightArrow);
    uint8_t encoding = controlArrow ? physicalCode : 0;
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
    if (!sender(code,character,held|real|encoding,true,false)) return false;
    keys[code] = {character,false,encoding};
    return true;
}
