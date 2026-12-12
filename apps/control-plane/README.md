# @scorebug/control-plane

The Scorebug API: a Cloudflare Worker behind `https://scorebug.live` (`src/worker/`,
`wrangler.jsonc`). It handles accounts (device accounts checked with App Attest, Sign in with
Apple and Google sign-in, linked to one person), teams (each with a permanent unlisted watch page
at `/:slug`, plus `/:slug/now` and `/:slug/player`), team invites, YouTube channels, the public
pages and the `/admin` page. Storage is D1 (`migrations/`). Each team has a
`TeamObject` Durable Object that holds its matches, relays on-demand in-memory camera preview
frames (`team-frames.ts`), and runs the team stream's container, built from
`apps/home-daemon/Dockerfile`, which pulls the camera from Cloudflare Stream and pushes the
composed stream back to Stream (serving live HLS on the team page and forwarding to YouTube).

The team object serves the match routes in `src/routes/` (the schedule, matches, scoring
commands, `GET /v1/matches/:id/scoring` for full undo history, and match join codes) over its own
SQLite storage. They use `src/matches-store.ts` and `src/scoring.ts` (pinned against the Swift
engine by shared vectors in `packages/protocol/test-vectors/scoring/`); queued offline commands are
accepted up to 14 hours after `issuedAt`, and `startedAt`/`endedAt` preserve the command's real
time. `src/worker/team-stream.ts` runs the team's one
stream: its persistent Stream inputs, the YouTube broadcast and live output, the container,
and the 14-hour cap. See
[docs/architecture.md](../../docs/architecture.md) for how the pieces fit and
[docs/api.md](../../docs/api.md) for the HTTP API.

## Develop

```sh
cp apps/control-plane/.dev.vars.example apps/control-plane/.dev.vars   # fill in the secrets
pnpm --filter @scorebug/control-plane exec wrangler d1 migrations apply scorebug --local
pnpm --filter @scorebug/control-plane dev:worker
```

`wrangler dev` reads secrets and a localhost `PUBLIC_URL` from `.dev.vars`, and runs
D1 and the Durable Objects locally. Google sign-in needs the real
`GOOGLE_CLIENT_SECRET`. Local containers are off (`dev.enable_containers` is
`false`), so starting a stream answers `container_unavailable` unless you turn them on and
have Docker running.

## Test

| Command                                             | Runs                                                              |
| --------------------------------------------------- | ----------------------------------------------------------------- |
| `pnpm --filter @scorebug/control-plane test`        | `test/**/*.test.ts` in Node (`vitest.config.ts`)                  |
| `pnpm --filter @scorebug/control-plane test:worker` | `test-worker/**/*.test.ts` in workerd (`vitest.worker.config.ts`) |
| `pnpm --filter @scorebug/control-plane typecheck`   | Both TypeScript configs (`tsconfig.json`, `tsconfig.worker.json`) |

The Node tests cover the stores and the match routes, composed as the team object
composes them (`test/helpers.ts`), on `node:sqlite` (`test/sqlite.ts`). The Worker
tests run through `@cloudflare/vitest-plugin` with the bindings from
`wrangler.jsonc` and test values for the secrets. Each test starts from empty D1 and
Durable Object storage with the migrations applied. Google, YouTube and Stream are faked (`test-worker/fake-google.ts`,
`test-worker/fake-media.ts`). Both test scripts build `@scorebug/protocol` first.

## Configuration

Vars, in `wrangler.jsonc`:

| Var                     | Purpose                                                                                     |
| ----------------------- | ------------------------------------------------------------------------------------------- |
| `PUBLIC_URL`            | `https://scorebug.live`: OAuth callback, invite and join links                              |
| `APP_AUTH_REDIRECT`     | `scorebug://auth`: where sign-in and channel connections return                             |
| `APP_STORE_URL`         | The app's App Store page; empty shows "Coming soon" on the site                             |
| `GOOGLE_CLIENT_ID`      | Google OAuth client                                                                         |
| `APPLE_APP_ID`          | `<team ID>.<bundle ID>`: App Attest's app and Sign in with Apple's client                   |
| `APPLE_WEB_SERVICES_ID` | Services ID for Sign in with Apple on the web (agent sign-in); empty hides the Apple button |
| `CF_ACCOUNT_ID`         | Cloudflare account that owns the Stream live inputs                                         |
| `LIVE_STREAM_CAP`       | Service-wide live cap: concurrent team streams across every team (5)                        |
| `SCORE_DELAY_MS`        | Estimated Stream intake delay (5000 ms). The container adds 1000 ms for camera buffering.   |
| `VIDEO_PROFILE`         | The team stream container's video profile, `1080p30` or `720p30`                            |

Secrets, set with `wrangler secret put` and never committed:

| Secret                 | Purpose                                                                                                                                  |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `GOOGLE_CLIENT_SECRET` | Google OAuth client secret                                                                                                               |
| `SERVER_SECRET`        | At least 32 characters. Signs OAuth state, keys code hashes and match credentials, and derives the key that seals YouTube tokens in D1   |
| `ADMIN_EMAILS`         | Comma-separated emails that may open `/admin`                                                                                            |
| `STREAM_API_TOKEN`     | Cloudflare API token with Stream:Edit on `CF_ACCOUNT_ID`                                                                                 |
| `APPLE_SIGN_IN_KEY_ID` | Key ID of a Sign in with Apple key (developer portal → Keys) for `APPLE_APP_ID`                                                          |
| `APPLE_SIGN_IN_KEY`    | That key's `.p8` (PEM). Signs the client secret that trades the app's code for a refresh token and revokes it when an account is deleted |

Without the two Apple key secrets, Sign in with Apple still works; account deletion then logs
`apple_sign_in_key_missing` instead of revoking Scorebug's access at Apple, which App Review expects.

Rotating `SERVER_SECRET` makes stored YouTube connections unreadable; they then
show as needing a reconnect.

Bindings: `DB` (D1), `TEAM` (the `TeamObject` namespace and its container),
`OAUTH_KV` (agent OAuth clients, grants and tokens), `ASSETS` (`public/`), and the
rate limits `AUTH_LIMIT` and `REDEEM_LIMIT`. A daily cron trigger runs the sweep in
`src/worker/sweep.ts` and purges expired agent grants from `OAUTH_KV`.

### Sign in with Apple on the web

AI agents sign in at `/authorize` with Apple or Google. The Apple button needs a
Services ID, which only the developer portal can make:

1. Certificates, Identifiers & Profiles → Identifiers → + → Services IDs →
   `live.scorebug.web`, description "Scorebug web".
2. Enable Sign in with Apple → Configure: primary App ID `live.scorebug.app`, domain
   `scorebug.live`, return URL `https://scorebug.live/oauth/apple/callback`.
3. Set `APPLE_WEB_SERVICES_ID` to `live.scorebug.web` in `wrangler.jsonc`.

Grouping it under the app's primary App ID gives a person the same Apple user ID on
the web as in the app, so the web finds their account. The client secret is signed
with the `APPLE_SIGN_IN_KEY` secret.

## Agent API end-to-end check

[`e2e/agent/README.md`](e2e/agent/README.md) runs the worker locally, connects a real
MCP client through OAuth, and has an agent fill a schedule from a sample tournament
page.

## Deploy

`.github/workflows/deploy.yml` deploys on every push to `main` that
touches this package, `apps/home-daemon`, `packages/protocol` or the lockfile. It
runs `wrangler d1 migrations apply scorebug --remote`, then `wrangler deploy`,
which also builds and pushes the team stream container image. Deploys queue rather than
cancel, so a migration is never left without its code.
