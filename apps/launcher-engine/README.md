# og_engine: Open Games launcher engine

Plain structs and free functions. The launcher UI polls `queue.Queue` each frame and sends actions by slug.

| Module | What it does |
|---|---|
| `og_engine.uri` | Parses `opengames://install/{slug}`, `launch/{slug}`, `auth/callback`; rejects the rest |
| `og_engine.osreg` | Text to register the scheme on Linux, Windows, macOS; reads a link from launcher args |
| `og_engine.paths` | OS-standard data and config folders; `safe_join` refuses paths that escape the install folder |
| `og_engine.queue` | Install states, download queue, pause, resume, cancel, reorder, ETA, bandwidth cap, backoff |
| `og_engine.plan` | Fresh install, delta update with chunk reuse and pruning, resume, repair of only bad chunks |
| `og_engine.store` | Streams chunks to disk at their offset, 0755 for executables, atomic partial-state save |
| `og_engine.api` | Depot URLs, chunk response handling (retry, redirect, deny), catalog view, UI actions |
| `og_engine.launch` | Runs a game, captures exit code and output; DRM games need a verified ticket |
| `og_engine.crash` | Crash report with the tail of the output; https-only report endpoints |
| `og_engine.trust` | STAND-IN for pqcrypto.Crypto: every signature and decrypt check fails closed |

## Stand-ins and what is missing
- `pqcrypto.blood`, `depot.blood`, `core.blood`, `pkg/depot`, `pkg/sdk` are not in this repository. `plan.Manifest` mirrors the expected depot types; `trust` refuses everything until the audited OpenSSL binding is linked. So today no build can be installed and no DRM game can start. That is intended.
- No network code: the spec forbids Blood's `pkg/tls`, so the app supplies an audited HTTPS transport and `api` decides what to do with each response.
- Chunk hash checking, device keypair generation, DRM envelope unwrap and AES-256-GCM all belong to pqcrypto and are not implemented.
- Gamepad and keyboard navigation live in the UI package.

## Test
`blood test -k uri` (also `paths`, `safe_join`, `queue`, `eta`, `trust`, `crash`, `plan`, `store`, `launch`, `api`, `osreg`). Whole-workspace `blood test` on Linux fails to link the host package's native tests, which is unrelated.
