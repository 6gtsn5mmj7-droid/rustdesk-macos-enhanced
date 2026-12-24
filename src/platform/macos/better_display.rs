//! One private local socket per authorized desktop connection. EOF also releases the lease.
pub(crate) mod handoff;

use base::message_proto::{
    option_message::BoolOption, DisplayInfo, LoginRequest, Message, Misc, PeerInfo,
};
use hbb_common::tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
    time::{timeout, Duration},
};

#[cfg(feature = "flutter")]
#[no_mangle]
pub extern "C" fn mac_fullscreen_size(display: u32) -> u64 {
    extern "C" {
        fn MacFullscreenSize(display: u32) -> u64;
    }
    unsafe { MacFullscreenSize(display) }
}

// Once per --server process, never on GUI open, login or a network retry.
// Only the user's installer may register this job. Do not install or restart
// a running helper (which may already be restoring the previous desktop).
pub(crate) fn start_with_service() {
    use std::{env, path::PathBuf, process::Command, thread};

    const JOB: &str = "org.rustdesk.enhanced.betterdisplay";
    let uid = unsafe { hbb_common::libc::geteuid() };
    if uid == 0
        || !env::var_os("HOME").is_some_and(|home| {
            PathBuf::from(home)
                .join(format!("Library/LaunchAgents/{JOB}.plist"))
                .is_file()
        })
    {
        return;
    }
    if let Err(err) = thread::Builder::new()
        .name("display-agent".into())
        .spawn(move || {
            match Command::new("/bin/launchctl")
                .args(["kickstart", &format!("gui/{uid}/{JOB}")])
                .output()
            {
                Ok(output) if output.status.success() => {}
                Ok(output) => hbb_common::log::warn!("Display agent start: {}", output.status),
                Err(e) => hbb_common::log::warn!("Could not start display agent: {e}"),
            }
        })
    {
        hbb_common::log::warn!("Could not schedule display agent startup: {err}");
    }
}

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
        let mut socket =
            UnixStream::connect(home.join(".rustdesk-betterdisplay/control.sock")).await?;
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
    dynamic: Option<DynamicLease>,
}

const REQUEST_V1: u8 = 0xfe;
const MAX_FRAME: usize = 1024;

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct Mode {
    width: u32,
    height: u32,
    retina: bool,
    hz: u32,
}

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(tag = "mode", rename_all = "lowercase", deny_unknown_fields)]
enum Request {
    Follow {},
    Physical {},
    Preset {},
    Dynamic {
        screens: Vec<Mode>,
        #[serde(rename = "vertical")]
        _vertical: bool,
        disconnect: bool,
        hdr: bool,
    },
}

impl Request {
    fn parse(value: &str) -> Option<Self> {
        if value.is_empty() || value.len() > MAX_FRAME {
            return None;
        }
        let request: Request = serde_json::from_str(value).ok()?;
        if let Self::Dynamic { screens, .. } = &request {
            if !(1..=3).contains(&screens.len()) {
                return None;
            }
            let mut total = 0;
            for mode in screens {
                if !(640..=3072).contains(&mode.width)
                    || !(400..=1920).contains(&mode.height)
                    || mode.width < mode.height
                    || (mode.width | mode.height) & 1 != 0
                    || !matches!(mode.hz, 30 | 60)
                {
                    return None;
                }
                total += mode.width * mode.height * if mode.retina { 4 } else { 1 };
            }
            if total > 32_000_000 {
                return None;
            }
        }
        Some(request)
    }

    fn hdr(&self) -> bool {
        matches!(self, Self::Dynamic { hdr: true, .. })
    }

    // Receivers before Enhanced.10 reject the entire layout if v1 contains
    // hdr=true. Carry that bit separately and only enable it on the local IPC.
    fn payload(&self, local_hdr: Option<bool>) -> Option<String> {
        let mut value = serde_json::to_value(self).ok()?;
        if let Self::Dynamic { .. } = self {
            value["hdr"] = local_hdr.unwrap_or(false).into();
            if local_hdr.is_some() {
                value["reportHDR"] = true.into();
            }
        }
        let text = value.to_string();
        (text.len() <= MAX_FRAME).then_some(text)
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn configure_login(login: &mut LoginRequest, saved: &str) {
    if saved.is_empty() {
        return;
    }
    // Explicit choices override the old default-on checkbox. Old receivers only
    // understand the preset bit, never send a dynamic request as that preset.
    login.request_better_display = false;
    let Ok(value) = serde_json::from_str::<serde_json::Value>(saved) else {
        return;
    };
    let Some(payload) = value.get("request") else {
        return;
    };
    let text = payload.to_string();
    if let Some(request) = Request::parse(&text) {
        let Some(text) = request.payload(None) else {
            return;
        };
        // Match the video opt-in even when an older client cached a split
        // preference. Never change HDR mode on a physical or preset display.
        login.mac_virtual_hdr =
            matches!(request, Request::Dynamic { .. }) && value["hdrVideo"] == true;
        login.request_better_display = matches!(request, Request::Preset {});
        login.mac_display_progress = matches!(request, Request::Dynamic { .. });
        login.mac_display_points =
            matches!(request, Request::Dynamic {screens, ..} if screens.len() > 1);
        login.mac_display_v1 = text;
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn update_message(text: String) -> Option<Message> {
    let request = Request::parse(&text)?;
    if !matches!(request, Request::Dynamic { .. }) {
        return None;
    }
    let mut misc = Misc::new();
    misc.mac_virtual_hdr = request.hdr();
    misc.set_mac_display_update_v1(request.payload(None)?);
    let mut msg = Message::new();
    msg.set_misc(misc);
    Some(msg)
}

struct DynamicLease {
    ids: Vec<u32>,
    disconnect: bool,
    last_update: Option<std::time::Instant>,
}

fn request_frame(id: &str, payload: &str) -> Vec<u8> {
    let mut frame = vec![REQUEST_V1, id.len() as u8];
    frame.extend_from_slice(id.as_bytes());
    frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    frame.extend_from_slice(payload.as_bytes());
    frame
}

async fn request_agent(
    login: &LoginRequest,
    request: &Request,
    hdr: bool,
    info: &mut PeerInfo,
) -> Result<Option<Lease>, &'static str> {
    let Some(home) = hbb_common::tokio::task::spawn_blocking(super::get_active_user_home)
        .await
        .ok()
        .flatten()
    else {
        return Err("unavailable");
    };
    let (payload, count, disconnect) = match request {
        Request::Dynamic {
            screens,
            disconnect,
            ..
        } => (
            request.payload(Some(hdr)).ok_or("invalid")?,
            screens.len(),
            *disconnect,
        ),
        Request::Physical {} => ("physical".to_owned(), 0, false),
        _ => return Err("invalid"),
    };
    let exchange = async {
        let mut socket =
            UnixStream::connect(home.join(".rustdesk-betterdisplay/control.sock")).await?;
        socket
            .write_all(&request_frame(&login.my_id, &payload))
            .await?;
        let first = socket.read_u32().await?;
        if first == 0 {
            let reason = match socket.read_u8().await? {
                1 => "denied",
                2 => "busy",
                3 | 5 if hdr => "hdr_unsupported",
                3 => "invalid",
                _ => "failed",
            };
            return Ok::<_, std::io::Error>(Err(reason));
        }
        if count == 0 {
            info.better_display_id = first;
            info.mac_display_status = "physical".into();
            return Ok(Ok(None));
        }
        let mut ids = vec![first];
        for _ in 1..count {
            let id = socket.read_u32().await?;
            if id == 0 || ids.contains(&id) {
                return Ok(Err("failed"));
            }
            ids.push(id);
        }
        let flags = socket.read_u8().await?;
        if flags > 7 || (flags & 2 != 0) != hdr {
            socket.write_u8(b'R').await?;
            return Ok(Err("failed"));
        }
        info.mac_physical_disconnected = flags & 1 != 0;
        info.mac_virtual_hdr = hdr;
        info.mac_virtual_hdr_available = flags & 4 != 0;
        let dynamic = DynamicLease {
            ids,
            disconnect,
            last_update: None,
        };
        Ok(Ok(Some(Lease {
            socket,
            display_id: first,
            dynamic: Some(dynamic),
        })))
    };
    // Native displays are quick, but a physical hot-unplug can take several
    // seconds in BetterDisplay. Leave time to check the final state.
    let budget = if disconnect { 14 } else { 9 };
    timeout(Duration::from_secs(budget), exchange)
        .await
        .map_err(|_| "timeout")?
        .map_err(|_| "unavailable")?
}

pub(crate) async fn update(active: &mut Option<Lease>, text: &str, hdr: bool) -> Option<Message> {
    let lease = active.as_mut()?;
    let dynamic = lease.dynamic.as_mut()?;
    let throttled = dynamic
        .last_update
        .is_some_and(|t| t.elapsed() < Duration::from_millis(250));
    let request = Request::parse(text).filter(|request| {
        !throttled
            && matches!(request, Request::Dynamic { screens, disconnect, .. }
            if screens.len() == dynamic.ids.len() && *disconnect == dynamic.disconnect)
    });
    let hdr = hdr || request.as_ref().is_some_and(Request::hdr);
    let mut accepted = false;
    if let Some(text) = request.and_then(|r| r.payload(Some(hdr))) {
        dynamic.last_update = Some(std::time::Instant::now());
        let exchange = async {
            lease.socket.write_u8(b'U').await?;
            lease.socket.write_u16(text.len() as u16).await?;
            lease.socket.write_all(text.as_bytes()).await?;
            lease.socket.read_u8().await
        };
        match timeout(Duration::from_secs(5), exchange).await {
            Ok(Ok(ack)) => accepted = ack == if hdr { 3 } else { 1 },
            // A partial frame cannot safely be followed by a heartbeat.
            _ => *active = None,
        }
    }
    let mut reply = Misc::new();
    reply.mac_virtual_hdr = accepted && hdr;
    reply.set_mac_display_updated_v1(accepted);
    let mut msg = Message::new();
    msg.set_misc(reply);
    Some(msg)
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
        Self::acquire_header(login, lease_header(login, keyboard)?).await
    }

    pub(crate) fn dynamic(&self) -> bool {
        self.dynamic.is_some()
    }

    async fn acquire_header(login: &LoginRequest, header: u8) -> Option<Self> {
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
            (display_id != 0).then_some(Self {
                socket,
                display_id,
                dynamic: None,
            })
        };
        // The helper can still be finishing an earlier restore. Keep the
        // response open while it rolls back an unsuccessful preset switch.
        let wait = if !login.mac_display_v1.is_empty() && header != CHECK_AUTO_SWITCH {
            16
        } else {
            9
        };
        timeout(Duration::from_secs(wait), acquire)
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

async fn requested_displays(
    login: &LoginRequest,
    keyboard: bool,
    active: &mut Option<Lease>,
    info: &mut PeerInfo,
) -> hbb_common::ResultType<(Vec<DisplayInfo>, usize)> {
    use crate::server::display_service::update_get_sync_displays_on_login as snapshot;
    if login.my_platform != "Mac OS" || lease_header(login, keyboard).is_none() {
        info.mac_display_status = "denied".into();
        return snapshot().await;
    }
    let Some(request) = Request::parse(&login.mac_display_v1) else {
        info.mac_display_status = "invalid".into();
        return snapshot().await;
    };
    let lease = match &request {
        Request::Follow {} => {
            info.mac_display_status = "follow".into();
            Lease::acquire_header(login, CHECK_AUTO_SWITCH).await
        }
        Request::Preset {} => {
            // Retain the preset's current mode instead of forcing the legacy MacBook size.
            info.mac_display_status = "unavailable".into();
            Lease::acquire_header(login, 0x80 | login.my_id.len() as u8).await
        }
        _ => {
            let hdr = matches!(request, Request::Dynamic { .. })
                && (login.mac_virtual_hdr || request.hdr());
            let result = request_agent(login, &request, hdr, info).await;
            // Only retry a pre-activation capability refusal. Never repeat a
            // write after a timeout or an ambiguous change of topology.
            let result = if matches!(result, Err("hdr_unsupported")) {
                request_agent(login, &request, false, info).await
            } else {
                result
            };
            match result {
                Ok(value) => value,
                Err(status) => {
                    info.mac_display_status = status.into();
                    return snapshot().await;
                }
            }
        }
    };
    let Some(lease) = lease else {
        let (list, mut index) = snapshot().await?;
        if info.better_display_id != 0 {
            if let Some(target) = list
                .iter()
                .position(|d| d.name.parse() == Ok(info.better_display_id))
            {
                index = target;
            } else {
                info.better_display_id = 0;
                info.mac_display_status = "failed".into();
            }
        }
        return Ok((list, index));
    };
    // The socket and the capturer see separate WindowServer notifications.
    for attempt in 0..6 {
        if attempt != 0 {
            hbb_common::tokio::time::sleep(Duration::from_millis(80)).await;
        }
        if let Ok((list, _)) = snapshot().await {
            if let Some(index) = lease.target(&list) {
                if let Some(dynamic) = &lease.dynamic {
                    if !dynamic
                        .ids
                        .iter()
                        .all(|id| list.iter().any(|d| d.online && d.name.parse() == Ok(*id)))
                    {
                        continue;
                    }
                    info.mac_display_points = login.mac_display_points && dynamic.ids.len() > 1;
                    info.mac_display_ids = dynamic.ids.clone();
                    info.mac_display_status = "dynamic".into();
                } else {
                    info.mac_display_status = "preset".into();
                }
                info.better_display_id = lease.display_id;
                *active = Some(lease);
                return Ok((list, index));
            }
        }
    }
    lease.release().await;
    info.mac_display_status = "failed".into();
    info.mac_physical_disconnected = false;
    info.mac_virtual_hdr = false;
    info.mac_virtual_hdr_available = false;
    snapshot().await
}

pub(crate) async fn initial_displays(
    login: &LoginRequest,
    keyboard: bool,
    active: &mut Option<Lease>,
    info: &mut PeerInfo,
) -> hbb_common::ResultType<(Vec<DisplayInfo>, usize)> {
    use crate::server::display_service::update_get_sync_displays_on_login;
    if !login.mac_display_v1.is_empty() {
        return requested_displays(login, keyboard, active, info).await;
    }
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

    pub(super) const DYNAMIC: &str = r#"{"mode":"dynamic","vertical":false,"disconnect":true,"hdr":false,"screens":[{"width":1728,"height":1080,"retina":true,"hz":60}]}"#;

    #[cfg(feature = "flutter")]
    #[test]
    fn explicit_macos_modes_are_isolated_from_the_legacy_preset() {
        let mut login = LoginRequest {
            request_better_display: true,
            ..Default::default()
        };
        configure_login(&mut login, "");
        assert!(login.request_better_display);
        assert!(!login.mac_display_progress);
        for mode in ["follow", "physical", "preset"] {
            let saved = serde_json::json!({"request":{"mode":mode},"screens":[1]});
            configure_login(&mut login, &saved.to_string());
            assert_eq!(login.request_better_display, mode == "preset");
            assert!(!login.mac_display_progress);
            assert_eq!(login.mac_display_v1, saved["request"].to_string());
        }
        configure_login(
            &mut login,
            &format!(r#"{{"request":{DYNAMIC},"followWindow":true}}"#),
        );
        assert!(!login.request_better_display);
        assert!(matches!(
            Request::parse(&login.mac_display_v1),
            Some(Request::Dynamic { .. })
        ));
        assert!(!login.mac_display_v1.contains("followWindow"));
        assert!(!login.mac_display_points);
        assert!(login.mac_display_progress);
        let mut two: serde_json::Value = serde_json::from_str(DYNAMIC).unwrap();
        let first = two["screens"][0].clone();
        two["screens"] = serde_json::json!([first, first]);
        configure_login(&mut login, &serde_json::json!({"request": two}).to_string());
        assert!(login.mac_display_points);
        assert!(update_message(DYNAMIC.to_string()).is_some());
        assert!(update_message(r#"{"mode":"physical"}"#.to_owned()).is_none());
    }

    #[cfg(feature = "flutter")]
    #[test]
    fn hdr_is_opt_in_without_breaking_legacy_sdr_requests() {
        let text = DYNAMIC.replace(r#""hdr":false"#, r#""hdr":true"#);
        let mut login = LoginRequest::new();
        configure_login(&mut login, &format!(r#"{{"request":{text}}}"#));
        assert!(!login.mac_virtual_hdr);
        configure_login(
            &mut login,
            &format!(r#"{{"request":{DYNAMIC},"hdrVideo":true}}"#),
        );
        assert!(login.mac_virtual_hdr);
        let request = Request::parse(&login.mac_display_v1).unwrap();
        assert!(!request.hdr());
        let ipc = request.payload(Some(login.mac_virtual_hdr)).unwrap();
        let local: serde_json::Value = serde_json::from_str(&ipc).unwrap();
        assert_eq!(local["hdr"], true);
        assert_eq!(local["reportHDR"], true);
        assert!(!login.mac_display_v1.contains("reportHDR"));
        configure_login(
            &mut login,
            r#"{"request":{"mode":"physical"},"hdrVideo":true}"#,
        );
        assert!(!login.mac_virtual_hdr);
        let msg = update_message(text).unwrap();
        assert!(msg.misc().mac_virtual_hdr);
        assert!(!Request::parse(msg.misc().mac_display_update_v1())
            .unwrap()
            .hdr());
    }

    #[test]
    fn reject_unsupported_modes_and_oversized_desktops() {
        for invalid in [
            DYNAMIC.replace("1728", "1727"),
            DYNAMIC.replace("60", "120"),
            DYNAMIC.replace(r#""hdr":false"#, r#""hdr":1"#),
            DYNAMIC.replace("1728", "4294967295"),
            DYNAMIC.replace("retina", "ignored"),
            " ".repeat(1025),
        ] {
            assert!(Request::parse(&invalid).is_none());
        }
        let mut plan: serde_json::Value = serde_json::from_str(DYNAMIC).unwrap();
        let mode = serde_json::json!({"width":2560,"height":1440,"hz":30,"retina":true});
        plan["screens"] = serde_json::json!([mode, mode]);
        assert!(Request::parse(&plan.to_string()).is_some());
        plan["screens"] = serde_json::json!([mode, mode, mode]);
        assert!(Request::parse(&plan.to_string()).is_none());
    }

    #[tokio::test]
    async fn resizing_requires_an_active_matching_dynamic_lease() {
        let (socket, mut agent) = UnixStream::pair().unwrap();
        let mut active = Some(Lease {
            socket,
            display_id: 42,
            dynamic: None,
        });
        assert!(update(&mut active, DYNAMIC, false).await.is_none());
        active.as_mut().unwrap().dynamic = Some(DynamicLease {
            ids: vec![42],
            disconnect: true,
            last_update: None,
        });
        let ack = async {
            assert_eq!(agent.read_u8().await.unwrap(), b'U');
            let size = agent.read_u16().await.unwrap();
            let mut bytes = vec![0; size as usize];
            agent.read_exact(&mut bytes).await.unwrap();
            let mut local = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap();
            assert_eq!(
                local.as_object_mut().unwrap().remove("reportHDR"),
                Some(true.into())
            );
            assert_eq!(
                local,
                serde_json::from_str::<serde_json::Value>(DYNAMIC).unwrap()
            );
            agent.write_u8(1).await.unwrap();
        };
        let (reply, ()) = tokio::join!(update(&mut active, DYNAMIC, false), ack);
        assert!(reply.unwrap().misc().mac_display_updated_v1());
        assert!(!update(&mut active, DYNAMIC, false)
            .await
            .unwrap()
            .misc()
            .mac_display_updated_v1());
    }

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
            dynamic: None,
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
