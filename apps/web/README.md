# Open Games web client

The storefront, library and developer portal from section 1 of the Open Games client
requirements, written in Blood. It is a server-rendered site: a Blood `http.App` builds
each page as HTML and every action is a plain form post, so it works with JavaScript off.

**It runs against a mock backend today.** No Open Games server exists in this repository
yet, so `Backend.Mock` (`src/mock.blood`) keeps sample data in memory. Nothing is bought,
signed or verified, and the site says so in a strip under the top bar.

The sample catalogue lists real games so the screens can be judged with real art. Each
listing's `media` holds https addresses of its cover and screenshots on the publisher's
public store CDN; the browser loads them from there and nothing is copied into this
repository. This is for looking at the design only and must be replaced before any public
release. The first image of a listing is its cover.

## Run it

```sh
blood build og.web.main -o dist/bin/og-web
./dist/bin/og-web            # http://127.0.0.1:8787
blood test apps/web/         # 23 tests, no network

# Over real HTTP: the mock API server, and the site pointed at it
./dist/bin/og-web --mock-api                                   # http://127.0.0.1:8788
OG_API_URL=http://127.0.0.1:8788 OG_API_IS_MOCK=1 ./dist/bin/og-web
```

Mock accounts: `player@example.com` / `playerpass` and `dev@example.com` / `developerpass`
(the second one owns three games in the developer portal). Redeem key: `MOCK-KILN-0001`.

| Variable | Meaning |
|---|---|
| `OG_WEB_PORT` | Port, default 8787. Listens on loopback only. |
| `OG_WEB_ASSETS` | Folder with the stylesheets, default `apps/web/assets`. |
| `OG_WEB_SECURE` | `1` behind HTTPS, so the session cookie is marked `Secure`. |
| `OG_API_PUBLIC` | Public API base URL, used for the direct download link on DRM-free games. |

## Pages

| Path | What it does | API call behind it |
|---|---|---|
| `/` | Browse: featured game with pager, sale and redeem cards, collections, tag chips, game grid | `GET /api/games` |
| `/search` | Search with sort and filters: query, price, tag, OS, DRM-free | `GET /api/games?q=&drm_free=&os=` |
| `/g/{slug}` | Game page: media, details, patch notes, Discord invite, reviews, Claim / Buy / Install | `GET /api/games/{slug}`, reviews, `claim-free`, `checkout/intent` |
| `/checkout/return?intent=` | Shows the intent and refreshes every 3 s until it is active or failed | `GET /api/checkout/intent/{id}` |
| `/redeem` | Redeem a key | `POST /api/entitlements/redeem` |
| `/login`, `/register`, `/logout` | Account and session cookie | `/api/auth/*` |
| `/library` | Owned games with status and the `opengames://install/{slug}` link | `GET /api/me/entitlements` |
| `/settings` | Discord connect, disconnect and owner-role sync | `/api/discord/*` |
| `/dev` and `/dev/g/{slug}/...` | Listings, builds and channels, publisher key, payments, redeem keys, webhook log, Discord | `POST /api/games`, `/api/dev/games/{slug}/keys`, `/webhooks` |

## Layout

- `src/types.blood`: domain types and the `Backend` service (one op per API call).
- `src/mock.blood`: `Backend.Mock`, the in-memory stand-in.
- `src/view.blood`: escaping, formatting, the page shell.
- `src/store.blood`, `account.blood`, `dev.blood`: the pages and form actions.
- `src/dev.blood` and `dev_listing`, `dev_builds`, `dev_key`, `dev_pay`, `dev_hooks`: the
  developer portal, one file per section, with `devui.blood` for shared pieces (dialog,
  drawer, tray). `devapi.blood` is the `DevApi` service for portal data `Backend` does not
  carry, with `DevApi.Mock` (`devmock.blood`) and `DevApi.Offline` for a real API.
  `assets/dev.css` is the portal's stylesheet.
- `src/site.blood`: routes, session cookie, the `Site` layer.
- `assets/`: `tokens.css`, `icons.css`, `components.css` are copies of the design
  foundation; `site.css` is this app's layout.

## Things to know

- **Stand-in types.** The spec says shared types live in `core.blood`, `depot.blood` and
  `pqcrypto.blood`. Those were not available, so `types.blood` mirrors the spec's fields.
- **Real server.** Set `OG_API_URL` and the site uses `Backend.Remote` (`src/remote.blood`).
  The request and response bodies are assumptions, listed in `API-GAPS.md`.
- **Crypto and TLS.** This app does no cryptography. The spec forbids Blood's unaudited
  `pkg/tls`, so run it behind an audited HTTPS reverse proxy and let it reach the API over
  a private link. Note that `pkg/http` links `pkg/tls` as a dependency even though this app
  never opens a TLS connection.
- **Signatures are never faked.** A build's "Verified" badge and the Publish button depend
  on what the server reports. The mock reports every manifest as not verified, so Publish
  stays disabled in the mock.
- **Safety.** All dynamic text is escaped; colours and outbound links from the API are
  validated; form posts from another origin are refused; the session cookie is `HttpOnly`
  and `SameSite=Lax`; pages send a strict Content-Security-Policy with no scripts.

## Developer portal

Every game page has the same header: back to all games, a game picker, the slug, its
status, and a row of sections (there is no side menu). Dialogs and drawers are part of
the page the server sends when the query string asks (`?dialog=`, `?build=`, `?batch=`,
`?delivery=`), and closing one is a link, so the portal works with JavaScript off.

Rules the portal keeps, each with a test:

- Publish and Promote are disabled unless the server reports the manifest signature as
  `verified` and the scan as `clean`, and the action checks again before calling the API.
- Only public keys are accepted. A paste that looks like a private key is refused and
  not echoed back.
- The webhook signing secret is shown once, in the response to its rotation, then only
  its last four characters. Unused redeem keys are masked outside an export. A saved
  Discord webhook address is never printed whole.
- A refused form comes back as posted with the reason on the field, and nothing is saved.

With a real API (`OG_API_URL`) the portal uses `DevApi.Offline`: the parts the server
does not define yet show "not reported" instead of sample data. See `API-GAPS.md`.
