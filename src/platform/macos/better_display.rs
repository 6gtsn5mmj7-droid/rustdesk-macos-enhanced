//! One private local socket per authorized desktop connection. EOF also releases the lease.
use base::message_proto::{option_message::BoolOption, DisplayInfo, LoginRequest, PeerInfo};
use hbb_common::tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
    time::{timeout, Duration},
};

// A zero prefix reports an authorized desktop login without requesting a display lease.
// Older agents reject the prefix. Losing the optional notification cannot block a login.
pub(crate) async fn report_controller(id: &str) {
    let send = async {
        let Some(home) = hbb_common::tokio::task::spawn_blocking(super::get_active_user_home)
            .await
            .ok()
            .flatten()
        else {
            return Ok(());
        };
        let mut socket = UnixStream::connect(home.join(".rustdesk-betterdisplay/control.sock")).await?;
        let bytes = id.as_bytes();
        let bytes = if bytes.len() <= 128 { bytes } else { &[] };
        let mut frame = Vec::with_capacity(2 + bytes.len());
        frame.extend_from_slice(&[0, bytes.len() as u8]);
        frame.extend_from_slice(bytes);
        socket.write_all(&frame).await
    };
    let _ = timeout(Duration::from_millis(100), send).await;
}

pub(crate) struct Lease {
    socket: UnixStream,
    display_id: u32,
}

// Unrecognized clients can use a receiver-side opt-in. Older agents reject 0xff.
const CHECK_AUTO_SWITCH: u8 = 0xff;

fn lease_header(login: &LoginRequest, keyboard: bool) -> Option<u8> {
    if !keyboard || login.option.disable_keyboard.enum_value() == Ok(BoolOption::Yes) {
        return None;
    }
    // A federated ID includes its server suffix. Never silently grant another server's ID.
    let peer = login.my_id.as_bytes();
    if peer.is_empty() || peer.len() > 64 || !peer.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let len = peer.len() as u8;
    // whoami 1.6 formats its iOS fallback as "Unknown: iOS".
    if ["iOS", "iPadOS", "Unknown: iOS"]
        .iter()
        .any(|platform| login.my_platform.eq_ignore_ascii_case(platform))
    {
        Some(0x80 | len)
    } else if login.my_platform == "Mac OS" && login.request_better_display {
        Some(len)
    } else {
        Some(CHECK_AUTO_SWITCH)
    }
}

impl Lease {
    async fn acquire(login: &LoginRequest, keyboard: bool) -> Option<Self> {
        let header = lease_header(login, keyboard)?;
        let home = hbb_common::tokio::task::spawn_blocking(super::get_active_user_home)
            .await
            .ok()??;
        let path = home.join(".rustdesk-betterdisplay/control.sock");
        let acquire = async {
            let mut socket = UnixStream::connect(path).await.ok()?;
            socket.write_u8(header).await.ok()?;
            if header == CHECK_AUTO_SWITCH {
                socket.write_u8(login.my_id.len() as u8).await.ok()?;
            }
            socket.write_all(login.my_id.as_bytes()).await.ok()?;
            let display_id = socket.read_u32().await.ok()?;
            (display_id != 0).then_some(Self { socket, display_id })
        };
        timeout(Duration::from_secs(9), acquire)
            .await
            .ok()
            .flatten()
    }

    pub(crate) fn target(&self, displays: &[DisplayInfo]) -> Option<usize> {
        displays
            .iter()
            .position(|d| d.name.parse() == Ok(self.display_id))
    }

    pub(crate) fn heartbeat(&self) -> bool {
        match self.socket.try_write(b"H") {
            Ok(1) => true,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => true,
            _ => false,
        }
    }

    pub(crate) async fn release(mut self) {
        // The local helper acknowledges once the physical screen is primary. Locking remains bounded.
        let _ = timeout(Duration::from_secs(3), async {
            self.socket.write_all(b"R").await?;
            self.socket.read_u8().await
        })
        .await;
    }
}

pub(crate) async fn initial_displays(
    login: &LoginRequest,
    keyboard: bool,
    active: &mut Option<Lease>,
    info: &mut PeerInfo,
) -> hbb_common::ResultType<(Vec<DisplayInfo>, usize)> {
    use crate::server::display_service::update_get_sync_displays_on_login;
    let lease = Lease::acquire(login, keyboard).await;
    let displays = update_get_sync_displays_on_login().await;
    let Some(lease) = lease else {
        return displays;
    };
    if let Ok((list, _)) = displays {
        if let Some(index) = lease.target(&list) {
            info.better_display_id = lease.display_id;
            *active = Some(lease);
            return Ok((list, index));
        }
    }
    lease.release().await;
    update_get_sync_displays_on_login().await
}

pub(crate) async fn renew(active: &mut Option<Lease>, keyboard: bool, since_rx: Duration) {
    if !keyboard {
        if let Some(lease) = active.take() {
            lease.release().await;
        }
    } else if since_rx < Duration::from_secs(5)
        && active.as_ref().is_some_and(|lease| !lease.heartbeat())
    {
        *active = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use hbb_common::tokio;

    #[test]
    fn standard_ios_control_uses_paired_mode_and_respects_view_only() {
        let mut login = LoginRequest {
            my_id: "123456789".into(),
            my_platform: "Unknown: iOS".into(),
            ..Default::default()
        };
        assert_eq!(lease_header(&login, true), Some(0x89));
        login.my_platform = "iOS".into();
        assert_eq!(lease_header(&login, true), Some(0x89));
        assert_eq!(lease_header(&login, false), None);
        login.option.mut_or_insert_default().disable_keyboard = BoolOption::Yes.into();
        assert_eq!(lease_header(&login, true), None);
        login.option.clear();
        login.my_platform = "Mac OS".into();
        assert_eq!(lease_header(&login, true), Some(CHECK_AUTO_SWITCH));
        login.request_better_display = true;
        assert_eq!(lease_header(&login, true), Some(9));
    }

    #[tokio::test]
    async fn display_lease_follows_current_id_and_releases_on_permission_loss() {
        let (socket, mut agent) = UnixStream::pair().unwrap();
        socket.writable().await.unwrap();
        let lease = Lease {
            socket,
            display_id: 31,
        };
        let displays: Vec<_> = ["2", "31"]
            .into_iter()
            .map(|id| DisplayInfo {
                name: id.to_owned(),
                ..Default::default()
            })
            .collect();
        assert_eq!(lease.target(&displays), Some(1));
        assert_eq!(lease.target(&displays[..1]), None);
        let mut active = Some(lease);
        renew(&mut active, true, Duration::ZERO).await;
        assert_eq!(
            timeout(Duration::from_secs(1), agent.read_u8())
                .await
                .unwrap()
                .unwrap(),
            b'H'
        );
        renew(&mut active, true, Duration::from_secs(10)).await;
        assert_eq!(
            agent.try_read(&mut [0]).unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
        let ack = async {
            assert_eq!(agent.read_u8().await.unwrap(), b'R');
            agent.write_u8(1).await.unwrap();
        };
        hbb_common::tokio::join!(renew(&mut active, false, Duration::ZERO), ack);
        assert!(active.is_none());
    }
}
