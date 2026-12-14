//! Native Main 10 transport. Each handle stays on its owning video thread.
use base::message_proto::{video_frame, EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{anyhow::anyhow, bail, bytes::Bytes, ResultType};
use std::{
    ffi::{c_char, c_void, CString},
    ptr::{self, NonNull},
};

extern "C" {
    fn RDCanCaptureHDR() -> bool;
    fn RDDisplayHDR(display: u32) -> bool;
    fn RDStartHDR(display: u32, w: i32, h: i32, bitrate: i32, fps: i32) -> *mut c_void;
    fn RDNextHDR(
        handle: *mut c_void,
        pts: i64,
        bitrate: i32,
        data: *mut *const u8,
        len: *mut usize,
        key: *mut bool,
    ) -> i32;
    fn RDStopHDR(handle: *mut c_void);
    fn RDCanPlayHDR() -> bool;
    fn RDStartHDRPlayer(token: *const c_char) -> *mut c_void;
    fn RDPlayHDR(handle: *mut c_void, data: *const u8, len: usize, key: bool) -> bool;
    fn RDStopHDRPlayer(handle: *mut c_void);
}

pub(crate) fn can_capture() -> bool {
    unsafe { RDCanCaptureHDR() }
}

pub(crate) fn enabled(display: u32) -> bool {
    unsafe { RDDisplayHDR(display) }
}

pub(crate) fn can_play() -> bool {
    unsafe { RDCanPlayHDR() }
}

pub(crate) fn requested(plan: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(plan)
        .ok()
        .is_some_and(|v| v["hdrVideo"] == true)
}

pub(crate) struct Capture(NonNull<c_void>);

impl Capture {
    pub(crate) fn start(display: u32, w: i32, h: i32, kbps: i32, fps: u32) -> ResultType<Self> {
        let ptr = unsafe { RDStartHDR(display, w, h, kbps * 1000, fps as i32) };
        Ok(Self(NonNull::new(ptr).ok_or_else(|| {
            anyhow!("HDR capture or encoder unavailable")
        })?))
    }

    pub(crate) fn next(&mut self, pts: i64, kbps: i32) -> ResultType<Option<VideoFrame>> {
        let (mut ptr, mut len, mut key) = (ptr::null(), 0, false);
        let rc = unsafe {
            RDNextHDR(
                self.0.as_ptr(),
                pts,
                kbps * 1000,
                &mut ptr,
                &mut len,
                &mut key,
            )
        };
        if rc == 0 {
            return Ok(None);
        }
        if rc != 1 || len == 0 || len > 16 * 1024 * 1024 || ptr.is_null() {
            bail!("HDR capture/encode failed ({rc})");
        }
        // The encoder retains its packet until the next call or Drop.
        let data = Bytes::copy_from_slice(unsafe { std::slice::from_raw_parts(ptr, len) });
        let mut vf = VideoFrame::new();
        vf.mac_hdr_pq = true;
        vf.set_h265s(EncodedVideoFrames {
            frames: vec![EncodedVideoFrame {
                data,
                key,
                pts,
                ..Default::default()
            }],
            ..Default::default()
        });
        Ok(Some(vf))
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        unsafe { RDStopHDR(self.0.as_ptr()) }
    }
}

pub(crate) struct Player {
    handle: NonNull<c_void>,
    pub(crate) token: String,
}

impl Player {
    pub(crate) fn start() -> ResultType<Self> {
        let token = uuid::Uuid::new_v4().to_string();
        let name = CString::new(token.as_str())?;
        let ptr = unsafe { RDStartHDRPlayer(name.as_ptr()) };
        Ok(Self {
            handle: NonNull::new(ptr).ok_or_else(|| anyhow!("HDR view unavailable"))?,
            token,
        })
    }

    pub(crate) fn play(&mut self, frame: &VideoFrame) -> ResultType<bool> {
        let Some(video_frame::Union::H265s(units)) = &frame.union else {
            bail!("HDR requires HEVC");
        };
        let [unit] = units.frames.as_slice() else {
            bail!("expected one HDR access unit");
        };
        if !unsafe {
            RDPlayHDR(
                self.handle.as_ptr(),
                unit.data.as_ptr(),
                unit.data.len(),
                unit.key,
            )
        } {
            bail!("invalid HDR sample or unavailable decoder");
        }
        Ok(unit.key)
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        unsafe { RDStopHDRPlayer(self.handle.as_ptr()) }
    }
}
