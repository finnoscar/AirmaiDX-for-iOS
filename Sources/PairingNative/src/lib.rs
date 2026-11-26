// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from Madeira's rppairing-ios at 5fda6a0e9543e5de1df010aff35748ab913fd0d9.
// See Resources/Licenses for Madeira's license and converter exception.

//! On-device remote pairing for Built-in StikJIT (iOS 27 and later).
//!
//! AirmaiDX plays the computer in iOS 27's device-initiated pairing: it listens
//! on a TCP port, the app advertises that port as a
//! `_remotepairing-pairable-host._tcp` Bonjour service (through dns_sd, so no
//! multicast entitlement is needed), the user taps "Pair with AirmaiDX" under
//! Settings > Privacy & Security > Developer Mode and types the PIN AirmaiDX
//! shows. The result is the RPPairing plist StikJIT reads.
//!
//! The protocol is idevice's `PairableHost` (MIT, jkcoxson/idevice). This file
//! only binds the listener, hands the advertisement to Swift and returns the
//! pairing file as bytes.
//!
use std::ffi::{CStr, CString, c_char, c_void};
use std::net::{Ipv4Addr, TcpListener};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use tokio::sync::Notify;

/// iOS shows the host as a computer; keep this a Mac model identifier.
const HOST_MODEL: &str = "Mac17,7";
pub struct AirmaiRPPairing {
    port: u16,
    service_name: CString,
    txt: Vec<(CString, CString)>,
    listener: Mutex<Option<TcpListener>>,
    identity: Mutex<Option<(RpPairingFile, PairableHostInfo)>>,
    cancelled: AtomicBool,
    cancel: Notify,
}

pub type AirmaiRPPairingPinCallback = Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

#[derive(Clone, Copy)]
struct PinTarget {
    callback: AirmaiRPPairingPinCallback,
    context: *mut c_void,
}
// The context is only handed back to the caller's callback, on the accepting thread.
unsafe impl Send for PinTarget {}
unsafe impl Sync for PinTarget {}

impl PinTarget {
    fn show(&self, pin: String) {
        if let (Some(callback), Ok(pin)) = (self.callback, CString::new(pin)) {
            callback(pin.as_ptr(), self.context);
        }
    }
}

enum Failure {
    Cancelled,
    Error(String),
}

fn set_error(out: *mut *mut c_char, message: impl Into<Vec<u8>>) {
    if !out.is_null() {
        unsafe { *out = CString::new(message).unwrap_or_default().into_raw() };
    }
}

/// Generates a fresh host identity and binds a TCP listener on all IPv4
/// interfaces. Returns NULL on failure, with `*error` set (free it with
/// `airmai_rppairing_string_free`).
///
/// # Safety
/// `name` must be a valid NUL-terminated string. `error` must be NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_new(name: *const c_char, error: *mut *mut c_char) -> *mut AirmaiRPPairing {
    if name.is_null() {
        set_error(error, "missing host name");
        return ptr::null_mut();
    }
    let name = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(name) if !name.is_empty() => name.to_string(),
        _ => {
            set_error(error, "invalid host name");
            return ptr::null_mut();
        }
    };

    let listener = match TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)) {
        Ok(listener) => listener,
        Err(e) => {
            set_error(error, format!("could not open the pairing port: {e}"));
            return ptr::null_mut();
        }
    };
    let port = match listener.local_addr().and_then(|addr| listener.set_nonblocking(true).map(|_| addr.port())) {
        Ok(port) => port,
        Err(e) => {
            set_error(error, format!("could not open the pairing port: {e}"));
            return ptr::null_mut();
        }
    };

    // The device only offers pair-setup to a host it does not recognise, so a
    // new identity per run is intended: the identifier stays the same (it is
    // derived from the name) and the device replaces its record for it.
    let pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, HOST_MODEL);
    let identifier = pairing_file.identifier.clone();
    let txt = host_info
        .mdns_txt_records(&identifier)
        .into_iter()
        .filter_map(|(k, v)| Some((CString::new(k).ok()?, CString::new(v).ok()?)))
        .collect();

    Box::into_raw(Box::new(AirmaiRPPairing {
        port,
        service_name: CString::new(identifier).unwrap_or_default(),
        txt,
        listener: Mutex::new(Some(listener)),
        identity: Mutex::new(Some((pairing_file, host_info))),
        cancelled: AtomicBool::new(false),
        cancel: Notify::new(),
    }))
}

/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_port(session: *const AirmaiRPPairing) -> u16 {
    unsafe { &*session }.port
}

/// The Bonjour service instance name to publish. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_service_name(session: *const AirmaiRPPairing) -> *const c_char {
    unsafe { &*session }.service_name.as_ptr()
}

/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_txt_count(session: *const AirmaiRPPairing) -> usize {
    unsafe { &*session }.txt.len()
}

/// TXT record key at `index`, or NULL past the end. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_txt_key(session: *const AirmaiRPPairing, index: usize) -> *const c_char {
    unsafe { &*session }.txt.get(index).map_or(ptr::null(), |(k, _)| k.as_ptr())
}

/// TXT record value at `index`, or NULL past the end. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_txt_value(session: *const AirmaiRPPairing, index: usize) -> *const c_char {
    unsafe { &*session }.txt.get(index).map_or(ptr::null(), |(_, v)| v.as_ptr())
}

/// Blocks until a device pairs, pairing fails, or `airmai_rppairing_cancel`
/// is called. `pin_callback` runs on this thread with the 6-digit code to show.
///
/// Returns 0 on success (`*out_plist`/`*out_len` hold the RPPairing plist, free
/// with `airmai_rppairing_bytes_free`; `*out_device_name` the device's name),
/// 1 on failure (`*error` set), 2 when cancelled. Call at most once per session.
///
/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`; the out
/// pointers must be NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_accept(
    session: *const AirmaiRPPairing,
    pin_callback: AirmaiRPPairingPinCallback,
    pin_context: *mut c_void,
    out_plist: *mut *mut u8,
    out_len: *mut usize,
    out_device_name: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let session = unsafe { &*session };
    let listener = session.listener.lock().ok().and_then(|mut l| l.take());
    let identity = session.identity.lock().ok().and_then(|mut i| i.take());
    let (Some(listener), Some((pairing_file, host_info))) = (listener, identity) else {
        set_error(error, "this pairing session has already been used");
        return 1;
    };

    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start the pairing runtime: {e}"));
            return 1;
        }
    };
    let target = PinTarget { callback: pin_callback, context: pin_context };

    match runtime.block_on(accept(session, listener, pairing_file, host_info, target)) {
        Ok((file, device_name)) => {
            let bytes = file.to_bytes().into_boxed_slice();
            if !out_len.is_null() {
                unsafe { *out_len = bytes.len() };
            }
            if !out_plist.is_null() {
                unsafe { *out_plist = Box::into_raw(bytes) as *mut u8 };
            }
            if !out_device_name.is_null() {
                unsafe { *out_device_name = CString::new(device_name).unwrap_or_default().into_raw() };
            }
            0
        }
        Err(Failure::Cancelled) => 2,
        Err(Failure::Error(message)) => {
            set_error(error, message);
            1
        }
    }
}

async fn attempt(
    stream: tokio::net::TcpStream,
    mut file: RpPairingFile,
    host_info: PairableHostInfo,
    target: PinTarget,
    pin_shown: &AtomicBool,
) -> Result<(RpPairingFile, String), idevice::IdeviceError> {
    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
    let peer = host
        .accept(&mut file, |pin| {
            pin_shown.store(true, Ordering::SeqCst);
            target.show(pin);
            async {}
        })
        .await?;
    Ok((file, peer.name))
}

async fn accept(
    session: &AirmaiRPPairing,
    listener: TcpListener,
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
    target: PinTarget,
) -> Result<(RpPairingFile, String), Failure> {
    let listener = tokio::net::TcpListener::from_std(listener)
        .map_err(|e| Failure::Error(format!("could not listen for the device: {e}")))?;
    let pair = async {
        loop {
            let (stream, peer) = listener.accept().await
                .map_err(|e| Failure::Error(format!("could not accept the device's connection: {e}")))?;
            if stream.local_addr().map(|local| local.ip() != peer.ip()).unwrap_or(true) {
                continue;
            }
            let pin_shown = AtomicBool::new(false);
            let result = tokio::time::timeout(
                Duration::from_secs(90),
                attempt(stream, pairing_file.clone(), host_info.clone(), target, &pin_shown),
            ).await;
            match result {
                Ok(Ok(paired)) => return Ok(paired),
                Ok(Err(e)) if pin_shown.load(Ordering::SeqCst) => return Err(Failure::Error(format!("pairing failed: {e}"))),
                Err(_) if pin_shown.load(Ordering::SeqCst) => return Err(Failure::Error("pairing code expired".into())),
                _ => continue,
            }
        }
    };

    if session.cancelled.load(Ordering::SeqCst) {
        return Err(Failure::Cancelled);
    }
    tokio::select! {
        biased;
        _ = session.cancel.notified() => Err(Failure::Cancelled),
        result = pair => result,
    }
}

/// Ends a running or future `airmai_rppairing_accept` with result 2. Safe from
/// any thread, any number of times.
///
/// # Safety
/// `session` must be a live pointer from `airmai_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_cancel(session: *const AirmaiRPPairing) {
    let session = unsafe { &*session };
    session.cancelled.store(true, Ordering::SeqCst);
    session.cancel.notify_one();
}

/// # Safety
/// `session` must be NULL or a pointer from `airmai_rppairing_new` whose
/// accept, if any, has returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_free(session: *mut AirmaiRPPairing) {
    if !session.is_null() {
        drop(unsafe { Box::from_raw(session) });
    }
}

/// # Safety
/// `bytes`/`len` must come from `airmai_rppairing_accept`, or `bytes` be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_bytes_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

/// # Safety
/// `string` must be NULL or a string returned by this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn airmai_rppairing_string_free(string: *mut c_char) {
    if !string.is_null() {
        drop(unsafe { CString::from_raw(string) });
    }
}

