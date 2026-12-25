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

## Developer portal data with no endpoint yet (`DevApi`, `src/devapi.blood`)
The portal design shows more than `Backend` carries. These calls are stand-ins served
only by `DevApi.Mock`. With a real API the site provides `DevApi.Offline`, which answers
501, and each screen says the data is not reported. Each needs an endpoint, or a field on
an existing answer, before it can be real.

| Screen | Call | What it carries |
|---|---|---|
| Games list | `summary`, `extras` | Entitlement counts, published or draft, builds waiting, key and webhook totals |
| Builds | `channels`, `create_channel` | Channel list and new channels (optionally invite-only) |
| Builds | `build_extras` | Chunk count, percent reused, per-file binfmt report, scan note and progress |
| Builds | `save_changelog` | Edit the changelog of a live build |
| Builds | promote | Assumed to be `publish` with `channel: main` and the version that is live on another channel |
| Publisher key | `key_fingerprint`, `key_history` | Fingerprint preview before registering, and past keys with Active or Retired |
| Payments | `rotate_secret` | Server-made signing secret, returned once; afterwards only its last four characters |
| Payments | `set_pwyw` | Minimum and suggested amounts for pay what you want |
| Redeem keys | `label_batch`, `batch_extras`, `batch_keys` | Batch label and expiry; per-key status with unused keys masked |
| Webhooks | `deliveries`, `redeliver` | Bug report and release note deliveries, headers and bodies, and sending a failed one again |
| Discord | `discord_status`, `discord_sync`, `discord_test_note` | Bot and role state, per-game owner role sync, a test release note |
| Listing | `support_test` | Post a sample bug report to the support webhook |

Also assumed: `GET /api/dev/games/{slug}/builds` lists newest first, and the listing's
slug cannot change after it is created.
