// Copyright (c) 2026 mirazbakis
//
// Derived from AltLoad (https://github.com/mirazbakis/AltLoad),
// core/src/install/device.rs, under the AltLoad License v6.0
// (see ../LICENSE-AltLoad.md).
// Based on AltLoad by mirazbakis - https://github.com/mirazbakis/AltLoad
//
// Changes for iRelocHelper: only ensure_ddi and simulate_location (with its
// update/stop statics) are kept. Every other device op was removed:
// install_app, install/remove/list/save profiles, remove_app,
// take_off/restore/backup app data, launch_app (and the DVT process-control
// launch under it), list_apps, live_container_apps, place_file, merge_plist,
// developer_mode, device_info, ddi_status, mount_ddi as standalone ops, and
// device_udid. simulate_location additionally refuses to start twice at once
// and always clears its running flag on the way out (AltLoad left it set when
// opening the instruments service failed).

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use idevice::cryptexd::{install_ddi, installed_ddi, Cryptex1Assets};
use idevice::dvt::location_simulation::LocationSimulationClient;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::RsdService;

use crate::common::{err, Callbacks};

/// A non-empty string field of the request JSON (AltLoad's string_field).
pub(crate) fn string_field(v: &serde_json::Value, key: &str) -> Result<String, String> {
    v.get(key)
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| format!("missing {key}"))
}

/// Mounts the cryptex Developer Disk Image (iOS 17+ needs it for DVT and
/// debugserver) unless it's already there. Personalised for this device via TSS.
/// `dir` holds BuildManifest.plist and the cryptex files; it is only read when
/// nothing is mounted yet.
pub(crate) async fn ensure_ddi(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
    dir: &str,
    cbs: Callbacks,
) -> Result<(), String> {
    cbs.progress("Checking the Developer Disk Image…", -1.0);
    let installed = installed_ddi(adapter, handshake)
        .await
        .map_err(|e| err("Couldn't read the Developer Disk Image state", e))?;
    if installed.is_some() {
        return Ok(());
    }
    cbs.progress("Mounting the Developer Disk Image…", -1.0);
    let assets = Cryptex1Assets::load(dir)
        .await
        .map_err(|e| err("Couldn't read the Developer Disk Image files", e))?;
    install_ddi(adapter, handshake, &assets)
        .await
        .map_err(|e| err("Couldn't mount the Developer Disk Image", e))?;
    Ok(())
}

static LOCATION_RUNNING: AtomicBool = AtomicBool::new(false);
static LOCATION_LAT: AtomicU64 = AtomicU64::new(0);
static LOCATION_LON: AtomicU64 = AtomicU64::new(0);

/// Holds the simulated location until `location_stop`. The device drops it
/// when the connection closes, so it's re-sent every 3 seconds
/// (12 x 250 ms, waking often enough to pick up a stop or a new location).
pub(crate) async fn simulate_location(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
    lat: f64,
    lon: f64,
    cbs: Callbacks,
) -> Result<(), String> {
    // One simulation at a time: the coordinate/stop statics are shared, so a
    // second run would fight the first over them.
    if LOCATION_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Err("Location simulation is already running.".into());
    }
    let result = simulate_location_running(adapter, handshake, lat, lon, cbs).await;
    LOCATION_RUNNING.store(false, Ordering::SeqCst);
    result
}

async fn simulate_location_running(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
    lat: f64,
    lon: f64,
    cbs: Callbacks,
) -> Result<(), String> {
    LOCATION_LAT.store(lat.to_bits(), Ordering::SeqCst);
    LOCATION_LON.store(lon.to_bits(), Ordering::SeqCst);

    let mut server = RemoteServerClient::connect_rsd(adapter, handshake)
        .await
        .map_err(|e| err("Couldn't open the instruments service", e))?;
    server
        .read_message(0)
        .await
        .map_err(|e| err("The instruments service didn't answer", e))?;
    let mut location = LocationSimulationClient::new(&mut server)
        .await
        .map_err(|e| err("Couldn't open location simulation", e))?;

    cbs.progress("Simulating location", -1.0);
    while LOCATION_RUNNING.load(Ordering::SeqCst) {
        let lat = f64::from_bits(LOCATION_LAT.load(Ordering::SeqCst));
        let lon = f64::from_bits(LOCATION_LON.load(Ordering::SeqCst));
        location
            .set(lat, lon)
            .await
            .map_err(|e| err("Couldn't set the location", e))?;
        // Wake often enough to pick up a stop or a new location quickly.
        for _ in 0..12 {
            if !LOCATION_RUNNING.load(Ordering::SeqCst) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
    }
    let _ = location.clear().await;
    Ok(())
}

/// Moves a running `simulate_location` to a new coordinate. Takes effect at
/// the next re-send, at most 3 seconds later. Safe to call when nothing runs.
pub(crate) fn location_update(latitude: f64, longitude: f64) {
    LOCATION_LAT.store(latitude.to_bits(), Ordering::SeqCst);
    LOCATION_LON.store(longitude.to_bits(), Ordering::SeqCst);
}

/// Ends a running `simulate_location`, which then clears the location and
/// returns (ireloc_dvt_run unblocks). Safe to call when nothing runs; a stop
/// sent before a run starts does not cancel that run.
pub(crate) fn location_stop() {
    LOCATION_RUNNING.store(false, Ordering::SeqCst);
}
