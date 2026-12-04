//! Controller-side macOS behavior for interactive desktop sessions.
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode, Message};
use hbb_common::SessionID;
use rdev::{CGEventSourceStateID, VirtualInput};
use std::{cell::Cell, ffi::c_void};

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn PushSymbolicHotKeyMode(mode: u32) -> *mut c_void;
    fn PopSymbolicHotKeyMode(token: *mut c_void);
    fn MacSetControlShortcuts(send: Option<extern "C" fn(u16, bool) -> bool>) -> bool;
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
    static OWNER: Cell<Option<(SessionID, *mut c_void)>> = Cell::new(None);
}

extern "C" fn forward_control_shortcut(code: u16, start_control: bool) -> bool {
    use crate::{flutter, keyboard::shortcuts};

    let Some((id, _)) = OWNER.with(Cell::get) else {
        return false;
    };
    let Some(session) = flutter::sessions::get_session_by_session_id(&id) else {
        return false;
    };
    // Flush the former owner's modifier even if focus or view-only changed.
    if code == rdev::kVK_Control {
        return queue_keys(&session, [control_edge(false)]);
    }
    let (key, remote_key) = match code {
        rdev::kVK_Space => ("space", ControlKey::Space),
        rdev::kVK_Tab => ("tab", ControlKey::Tab),
        _ => return false,
    };
    if id != flutter::get_cur_session_id() || !can_control_mac(&session) {
        return false;
    }
    if shortcuts::match_normalized(key, &[shortcuts::Modifier::Ctrl], &shortcuts::current())
        .is_some()
    {
        return false;
    }
    queue_keys(
        &session,
        start_control
            .then(|| control_edge(true))
            .into_iter()
            .chain(std::iter::once(shortcut_press(remote_key))),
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

fn control_edge(down: bool) -> KeyEvent {
    let mut event = KeyEvent::new();
    event.set_control_key(ControlKey::Control);
    event.mode = KeyboardMode::Legacy.into();
    event.down = down;
    if down {
        event.modifiers.push(ControlKey::Control.into());
    }
    event
}

fn shortcut_press(key: ControlKey) -> KeyEvent {
    let mut event = KeyEvent::new();
    event.set_control_key(key);
    event.mode = KeyboardMode::Legacy.into();
    event.press = true;
    event.modifiers.push(ControlKey::Control.into());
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

// The keyboard menu has no hardware Control release. Supply both edges so
// macOS commits the input-source selection and returns to ordinary typing.
pub fn send_control_shortcut(session: &crate::flutter::FlutterSession, key: ControlKey) -> bool {
    can_control_mac(session)
        && queue_keys(
            session,
            [control_edge(true), shortcut_press(key), control_edge(false)],
        )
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
        OWNER.with(|owner| unsafe {
            let token = match owner.get() {
                Some((previous, token)) => {
                    if previous != id {
                        MacSetControlShortcuts(None);
                    }
                    token
                }
                None => PushSymbolicHotKeyMode(1), // kHIHotKeyModeAllDisabled
            };
            owner.set(Some((id, token)));
            if !MacSetControlShortcuts(Some(forward_control_shortcut)) {
                hbb_common::throttled_log!(
                    std::time::Duration::from_secs(30),
                    warn,
                    "macOS Control shortcut tap unavailable for focused window"
                );
            }
        });
    });
}

fn release_capture(id: SessionID) {
    OWNER.with(|owner| unsafe {
        if let Some((current, token)) = owner.get() {
            if id == current {
                MacSetControlShortcuts(None);
                owner.set(None);
                if !token.is_null() {
                    PopSymbolicHotKeyMode(token);
                }
            }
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
    fn control_shortcuts_queue_one_complete_remote_press_only_on_a_live_session() {
        use hbb_common::tokio::sync::mpsc;
        let session = crate::flutter::FlutterSession::default();
        session.lc.write().unwrap().get_config().info.platform = "Mac OS".into();
        *session.server_keyboard_enabled.write().unwrap() = true;
        let (tx, mut rx) = mpsc::unbounded_channel();
        *session.sender.write().unwrap() = Some(tx);
        assert!(!send_control_shortcut(&session, ControlKey::Space));
        session
            .connection_round_state
            .lock()
            .unwrap()
            .set_connected();
        for key in [ControlKey::Space, ControlKey::Tab] {
            assert!(send_control_shortcut(&session, key));
            for (code, down, press) in [
                (ControlKey::Control, true, false),
                (key, false, true),
                (ControlKey::Control, false, false),
            ] {
                let crate::client::Data::Message(message) = rx.try_recv().unwrap() else {
                    panic!("expected input")
                };
                let Some(message::Union::KeyEvent(e)) = message.union else {
                    panic!("expected key")
                };
                assert_eq!((e.control_key(), e.down, e.press), (code, down, press));
                assert_eq!(e.mode.enum_value(), Ok(KeyboardMode::Legacy));
                assert_eq!(
                    e.modifiers.contains(&ControlKey::Control.into()),
                    down || press
                );
            }
        }
        session.lc.write().unwrap().get_config().view_only.v = true;
        assert!(!send_control_shortcut(&session, ControlKey::Tab));
        assert!(rx.try_recv().is_err());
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
