// Copyright (c) 2026 mirazbakis
//
// Derived from AltLoad (https://github.com/mirazbakis/AltLoad), core/src/lib.rs
// (block_on and the loopback FFI) and core/src/install/device.rs
// (altload_device_run), under the AltLoad License v6.0
// (see ../LICENSE-AltLoad.md; source-available, personal non-commercial use,
// not an open-source license).
// Based on AltLoad by mirazbakis - https://github.com/mirazbakis/AltLoad
//
// Changes for iRelocHelper: trimmed to the DVT location-simulation subset.
// The pairing host (altload_run_host and friends), the install API, the
// kept-tunnel API and every other AltLoad entry point were removed. What
// remains is ireloc_dvt_run (simulate_location only), its update/stop, and
// the WireGuard loopback responder controls. The C header is
// include/ireloc_dvt_ffi.h; keep the two in step.

mod common;
mod device;
mod direct;
/// AltLoad's end of the WireGuard loopback tunnel, copied (see loopback.rs
/// for the 127.0.0.1:51820 port coordination with AltLoad/SideStore).
pub mod loopback;
mod tunnel;

pub use common::IrelocDvtProgressCb;

use std::ffi::{c_char, c_void};
use std::ptr;

use common::{cstr, device_target, err, init_once, opt, Callbacks};

/// Stack for the thread that drives a call's top-level future. The FFI entry points
/// are called on GCD queue threads, whose 512 KB stack is too small for the tunnel
/// and install futures (EXC_BAD_ACCESS in the stack guard on altload.device-ops).
const DRIVER_STACK: usize = 16 * 1024 * 1024;

struct AssertSend<T>(T);
// Sound here: the value moves to one thread and the caller blocks until it is back.
unsafe impl<T> Send for AssertSend<T> {}

/// `rt.block_on(make())`, but on a fresh thread with a large stack. The caller waits.
/// It takes a closure so the future is also made there: it is held by value, and an
/// install's is big enough to overflow the caller's stack just by being passed along.
/// A panic in it comes back as an error, since unwinding into Swift would end the app.
pub(crate) fn block_on<T, F>(rt: &tokio::runtime::Runtime, make: impl FnOnce() -> F) -> Result<T, String>
where
    F: std::future::Future<Output = Result<T, String>>,
{
    let make = AssertSend(make);
    let out = std::thread::scope(|s| {
        std::thread::Builder::new()
            .name("ireloc-dvt-driver".into())
            .stack_size(DRIVER_STACK)
            .spawn_scoped(s, move || {
                let make = make;
                AssertSend(rt.block_on((make.0)()))
            })
            .map(|thread| thread.join())
    });
    match out {
        Ok(Ok(v)) => v.0,
        Ok(Err(panic)) => Err(format!("iRelocHelper hit an internal error ({}).", panic_message(&panic))),
        Err(e) => Err(format!("Couldn't start a thread: {e}")),
    }
}

fn panic_message(panic: &(dyn std::any::Any + Send)) -> String {
    let text = panic.downcast_ref::<&str>().map(|s| s.to_string());
    text.or_else(|| panic.downcast_ref::<String>().cloned()).unwrap_or_else(|| "unknown".into())
}

// ---------------------------------------------------------------- run

/// Runs one DVT operation. Blocking: call it from a background thread, never
/// the main thread. Progress arrives via `cb` (fraction < 0 = indeterminate).
///
/// `config_json`: {"pairing_file_path":"...","host_name":"iRelocHelper",
/// "endpoints":["10.7.0.1:49152"]} - host_name defaults to "iRelocHelper";
/// endpoints is optional/may be empty (see common::device_target: Rust does
/// no Bonjour discovery, Swift passes what it found; empty only works via
/// the lockdown/direct route of a computer-made pairing file).
///
/// `request_json`: {"op":"simulate_location","lat":f,"lon":f,"ddiDir":"..."}
/// - the only op. It mounts the Developer Disk Image from ddiDir if needed,
/// then blocks re-sending the location every 3 seconds until
/// ireloc_dvt_location_stop; move it with ireloc_dvt_location_update.
///
/// Returns 0 on success, 1 on failure, 2 when `out_json` is NULL (AltLoad's
/// altload_device_run codes). Unlike AltLoad, which put a plain error message
/// in *out_json on failure, *out_json is always JSON here:
/// {"ok":true} or {"ok":false,"error":"..."}. Free it with
/// ireloc_dvt_free_string.
#[no_mangle]
pub unsafe extern "C" fn ireloc_dvt_run(
    config_json: *const c_char,
    request_json: *const c_char,
    cb: IrelocDvtProgressCb,
    ctx: *mut c_void,
    out_json: *mut *mut c_char,
) -> i32 {
    if out_json.is_null() {
        return 2;
    }
    *out_json = ptr::null_mut();
    init_once();

    let fail = |msg: String| -> i32 {
        *out_json = cstr(serde_json::json!({ "ok": false, "error": msg }).to_string());
        1
    };

    let config: serde_json::Value = match serde_json::from_str(&opt(config_json, "{}")) {
        Ok(v) => v,
        Err(e) => return fail(err("Bad config", e)),
    };
    let (pairing, host_name, endpoints) = match device_target(&config) {
        Ok(v) => v,
        Err(e) => return fail(e),
    };
    let request: serde_json::Value = match serde_json::from_str(&opt(request_json, "{}")) {
        Ok(v) => v,
        Err(e) => return fail(err("Bad request", e)),
    };

    let cbs = Callbacks { progress: cb, ctx };
    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => return fail(format!("failed to start runtime: {e}")),
    };

    match block_on(&rt, || run(pairing, host_name, endpoints, request, cbs)) {
        Ok(json) => {
            *out_json = cstr(json.to_string());
            0
        }
        Err(e) => fail(e),
    }
}

async fn run(
    pairing: String,
    host_name: String,
    endpoints: Vec<common::Endpoint>,
    request: serde_json::Value,
    cbs: Callbacks,
) -> Result<serde_json::Value, String> {
    let op = request.get("op").and_then(|v| v.as_str()).unwrap_or_default();
    if op != "simulate_location" {
        return Err(format!("Unknown device op \"{op}\"."));
    }
    let lat = request.get("lat").and_then(|v| v.as_f64()).ok_or("Missing latitude.")?;
    let lon = request.get("lon").and_then(|v| v.as_f64()).ok_or("Missing longitude.")?;
    let dir = device::string_field(&request, "ddiDir")?;

    cbs.progress("Opening device link…", -1.0);
    let (mut adapter, mut handshake) = tunnel::open_tunnel_to(&pairing, &host_name, &endpoints).await?;
    device::ensure_ddi(&mut adapter, &mut handshake, &dir, cbs).await?;
    device::simulate_location(&mut adapter, &mut handshake, lat, lon, cbs).await?;
    Ok(serde_json::json!({ "ok": true }))
}

/// Moves a running simulate_location to a new coordinate (next re-send, at
/// most 3 seconds later). Safe to call when nothing runs.
#[no_mangle]
pub extern "C" fn ireloc_dvt_location_update(lat: f64, lon: f64) {
    device::location_update(lat, lon);
}

/// Ends a running simulate_location: it clears the location and
/// ireloc_dvt_run returns {"ok":true}. Safe to call when nothing runs.
#[no_mangle]
pub extern "C" fn ireloc_dvt_location_stop() {
    device::location_stop();
}

// ---------------------------------------------------------------- loopback (WireGuard)

/// Starts this app's end of the loopback tunnel (127.0.0.1:51820, see
/// loopback). Safe to call any number of times. 0 when it's running here, 1
/// when the port couldn't be opened - usually because AltLoad or SideStore
/// already answers the same tunnel, which still works for iRelocHelper; this
/// app takes over automatically once the other app lets the port go. The
/// error is in ireloc_dvt_loopback_error.
#[no_mangle]
pub extern "C" fn ireloc_dvt_loopback_start() -> i32 {
    match loopback::start() {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

/// Lets the loopback ports go, for AltLoad/SideStore to answer. The sockets
/// are closed when this returns.
#[no_mangle]
pub extern "C" fn ireloc_dvt_loopback_stop() {
    loopback::stop();
}

/// True when this app is the one answering the shared loopback tunnel.
/// False also when another app answers it (the tunnel still works then).
#[no_mangle]
pub extern "C" fn ireloc_dvt_loopback_is_running() -> bool {
    loopback::is_running()
}

/// Last error from the loopback, or "". Free with ireloc_dvt_free_string.
#[no_mangle]
pub extern "C" fn ireloc_dvt_loopback_error() -> *mut c_char {
    cstr(loopback::last_error())
}

/// Frees a string this crate handed out (ireloc_dvt_run's *out_json,
/// ireloc_dvt_loopback_error). NULL is fine.
#[no_mangle]
pub unsafe extern "C" fn ireloc_dvt_free_string(s: *mut c_char) {
    if !s.is_null() {
        drop(std::ffi::CString::from_raw(s));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn run(config: &str, request: &str) -> (i32, serde_json::Value) {
        let config = CString::new(config).unwrap();
        let request = CString::new(request).unwrap();
        let mut out: *mut c_char = ptr::null_mut();
        let code = unsafe {
            ireloc_dvt_run(config.as_ptr(), request.as_ptr(), None, ptr::null_mut(), &mut out)
        };
        assert!(!out.is_null());
        let text = unsafe { std::ffi::CStr::from_ptr(out) }.to_string_lossy().into_owned();
        unsafe { ireloc_dvt_free_string(out) };
        (code, serde_json::from_str(&text).unwrap())
    }

    #[test]
    fn run_rejects_null_out_json() {
        let code = unsafe {
            ireloc_dvt_run(ptr::null(), ptr::null(), None, ptr::null_mut(), ptr::null_mut())
        };
        assert_eq!(code, 2);
    }

    #[test]
    fn run_errors_are_json() {
        let (code, out) = run("not json", "{}");
        assert_eq!(code, 1);
        assert_eq!(out["ok"], false);
        assert!(out["error"].as_str().unwrap().contains("Bad config"));

        let (code, out) = run("{}", "{}");
        assert_eq!(code, 1);
        assert!(out["error"].as_str().unwrap().contains("missing pairing file"));

        // Unknown op is refused before any tunnel is opened.
        let (code, out) = run(
            r#"{"pairing_file_path":"/tmp/p.plist","endpoints":[]}"#,
            r#"{"op":"install_app"}"#,
        );
        assert_eq!(code, 1);
        assert!(out["error"].as_str().unwrap().contains("Unknown device op"));
    }

    #[test]
    fn loopback_error_is_a_freeable_string() {
        let s = ireloc_dvt_loopback_error();
        assert!(!s.is_null());
        unsafe { ireloc_dvt_free_string(s) };
        unsafe { ireloc_dvt_free_string(ptr::null_mut()) };
    }
}
