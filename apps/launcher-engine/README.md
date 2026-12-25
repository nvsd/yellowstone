# og_engine: Open Games launcher engine

Plain structs and free functions. The launcher UI polls `queue.Queue` each frame and sends actions by slug.

| Module | What it does |
|---|---|
| `og_engine.uri` | Parses `opengames://install/{slug}`, `launch/{slug}`, `auth/callback`; rejects the rest |
| `og_engine.osreg` | Text to register the scheme on Linux, Windows, macOS; reads a link from launcher args |
| `og_engine.open` | Opens an https page in the default browser (checked in Blood and in C, no shell) |
| `og_engine.paths` | OS-standard data and config folders; `safe_join` refuses paths that escape the install folder |
| `og_engine.queue` | Install states, download queue, pause, resume, cancel, reorder, ETA, bandwidth cap, backoff |
| `og_engine.plan` | Fresh install, delta update with chunk reuse and pruning, resume, repair of only bad chunks |
| `og_engine.store` | Streams chunks to disk at their offset, 0755 for executables, atomic partial-state save |
| `og_engine.api` | Depot URLs, chunk response handling (retry, redirect, deny), catalog view, UI actions |
| `og_engine.launch` | Runs a game, captures exit code and output; DRM games need a verified ticket |
| `og_engine.crash` | Crash report with the tail of the output; https-only report endpoints |
| `og_engine.trust` | ML-DSA-65 verify, X25519MLKEM768 device keys and decapsulation, AES-256-GCM chunk open, SHA-256, all through OpenSSL |
| `og_engine.install` | End to end: fetch manifest, verify signature, stage, hash-check every chunk, swap in, prune; verify and repair. `begin` + `step` do one chunk per call with pause and cancel; `publish_sample` writes a signed demo depot |
| `og_engine.http` | HTTPS GET over libcurl, chunk and manifest fetch with retry, backoff and presigned redirects |
| `og_engine.native` | FFI binding to `native/og_crypto.c`, a thin shim over OpenSSL's EVP API |

## Crypto
- Only OpenSSL is used (never Blood's `std.crypto`, `pkg/tls` or `pkg/jwt`). `og_engine.trust` stands where `pqcrypto.Crypto` will go and can be swapped for it.
- A check passes only when OpenSSL returns exactly 1. ML-DSA-65 and X25519MLKEM768 need OpenSSL 3.5 or newer; on an older libcrypto they refuse.
- Linux links the system `libcrypto`.
- Windows links OpenSSL statically. Run `scripts/vendor-openssl-windows.ps1` first: it copies the headers and `libcrypto_static.lib` from an installed OpenSSL (3.5 or newer, checked) into `native/vendor/openssl` and prints the version and file hash. Without that step the build falls back to the refusing placeholder. The hash is logged but not yet pinned.
- macOS links OpenSSL statically after `scripts/vendor-openssl-macos.sh` (Homebrew `openssl@3`, 3.5 or newer, checked), and falls back to the refusing placeholder without it. Built and tested on an Apple silicon Mac with Homebrew OpenSSL 3.5.10 (39 of 39 engine tests, static link confirmed with `otool -L`). A Homebrew libcrypto built for a newer macOS than the deployment target links with warnings; release builds should use an OpenSSL built for the target version. OpenSSL 4 is untried.
- CI job `launcher-windows-package` builds the launcher with OpenSSL linked in and uploads it as the `OpenGamesLauncher-windows-x64` artifact. The build is unsigned.
- Tested on Linux against OpenSSL 3.5.10 (real signature accepted; changed message, signature or key rejected; KEM roundtrip; GCM tamper rejection; NIST GCM and SHA-256 vectors) and against 3.0.13 (post-quantum checks refuse). ML-DSA and ML-KEM were checked by roundtrip and tampering, not against published NIST vectors.

## Still stand-ins or missing
- `depot.blood`, `core.blood`, `pqcrypto.blood`, `pkg/depot`, `pkg/sdk` are not in this repository. So the signed-manifest format (`install.SignedManifestV1`, marked `1-provisional`), the manifest shape (`plan.Manifest`) and the chunk id (SHA-256 hex) are this engine's own and provisional. DRM (PlatformLicense) builds are refused: `trust.unwrap_drm_key` has no envelope format to follow.
- Installs work end to end from a local depot folder (`install.Source.LocalDir`), which the tests use. The same path runs over HTTPS (`Source.Https`) but has not been run against a real Open Games server.
- HTTPS uses libcurl with certificate and host checks on, https only, no automatic redirects (`native/og_http.c`). Linux links the system libcurl. Windows uses WinHTTP, the operating system's own TLS (`native/og_http_win.c`), with the same rules. macOS links the system libcurl with the same code as Linux. `http.post` sends JSON with the same rules. Concurrent downloads are not wired yet: `http.fetch_chunk` fetches one chunk per call and `api.free_slots` says how many may run.
- Gamepad and keyboard navigation live in the UI package.

## Test
`blood test -k og_engine`. To exercise the post-quantum path, run with an OpenSSL 3.5+ `libcrypto.so.3` first on `LD_LIBRARY_PATH`. Whole-workspace `blood test` on Linux fails to link the host package's native tests, which is unrelated.
