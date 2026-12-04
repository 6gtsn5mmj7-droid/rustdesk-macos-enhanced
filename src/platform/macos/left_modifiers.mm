// Controller-side transport for Karabiner's opt-in left modifier rule.
// All input state is confined to the main run loop and the owning canvas.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <atomic>
#include <map>

using LeftKeySender = bool (*)(uint16_t, uint32_t, uint8_t, bool, bool);
static LeftKeySender sender;
static uint8_t held;
static constexpr uint8_t control = 1, option = 2, command = 4, shift = 8;
struct KeyDown {
    uint32_t character;
    bool released = false;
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
            task.arguments = @[@"--set-variables", active ? @"{\"rustdesk_remote_left_modifiers\":1}" :
                                                          @"{\"rustdesk_remote_left_modifiers\":0}"];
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

static uint8_t realModifiers(CGEventFlags flags) {
    return ((flags & kCGEventFlagMaskControl) ? control : 0) |
           ((flags & kCGEventFlagMaskAlternate) ? option : 0) |
           ((flags & kCGEventFlagMaskCommand) ? command : 0) |
           ((flags & kCGEventFlagMaskShift) ? shift : 0);
}

static void finishKeys(uint8_t mask) {
    for (auto &entry : keys) {
        if (!entry.second.released) {
            sender(entry.first, entry.second.character, mask, false, true);
            entry.second.released = true;
        }
    }
}

extern "C" void MacResetLeftModifiers() {
    if (!sender) return;
    finishKeys(held);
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
    if (!sender || (type != kCGEventKeyDown && type != kCGEventKeyUp)) return false;
    const auto code = static_cast<CGKeyCode>(CGEventGetIntegerValueField(event,kCGKeyboardEventKeycode));
    const bool down = type == kCGEventKeyDown;
    const uint8_t real = realModifiers(CGEventGetFlags(event));
    const uint8_t bit = modifierBit(code);
    if (bit && ((held & bit) || !(real & (control|option|command)))) {
        if (down == !!(held & bit)) return true;
        if (down && CGEventGetIntegerValueField(event,kCGKeyboardEventAutorepeat)) return true;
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
        if (!existing->second.released) sender(code,existing->second.character,held|real,false,true);
        keys.erase(existing);
        return true;
    }
    if (existing != keys.end() && existing->second.released) return true;
    if (!down || !held) return false;
    uint32_t character = 0;
    if (existing != keys.end()) {
        character = existing->second.character;
    } else {
        NSString *text = [[NSEvent eventWithCGEvent:event] charactersByApplyingModifiers:0];
        // Printable Option-only keys use the stock physical Map path.
        // Keep that choice on key-up even if Ctrl is pressed meanwhile.
        if (((held|real) & (control|command)) && text.length == 1) character = [text characterAtIndex:0];
    }
    if (!sender(code,character,held|real,true,false)) return false;
    keys[code] = {character,false};
    return true;
}
