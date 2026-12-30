# RustCore — iRelocHelper DVT location simulation

Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad

Trimmed copy of AltLoad's Rust core (`core/`), keeping only what DVT
location simulation needs. AltLoad is source-available under the AltLoad
License v6.0 (personal, non-commercial; **not** an open-source license) —
see `LICENSE-AltLoad.md`, kept with this code as that license requires.
Every source file carries the copyright notice and a note of what changed.

## What is here

| File | From AltLoad | Contents |
|---|---|---|
| `src/lib.rs` | `core/src/lib.rs`, `core/src/install/device.rs` | `block_on` (16 MiB driver thread), the FFI below |
| `src/tunnel.rs` | `core/src/install/tunnel.rs` | RemotePairing pair-verify → TLS-PSK → RSD; endpoint retry, port scan, lockdown/CoreDeviceProxy fallback |
| `src/direct.rs` | `core/src/install/direct.rs` | lockdownd without a VPN (computer-made pairing files) |
| `src/loopback.rs` | `core/src/loopback.rs` | WireGuard loopback responder (127.0.0.1:51820 + 51842) |
| `src/device.rs` | `core/src/install/device.rs` | `ensure_ddi`, `simulate_location` (re-send every 3 s), update/stop |
| `src/common.rs` | `core/src/install/mod.rs`, `device.rs` | progress callback, JSON config → pairing/host/endpoints |
| `include/ireloc_dvt_ffi.h` | `core/include/altload.h` | C header for Swift |
| `Cargo.toml` | `core/Cargo.toml` | crate `ireloc_dvt_ffi`, staticlib + rlib, edition 2021 |

Removed: isideload and everything it powered (Apple ID sign-in, signing,
install/refresh, profiles, app data, house arrest), the pairing host,
JIT/debugserver, developer-mode and app-list ops, the kept-tunnel cache,
and their dependencies. `idevice` is pinned to the same git revision
AltLoad used (`49e95846`), with only the features this subset needs —
including `core_device_proxy`/`heartbeat` for tunnel.rs's lockdown
fallback (computer-made pairing records).

## FFI (include/ireloc_dvt_ffi.h)

```c
typedef void (*ireloc_dvt_progress_cb)(void *ctx, const char *stage, double fraction);
int  ireloc_dvt_run(const char *config_json, const char *request_json,
                    ireloc_dvt_progress_cb cb, void *ctx, char **out_json);
void ireloc_dvt_location_update(double lat, double lon);
void ireloc_dvt_location_stop(void);
int  ireloc_dvt_loopback_start(void);
void ireloc_dvt_loopback_stop(void);
bool ireloc_dvt_loopback_is_running(void);
char *ireloc_dvt_loopback_error(void);
void ireloc_dvt_free_string(char *s);
```

- `config_json`: `{"pairing_file_path":"...","host_name":"iRelocHelper","endpoints":["10.7.0.1:49152"]}`
  — `host_name` optional; `endpoints` optional/may be empty (Rust does no
  Bonjour discovery; Swift passes what it found, as `"host:port"` strings
  or `{"host","port","identifier","auth_tag"}` objects). Empty endpoints
  only work via the lockdown/direct route; the remotepairingd port scan
  starts from a given endpoint's host, as in AltLoad.
- `request_json`: `{"op":"simulate_location","lat":f,"lon":f,"ddiDir":"..."}`
  — the only op; blocks until `ireloc_dvt_location_stop`.
- Return codes are AltLoad's `altload_device_run` codes (0 ok, 1 failure,
  2 NULL `out_json`), but `*out_json` is always JSON here:
  `{"ok":true}` / `{"ok":false,"error":"..."}` (AltLoad put a plain error
  message there on failure).

## Sharing 127.0.0.1:51820 with AltLoad

The loopback responder binds the same UDP ports and keys as AltLoad and
SideStore on purpose: whichever app holds 51820 answers the one WireGuard
tunnel for all of them. If AltLoad holds it, `ireloc_dvt_loopback_start`
returns 1 and `is_running` is false, but the tunnel still works, and this
app retries every 700 ms and takes over when AltLoad lets go.
`ireloc_dvt_loopback_stop` closes the sockets before returning so AltLoad
can bind again at once. No handshake between the apps; first binder wins.

## Building

Host check: `cargo check` (also `cargo test`). For the app, build the
staticlib for the iOS target and link it with `include/ireloc_dvt_ffi.h`
on the header search path (bridging header or module map is the app
project's side).
