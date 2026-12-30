/*
 * iRelocHelper DVT location-simulation core - C FFI.
 *
 * Derived from AltLoad (https://github.com/mirazbakis/AltLoad),
 * core/include/altload.h, under the AltLoad License v6.0
 * (see ../LICENSE-AltLoad.md; source-available, personal non-commercial
 * use, not an open-source license).
 * Based on AltLoad by mirazbakis - https://github.com/mirazbakis/AltLoad
 *
 * Changes for iRelocHelper: only the device-run (simulate_location),
 * location update/stop and loopback-tunnel entry points are kept, renamed
 * altload_* -> ireloc_dvt_*. The pairing host, install sessions, kept
 * tunnel and every other AltLoad declaration were removed.
 */

#ifndef IRELOC_DVT_FFI_H
#define IRELOC_DVT_FFI_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Progress for ireloc_dvt_run. fraction < 0 means indeterminate; otherwise
 * 0..1. Called on the thread running ireloc_dvt_run (its driver thread);
 * `stage` is only valid for the duration of the call. May be NULL. */
typedef void (*ireloc_dvt_progress_cb)(void *ctx, const char *stage, double fraction);

/*
 * Runs one DVT operation. BLOCKING: call from a background thread, never the
 * main thread. simulate_location blocks until ireloc_dvt_location_stop.
 *
 * config_json:
 *   {"pairing_file_path":"...","host_name":"iRelocHelper",
 *    "endpoints":["10.7.0.1:49152"]}
 *   host_name is optional (default "iRelocHelper"). endpoints is optional
 *   and may be empty: Rust does no Bonjour/mDNS discovery, Swift passes the
 *   remotepairingd address it discovered (each entry "host:port", or
 *   {"host":..,"port":..,"identifier":..,"auth_tag":..} with the Bonjour
 *   TXT records). With no endpoints the run can still succeed through the
 *   lockdown/direct route of a computer-made pairing file; otherwise it
 *   fails with "No address to reach this iPhone was given...". The Rust
 *   port scan for remotepairingd only starts from a given endpoint's host.
 *
 * request_json (the only op):
 *   {"op":"simulate_location","lat":f,"lon":f,"ddiDir":"..."}
 *   Mounts the Developer Disk Image from ddiDir if needed (BuildManifest
 *   .plist + cryptex files), then re-sends the location every 3 seconds
 *   until ireloc_dvt_location_stop; move it with ireloc_dvt_location_update.
 *   Only one simulation may run at a time.
 *
 * Returns 0 on success, 1 on failure, 2 when out_json is NULL (AltLoad's
 * altload_device_run codes). *out_json is always JSON (AltLoad put a plain
 * error message there on failure; this crate does not):
 *   {"ok":true}  or  {"ok":false,"error":"..."}
 * Free *out_json with ireloc_dvt_free_string.
 */
int ireloc_dvt_run(const char *config_json, const char *request_json,
                   ireloc_dvt_progress_cb cb, void *ctx, char **out_json);

/* Moves a running simulate_location to a new coordinate (takes effect at
 * the next re-send, at most 3 seconds later). Safe when nothing runs. */
void ireloc_dvt_location_update(double lat, double lon);

/* Ends a running simulate_location: it clears the location and
 * ireloc_dvt_run returns {"ok":true}. Safe when nothing runs; a stop sent
 * before a run starts does not cancel that run. */
void ireloc_dvt_location_stop(void);

/*
 * Loopback tunnel: this app's end of the shared WireGuard tunnel
 * (127.0.0.1:51820, plus AltLoad 2.2.0's 51842), the same ports and keys
 * AltLoad and SideStore answer. Whichever app binds 51820 answers the one
 * WireGuard tunnel for all of them: if AltLoad already holds it, start
 * returns 1 and is_running is false, but the tunnel still works (AltLoad
 * answers), and this app retries every 700 ms and takes over when AltLoad
 * lets go. stop closes the sockets before returning, so AltLoad can bind
 * again immediately. There is no handshake between the apps.
 *
 * start is safe to call any number of times: 0 when this app is answering,
 * 1 when the port couldn't be opened (see ireloc_dvt_loopback_error).
 * ireloc_dvt_run also starts it on its own before connecting.
 */
int ireloc_dvt_loopback_start(void);
void ireloc_dvt_loopback_stop(void);
/* True only when THIS app answers the tunnel; false also when AltLoad or
 * SideStore answers it instead (the tunnel still works then). */
bool ireloc_dvt_loopback_is_running(void);
/* Last loopback error, or "" when none. Free with ireloc_dvt_free_string. */
char *ireloc_dvt_loopback_error(void);

/* Frees a string from this crate (*out_json, ireloc_dvt_loopback_error).
 * NULL is fine. */
void ireloc_dvt_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif /* IRELOC_DVT_FFI_H */
