// Copyright (c) 2026 mirazbakis
//
// Derived from AltLoad (https://github.com/mirazbakis/AltLoad),
// core/src/install/mod.rs (the helpers section) and core/src/install/device.rs
// (device_target), under the AltLoad License v6.0 (see ../LICENSE-AltLoad.md).
// Based on AltLoad by mirazbakis - https://github.com/mirazbakis/AltLoad
//
// Changes for iRelocHelper: only the helpers the DVT subset needs are kept.
// AltLoad's C-struct config (AltLoadInstallConfig with Apple ID fields and an
// endpoint array) is replaced by the JSON config of ireloc_dvt_run; the prompt
// callback (two-factor/team/VPN prompts for installs) is gone, only progress
// remains. init_once no longer initialises isideload.

use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::Once;

/// Progress callback, as in AltLoad: `fraction` < 0 means indeterminate.
/// Called on the thread that called ireloc_dvt_run (via its driver thread);
/// `stage` is only valid for the duration of the call.
pub type IrelocDvtProgressCb =
    Option<extern "C" fn(ctx: *mut c_void, stage: *const c_char, fraction: f64)>;

#[derive(Clone, Copy)]
pub(crate) struct Callbacks {
    pub(crate) progress: IrelocDvtProgressCb,
    pub(crate) ctx: *mut c_void,
}
// Sound here, as in AltLoad: the caller blocks until the run is over, and
// Swift owns whatever `ctx` points at for that whole time.
unsafe impl Send for Callbacks {}
unsafe impl Sync for Callbacks {}

impl Callbacks {
    pub(crate) fn progress(&self, stage: &str, fraction: f64) {
        if let (Some(cb), Ok(c)) = (self.progress, CString::new(stage)) {
            cb(self.ctx, c.as_ptr(), fraction);
        }
    }
}

/// One address remotepairingd may be listening on, as Swift found it over
/// Bonjour. `identifier`/`auth_tag` come from the advertisement's TXT records
/// and let tunnel.rs put advertisements that prove they belong to the paired
/// device first (PeerDevice::validate_auth_tag); both may be empty.
#[derive(Clone)]
pub(crate) struct Endpoint {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) identifier: String,
    pub(crate) auth_tag: String,
}

/// The pairing file, host name and addresses a run connects with, from
/// config_json: {"pairing_file_path":"...","host_name":"iRelocHelper",
/// "endpoints":["10.7.0.1:49152"]}.
///
/// `host_name` defaults to "iRelocHelper" (AltLoad defaulted to "AltLoad").
/// `endpoints` is optional and may be empty, exactly as in AltLoad: Rust does
/// no Bonjour/mDNS discovery of its own. With no endpoints the run can still
/// succeed through the lockdown/direct route (computer-made pairing file, no
/// VPN); otherwise it fails with "No address to reach this iPhone was given".
/// The port scan in tunnel.rs only starts from a given endpoint's host, so
/// Swift must pass at least one Bonjour-discovered address for the
/// RemotePairing route. Each endpoint is either "host:port" or an object
/// {"host":..,"port":..,"identifier":..,"auth_tag":..} ("authTag" also
/// accepted) when Swift has the TXT records.
pub(crate) fn device_target(
    config: &serde_json::Value,
) -> Result<(String, String, Vec<Endpoint>), String> {
    let pairing = config
        .get("pairing_file_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or("missing pairing file")?;
    let host_name = config
        .get("host_name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("iRelocHelper")
        .to_string();
    let mut endpoints = Vec::new();
    if let Some(list) = config.get("endpoints") {
        let list = list.as_array().ok_or("endpoints must be an array")?;
        for item in list {
            endpoints.push(parse_endpoint(item)?);
        }
    }
    Ok((pairing, host_name, endpoints))
}

fn parse_endpoint(item: &serde_json::Value) -> Result<Endpoint, String> {
    if let Some(text) = item.as_str() {
        // "host:port"; the host may be an IPv6 literal in brackets.
        let (host, port) = text
            .rsplit_once(':')
            .ok_or_else(|| format!("bad endpoint \"{text}\" (want host:port)"))?;
        let host = host.trim_start_matches('[').trim_end_matches(']');
        if host.is_empty() {
            return Err(format!("bad endpoint \"{text}\" (empty host)"));
        }
        let port: u16 = port
            .parse()
            .map_err(|_| format!("bad endpoint \"{text}\" (bad port)"))?;
        return Ok(Endpoint {
            host: host.to_string(),
            port,
            identifier: String::new(),
            auth_tag: String::new(),
        });
    }
    let host = item
        .get("host")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .ok_or("missing endpoint host")?
        .to_string();
    let port = item
        .get("port")
        .and_then(|v| v.as_u64())
        .and_then(|p| u16::try_from(p).ok())
        .ok_or("missing endpoint port")?;
    let text = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| item.get(k).and_then(|v| v.as_str()))
            .unwrap_or_default()
            .to_string()
    };
    Ok(Endpoint {
        host,
        port,
        identifier: text(&["identifier"]),
        auth_tag: text(&["auth_tag", "authTag"]),
    })
}

pub(crate) fn cstr(s: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(s).unwrap_or_default().into_raw()
}

/// A C string argument, or `default` when NULL/empty/invalid (AltLoad's opt()).
///
/// # Safety
/// `p` must be NULL or point at a NUL-terminated C string.
pub(crate) unsafe fn opt(p: *const c_char, default: &str) -> String {
    if p.is_null() {
        return default.to_string();
    }
    match CStr::from_ptr(p).to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => default.to_string(),
    }
}

pub(crate) fn err(prefix: &str, e: impl std::fmt::Display) -> String {
    format!("{prefix}: {e}")
}

static INIT: Once = Once::new();

pub(crate) fn init_once() {
    INIT.call_once(|| {
        // idevice's TLS-PSK tunnel needs a rustls crypto provider installed.
        // (AltLoad's call; newer rustls deprecates it over post-quantum
        // support, which this tunnel does not use.)
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_endpoints_string_and_object_forms() {
        let cfg = serde_json::json!({
            "pairing_file_path": "/tmp/p.plist",
            "endpoints": ["10.7.0.1:49152", {"host": "10.7.0.1", "port": 49200,
                                              "identifier": "id", "authTag": "tag"}],
        });
        let (pairing, host_name, endpoints) = device_target(&cfg).unwrap();
        assert_eq!(pairing, "/tmp/p.plist");
        assert_eq!(host_name, "iRelocHelper");
        assert_eq!(endpoints.len(), 2);
        assert_eq!((endpoints[0].host.as_str(), endpoints[0].port), ("10.7.0.1", 49152));
        assert_eq!(endpoints[1].auth_tag, "tag");
    }

    #[test]
    fn config_endpoints_may_be_missing_or_empty() {
        for cfg in [
            serde_json::json!({"pairing_file_path": "/tmp/p.plist"}),
            serde_json::json!({"pairing_file_path": "/tmp/p.plist", "endpoints": []}),
        ] {
            assert!(device_target(&cfg).unwrap().2.is_empty());
        }
        assert!(device_target(&serde_json::json!({})).is_err());
        assert!(device_target(&serde_json::json!({
            "pairing_file_path": "/tmp/p.plist", "endpoints": ["no-port"]
        }))
        .is_err());
    }
}
