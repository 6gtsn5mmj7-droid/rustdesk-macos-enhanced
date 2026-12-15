use std::ptr;

use hbb_common::libc::c_void;

use super::ffi::*;

//TODO: Color space, YCbCr matrix.
pub struct Config {
    /// Whether the cursor is visible.
    pub cursor: bool,
    /// Whether it should letterbox or stretch.
    pub letterbox: bool,
    /// Minimum seconds per frame.
    pub throttle: f64,
    /// How many frames are allocated.
    /// 3 is the recommended value.
    /// 8 is the maximum value.
    pub queue_length: i8,
}

impl Config {
    /// Don't forget to CFRelease this!
    pub fn build(self) -> CFDictionaryRef {
        self.build_with_srgb(false)
    }

    pub(super) fn build_with_srgb(self, srgb: bool) -> CFDictionaryRef {
        unsafe {
            let throttle = CFNumberCreate(
                ptr::null_mut(),
                CFNumberType::Float64,
                &self.throttle as *const _ as *const c_void,
            );
            let queue_length = CFNumberCreate(
                ptr::null_mut(),
                CFNumberType::SInt8,
                &self.queue_length as *const _ as *const c_void,
            );

            // Quartz otherwise returns display-native P3 bytes. The 8-bit
            // encoder and SDR clients interpret those bytes as sRGB.
            let space = if srgb {
                CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
            } else {
                ptr::null_mut()
            };
            let keys = [
                kCGDisplayStreamShowCursor,
                kCGDisplayStreamPreserveAspectRatio,
                kCGDisplayStreamMinimumFrameTime,
                kCGDisplayStreamQueueDepth,
                kCGDisplayStreamColorSpace,
            ];
            let values = [
                cfbool(self.cursor),
                cfbool(self.letterbox),
                throttle,
                queue_length,
                space,
            ];

            let res = CFDictionaryCreate(
                ptr::null_mut(),
                keys.as_ptr(),
                values.as_ptr(),
                if space.is_null() { 4 } else { 5 },
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            );

            CFRelease(throttle);
            CFRelease(queue_length);
            if !space.is_null() {
                CFRelease(space);
            } else if srgb {
                hbb_common::throttled_log!(
                    std::time::Duration::from_secs(60),
                    warn,
                    "sRGB unavailable, using display-native SDR capture"
                );
            }

            res
        }
    }
}

impl Default for Config {
    fn default() -> Config {
        Config {
            cursor: false,
            letterbox: true,
            throttle: 0.0,
            queue_length: 3,
        }
    }
}
