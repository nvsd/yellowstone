# Open Games launcher

Native desktop client written in Blood with the `ui` library (Win32 + Direct3D 12 on Windows, Metal on macOS).
It shares the `apps` workspace with the engine package (`apps/launcher-engine`), apart from the root workspace, so the streaming host and Mac client in the repository root are unaffected.

```sh
cd apps
blood pkg fetch   # once per fresh clone
blood test
blood run launcher.main
```

- `ui/src/theme.blood`: design tokens (light and dark) and shared styles.
- `ui/src/icons.blood`: line icons drawn as strokes.
- `ui/src/engine.blood`: the interface the views read, with the seven install states and a sample catalog. The engine replaces `Engine.demo()`.
- `ui/src/state.blood`, `shell.blood`, `views.blood`: messages, window frame and pages.

Status: scaffold. `blood check`, `blood test` and `blood build launcher.main` pass on Blood 0.0.22. `launcher --shot out.png --page N [--dark]` renders a page to a PNG.

Queue contents, the action each install state offers and what an action does come from `og_engine` (see `ui/src/bridge.blood`). The catalog is still sample data and no download is started yet. On Linux the engine links libcrypto and libcurl (install `libcurl4-openssl-dev`).

`launcher --server https://host` loads the catalog from the server's `/api/games`; with `OG_TOKEN` set it also loads the account and library. Only https servers are accepted, so the plain-http mock API server cannot be used directly. Without `--server` the launcher shows the sample catalog.

Downloads run through the engine (`ui/src/worker.blood`): one chunk per tick with `og_engine.install.begin` and `step`. `--depot DIR` installs from a local depot folder, otherwise from `--server`; `--library DIR` is where games go (default: the per-user data folder, such as `~/Library/Application Support/OpenGames/library` on macOS). A game installs only when its publisher key is known and the engine verifies the build. Server listings do not carry a usable publisher key yet, so server installs are refused until that is defined.

With `--server`, sign-in, register, log out, claim free, redeem and checkout go to the server (`ui/src/account.blood`) over the engine's HTTPS GET and POST. A game is owned only when the server's entitlement list says so. Paid games open the developer's https checkout page in the browser and the launcher polls the intent. These calls have unit tests for their parsing and guards but have not been run against a live server, because the mock API server is plain http.

Trying a real install without a server: `launcher --make-sample-depot DIR` writes one small signed sample build (throwaway key, needs OpenSSL 3.5+ in the build), then `launcher --depot DIR --library LIB --install sky` installs it with no window and exits 0 only if the engine verified it. A game's key is read from `DIR/{slug}/publisher.pk`; a missing or wrong key installs nothing (exit 5).

## Cover art

A game's listing names its images by https address: the cover first, then screenshots. On start the launcher downloads the cover and up to three screenshots per game over the engine's HTTPS transport, keeps them in a cache folder (`OG_ART_DIR`, default the per-user cache folder (`~/Library/Caches/OpenGames/art` on macOS)), and draws them in place of the gradient covers and tiles. A game with no usable image keeps its gradient. The first start with an empty cache opens an empty window for a few seconds while the images arrive.

The sample catalog lists real games and points at their art on the publisher's public store CDN so the screens can be judged with real art. Nothing is copied into this repository, and the sample must be replaced before any public release.
