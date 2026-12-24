//! Screen Sharing keeps its exclusive virtual display alive briefly after the
//! viewer closes. Taking a recovery snapshot during that interval records no
//! physical ports. Wait *before* asking the agent to make any changes.
use super::{lease_header, Request};
use base::message_proto::{misc, LoginRequest, Message, TestDelay};
use hbb_common::{
    bytes::BytesMut,
    protobuf::Message as _,
    tokio::{
        self,
        sync::watch,
        time::{self, Duration, Instant},
    },
    Stream,
};
use std::collections::VecDeque;

const SETTLE: Duration = Duration::from_millis(750);
const WAIT: Duration = Duration::from_secs(18);

pub(super) fn requested(login: &LoginRequest, keyboard: bool) -> bool {
    login.my_platform == "Mac OS"
        && lease_header(login, keyboard).is_some()
        && matches!(
            Request::parse(&login.mac_display_v1),
            Some(Request::Dynamic {
                disconnect: true,
                ..
            })
        )
}

#[derive(Debug, PartialEq, Eq)]
enum Desktop {
    Sharing,
    Hardware(Vec<u32>),
    Uncertain,
    Other,
}

fn snapshot() -> Desktop {
    use scrap::quartz::ffi::{CGDisplayIsActive, CGError, CGGetOnlineDisplayList};
    extern "C" {
        fn MacDisplayHandoffKind(display: u32) -> u32;
    }
    let mut displays = [0u32; 32];
    let mut count = 0;
    let mut hardware = Vec::new();
    let mut virtual_only = false;
    unsafe {
        if CGGetOnlineDisplayList(displays.len() as _, displays.as_mut_ptr(), &mut count)
            != CGError::Success
            || count as usize >= displays.len()
        {
            return Desktop::Uncertain;
        }
        for &id in &displays[..count as usize] {
            match MacDisplayHandoffKind(id) {
                1 => return Desktop::Sharing,
                2 if CGDisplayIsActive(id) > 0 => hardware.push(id),
                3 => virtual_only = true,
                _ => {}
            }
        }
    }
    if hardware.is_empty() {
        if virtual_only {
            Desktop::Other
        } else {
            Desktop::Uncertain
        }
    } else {
        hardware.sort_unstable();
        Desktop::Hardware(hardware)
    }
}

#[derive(Default)]
struct Settling(Option<(Vec<u32>, Duration)>);

impl Settling {
    fn ready(&mut self, now: Duration, desktop: Desktop) -> bool {
        let Desktop::Hardware(ids) = desktop else {
            self.0 = None;
            return false;
        };
        match &self.0 {
            Some((prior, since)) if *prior == ids => now.saturating_sub(*since) >= SETTLE,
            _ => {
                self.0 = Some((ids, now));
                false
            }
        }
    }
}

// A login can also arrive in the short headless gap between teardown and
// hot-plug. If no evidence of a handoff appears, keep true headless hosts usable.
async fn settled(first: Desktop) -> bool {
    let start = Instant::now();
    let mut seen_transition = first == Desktop::Sharing;
    let mut settling = Settling::default();
    loop {
        time::sleep(Duration::from_millis(150)).await;
        let Ok(desktop) = tokio::task::spawn_blocking(snapshot).await else {
            return false;
        };
        let now = start.elapsed();
        seen_transition |= matches!(desktop, Desktop::Sharing | Desktop::Hardware(_));
        if !seen_transition && now >= Duration::from_millis(1500) {
            return true;
        }
        if settling.ready(now, desktop) {
            return true;
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Stop {
    Peer,
    Transport,
    Manager,
    Keyboard,
}

#[derive(Clone)]
pub(crate) struct Manager(watch::Sender<Option<Stop>>);

impl Default for Manager {
    fn default() -> Self {
        Self(watch::channel(None).0)
    }
}

impl Manager {
    // Mirror only cancellations. The existing CM dispatcher still processes
    // the actual permission message and sends the normal acknowledgement.
    pub(crate) fn observe(&self, data: &crate::ipc::Data) {
        use crate::ipc::Data;
        match data {
            Data::Close => {
                self.0.send_replace(Some(Stop::Manager));
            }
            Data::SwitchPermission { name, enabled } if name == "keyboard" => {
                self.0.send_replace((!*enabled).then_some(Stop::Keyboard));
            }
            _ => {}
        }
    }
}

#[derive(Default)]
pub(crate) struct DisplayLogin {
    pub(crate) manager: Manager,
    pub(crate) pending: VecDeque<BytesMut>,
}

impl DisplayLogin {
    // Only exclusive-display transitions need this loop. Keep KCP alive and
    // protect both the preflight and the agent exchange from late cancellation.
    // Dropping a pending agent exchange closes its lease socket immediately.
    async fn watch<T>(
        &mut self,
        stream: &mut Stream,
        future: impl std::future::Future<Output = T>,
    ) -> Result<T, Stop> {
        let mut local = self.manager.0.subscribe();
        let mut keep_alive = time::interval(Duration::from_secs(4));
        let mut ping = Message::new();
        ping.set_test_delay(TestDelay::new());
        tokio::pin!(future);
        let mut received = 0;
        loop {
            tokio::select! {
                biased;
                cancel = async {
                    local.wait_for(Option::is_some).await.ok()
                        .and_then(|state| *state).unwrap_or(Stop::Manager)
                } => return Err(cancel),
                next = stream.next() => {
                    let Some(Ok(frame)) = next else { return Err(Stop::Transport) };
                    received += 1;
                    if received > 128 || self.pending.len() >= 32 || frame.len() > 64 * 1024 {
                        return Err(Stop::Transport);
                    }
                    let message = Message::parse_from_bytes(&frame).map_err(|_| Stop::Transport)?;
                    if matches!(message.misc().union, Some(misc::Union::CloseReason(_))) {
                        return Err(Stop::Peer);
                    }
                    if message.has_test_delay() && !message.test_delay().from_client {
                        continue;
                    }
                    // Replay ordinary messages in wire order after login.
                    self.pending.push_back(frame);
                }
                result = &mut future => return Ok(result),
                _ = keep_alive.tick() => {
                    if !matches!(time::timeout(Duration::from_secs(1), stream.send(&ping)).await, Ok(Ok(()))) {
                        return Err(Stop::Transport);
                    }
                }
            }
        }
    }

    pub(crate) async fn displays(
        &mut self,
        login: &LoginRequest,
        keyboard: bool,
        active: &mut Option<super::Lease>,
        info: &mut base::message_proto::PeerInfo,
        stream: &mut Stream,
        last_delay: &mut Option<Instant>,
    ) -> Result<hbb_common::ResultType<(Vec<base::message_proto::DisplayInfo>, usize)>, Stop> {
        use crate::server::display_service::update_get_sync_displays_on_login;
        let first = if requested(login, keyboard) {
            tokio::task::spawn_blocking(snapshot)
                .await
                .unwrap_or(Desktop::Uncertain)
        } else {
            return Ok(super::initial_displays(login, keyboard, active, info).await);
        };
        if matches!(first, Desktop::Hardware(_) | Desktop::Other) {
            return Ok(super::initial_displays(login, keyboard, active, info).await);
        }
        *last_delay = None;
        let start = Instant::now();
        let exchange = async {
            let ready = matches!(time::timeout(WAIT, settled(first)).await, Ok(true));
            hbb_common::log::info!("Display handoff after {:?}, ready={ready}", start.elapsed());
            if !ready {
                return Err("busy");
            }
            // Bound both phases below the server's 30s idle deadline.
            let remaining = Duration::from_secs(27).saturating_sub(start.elapsed());
            time::timeout(
                remaining,
                super::requested_displays(login, keyboard, active, info),
            )
            .await
            .map_err(|_| "timeout")
        };
        let status = match self.watch(stream, exchange).await {
            Ok(Ok(result)) => return Ok(result),
            Ok(Err(status)) => status,
            Err(Stop::Keyboard) => "denied",
            Err(reason) => return Err(reason),
        };
        info.mac_physical_disconnected = false;
        info.mac_virtual_hdr = false;
        info.mac_virtual_hdr_available = false;
        info.mac_display_status = status.into();
        Ok(update_get_sync_displays_on_login().await)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn pair() -> (Stream, Stream) {
        use tokio::net::{TcpListener, TcpStream};
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let client = TcpStream::connect(address).await.unwrap();
        let (server, _) = listener.accept().await.unwrap();
        (Stream::from(server, address), Stream::from(client, address))
    }

    #[tokio::test]
    async fn peer_cancel_and_eof_abort_the_exchange() {
        let mut login = DisplayLogin::default();
        for expected in [Stop::Peer, Stop::Transport] {
            let (mut server, mut peer) = pair().await;
            if expected == Stop::Peer {
                let mut msg = Message::new();
                msg.mut_misc().set_close_reason("cancel".into());
                peer.send(&msg).await.unwrap();
            }
            drop(peer);
            let waiting = std::future::pending::<()>();
            let result =
                time::timeout(Duration::from_secs(1), login.watch(&mut server, waiting)).await;
            assert_eq!(result.unwrap(), Err(expected));
            assert!(login.pending.is_empty());
        }
    }

    #[tokio::test]
    async fn local_revocation_drops_in_progress_request() {
        use crate::ipc::Data;
        let (mut server, _peer) = pair().await;
        let mut login = DisplayLogin::default();
        let manager = login.manager.clone();
        let waiting = async {
            manager.observe(&Data::SwitchPermission {
                name: "keyboard".into(),
                enabled: false,
            });
            std::future::pending::<()>().await
        };
        assert_eq!(
            time::timeout(Duration::from_secs(1), login.watch(&mut server, waiting))
                .await
                .unwrap(),
            Err(Stop::Keyboard)
        );
        manager.observe(&Data::Close);
        assert_eq!(login.watch(&mut server, async {}).await, Err(Stop::Manager));
    }

    #[tokio::test]
    async fn waits_preserve_early_messages_in_order_without_replaying_pings() {
        let (mut server, mut peer) = pair().await;
        let mut login = DisplayLogin::default();
        let waiting = async {
            let ping = peer.next().await.unwrap().unwrap();
            let message = Message::parse_from_bytes(&ping).unwrap();
            assert!(message.has_test_delay());
            peer.send(&message).await.unwrap();
            for index in [3, 4] {
                let mut msg = Message::new();
                msg.mut_misc().mut_switch_display().display = index;
                peer.send(&msg).await.unwrap();
            }
            time::sleep(Duration::from_millis(100)).await;
        };
        assert_eq!(login.watch(&mut server, waiting).await, Ok(()));
        let order: Vec<_> = login
            .pending
            .iter()
            .map(|data| {
                Message::parse_from_bytes(data)
                    .unwrap()
                    .misc()
                    .switch_display()
                    .display
            })
            .collect();
        assert_eq!(order, vec![3, 4]);
    }

    #[test]
    fn waits_only_for_an_authorized_dynamic_disconnect() {
        let mut login = LoginRequest {
            my_id: "123".into(),
            my_platform: "Mac OS".into(),
            mac_display_v1: super::super::tests::DYNAMIC.into(),
            ..Default::default()
        };
        assert!(requested(&login, true));
        assert!(!requested(&login, false));
        login.my_platform = "iOS".into();
        assert!(!requested(&login, true));
        login.my_platform = "Mac OS".into();
        login.mac_display_v1 = login.mac_display_v1.replace("true", "false");
        assert!(!requested(&login, true));
        for other in ["physical", "preset", "follow"] {
            login.mac_display_v1 = format!(r#"{{"mode":"{other}"}}"#);
            assert!(!requested(&login, true));
        }
    }

    #[test]
    fn one_stable_return_after_short_and_long_exclusive_sessions() {
        for release in [1932, 10134, 12206, 13464] {
            let mut settling = Settling::default();
            let mut ready = None;
            for elapsed in (0..WAIT.as_millis() as u64).step_by(150) {
                let desktop = if elapsed < release {
                    Desktop::Sharing
                } else if elapsed < release + 350 {
                    Desktop::Uncertain
                } else {
                    Desktop::Hardware(vec![7])
                };
                if settling.ready(Duration::from_millis(elapsed), desktop) {
                    ready = Some(elapsed);
                    break;
                }
            }
            assert!(ready.is_some_and(|t| t >= release + 1100 && t < release + 1300));
        }
    }

    #[test]
    fn flicker_and_port_changes_restart_the_stability_window() {
        let mut settling = Settling::default();
        for (ms, desktop) in [
            (0, Desktop::Hardware(vec![5])),
            (600, Desktop::Sharing),
            (1050, Desktop::Hardware(vec![5])),
            (1500, Desktop::Uncertain),
            (1950, Desktop::Hardware(vec![5])),
            (2400, Desktop::Hardware(vec![5, 7])),
            (3000, Desktop::Hardware(vec![5, 7])),
        ] {
            assert!(!settling.ready(Duration::from_millis(ms), desktop));
        }
        assert!(settling.ready(Duration::from_millis(3150), Desktop::Hardware(vec![5, 7])));
    }
}
