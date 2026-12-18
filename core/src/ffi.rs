//! C ABI for the iOS app, mirroring the JNI bridge one function for one
//! (INTERFACE.md). Same registry, worker and limits as `bridge`; only argument
//! conversion differs. Built for `target_os = "ios"` (and unit tests), never into
//! the Android library, so the JNI exports and their behaviour are unchanged.
//!
//! Strings are NUL-terminated UTF-8. Each is read at most to its documented
//! byte limit plus one, so an unterminated pointer is never scanned without
//! bound. Byte buffers returned by the poll functions are owned by the caller
//! and must be released with `sigil_buffer_free` (pointer and length as returned).
//! All functions catch panics and report failure the same way the JNI versions do.

use crate::bridge::{entry, lock, start, REGISTRY};
use crate::session::Control;
use crate::transport::ConnectOptions;
use std::ffi::{c_char, c_int};
use zeroize::Zeroizing;

/// Reads at most `max` bytes before a NUL. None for null, too long or invalid UTF-8.
unsafe fn text(pointer: *const c_char, max: usize) -> Option<String> {
    if pointer.is_null() {
        return None;
    }
    let bytes = pointer as *const u8;
    let mut len = 0usize;
    while unsafe { *bytes.add(len) } != 0 {
        len += 1;
        if len > max {
            return None;
        }
    }
    let slice = unsafe { std::slice::from_raw_parts(bytes, len) };
    std::str::from_utf8(slice).ok().map(str::to_owned)
}

fn hand_out(buffer: Vec<u8>, out_len: *mut usize) -> *mut u8 {
    if out_len.is_null() {
        return std::ptr::null_mut();
    }
    let boxed = buffer.into_boxed_slice();
    let len = boxed.len();
    let pointer = Box::into_raw(boxed) as *mut u8;
    unsafe { *out_len = len };
    pointer
}

/// Releases a buffer from `sigil_poll_event` or `sigil_poll_audio`.
///
/// # Safety
/// `pointer` and `len` must be exactly a pair returned by this library, released once.
#[no_mangle]
pub unsafe extern "C" fn sigil_buffer_free(pointer: *mut u8, len: usize) {
    if pointer.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(|| unsafe {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(pointer, len)));
    });
}

/// openSession / openSessionWithMode / openSessionOnOutput in one call.
/// `headless` 0 mirrors, 1 requests the private output; `output` may be null
/// (auto) and is mirror-only. Returns a positive handle or 0.
///
/// # Safety
/// String arguments must be null or NUL-terminated.
#[no_mangle]
pub unsafe extern "C" fn sigil_open_session(
    host: *const c_char,
    port: c_int,
    user: *const c_char,
    private_key: *const c_char,
    passphrase: *const c_char,
    fingerprint: *const c_char,
    max_width: c_int,
    max_height: c_int,
    headless: c_int,
    output: *const c_char,
) -> i64 {
    std::panic::catch_unwind(|| {
        if headless != 0 && headless != 1 {
            return None;
        }
        let options = ConnectOptions {
            host: unsafe { text(host, 253) }?,
            port: u16::try_from(port).ok()?,
            user: unsafe { text(user, 128) }?,
            private_key: Zeroizing::new(unsafe { text(private_key, 65536) }?),
            passphrase: Zeroizing::new(unsafe { text(passphrase, 1024) }?),
            fingerprint: unsafe { text(fingerprint, 100) }?,
            width: u32::try_from(max_width).ok()?,
            height: u32::try_from(max_height).ok()?,
            headless: headless == 1,
            output: if output.is_null() {
                None
            } else {
                Some(unsafe { text(output, 128) }?)
            },
        };
        start(options).map(|id| id as i64)
    })
    .ok()
    .flatten()
    .unwrap_or(0)
}

/// Next event (type byte first, INTERFACE.md) or null when none is queued.
///
/// # Safety
/// `out_len` must point to writable memory.
#[no_mangle]
pub unsafe extern "C" fn sigil_poll_event(handle: i64, out_len: *mut usize) -> *mut u8 {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        let event = lock(&entry.events)
            .try_recv()
            .ok()
            .or_else(|| lock(&entry.terminal).pop_front())?;
        Some(hand_out(event, out_len))
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn sigil_send_control(handle: i64, kind: c_int, a: f64, b: f64, c: c_int, d: c_int) -> bool {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        let command = Control::from_jni(kind, a, b, c, d)?;
        entry.commands.try_send(command).ok()
    })
    .ok()
    .flatten()
    .is_some()
}

/// # Safety
/// `value` must be null or NUL-terminated.
#[no_mangle]
pub unsafe extern "C" fn sigil_set_clipboard(handle: i64, value: *const c_char) -> bool {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        let value = unsafe { text(value, crate::protocol::TEXT_LIMIT) }?;
        entry.commands.try_send(Control::SetClipboard(value)).ok()
    })
    .ok()
    .flatten()
    .is_some()
}

#[no_mangle]
pub extern "C" fn sigil_request_clipboard(handle: i64) -> bool {
    std::panic::catch_unwind(|| entry(handle)?.commands.try_send(Control::RequestClipboard).ok())
        .ok()
        .flatten()
        .is_some()
}

/// # Safety
/// `identity` must be null or NUL-terminated.
#[no_mangle]
pub unsafe extern "C" fn sigil_remote_action(handle: i64, kind: c_int, identity: *const c_char) -> bool {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        let identity = unsafe { text(identity, if kind == 15 { 16384 } else { 128 }) }?;
        let action = crate::desktop::Action::new(kind, identity)?;
        entry.actions.try_send(action).ok()
    })
    .ok()
    .flatten()
    .is_some()
}

#[no_mangle]
pub extern "C" fn sigil_close_session(handle: i64) {
    let _ = std::panic::catch_unwind(|| REGISTRY.close(handle));
}

#[no_mangle]
pub extern "C" fn sigil_open_input(handle: i64) -> bool {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        if *entry.cancel.borrow() {
            return None;
        }
        entry.input.open().then_some(())
    })
    .ok()
    .flatten()
    .is_some()
}

/// Returns an `input::SendStatus` code: 0 queued, 1 full, 2 not open, 3 rejected.
///
/// # Safety
/// `packet` must be readable for `len` bytes (or null).
#[no_mangle]
pub unsafe extern "C" fn sigil_send_input(handle: i64, packet: *const u8, len: usize) -> c_int {
    use crate::input::SendStatus;
    std::panic::catch_unwind(|| {
        let Some(entry) = entry(handle) else {
            return SendStatus::NotOpen;
        };
        if packet.is_null() || !(1..=crate::input::MAX_PACKET).contains(&len) {
            return SendStatus::Rejected;
        }
        let bytes = unsafe { std::slice::from_raw_parts(packet, len) };
        entry.input.submit(bytes)
    })
    .unwrap_or(SendStatus::NotOpen) as c_int
}

/// 0 for an unknown/closing session; for on the run number, for off 1.
#[no_mangle]
pub extern "C" fn sigil_set_audio(handle: i64, on: bool) -> c_int {
    std::panic::catch_unwind(|| {
        let entry = entry(handle)?;
        if *entry.cancel.borrow() {
            return None;
        }
        let run = entry.audio.set(on)?;
        Some(if on { run as c_int } else { 1 })
    })
    .ok()
    .flatten()
    .unwrap_or(0)
}

/// Oldest audio packet `[sequence u32 LE][flags u8][Opus]`, or null.
///
/// # Safety
/// `out_len` must point to writable memory.
#[no_mangle]
pub unsafe extern "C" fn sigil_poll_audio(handle: i64, out_len: *mut usize) -> *mut u8 {
    std::panic::catch_unwind(|| {
        let packet = entry(handle)?.audio.poll()?;
        Some(hand_out(packet, out_len))
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn strings_are_bounded_and_utf8() {
        let ok = CString::new("desk").unwrap();
        assert_eq!(unsafe { text(ok.as_ptr(), 4) }.as_deref(), Some("desk"));
        assert_eq!(unsafe { text(ok.as_ptr(), 3) }, None);
        assert_eq!(unsafe { text(std::ptr::null(), 10) }, None);
        let bad = [0xffu8, 0];
        assert_eq!(unsafe { text(bad.as_ptr() as *const c_char, 10) }, None);
    }

    #[test]
    fn unknown_handles_fail_like_jni() {
        let mut len = 0usize;
        assert!(unsafe { sigil_poll_event(42, &mut len) }.is_null());
        assert!(unsafe { sigil_poll_audio(-1, &mut len) }.is_null());
        assert!(!sigil_send_control(42, 8, 0.0, 0.0, 0, 0));
        assert!(!sigil_request_clipboard(42));
        assert!(!sigil_open_input(0));
        assert_eq!(sigil_set_audio(42, true), 0);
        let packet = [4u8];
        assert_eq!(unsafe { sigil_send_input(42, packet.as_ptr(), 1) }, 2);
        sigil_close_session(42);
        let empty = CString::new("").unwrap();
        // Invalid port and headless values are rejected before any session starts.
        assert_eq!(
            unsafe {
                sigil_open_session(empty.as_ptr(), 70000, empty.as_ptr(), empty.as_ptr(), empty.as_ptr(), empty.as_ptr(), 1920, 1080, 0, std::ptr::null())
            },
            0
        );
        assert_eq!(
            unsafe {
                sigil_open_session(empty.as_ptr(), 22, empty.as_ptr(), empty.as_ptr(), empty.as_ptr(), empty.as_ptr(), 1920, 1080, 2, std::ptr::null())
            },
            0
        );
    }

    #[test]
    fn buffers_round_trip() {
        let mut len = 0usize;
        let pointer = hand_out(vec![1, 2, 3], &mut len);
        assert_eq!(len, 3);
        assert_eq!(unsafe { std::slice::from_raw_parts(pointer, len) }, &[1, 2, 3]);
        unsafe { sigil_buffer_free(pointer, len) };
    }
}
