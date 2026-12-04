//! Controller-side macOS behavior for interactive desktop sessions.
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode, Message};
use hbb_common::SessionID;
use rdev::{CGEventSourceStateID, VirtualInput};
use std::{cell::Cell, ffi::c_void};

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn PushSymbolicHotKeyMode(mode: u32) -> *mut c_void;
    fn PopSymbolicHotKeyMode(token: *mut c_void);
    fn MacBeginRemoteActivity() -> usize;
    fn MacEndRemoteActivity(token: usize);
}

pub struct RemoteActivity(usize);

impl RemoteActivity {
    pub fn begin() -> Self {
        Self(unsafe { MacBeginRemoteActivity() })
    }
}

impl Drop for RemoteActivity {
    fn drop(&mut self) {
        unsafe { MacEndRemoteActivity(self.0) }
    }
}

// Carbon's hotkey mode stack is app-scoped, frontmost-only and not thread safe.
pub fn set_shortcut_capture(id: SessionID, active: bool) {
    dispatch::Queue::main().exec_async(move || {
        thread_local! {
            static OWNER: Cell<Option<(SessionID, *mut c_void)>> = Cell::new(None);
        }
        OWNER.with(|owner| match (owner.get(), active) {
            (Some((_, token)), true) => owner.set(Some((id, token))),
            (None, true) => {
                const ALL_DISABLED: u32 = 1;
                let token = unsafe { PushSymbolicHotKeyMode(ALL_DISABLED) };
                if !token.is_null() {
                    owner.set(Some((id, token)));
                }
            }
            (Some((current, token)), false) if current == id => {
                unsafe { PopSymbolicHotKeyMode(token) };
                owner.set(None);
            }
            _ => {}
        });
    });
}

pub fn key_is_down(code: u16) -> bool {
    VirtualInput::get_key_state(CGEventSourceStateID::HIDSystemState, code)
}

pub fn stale_modifier_release(
    event: &rdev::Event,
    down: impl Fn(u16) -> bool,
) -> Option<rdev::Event> {
    let rdev::EventType::KeyPress(key) = event.event_type else {
        return None;
    };
    if !crate::keyboard::is_modifier(&key) || down(event.platform_code.try_into().ok()?) {
        return None;
    }
    let mut release = event.clone();
    release.event_type = rdev::EventType::KeyRelease(key);
    Some(release)
}

// The stock server locks with Ctrl+Cmd+Q. Release the two absolute remote keys
// before the first new input, regardless of the session's Ctrl/Cmd swap option.
pub fn lock_chord_releases(swap: bool, down: impl Fn(u16) -> bool) -> Vec<Message> {
    let ctrl_held = down(rdev::kVK_Control) || down(rdev::kVK_RightControl);
    let cmd_held = down(rdev::kVK_Command) || down(rdev::kVK_RightCommand);
    [
        (if swap { cmd_held } else { ctrl_held }, ControlKey::Control),
        (if swap { ctrl_held } else { cmd_held }, ControlKey::Meta),
    ]
    .into_iter()
    .filter_map(|(held, key)| {
        if held {
            return None;
        }
        let mut event = KeyEvent::new();
        event.mode = KeyboardMode::Legacy.into();
        event.set_control_key(key);
        let mut msg = Message::new();
        msg.set_key_event(event);
        Some(msg)
    })
    .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::message;

    #[test]
    fn lock_screen_keys_are_released_before_typing() {
        let releases = |held, swap| {
            lock_chord_releases(swap, |code| Some(code) == held)
                .into_iter()
                .map(|msg| match msg.union {
                    Some(message::Union::KeyEvent(key)) if !key.down && !key.press => {
                        key.control_key()
                    }
                    _ => panic!("expected key up"),
                })
                .collect::<Vec<_>>()
        };
        assert_eq!(
            releases(None, false),
            [ControlKey::Control, ControlKey::Meta]
        );
        assert_eq!(releases(Some(rdev::kVK_Control), false), [ControlKey::Meta]);
        assert_eq!(
            releases(Some(rdev::kVK_RightControl), true),
            [ControlKey::Control]
        );
    }

    #[test]
    fn dock_click_drops_stale_command_but_preserves_held_right_command() {
        use rdev::{Event, EventType, Key};
        let cmd = Event {
            event_type: EventType::KeyPress(Key::MetaRight),
            platform_code: rdev::kVK_RightCommand.into(),
            position_code: 0,
            usb_hid: 0,
            unicode: None,
            extra_data: 0,
            time: std::time::SystemTime::now(),
        };
        assert_eq!(
            stale_modifier_release(&cmd, |_| false).unwrap().event_type,
            EventType::KeyRelease(Key::MetaRight)
        );
        assert!(stale_modifier_release(&cmd, |code| code == rdev::kVK_RightCommand).is_none());
    }
}
