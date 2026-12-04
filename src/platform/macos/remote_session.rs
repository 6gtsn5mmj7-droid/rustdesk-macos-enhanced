//! Controller-side macOS behavior for interactive desktop sessions.
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode, Message};
use hbb_common::SessionID;
use rdev::{CGEventSourceStateID, VirtualInput};
use std::cell::Cell;

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn MacSetRemoteShortcuts(
        send: Option<extern "C" fn(u16, bool) -> bool>,
        reserve_space: bool,
        rearm: bool,
    ) -> i32;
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

thread_local! {
    // Carbon and the HID tap both run on the main thread.
    static OWNER: Cell<Option<SessionID>> = Cell::new(None);
}

extern "C" fn forward_shortcut(code: u16, start_modifier: bool) -> bool {
    use crate::{flutter, keyboard::shortcuts};

    let Some(id) = OWNER.with(Cell::get) else {
        return false;
    };
    let Some(session) = flutter::sessions::get_session_by_session_id(&id) else {
        return false;
    };
    // Flush the former owner's modifier even if focus or view-only changed.
    let (key, binding_modifier, modifier, remote_key) = match code {
        rdev::kVK_Control => {
            return queue_keys(&session, [modifier_edge(ControlKey::Control, false)])
        }
        rdev::kVK_Command => return queue_keys(&session, [modifier_edge(ControlKey::Meta, false)]),
        rdev::kVK_Space => (
            "space",
            shortcuts::Modifier::Ctrl,
            ControlKey::Control,
            ControlKey::Space,
        ),
        rdev::kVK_Tab => (
            "tab",
            shortcuts::Modifier::Primary,
            ControlKey::Meta,
            ControlKey::Tab,
        ),
        _ => return false,
    };
    if id != flutter::get_cur_session_id()
        || !can_control_mac(&session)
        || shortcuts::match_normalized(key, &[binding_modifier], &shortcuts::current()).is_some()
    {
        return false;
    }
    queue_keys(
        &session,
        start_modifier
            .then(|| modifier_edge(modifier, true))
            .into_iter()
            .chain(std::iter::once(shortcut_press(remote_key, modifier))),
    )
}

fn can_control_mac(session: &crate::flutter::FlutterSession) -> bool {
    session.is_default()
        && session.peer_platform() == "Mac OS"
        && session
            .connection_round_state
            .lock()
            .unwrap()
            .is_connected()
        && *session.server_keyboard_enabled.read().unwrap()
        && !session.lc.read().unwrap().view_only.v
}

fn modifier_edge(modifier: ControlKey, down: bool) -> KeyEvent {
    let mut event = KeyEvent::new();
    event.set_control_key(modifier);
    event.mode = KeyboardMode::Legacy.into();
    event.down = down;
    if down {
        event.modifiers.push(modifier.into());
    }
    event
}

fn shortcut_press(key: ControlKey, modifier: ControlKey) -> KeyEvent {
    let mut event = KeyEvent::new();
    event.set_control_key(key);
    event.mode = KeyboardMode::Legacy.into();
    event.press = true;
    event.modifiers.push(modifier.into());
    event
}

fn queue_keys(
    session: &crate::flutter::FlutterSession,
    keys: impl IntoIterator<Item = KeyEvent>,
) -> bool {
    let sender = session.sender.read().unwrap();
    let Some(tx) = sender.as_ref() else {
        return false;
    };
    keys.into_iter().all(|event| {
        let mut msg = Message::new();
        msg.set_key_event(event);
        tx.send(crate::client::Data::Message(msg)).is_ok()
    })
}

fn arm_native_capture(rearm: bool) {
    use crate::keyboard::shortcuts;
    let reserve =
        shortcuts::match_normalized("space", &[shortcuts::Modifier::Ctrl], &shortcuts::current())
            .is_none();
    let status = unsafe { MacSetRemoteShortcuts(Some(forward_shortcut), reserve, rearm) };
    if status < 0 {
        hbb_common::throttled_log!(
            std::time::Duration::from_secs(15),
            warn,
            "macOS shortcut capture deferred: {}",
            match status {
                -1 => "app inactive",
                -2 => "no eligible key window",
                _ => "another window owns capture",
            }
        );
    } else {
        hbb_common::throttled_log!(
            std::time::Duration::from_secs(30),
            info,
            "macOS shortcut capture: HID={}, AppKit={}, Ctrl+Space registration={}, AX={}",
            status & 1 != 0,
            status & 2 != 0,
            status & 4 != 0,
            status & 8 != 0
        );
    }
}

pub fn rearm_focused_shortcuts(id: SessionID) {
    dispatch::Queue::main().exec_async(move || {
        if OWNER.with(Cell::get) == Some(id) && crate::flutter::get_cur_session_id() == id {
            arm_native_capture(true);
        }
    });
}

pub fn set_shortcut_capture(id: SessionID, active: bool) {
    dispatch::Queue::main().exec_async(move || {
        if !active {
            release_capture(id);
            return;
        }
        if crate::flutter::sessions::get_session_by_session_id(&id).is_none() {
            return;
        }
        OWNER.with(|owner| {
            if let Some(previous) = owner.get() {
                if previous != id {
                    release_capture(previous);
                }
            }
            owner.set(Some(id));
            arm_native_capture(false);
        });
    });
}

fn release_capture(id: SessionID) {
    OWNER.with(|owner| {
        if owner.get() == Some(id) {
            unsafe {
                MacSetRemoteShortcuts(None, false, false);
            }
            owner.set(None);
        }
    });
}

// Enqueue the remote key-up before removing the window UUID or closing its transport.
pub fn close_shortcut_capture(id: SessionID) {
    if unsafe { hbb_common::libc::pthread_main_np() } != 0 {
        release_capture(id);
    } else {
        dispatch::Queue::main().exec_sync(move || release_capture(id));
    }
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
    fn system_shortcuts_send_the_correct_modifier_and_release_it() {
        for (key, modifier) in [
            (ControlKey::Tab, ControlKey::Meta),
            (ControlKey::Space, ControlKey::Control),
        ] {
            let mut events = [
                modifier_edge(modifier, true),
                shortcut_press(key, modifier),
                modifier_edge(modifier, false),
            ]
            .into_iter();
            let down = events.next().unwrap();
            assert_eq!((down.control_key(), down.down), (modifier, true));
            let press = events.next().unwrap();
            assert_eq!((press.control_key(), press.press), (key, true));
            assert_eq!(press.modifiers, [modifier.into()]);
            let up = events.next().unwrap();
            assert_eq!(
                (up.control_key(), up.down, up.press),
                (modifier, false, false)
            );
            assert!(up.modifiers.is_empty());
        }
    }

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
