//! Post one explicitly flagged Mac-to-Mac key without sampling the previous
//! event's modifiers. WindowServer can still be processing that event.
use core_graphics::{
    event::{CGEvent, CGEventFlags as Flags, CGEventTapLocation, EventField},
    event_source::{CGEventSource, CGEventSourceStateID},
};

fn keyboard_event(code: u16, down: bool, modifiers: u32) -> Result<CGEvent, ()> {
    let source = CGEventSource::new(CGEventSourceStateID::Private)?;
    let event = CGEvent::new_keyboard_event(source, code, down)?;
    let mut flags = event.get_flags();
    for (bit, flag) in [
        (1, Flags::CGEventFlagControl),
        (2, Flags::CGEventFlagAlternate),
        (4, Flags::CGEventFlagCommand),
        (8, Flags::CGEventFlagShift),
    ] {
        flags.set(flag, modifiers & bit != 0);
    }
    // Quartz adds Fn/NumericPad to arrows, even without a physical Globe.
    // On release, clear their identification flags like stock macOS Map input.
    let arrow = matches!(
        code,
        rdev::kVK_UpArrow | rdev::kVK_DownArrow | rdev::kVK_LeftArrow | rdev::kVK_RightArrow
    );
    if arrow {
        flags.set(Flags::CGEventFlagNumericPad, down);
    }
    let intrinsic_fn = down && flags.contains(Flags::CGEventFlagSecondaryFn);
    flags.set(
        Flags::CGEventFlagSecondaryFn,
        intrinsic_fn || modifiers & 32 != 0,
    );
    event.set_flags(flags);
    event.set_integer_value_field(
        EventField::EVENT_SOURCE_USER_DATA,
        enigo::ENIGO_INPUT_EXTRA_VALUE as i64,
    );
    Ok(event)
}

pub(crate) fn post(code: u16, down: bool, modifiers: u32) -> bool {
    match keyboard_event(code, down, modifiers) {
        Ok(event) => {
            event.post(CGEventTapLocation::HID);
            true
        }
        Err(()) => {
            hbb_common::throttled_log!(
                std::time::Duration::from_secs(5),
                warn,
                "Cannot create macOS shortcut event"
            );
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_remains_on_arrows_and_globe_f_even_without_a_preceding_event() {
        for code in [rdev::kVK_UpArrow, rdev::kVK_DownArrow] {
            let flags = keyboard_event(code, true, 1).unwrap().get_flags();
            assert!(flags.contains(
                Flags::CGEventFlagControl
                    | Flags::CGEventFlagSecondaryFn
                    | Flags::CGEventFlagNumericPad
            ));
        }
        let f = keyboard_event(rdev::kVK_ANSI_F, true, 33).unwrap();
        assert!(f
            .get_flags()
            .contains(Flags::CGEventFlagSecondaryFn | Flags::CGEventFlagControl));
        let up = keyboard_event(rdev::kVK_Function, false, 1).unwrap();
        assert!(!up.get_flags().contains(Flags::CGEventFlagSecondaryFn));
    }
}
