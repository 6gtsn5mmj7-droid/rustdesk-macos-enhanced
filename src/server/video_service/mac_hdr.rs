//! ScreenCaptureKit feeds VideoToolbox directly. The regular service still
//! owns SDR, screenshots, recordings and clients without native HDR support.
use super::{
    back_notification, display_service, get_privacy_mode_conn_id, make_display_changed_msg,
    Service, VideoFrameController, VideoSource, DISPLAY_CONN_IDS, INVALID_PRIVACY_MODE_CONN_ID,
    OPTION_REFRESH, SCREENSHOTS, VIDEO_QOS,
};
use crate::platform::hdr;
use base::message_proto::Message;
use hbb_common::{
    bail,
    config::{self, Config},
    log, ResultType,
};
use scrap::codec::{base_bitrate, enable_hwcodec_option, Encoder};
use std::{
    collections::HashSet,
    time::{Duration, Instant},
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Target {
    display: u32,
    width: i32,
    height: i32,
    origin: (i32, i32),
}

pub(super) fn target(source: VideoSource, idx: usize) -> Option<Target> {
    if !source.is_monitor()
        || !Encoder::mac_hdr_requested()
        || !hdr::can_capture()
        || !enable_hwcodec_option()
        || VIDEO_QOS.lock().unwrap().record()
        || config::option2bool(
            "allow-auto-record-incoming",
            &Config::get_option("allow-auto-record-incoming"),
        )
        || SCREENSHOTS.lock().unwrap().contains_key(&(source, idx))
    {
        return None;
    }
    let d = display_service::get_display_info(idx)?;
    let display = d.name.parse().ok()?;
    (d.online && hdr::enabled(display)).then_some(Target {
        display,
        width: d.width,
        height: d.height,
        origin: (d.x, d.y),
    })
}

fn announce_display(sp: &super::GenericService, idx: usize) {
    if let Some(msg) = make_display_changed_msg(idx, None, VideoSource::Monitor) {
        sp.send(msg);
    }
}

fn bitrate(target: Target, quality: f32) -> i32 {
    let base = base_bitrate(target.width as u32, target.height as u32);
    (base as f32 * quality * 2.0).clamp(500., 100_000.) as i32
}

pub(super) fn run(sp: &super::GenericService, idx: usize, screen: Target) -> ResultType<()> {
    let name = sp.name();
    let owner = get_privacy_mode_conn_id().unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
    let (mut kbps, fps) = {
        let mut qos = VIDEO_QOS.lock().unwrap();
        (bitrate(screen, qos.ratio()), qos.fps().min(60))
    };
    let mut capture = hdr::Capture::start(screen.display, screen.width, screen.height, kbps, fps)?;
    let mut controller = VideoFrameController::new(idx);
    let start = Instant::now();
    let mut last_check = start;
    let mut sent = 0;
    let mut ready = false;
    {
        let mut qos = VIDEO_QOS.lock().unwrap();
        qos.set_support_changing_quality(&name, true);
        qos.store_bitrate(kbps as u32);
    }
    while sp.ok() {
        let now = Instant::now();
        let current = get_privacy_mode_conn_id().unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
        if owner != current {
            if current != INVALID_PRIVACY_MODE_CONN_ID {
                sp.send_to_others(
                    crate::common::make_privacy_mode_msg(
                        back_notification::PrivacyModeState::PrvOnByOther,
                        String::new(),
                    ),
                    current,
                );
            }
            return Ok(());
        }
        // Promote new subscribers only at a sync point. Recheck negotiation
        // after promotion before sending anything on this shared stream.
        let mut refresh = false;
        sp.snapshot(|_| {
            refresh = true;
            Ok(())
        })?;
        if !Encoder::mac_hdr_requested()
            || SCREENSHOTS
                .lock()
                .unwrap()
                .contains_key(&(VideoSource::Monitor, idx))
        {
            return Ok(());
        }
        if sp.is_option_true(OPTION_REFRESH) {
            sp.set_option_bool(OPTION_REFRESH, false);
            display_service::check_displays_changed()?;
            refresh = true;
        }
        let check = last_check.elapsed() >= Duration::from_secs(1);
        if (check || refresh) && target(VideoSource::Monitor, idx) != Some(screen) {
            announce_display(sp, idx);
            return Ok(());
        }
        // Restart capture even on a static desktop. Sending a cached frame to
        // a new subscriber or on manual refresh could replay stale contents.
        if ready && refresh {
            return Ok(());
        }
        let spf = {
            let mut qos = VIDEO_QOS.lock().unwrap();
            if qos.record() {
                return Ok(());
            }
            if check {
                qos.update_display_data(&name, sent);
                sent = 0;
                last_check = now;
            }
            let rate = bitrate(screen, qos.ratio());
            if rate != kbps {
                kbps = rate;
                qos.store_bitrate(rate as u32);
            }
            qos.spf()
        };
        let frame = match capture.next(start.elapsed().as_millis() as i64, kbps) {
            // SCK stops during sleep and mode changes. A failed first frame
            // on restart falls back to SDR instead of restarting in a loop.
            Err(e) if ready => {
                log::trace!("Restarting HDR capture: {e}");
                display_service::check_displays_changed()?;
                if target(VideoSource::Monitor, idx) != Some(screen) {
                    announce_display(sp, idx);
                }
                return Ok(());
            }
            result => result?,
        };
        if let Some(mut vf) = frame {
            if !ready && !vf.h265s().frames.first().is_some_and(|frame| frame.key) {
                bail!("HDR encoder did not return a sync sample");
            }
            if !ready {
                log::info!(
                    "HDR stream {name} HEVC Main 10 BT.2020/PQ {}x{}",
                    screen.width,
                    screen.height
                );
                ready = true;
            }
            vf.display = idx as i32;
            let mut msg = Message::new();
            msg.set_video_frame(vf);
            controller.reset();
            controller.set_send(now, sp.send_video_frame(msg));
            sent += 1;
            let mut fetched = HashSet::new();
            let wait = Instant::now();
            while fetched.len() < controller.send_conn_ids.len()
                && wait.elapsed() < Duration::from_secs(3)
            {
                controller.try_wait_next(&mut fetched, 300);
            }
            DISPLAY_CONN_IDS.lock().unwrap().remove(&idx);
        } else if !ready && start.elapsed() > Duration::from_secs(3) {
            bail!("no HDR capture frames");
        }
        std::thread::sleep(spf.saturating_sub(now.elapsed()));
    }
    Ok(())
}
