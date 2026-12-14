use super::{InvokeUiSession, LoginConfigHandler, Session};
use crate::platform::hdr::{self, Player};
use base::message_proto::VideoFrame;
use hbb_common::{bail, rendezvous_proto::ConnType, ResultType};
use std::sync::atomic::Ordering;

impl LoginConfigHandler {
    pub(super) fn wants_mac_hdr(&self) -> bool {
        self.conn_type == ConnType::DEFAULT_CONN
            && !self.mac_hdr_failed
            && hdr::requested(&self.get_ui_flutter("mac-display-v1"))
            && scrap::codec::enable_hwcodec_option()
            && hdr::can_play()
    }
}

// Keep the player across SwitchDisplay resets. A refresh keyframe can
// precede that message, and the next frame might not come until input.
// Each keyframe revalidates the new parameter sets in the native decoder.
pub(super) struct Playback {
    player: Option<Player>,
    round: usize,
}

impl Playback {
    pub(super) fn new(round: usize) -> Self {
        Self {
            player: None,
            round,
        }
    }

    fn current<T: InvokeUiSession>(&self, session: &Session<T>) -> bool {
        self.round == session.reconnect_count.load(Ordering::SeqCst)
    }

    pub(super) fn clear<T: InvokeUiSession>(&mut self, session: &Session<T>, display: usize) {
        if self.player.take().is_some() && self.current(session) {
            session.on_mac_hdr(display, "");
        }
    }

    fn decode<T: InvokeUiSession>(
        &mut self,
        session: &Session<T>,
        vf: &VideoFrame,
    ) -> ResultType<bool> {
        let key = vf.h265s().frames.first().is_some_and(|f| f.key);
        if key {
            let lc = session.lc.read().unwrap();
            if lc.mac_hdr_failed || !self.current(session) {
                return Ok(false);
            }
            if !lc.wants_mac_hdr()
                || !lc
                    .peer_info
                    .as_ref()
                    .is_some_and(|pi| pi.platform == "Mac OS")
            {
                bail!("HDR disabled for this session");
            }
        }
        if self.player.is_none() {
            if !key {
                return Ok(false);
            }
            self.player = Some(Player::start()?);
        }
        let Some(player) = self.player.as_mut() else {
            return Ok(false);
        };
        if player.play(vf)? && self.round == session.reconnect_count.load(Ordering::SeqCst) {
            // Resend on sync samples so a detached window can attach to the same decoder.
            session.on_mac_hdr(vf.display as usize, &player.token);
        }
        Ok(true)
    }

    pub(super) fn play<T: InvokeUiSession>(
        &mut self,
        session: &Session<T>,
        vf: &VideoFrame,
    ) -> bool {
        match self.decode(session, vf) {
            Ok(decoded) => decoded,
            Err(err) => {
                {
                    let mut lc = session.lc.write().unwrap();
                    if lc.mac_hdr_failed || !self.current(session) {
                        return false;
                    }
                    lc.mac_hdr_failed = true;
                }
                self.clear(session, vf.display as usize);
                hbb_common::throttled_log!(
                    std::time::Duration::from_secs(30),
                    warn,
                    "HDR playback failed, requesting SDR: {err}"
                );
                session.update_supported_decodings();
                session.refresh_video(vf.display);
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{client::Data, flutter::FlutterHandler};
    use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames};
    use hbb_common::tokio::sync::mpsc;

    #[test]
    fn desktop_hdr_never_opts_a_legacy_plan_into_hdr_video() {
        assert!(!hdr::requested(r#"{"hdr":true,"request":{"hdr":true}}"#));
        assert!(!hdr::requested(r#"{"hdrVideo":"true"}"#));
        assert!(hdr::requested(r#"{"hdrVideo":true,"hdr":false}"#));
    }

    #[test]
    fn unwanted_hdr_requests_sdr_once_then_ignores_in_flight_frames() {
        let session = Session::<FlutterHandler>::default();
        let (tx, mut rx) = mpsc::unbounded_channel();
        *session.sender.write().unwrap() = Some(tx);
        let mut vf = VideoFrame::new();
        vf.mac_hdr_pq = true;
        vf.set_h265s(EncodedVideoFrames {
            frames: vec![EncodedVideoFrame {
                key: true,
                ..Default::default()
            }],
            ..Default::default()
        });
        let mut player = Playback::new(0);
        assert!(!player.play(&session, &vf));
        let Data::Message(msg) = rx.try_recv().unwrap() else {
            panic!("missing SDR request")
        };
        let option = msg.misc().option();
        assert!(option.supported_decoding.is_some());
        assert!(!option.supported_decoding.mac_hdr_pq);
        let Data::Message(refresh) = rx.try_recv().unwrap() else {
            panic!("missing refresh")
        };
        assert!(refresh.misc().refresh_video());
        assert!(!player.play(&session, &vf));
        assert!(rx.try_recv().is_err());
    }
}
