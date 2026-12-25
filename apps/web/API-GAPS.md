# What the server spec leaves open for the web client

Section 3 of the client requirements names endpoints but not their bodies. `Backend.Remote`
(`src/remote.blood`) and the mock API server (`src/apiserver.blood`) agree on the choices
below. Each one is an assumption to confirm or change when the real server is written.

## Endpoints the web client needs that the table does not list
| Needed for | Assumed endpoint |
|---|---|
| Developer portal: list my games | `GET /api/dev/games` |
| Builds and channels: list builds, binfmt report, scan and signature status | `GET /api/dev/games/{slug}/builds` |
| Publish or promote a build with changelog | `POST /api/dev/games/{slug}/builds/publish` `{channel, version, changelog}` |
| Settings: is Discord linked, as whom, last sync | `GET /api/discord/status` |
| Settings: disconnect Discord | `POST /api/discord/disconnect` |
| Webhook delivery log (read) | `POST /api/dev/games/{slug}/webhooks` with `{"action":"deliveries"}` |
| Mock only: settle a checkout intent | `POST /api/mock/settle` |

## Fields and behaviour the spec does not define
- **Auth transport.** Assumed `Authorization: Bearer <token>`; login and register answer `{"token": "..."}`. The site keeps the token in an `HttpOnly` cookie of its own.
- **Errors.** Assumed `{"message": "..."}` with the HTTP status; the message is shown to the user.
- **Catalogue filters.** The table has `q`, `drm_free`, `os`. Zack's storefront list also needs price (free or paid) and tags, so `price=` and `tag=` are assumed.
- **Game detail.** Assumed `{"game": {...}, "changelogs": [...]}`. Media is a list of strings.
- **`POST /api/games`.** Assumed `{"game": {...}, "create": bool}` for both create and edit.
- **`POST /api/dev/games/{slug}/keys`.** The table gives this one endpoint for both the ML-DSA-65 publisher key and redeem key batches, so an `action` field is assumed: `set_publisher_key`, `list_batches`, `create_batch`, `export_batch`, `revoke_batch`.
- **`POST /api/dev/games/{slug}/webhooks`.** Assumed `action: configure` with `{url_template, secret}`. The secret is write-only.
- **Discord config** (server ID, owner role ID, release-notes webhook) and **Free / PWYW** travel as fields of the game in `POST /api/games`.
- **`GET /api/discord/connect`.** Assumed to answer `{"url": "https://..."}` for the browser to follow, not a redirect.
- **Checkout intent.** Assumed `{id, slug, status, checkout_url}` with status `pending`, `active` or `failed`. The site only follows `https://` checkout URLs.
- **Entitlements.** Assumed each entry carries `slug, title, developer, status, drm_mode, latest_version, ticket`. The web client treats `ticket` as opaque.
- **Build signature status.** Assumed the server reports `signature: verified | invalid | unchecked` per build. The portal enables Publish only for `verified` with a clean scan.
- **Reviews.** Assumed `{recommend: bool, body}`; the spec does not say whether there is a star rating.
- **Device key registration** on login (X25519MLKEM768) is a launcher concern; the web client sends none.
