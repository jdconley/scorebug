# Architecture

Scorebug streams a youth volleyball team's day to YouTube from one iPhone, with the live
score burned onto the video. The team has one schedule and one stream. The phone films and
publishes; a server-side container draws the score and sends the result to YouTube. Each match
is also recorded on the phone and saved to Photos.

It runs as a hosted service at [scorebug.live](https://scorebug.live), on Cloudflare.

## Hosted service

```mermaid
flowchart LR
    Phone[Camera iPhone: film + record] -->|SRT publish| Camera[Stream input: camera]
    Camera -->|RTMPS playback| Container[Team container: compositor + FFmpeg]
    Container -->|RTMPS| View[Stream input: view]
    View -->|live output| YouTube[YouTube liveBroadcast]
    View -->|HLS + poster| WatchPage[scorebug.live/&lt;slug&gt;]
    YouTube -->|embed| WatchPage
    Phone -->|HTTPS + preview JPEG| Worker[Cloudflare Worker]
    Scorer[Scoring iPhones] -->|HTTPS + preview JPEG| Worker
    Watch[Apple Watch scoring + camera] <-->|WatchConnectivity| Scorer
    Worker --> D1[(D1)]
    Worker --> Team[TeamObject Durable Object]
    Team -->|starts, stops| Container
    Container -->|api.internal| Team
    Team -->|Stream API| Camera
    Team -->|Stream API| View
    Team -->|YouTube Data API| YouTube
```

### Worker (`apps/control-plane/src/worker`)

A Hono app on Cloudflare Workers, configured by `apps/control-plane/wrangler.jsonc`
and served at `scorebug.live`. It handles:

- **Accounts.** After age selection and consent a phone creates a device account with App Attest
  (`app-attest.ts`). Sign in with Apple and Google link to it (`apple.ts`, `link.ts`). Google
  sign-in is a server redirect: the app opens `/v1/auth/google/start` with a PKCE-style
  challenge, the callback redirects to `scorebug://auth` with a single-use ticket, and the app
  trades the ticket plus its verifier for a long-lived session token (`auth-routes.ts`).
- **Age and permissions.** Accounts require age 13+. An adult signed in with Apple or Google
  can grant a teen permission with a single-use code valid for 15 minutes (`age-access.ts`).
  Approved teens can join teams and score. Only adults can create teams, manage schedules,
  operate cameras, broadcast, connect YouTube or authorize agents. Revoking approval blocks
  team and scoring access, including requests with existing match credentials.
  `DELETE /v1/me` deletes the account from the app's Settings (`account.ts`): teams with no one
  else go with it. The longest-standing eligible adult succeeds a departing sole owner.
  Teams without a successor pause. At `/admin`, admins listed in `ADMIN_EMAILS` can
  see every team, review safety reports, pause teams, stop streams or suspend accounts
  (`admin-page.ts`, `safety.ts`).
- **Teams.** Teams have owners and members. Owners mint team invites (an 8-character
  code and a `https://scorebug.live/invite/<code>` link, optionally bound to one
  email).
- **YouTube channels.** An adult connects a channel through a second Google OAuth
  consent with the `youtube` scope. A team owner then picks one of their own
  connections as the team's channel. Refresh tokens and the stream's ingest URL are
  sealed with AES-256-GCM under a key derived from `SERVER_SECRET`
  (`secret-box.ts`).
- **Routing.** Schedule, match, stream and camera requests are forwarded to the team's
  Durable Object (`match-forwarding.ts`). Member routes (`/v1/teams/:teamId/schedule`,
  `/matches/...`, `/stream/...`, `/camera/...`) check membership first and pass the member's
  role, so the object can keep ending, extending and "Show camera between matches" to owners.
  Match-token routes (`/v1/matches/:id/...`) look up the owning team in D1's `match_index`.
- **Match join codes.** `POST /v1/invites/redeem` routes a 6-character code to its
  team through D1's `match_codes`. Redeeming requires an eligible session. Each subsequent
  match request needs both the match credential and the app session in `X-Scorebug-Session`.
- **Public pages and team watch pages.** The home page, `/support`, `/privacy`, `/terms`, the
  `/invite/:code` and `/join/:code` landing pages, and the Apple app site association file for
  universal links (`site.ts`, `site-legal.ts`). Every team also has a permanent, unlisted
  (`noindex`) watch page at `/:slug` (plus `/:slug/now` and the bare `/:slug/player` stage in
  `team-page.ts`, with slugs in `slug.ts`). `public/team.js` polls `/:slug/now` and switches
  between the live player (YouTube embed with automatic fallback to Cloudflare Stream HLS via
  native playback or `public/vendor/hls.light.min.js`) and the off-air schedule card without
  reloading. Fonts, icons and scripts are static assets in `apps/control-plane/public`.
- **Rate limits.** Cloudflare rate-limit bindings: 20 requests a minute per client
  IP on `/v1/auth/*`, and 10 a minute on match code redemption and team invite
  accept.
- **Daily sweep.** A cron trigger (`17 10 * * *`) runs `sweep.ts`. It visits every
  team that could have something running, lets the team object apply its guards,
  stop an orphaned container and remove an orphaned live output, deletes Stream inputs no
  team keeps (a leftover per-match input, or one named for a deleted team), and drops
  stale live slots. Each orphan it finds is logged as an error.
- **Owner alerts.** `alerts.ts` emails the owner about safety reports, server errors, streams that
  fail, a full service and a failed sweep, through one rate-limiting `AlertObject`. A GitHub
  Actions schedule (`uptime.yml`) checks `/healthz` from outside. The
  [control-plane README](../apps/control-plane/README.md#alerts) lists every alert.

### D1 (`apps/control-plane/migrations`)

D1 holds everything that crosses teams: people and their Apple and Google identities, session
tokens (SHA-256 hashes only), sign-in tickets, teams (with their `slug` and `team_slug_history`
for redirects), memberships, team invites (keyed hashes of the codes), `match_index`, `match_codes`,
YouTube grants and connections, and `live_slots` (one row per running team stream). Each team's
schedule and matches do not live in D1.

### Team objects

Each team has one `TeamObject` Durable Object, named by the team ID
(`team-object.ts`). Its SQLite storage holds the team's schedule and matches, scores, command
receipts, match credentials, match join codes and the team stream. The match and scoring logic
lives in `src/matches-store.ts`, `src/scoring.ts` and `src/routes/matches.ts`. A team has one
schedule: any number of upcoming matches, and at most one match on air.

The object also owns a Cloudflare Container (`containers` in `wrangler.jsonc`,
scheduling policy `durable_object`). The image is built from
`apps/home-daemon/Dockerfile` and started with instance type `standard-4`. The
container's only control channel is `http://api.internal/v1/worker/*`, an outbound
intercept that forwards to its own team object (`worker-api.ts`). It holds no
credential for the API.

### Team stream

The team stream (`team-stream.ts`) is the object's one stream, kept in its own row. It has a
state, `off`, `starting`, `live` or `ending`, and `onAirMatchId`, the match being scored on air.
`onAirMatchId` follows the match commands and survives the stream ending, so the camera phone can
name a recording after the match. The row also holds the stream's start time and cap, the
camera claim, "Show camera between matches", the YouTube broadcast and live output (while there
are any), and the container's state.

**Inputs.** The team has two persistent Stream live inputs, `scorebug:<teamId>:camera` and
`scorebug:<teamId>:view`. Both are created on the first use, never swept, and deleted only with
the team. The camera phone publishes SRT to `camera`. The container pulls `camera`'s RTMPS
playback and pushes its composed RTMPS to `view`. `view` records temporarily so Cloudflare Stream
serves live HLS and thumbnails to the team watch page; a cleanup alarm deletes finished recordings
shortly after the stream ends (with the daily sweep as a backstop).

**One container per team stream.** An adult member starts the stream. Only an owner ends it, extends
it or changes "Show camera between matches". Starting needs no camera and no YouTube channel.
The container runs the team stream worker (`apps/home-daemon`) from the start to the end of the
stream:

1. FFmpeg decodes the camera at the output size. A bounded jitter buffer holds 2 s of
   video and matching PCM sound, with up to 300 ms of extra video when sound arrives
   late at startup. Only the decoder restarts when the camera drops. A lost or replaced
   phone shows as "absent".
2. A compositor in Node runs a 30 fps clock. Each frame is the camera, or the dead-time
   background (`src/media/dead-time.ts`) when the camera is absent or hidden between matches,
   with the scorebug or the "Next" card blended on top. During a match, after queued media
   runs out, the compositor holds the last camera picture with silence for up to 10 s through
   interruptions and decoder restarts. The score keeps updating. The dead-time background is a
   screensaver (`src/screensaver/`) that worker threads paint a few frames ahead, dimmed under
   the overlay, a new riff every three minutes.
3. An encoder FFmpeg encodes the frames to H.264 and AAC and pushes RTMPS to the `view` input.
   It restarts only if it exits or stalls.

The output never restarts for a point, a new match or a lost camera. Scene changes go through
the estimated intake delay (`SCORE_DELAY_MS`, 7 s) plus the 2 s camera buffer. The worker polls
`GET /v1/worker/state` for the scene and camera URL, and reports its output and camera state
about every 2 seconds.

**YouTube.** With a team channel, a start makes the stream's one public `liveBroadcast` (titled
`<tournament> · <Team>`, else `<Team> · <Mon D>`), binds it to the channel's reusable
`liveStream`, and adds a Stream live output from the `view` input to that stream's RTMPS ingest.
Without a channel the stream runs with no broadcast.

**Guards.** The stream ends itself 14 hours after it starts (`MAX_STREAM_MS`). Owners are warned
30 minutes before (`endingSoon`) and can extend it by two hours. `LIVE_STREAM_CAP` (20) bounds
the team streams running at once across all teams; a start past it is refused with `busy`. A
team object alarm runs every 30 seconds while the stream is not off. It renews the container
(which the platform stops after 5 minutes without a renewal) and the stream's live slot, restarts
a container that exited while wanted, and ends the stream at the cap or when an end was
interrupted. A live slot not renewed for 3 minutes stops counting against the cap.

**Ending.** An end stops the container, removes the live output, ends the YouTube broadcast and
frees the slot. The two inputs stay. Every step runs even when one before it fails.

**Health.** The camera phone sends its SRT stats with its heartbeats, and the container sends its
status. `stream-health.ts` combines them into `good`, `fair`, `poor` or `offline`, which every
screen shows, including the Apple Watch.

**Camera phone and preview frames.** The camera is the latest phone to claim it (`team-camera.ts`).
A claim is a take-over: the epoch goes up by one, and the old phone hears `moved` on its next
heartbeat (every 2 seconds) and stops publishing. Only the current camera is given the SRT publish
URL, and only while the stream is starting or live. It keeps recording locally either way. When a
team member opens the camera preview on a scoring phone or Apple Watch, `TeamFrames`
(`team-frames.ts`) records a 10 s demand window in memory and `CameraState.preview` asks the camera
phone for 480×270 JPEGs at 1–2 fps. Only the latest frame is held in memory (never written to disk
or D1) and expires after 10 s.

### Schedule and matches flow

1. A team member adds matches to the schedule (`POST /v1/teams/:teamId/matches`). The Worker
   claims the client-chosen match ID for the team in `match_index`. Matches can be edited,
   deleted or reordered while upcoming.
2. A member starts the team stream. Starting needs no camera, so the container can be
   up before anyone films.
3. The camera phone claims the camera, reads its publish URL from the claim and the 2 s
   heartbeat, and publishes H.264/AAC over SRT. The container's first live report makes the
   stream live.
4. A match goes on air when it starts (`start_match` or its first point). While a match is on
   air the scorebug shows its score; between matches the container shows the "Next" card, with
   or without the camera. When the match ends, the next one waits for its start.
5. The camera phone follows `onAir` in its heartbeats. When the on-air match ends it closes the
   current recording and starts the next one without stopping the camera or SRT, and saves the
   closed file to Photos named `YYYY-MM-DD HHmm <Home> vs <Away>.mp4`. Footage with no match on
   air is saved as `... <Team> warmup.mp4`.
6. An owner ends the stream (or it ends itself at the cap).

### Other cleanup

- **Account deletion.** A team deleted with its last member ends its stream and deletes both
  inputs. A stream on a surviving team that broadcasts to the deleted person's channel keeps
  running to its `view` input, but its broadcast ends and is forgotten.
- **Crash.** A container that exits while wanted is restarted by the alarm.

The daily sweep is the backstop for all of these.

### Deploy

`.github/workflows/deploy.yml` runs on every push to `main` that touches the control
plane, the worker, `packages/protocol` or the lockfile. It applies D1 migrations,
then runs `wrangler deploy`, which also builds and pushes the container image.

## Why the container reads RTMPS playback

The phone publishes SRT to Stream, but the container reads Stream's RTMPS playback
URL, not its SRT playback. Through Stream's SRT playback, the iPhone's HaishinKit
feed arrived corrupted: every frame failed to decode a few macroblock rows in. The
RTMPS playback of the same input decodes cleanly. The phone requests 6 s of SRT latency
for retransmissions on unreliable uplinks. Recovery depends on spare upload bandwidth.
Allowing another second for Stream processing and two for the compositor's camera buffer
gives a 9 s scene delay. YouTube adds its own playback delay.

The phone lowers the bitrate after 3 s of continuous network pressure. A step up needs
20 s of healthy readings for 540p or 720p and 60 s for 1080p. All upgrades wait at least
30 s after a downgrade. If pressure or a disconnect ends an upgrade to 1080p within 30 s,
the phone waits at least 120 s before trying 1080p again. The phone can earn healthy time
during that wait and lower resolutions can recover as usual. An isolated backlog spike
pauses progress. A second spike within 10 s, a sender drop or a gap of 2 s or more in the
readings resets progress. Thermal limits still apply.

## iPhone and Watch apps (`ios/`)

- **Scorebug** (iPhone) starts with a device account, then links Apple or Google. It manages
  teams, watch links (`scorebug.live/<slug>` with QR code and owner-editable slug), invites and the
  team's YouTube channel, shows the team's schedule and one stream on Home (with a live poster that
  opens the in-app `/:slug/player` viewer), and scores (with an on-demand collapsible camera
  preview). A Swift scoring engine in `ScorebugCore` (matching `apps/control-plane/src/scoring.ts`
  and pinned by shared JSON test vectors) plus a per-match persisted `OperationLog` and cached team
  schedule let a phone keep scoring, starting or creating matches offline—even across a cold
  relaunch—and replay commands in order with their original IDs when back online. If another phone
  took over while offline, rejected operations are shown in a sticky discard notice rather than
  merged silently. A second phone joins one match with a match join code and takes over scoring.
- **Camera phone.** Opening the camera screen claims the camera. The phone films, keeps a clean
  local recording with no overlay, and publishes SRT to the team's camera input whenever the
  stream is starting or live. Recording does not depend on the network: it keeps going if the
  stream, API or container fails. When the on-air match changes, the recording rolls over to a
  new file without stopping the camera or the SRT stream; if an offline match end arrives more than
  10 s late, the closed archive is split retroactively at the 2 s segment nearest `endedAt` and the
  tail becomes its own recording. Each closed recording moves into Photos
  as a normal MP4 named for its start time and match (`YYYY-MM-DD HHmm <Home> vs <Away>.mp4`),
  or `<Team> warmup` when no match was on air. If another phone takes the camera, this one shows
  that the stream moved, and keeps recording.
- **Stream status.** The phone shows the team stream's state and health (good, fair, poor or
  offline) on Home, the scorer and the camera screen, and sends it to the Watch.
- **ScorebugWatch** scores and monitors the stream from the wrist across every size from 40 to
  49 mm. Over WatchConnectivity (`WatchBridge` / `PhoneWatchLink`) it mirrors the paired iPhone's
  open Scorer or Camera day—active match score with set pips, offline connection state, queued
  operation count, any discard notice, today's match picker (`Next` + `Later` with `Start match`),
  and full stream health (status, quality rung, backlog)—and shows a dedicated **Stream** page that
  requests the camera phone's latest preview frame (~1 fps, relayed only while visible). It holds
  no server credential.
- Shared Swift packages live in `ios/Packages`. The publisher uses the pinned
  HaishinKit in `vendor/HaishinKit`.

## Team stream worker (`apps/home-daemon`)

A Node process that wraps FFmpeg: the team stream container's image. It polls the team object for
its stream (`/v1/worker/state`), decodes the camera, composes every output frame itself (the
camera or the dead-time background, then the scorebug or the "Next" card), and pushes one RTMPS
stream to the `view` input. Only the decoder restarts when the camera drops, so a point, a new
match or a lost camera never restarts the output. It only makes outbound connections.

The hosted container runs it with the software (x264) encoder and `VIDEO_PROFILE` from
`wrangler.jsonc` (`1080p30`). See [its README](../apps/home-daemon/README.md).

## Shared contracts (`packages/protocol`)

TypeScript types for matches, the schedule, the team stream and camera state, the worker's
scene and status, and invites, plus JSON fixtures and scoring test vectors
(`packages/protocol/test-vectors/scoring/`) that both Vitest and the Swift `ScorebugCore` tests
replay so both sides stay in sync.

## Scope

In scope: one schedule and one stream per team, one camera at a time, a few seconds of latency.
Out of scope: multiple cameras, sub-second latency, automatic failover between hosts.
