//! Controller-side macOS behavior for interactive desktop sessions.
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode, Message};
use hbb_common::SessionID;
use rdev::{CGEventSourceStateID, VirtualInput};
use std::{cell::Cell, sync::Mutex};

#[link(name = "AppKit", kind = "framework")]
extern "C" {
    static mut NSApp: *mut std::ffi::c_void;
}

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn MacSetRemoteShortcuts(
        send: Option<extern "C" fn(u16, bool) -> bool>,
        reserve_space: bool,
        rearm: bool,
        left_sender: Option<extern "C" fn(u16, u32, u8, bool, bool) -> bool>,
        logi_sender: Option<extern "C" fn(bool, bool) -> bool>,
    ) -> i32;
    pub(crate) fn MacInitLeftModifiers();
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
    let (key, binding_modifier, legacy) = match code {
        rdev::kVK_Control => {
            return queue_keys(&session, [modifier_edge(ControlKey::Control, false)])
        }
        rdev::kVK_Command => return queue_keys(&session, [modifier_edge(ControlKey::Meta, false)]),
        rdev::kVK_LeftArrow => ("arrow_left", shortcuts::Modifier::Ctrl, None),
        rdev::kVK_RightArrow => ("arrow_right", shortcuts::Modifier::Ctrl, None),
        rdev::kVK_UpArrow => ("arrow_up", shortcuts::Modifier::Ctrl, None),
        rdev::kVK_DownArrow => ("arrow_down", shortcuts::Modifier::Ctrl, None),
        rdev::kVK_Space => (
            "space",
            shortcuts::Modifier::Ctrl,
            Some((ControlKey::Control, ControlKey::Space)),
        ),
        rdev::kVK_Tab => (
            "tab",
            shortcuts::Modifier::Primary,
            Some((ControlKey::Meta, ControlKey::Tab)),
        ),
        _ => return false,
    };
    if id != flutter::get_cur_session_id()
        || !can_control_mac(&session)
        || shortcuts::match_normalized(key, &[binding_modifier], &shortcuts::current()).is_some()
    {
        return false;
    }
    let Some((modifier, remote_key)) = legacy else {
        return queue_keys(&session, control_arrow_events(code));
    };
    queue_keys(
        &session,
        start_modifier
            .then(|| modifier_edge(modifier, true))
            .into_iter()
            .chain(std::iter::once(shortcut_press(remote_key, modifier))),
    )
}

extern "C" fn forward_logi_f11(commit: bool, modified: bool) -> bool {
    use crate::flutter;
    let Some(id) = OWNER.with(Cell::get) else {
        return false;
    };
    let Some(session) = flutter::sessions::get_session_by_session_id(&id) else {
        return false;
    };
    if id != flutter::get_cur_session_id() || !can_control_mac(&session) || local_f11_binding() {
        return false;
    }
    // Check eligibility before taking the HID down and again at delivery.
    !commit || queue_keys(&session, logi_f11_events(modified))
}

fn local_f11_binding() -> bool {
    use crate::keyboard::shortcuts;
    shortcuts::match_normalized(
        "f11",
        &[shortcuts::Modifier::Ctrl, shortcuts::Modifier::Alt],
        &shortcuts::current(),
    )
    .is_some()
}

fn logi_f11_events(modified: bool) -> [KeyEvent; 2] {
    const PHYSICAL: u8 = 16;
    const CTRL_OPTION: u8 = 3;
    let flags = if modified { CTRL_OPTION } else { 0 };
    [
        left_key_event(rdev::kVK_F11, 0, PHYSICAL | flags, true),
        left_key_event(rdev::kVK_F11, 0, PHYSICAL, false),
    ]
}

fn control_arrow_events(code: u16) -> [KeyEvent; 2] {
    // A gesture has no physical Control release. Clear its flag on key-up
    // without sending a separate Control key that could get stuck.
    const PHYSICAL: u8 = 16;
    const CTRL: u8 = 1;
    [
        left_key_event(code, 0, PHYSICAL | CTRL, true),
        left_key_event(code, 0, PHYSICAL, false),
    ]
}

// Only the virtual modifiers belonging to the exact canvas may decorate its
// mouse packets. Reading this from Flutter FFI must not block the main queue.
static LEFT_MOUSE_MODIFIERS: Mutex<Option<(SessionID, u8)>> = Mutex::new(None);

pub fn left_mouse_modifiers(id: SessionID) -> u8 {
    LEFT_MOUSE_MODIFIERS
        .lock()
        .unwrap()
        .filter(|(owner, _)| *owner == id)
        .map_or(0, |(_, mask)| mask)
}

extern "C" fn forward_left_key(
    code: u16,
    character: u32,
    mask: u8,
    down: bool,
    cleanup: bool,
) -> bool {
    use crate::flutter;
    let Some(id) = OWNER.with(Cell::get) else {
        return false;
    };
    let Some(session) = flutter::sessions::get_session_by_session_id(&id) else {
        return false;
    };
    if !cleanup && (id != flutter::get_cur_session_id() || !can_control_mac(&session)) {
        return false;
    }
    if down && code == rdev::kVK_F11 && mask & 15 == 3 && local_f11_binding() {
        return false;
    }
    let event = left_key_event(code, character, mask, down);
    let delivered = queue_keys(&session, [event]);
    if down && !delivered {
        return false;
    }
    let bit = match code {
        rdev::kVK_Control => 1,
        rdev::kVK_Option => 2,
        rdev::kVK_Command => 4,
        _ => 0,
    };
    if bit != 0 {
        let mut state = LEFT_MOUSE_MODIFIERS.lock().unwrap();
        let old = state
            .filter(|(owner, _)| *owner == id)
            .map_or(0, |(_, m)| m);
        let next = if down { old | bit } else { old & !bit };
        *state = if next != 0 { Some((id, next)) } else { None };
    }
    delivered || cleanup
}

fn left_key_event(code: u16, character: u32, mask: u8, down: bool) -> KeyEvent {
    use rdev::Key;
    // Older receivers can still use these physical Map edges. Enhanced peers
    // also receive the modifiers needed when successive edges arrive together.
    if mask & 16 != 0 {
        let mut event = KeyEvent::new();
        event.mode = KeyboardMode::Map.into();
        event.set_chr(code.into());
        event.macos_shortcut_modifiers = Some(u32::from(mask & (1 | 2 | 4 | 8 | 32)));
        event.down = down;
        return event;
    }
    let named = match rdev::macos_key_from_code(code) {
        Key::ControlLeft => Some(ControlKey::Control),
        Key::Alt => Some(ControlKey::Alt),
        Key::MetaLeft => Some(ControlKey::Meta),
        Key::Space => Some(ControlKey::Space),
        Key::Tab => Some(ControlKey::Tab),
        Key::Return => Some(ControlKey::Return),
        Key::Escape => Some(ControlKey::Escape),
        Key::Backspace => Some(ControlKey::Backspace),
        Key::Delete => Some(ControlKey::Delete),
        Key::UpArrow => Some(ControlKey::UpArrow),
        Key::DownArrow => Some(ControlKey::DownArrow),
        Key::LeftArrow => Some(ControlKey::LeftArrow),
        Key::RightArrow => Some(ControlKey::RightArrow),
        Key::Home => Some(ControlKey::Home),
        Key::End => Some(ControlKey::End),
        Key::PageUp => Some(ControlKey::PageUp),
        Key::PageDown => Some(ControlKey::PageDown),
        Key::F1 => Some(ControlKey::F1),
        Key::F2 => Some(ControlKey::F2),
        Key::F3 => Some(ControlKey::F3),
        Key::F4 => Some(ControlKey::F4),
        Key::F5 => Some(ControlKey::F5),
        Key::F6 => Some(ControlKey::F6),
        Key::F7 => Some(ControlKey::F7),
        Key::F8 => Some(ControlKey::F8),
        Key::F9 => Some(ControlKey::F9),
        Key::F10 => Some(ControlKey::F10),
        Key::F11 => Some(ControlKey::F11),
        Key::F12 => Some(ControlKey::F12),
        _ => None,
    };
    let mut event = KeyEvent::new();
    event.down = down;
    event.mode = KeyboardMode::Legacy.into();
    if let Some(key) = named {
        event.set_control_key(key);
    } else if mask & (1 | 4) != 0 && (0x21..=0x7e).contains(&character) {
        event.set_chr(character);
    } else {
        // Keys without a portable Legacy name retain their physical Mac code.
        event.mode = KeyboardMode::Map.into();
        event.set_chr(code.into());
        return event;
    }
    for (bit, key) in [
        (1, ControlKey::Control),
        (2, ControlKey::Alt),
        (4, ControlKey::Meta),
        (8, ControlKey::Shift),
    ] {
        if mask & bit != 0 {
            event.modifiers.push(key.into());
        }
    }
    event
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
    let status = unsafe {
        MacSetRemoteShortcuts(
            Some(forward_shortcut),
            reserve,
            rearm,
            Some(forward_left_key),
            Some(forward_logi_f11),
        )
    };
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
        if status & 1 == 0 {
            warn_missing_keyboard_tap();
        }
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

fn warn_missing_keyboard_tap() {
    use serde_json::json;
    static NOTICE: std::sync::Once = std::sync::Once::new();

    let Some(id) = OWNER.with(Cell::get) else {
        return;
    };
    let Some(session) = crate::flutter::sessions::get_session_by_session_id(&id) else {
        return;
    };
    if id == crate::flutter::get_cur_session_id() && can_control_mac(&session) {
        NOTICE.call_once(|| {
            session.ui_handler.push_event_to(
                "toast",
                &[
                    ("text", json!("⌃⌥F11 可能被本机拦截。请在主控 Mac 的「隐私与安全性」中检查 RustDesk 的「辅助功能」和「输入监控」，然后重新打开 RustDesk。")),
                    ("dur_msec", json!(8000)),
                ],
                &[&id],
            );
        });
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
                MacSetRemoteShortcuts(None, false, false, None, None);
            }
            owner.set(None);
            *LEFT_MOUSE_MODIFIERS.lock().unwrap() = None;
        }
    });
}

// Enqueue the remote key-up before removing the window UUID or closing its transport.
pub fn close_shortcut_capture(id: SessionID) {
    // A headless session has no AppKit window and no main event loop to drain a sync dispatch.
    if unsafe { NSApp.is_null() } {
        return;
    }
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
    fn left_shortcuts_encode_system_and_arbitrary_printable_keys() {
        for (code, ch, mask, expected) in [
            (rdev::kVK_Space, 32, 4, vec![ControlKey::Meta]),
            (
                rdev::kVK_Space,
                32,
                6,
                vec![ControlKey::Alt, ControlKey::Meta],
            ),
            (
                rdev::kVK_ANSI_D,
                100,
                6,
                vec![ControlKey::Alt, ControlKey::Meta],
            ),
            (
                rdev::kVK_ANSI_M,
                109,
                3,
                vec![ControlKey::Control, ControlKey::Alt],
            ),
            (
                rdev::kVK_ANSI_N,
                110,
                3,
                vec![ControlKey::Control, ControlKey::Alt],
            ),
            (
                rdev::kVK_ANSI_B,
                98,
                3,
                vec![ControlKey::Control, ControlKey::Alt],
            ),
        ] {
            for down in [true, false] {
                let e = left_key_event(code, ch, mask, down);
                if code == rdev::kVK_Space {
                    assert_eq!(e.control_key(), ControlKey::Space);
                } else {
                    assert_eq!(e.chr(), ch);
                }
                assert_eq!(e.down, down);
                assert_eq!(
                    e.modifiers
                        .iter()
                        .map(|m| m.enum_value().unwrap())
                        .collect::<Vec<_>>(),
                    expected
                );
            }
        }
    }

    #[test]
    fn logi_f11_preserves_show_desktop_and_only_adds_control_option_for_the_ring() {
        for (modified, mask) in [(false, 0), (true, 3)] {
            let [down, up] = logi_f11_events(modified);
            for key in [&down, &up] {
                assert_eq!(key.mode.enum_value(), Ok(KeyboardMode::Map));
                assert_eq!(key.chr(), 103);
            }
            assert_eq!(
                (down.down, down.macos_shortcut_modifiers),
                (true, Some(mask))
            );
            assert_eq!((up.down, up.macos_shortcut_modifiers), (false, Some(0)));
        }
    }

    #[test]
    fn gesture_arrows_carry_control_without_a_separate_modifier_key() {
        for code in [
            rdev::kVK_RightArrow,
            rdev::kVK_LeftArrow,
            rdev::kVK_UpArrow,
            rdev::kVK_DownArrow,
        ] {
            let [down, up] = control_arrow_events(code);
            for event in [&down, &up] {
                assert_eq!(event.mode.enum_value(), Ok(KeyboardMode::Map));
                assert_eq!(event.chr(), u32::from(code));
            }
            assert_eq!((down.down, down.macos_shortcut_modifiers), (true, Some(1)));
            assert_eq!((up.down, up.macos_shortcut_modifiers), (false, Some(0)));
        }
    }

    #[test]
    fn globe_tap_globe_chords_and_control_arrows_use_mac_positions() {
        for code in [
            0xb3, // Standalone Globe action
            rdev::kVK_Function,
            rdev::kVK_ANSI_F,
            rdev::kVK_UpArrow,
            rdev::kVK_DownArrow,
        ] {
            for down in [true, false] {
                let key = left_key_event(code, 0, 16 | 1, down);
                assert_eq!(key.mode.enum_value(), Ok(KeyboardMode::Map));
                assert_eq!(key.macos_shortcut_modifiers, Some(1));
                assert_eq!((key.chr(), key.down), (u32::from(code), down));
            }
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
