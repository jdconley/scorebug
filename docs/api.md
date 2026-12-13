# Scorebug API

This is the HTTP API of the hosted Worker at `https://scorebug.live`
(`apps/control-plane/src/worker`).

Requests and responses are JSON. JSON responses carry `Cache-Control: no-store`.
Authenticated requests send `Authorization: Bearer <token>`. Most responses include
`serverTime`. Shared types live in `packages/protocol` (`matches.ts`, `team-stream.ts`,
`setup.ts`).

## Conventions

Errors are `{ "error": "<code>" }` with a matching status. These can come from any
route:

| Status | Error                  | Meaning                                                                                   |
| ------ | ---------------------- | ----------------------------------------------------------------------------------------- |
| 400    | `invalid_request`      | The body or query failed validation                                                       |
| 401    | `unauthorized`         | Missing or invalid token                                                                  |
| 404    | `not_found`            | No such route                                                                             |
| 429    | `rate_limited`         | Rate limit hit; `Retry-After: 60`                                                         |
| 503    | `server_misconfigured` | `SERVER_SECRET` is missing or shorter than 32 characters (every `/v1` route and `/admin`) |
| 500    | `internal`             | Unhandled error                                                                           |

The match, scoring, stream, camera and worker routes validate bodies with
`@hono/zod-validator`, so their 400 body is the validator's own error object
rather than `invalid_request`.

Rate limits are per client IP: 20 requests a minute on `/v1/auth/*`, and 10 a
minute shared by `POST /v1/invites/redeem` and `POST /v1/team-invites/accept`.

`GET /healthz` returns `{ "ok": true }` with no auth.

## Credentials

| Credential               | How a phone gets it                                                             | Used for                                                                |
| ------------------------ | ------------------------------------------------------------------------------- | ----------------------------------------------------------------------- |
| Session token            | `POST /v1/auth/device`, then Apple or Google sign-in on the same session        | `/v1/me`, `/v1/teams/...`, `/v1/youtube/...`, `/v1/team-invites/accept` |
| Match `score` credential | Creating a match, joining it as a team member, or redeeming a match join code   | Scoring commands and reads for that match                               |
| Worker bearer            | None: a fixed placeholder the stream container sends through its `api.internal` | `/v1/worker/...` (see [Worker endpoints](#worker-endpoints))            |

Session tokens are long-lived until revoked. D1 stores only their SHA-256 hashes.
A match credential is scoped to one match and one device ID, and there is only one kind:
`score`. Match requests also require the active Scorebug session in `X-Scorebug-Session`. Everything about the stream and the camera
goes through the team routes with a session token.

## Age and permissions

New device requests require `enrollment` with `{ "band": "adult", "accept": true }` or
`{ "band": "teen", "accept": true, "code": "…" }`. Under 13 cannot enroll.
For existing accounts without an age band, POST that object to `/v1/me/access`.
A revoked teen can only re-enroll with a fresh code. Successful enrollment returns a
person with `access` of `adult` or `teen`. A missing band, `revoked` or `suspended`
blocks team access and scoring. Reading and deleting the account remain available.

A signed-in adult guardian can POST `{ "guardianConsent": true }` to
`/v1/me/approvals/code` for one 15-minute code, or DELETE there to invalidate it.
GET `/v1/me/approvals/teens` lists approvals. DELETE `/v1/me/approvals/teens/:id` withdraws one.
Teen members may read the schedule and camera preview, join a scheduled match and score.
Schedule edits, team administration, scorer invitations, camera writes, streaming, YouTube and
agent access require an adult in addition to the role required by each route.

## Accounts and sign-in

A phone starts with a device account: a person with no name or email, vouched for by App
Attest. Apple and Google identities link to it later. The Apple and Google routes below take the
current session (if any) as `Authorization: Bearer <token>`, and what they link to depends on it.

**Device account.** `POST /v1/auth/device/challenge` → `{ challenge }`. The phone has App Attest
vouch for the challenge, then
`POST /v1/auth/device { challenge, keyId, attestation, enrollment, deviceName? }` →
`201 { token, person, serverTime }`. A bad challenge gets `401 challenge_invalid`; a refused
or reused attestation, `401 attestation_invalid`.

**Sign in with Apple.**
`POST /v1/auth/apple { identityToken, nonce, authorizationCode?, givenName?, familyName?, adultAcceptance?, deviceName? }`
→ `200 { token, person, serverTime }`. A refused token gets `401 apple_token_invalid`. With
`authorizationCode` and the server's Apple key, the server keeps a refresh token so account
deletion can revoke it.

**Sign in with Google** is a server redirect with a ticket and a verifier. The app makes a random
`verifier` (43–128 characters of `A-Z a-z 0-9 . _ ~ -`) and sends
`challenge = base64url(SHA-256(verifier))`.

1. The app opens `GET /v1/auth/google/start?challenge=<challenge>` in
   `ASWebAuthenticationSession`. The response is a 302 to Google.
2. Google returns to `GET /v1/auth/google/callback`, which redirects to
   `scorebug://auth?status=<status>[&ticket=<ticket>]`. `status` is `ok`,
   `cancelled` or `error`. A ticket comes only with `ok`; it is
   single use and expires after 2 minutes. The signed state expires after 10
   minutes.
3. `POST /v1/auth/session`
   `{ "ticket": "…", "verifier": "…", "deviceName": "JD's iPhone" }` (`deviceName`
   optional) → `200 { token, person, serverTime }`. A wrong, used or expired ticket,
   or a verifier that does not match, gets `401 ticket_invalid`.

**Linking.** A new identity links to the current person, or requires explicit `adultAcceptance: true` to register a new adult when there is no session. Existing accounts can sign in without it. Merging requires matching age permissions and, for teens, the same guardian.
An identity that already belongs to someone signs in as them; if the current person is a device
account, its teams and YouTube connections move over and it is deleted. A person with identities
of their own is never folded away (`409 identity_in_use`), and a person has one identity per
provider (`409 provider_linked`). The response's session replaces the one the request came
with. At sign-in the person joins every team with a live invite bound to a verified email of the
identity.

`person` is `{ id, email, name, picture, access? }`. `email`, `name` and `picture` are `null` on a device
account. Google sign-in requires a verified email. Unclassified accounts omit `access` until enrollment.

`DELETE /v1/auth/session` revokes the bearer session → `204`.

`/admin` is a server-rendered page for the emails in `ADMIN_EMAILS`. It signs in
through the same callback (`purpose=admin`) with a cookie-held verifier, stores
nothing for an account that is not an admin, and lists every team.

## Me

`GET /v1/me` (session) →

```json
{
    "person": { "id": "…", "email": "…", "name": "…", "picture": "…", "access": "adult" },
    "identities": [{ "provider": "google", "email": "…" }],
    "teams": [
        {
            "id": "…",
            "name": "…",
            "shortName": "…",
            "color": "#2563EB",
            "slug": "eagles-k3f9x",
            "role": "owner"
        }
    ],
    "serverTime": "…"
}
```

`PATCH /v1/me { name: string | null }` sets the name teammates see → `{ person, serverTime }`.

`DELETE /v1/me` (session) deletes the account for good → `204`. In order:

1. Teams with no other member are deleted: the team stream ends (container, live output,
   YouTube broadcast), both of the team's Stream inputs are deleted, then the team object's
   storage, and the team's invites, match routing and membership rows.
2. On every other team, a stream broadcasting to one of the person's YouTube connections
   keeps running to its view input, but its broadcast ends and is forgotten; the next stream
   needs the team's new channel (a stream without a channel has no broadcast).
3. Google grants for the person's connections and unclaimed grants are revoked
   (best effort), and so is Sign in with Apple's refresh token.
4. In one D1 transaction, the longest-standing eligible adult takes over any team losing its
   last owner. Without a successor the team pauses. Guardian approvals and pending codes
   issued by the deleted account end. Their memberships, invites bound to their email, YouTube
   connections (teams streaming to one lose their channel) and grants, sign-in
   tickets, sessions and the person are deleted. Every token they held gets `401`
   afterwards.

## Teams

All team routes need a session token. Non-members get `404 team_not_found`;
members calling an owner route get `403 owner_required`.

| Method | Path                                  | Who            | Body                                        | Response                                        |
| ------ | ------------------------------------- | -------------- | ------------------------------------------- | ----------------------------------------------- |
| POST   | `/v1/teams`                           | adult          | `{ name, shortName?, color? }`              | `201 { team, role: "owner" }`                   |
| GET    | `/v1/teams/:teamId`                   | member         |                                             | `{ team, role, members, youtube, invites? }`    |
| PATCH  | `/v1/teams/:teamId`                   | owner          | any of `name`, `shortName`, `color`, `slug` | `{ team }`; `409 slug_taken`                    |
| PUT    | `/v1/teams/:teamId/youtube`           | owner          | `{ connectionId: uuid \| null }`            | `{ youtube }`; `404 connection_not_found`       |
| DELETE | `/v1/teams/:teamId/members/:personId` | self, or owner |                                             | `204`; `404 member_not_found`; `409 last_owner` |

- `team` is `{ id, name, shortName, color, slug, createdAt }`. `name` is 1–80 characters,
  `shortName` (the scorebug label) at most 8 characters and defaults from the name,
  `color` is `#RRGGBB` and defaults to `#2563EB`. `slug` is 3–40 lowercase ASCII letters and
  digits in hyphen-separated words, never a reserved site path; new teams get `<name>-<5 chars>`.
  When an owner changes `slug`, the old slug 301-redirects to the new one until another team
  takes it or the team is deleted.
- `members` is `[{ personId, name, email, role }]`. `invites` is included for owners
  only. Teen emails are hidden. Teen viewers see no email addresses.
- `youtube` is the team's channel or `null`:
  `{ connectionId, channelTitle, channelThumbnail, status, connectedBy }`.
  `connectedBy` is the person ID of the owner whose connection it is.
- `PUT /youtube` accepts only one of the caller's own connections.
- Removing a member also revokes their email-bound invites to that team, so their
  next sign-in does not add them back. The last owner cannot leave through this route.

### Team invites

| Method | Path                                  | Who     | Body                         | Response                                                            |
| ------ | ------------------------------------- | ------- | ---------------------------- | ------------------------------------------------------------------- |
| POST   | `/v1/teams/:teamId/invites`           | owner   | `{ email?, expiresInDays? }` | `201 { invite, code, link }`; `409 invite_limit`                    |
| DELETE | `/v1/teams/:teamId/invites/:inviteId` | owner   |                              | `{ invite }`; `404 invite_not_found`                                |
| POST   | `/v1/team-invites/accept`             | session | `{ code }`                   | `{ team, role }`; `404 invite_invalid`; `403 invite_email_mismatch` |

- `invite` is `{ id, teamId, email, createdAt, expiresAt, revokedAt }`.
- `code` is 8 characters shown as `ABCD-EFGH`; `link` is
  `https://scorebug.live/invite/ABCDEFGH`. The code is shown only in the create
  response. D1 stores a keyed hash.
- `expiresInDays` is 1–30, default 14. A team has at most 50 live invites.
- With `email`, only that Google account can use the invite, and it is accepted
  automatically when that person signs in. Without it, anyone with the code can join
  until it expires or is revoked.
- Codes use `23456789ABCDEFGHJKMNPQRSTVWXYZ`. Accepting ignores case, spaces and
  dashes.

## YouTube channels

Connections belong to the person who made them. All routes need a session token.

1. `POST /v1/youtube/connect` → `{ url }`. The app opens `url` in
   `ASWebAuthenticationSession`. Google asks for the `youtube` scope with offline
   access.
2. Google returns to `/v1/auth/google/callback`, which redirects to
   `scorebug://auth?purpose=youtube&status=<status>[&ticket=<ticket>]`. `status` is
   `ok`, `cancelled`, `scope_denied` (the YouTube box was unticked) or `error`. The
   ticket expires after 10 minutes.
3. `POST /v1/youtube/connections` `{ ticket }` → `201 { connection }`. The server
   reads the channel, checks that live streaming is enabled, and creates (or keeps)
   the connection's reusable `liveStream`. A wrong or expired ticket gets
   `404 ticket_invalid`.

| Method | Path                                | Response                               |
| ------ | ----------------------------------- | -------------------------------------- |
| GET    | `/v1/youtube/connections`           | `{ connections }`                      |
| POST   | `/v1/youtube/connections/:id/check` | `{ connection }`, re-read from YouTube |
| DELETE | `/v1/youtube/connections/:id`       | `204`; `404 connection_not_found`      |

`connection` is
`{ id, channelId, channelTitle, channelThumbnail, status, createdAt, updatedAt }`.
`status` is `ready`, `live_disabled` (YouTube's live streaming is not enabled yet)
or `needs_reconnect` (the refresh token stopped working). Refresh tokens and the
stream key never leave the server.

YouTube failures map to `409 youtube_needs_reconnect`, `409 youtube_no_channel`,
`503 youtube_quota` or `503 youtube_unavailable`.

## Schedule and matches

Each team's matches live in its team object, on one schedule. There are two ways in:

- **Member routes**, `/v1/teams/:teamId/...`, with a session token. The Worker checks
  membership and forwards to the team object as that member.
- **Match-token routes**, `/v1/matches/:id/...`, with a match credential and `X-Scorebug-Session`. The Worker
  finds the team through `match_index`; an unknown match gets `404 match_not_found`.

| Method | Path                                  | Auth             | Response                                    |
| ------ | ------------------------------------- | ---------------- | ------------------------------------------- |
| GET    | `/v1/teams/:teamId/schedule`          | member           | `ScheduleResponse`                          |
| POST   | `/v1/teams/:teamId/schedule/order`    | adult member     | `ScheduleResponse`                          |
| POST   | `/v1/teams/:teamId/matches`           | adult member     | `201 { snapshot, credential, serverTime }`  |
| PATCH  | `/v1/teams/:teamId/matches/:id`       | adult member     | `{ snapshot, serverTime }`                  |
| DELETE | `/v1/teams/:teamId/matches/:id`       | adult member     | `204`                                       |
| POST   | `/v1/teams/:teamId/matches/:id/join`  | member           | `{ credential, snapshot, serverTime }`      |
| GET    | `/v1/matches/:id`                     | match credential | `{ snapshot, stream, serverTime }`          |
| POST   | `/v1/matches/:id/commands`            | `score`          | `CommandOutcome`, 200 if accepted, else 409 |
| GET    | `/v1/matches/:id/commands/:commandId` | `score`          | `CommandOutcome`; `404 command_not_found`   |
| GET    | `/v1/matches/:id/scoring`             | match credential | `{ revision, scoring }` (with undo history) |

Approved teens can read the schedule, join a scheduled match and score. Starting an existing match is a scoring command.

### The schedule

`GET /v1/teams/:teamId/schedule` →

```json
{
    "matches": [],
    "stream": {},
    "defaultRules": null,
    "serverTime": "…"
}
```

- `matches` is every match not ended, next first, then the matches that ended in the last 24
  hours, newest first. "Next first" is by `scheduledAt` when set, then by `order`.
- `stream` is the [team stream](#team-stream) as it stands.
- `defaultRules` is the rules of the most recently created match, or `null`: the format a new
  match starts from.

`POST .../schedule/order` `{ "ids": ["…"] }` puts those upcoming matches in that sequence,
after every other match, and returns the schedule. Unknown, repeated or already started IDs get
`409 invalid_order`.

### Creating, editing and deleting

`POST /v1/teams/:teamId/matches`:

```json
{
    "id": "<client-chosen ID>",
    "deviceId": "<this phone>",
    "teams": {
        "home": { "name": "Team 1", "shortName": "T1", "color": "#2563EB" },
        "away": { "name": "Team 2", "color": "#DC2626" }
    },
    "rules": {
        "bestOf": 3,
        "pointsToWin": 25,
        "decidingPointsToWin": 15,
        "winBy": 2,
        "pointCap": null
    },
    "scorebugStyle": "bar",
    "start": false,
    "scheduledAt": "2026-12-12T17:30:00-08:00",
    "tournament": "Winter Classic",
    "court": "Court 3"
}
```

- `id` and `deviceId` are 1–128 characters of `A-Z a-z 0-9 _ -`; `id` may not be
  `schedule` or `order`.
- `teams.home` is team 1 and `teams.away` is team 2. `shortName` is at most 8
  characters and defaults to the first 8 of the name.
- `bestOf` is 3 or 5. `pointCap` is `null` or at least both set targets.
- `scorebugStyle` is `bar` (default), `lowerThird` or `setCard`.
- `start` is required. `true` puts the match on air at once; `false` adds it to the schedule as
  upcoming.
- `startedAt` (optional, an ISO time with offset) is when a match created offline really started;
  only with `start: true` (`start: false` with it gets `400`). The server keeps it within the last
  14 hours up to now (earlier is raised to now - 14 h, later lowered to now) and otherwise uses its
  own time; `createdAt` is always the server's time. It is part of the request, so a retry must
  repeat it.
- `scheduledAt` (an ISO time with offset, stored in UTC), `tournament` and `court` (at most 80
  characters) are optional and may be `null`.
- Unknown fields get `400`.
- The response's `credential` is a `score` credential for `deviceId`.

Errors: `409 match_id_taken` (another team holds the ID), `409 match_id_reused` (this
team made it with a different body). Retrying a create with the same body is safe.

`PATCH .../matches/:id` takes any of `teams`, `rules`, `scheduledAt`, `tournament`, `court`.
`DELETE .../matches/:id` deletes the match with its credentials, join codes and command
receipts, and frees its ID. Both work only while the match is upcoming; after that they get
`409 match_started`.

`POST .../matches/:id/join` `{ deviceId }` issues a `score` credential for that device.

### Scoring commands

`POST /v1/matches/:id/commands`:

```json
{
    "commandId": "<unique per command>",
    "gameId": "<match ID>",
    "deviceId": "<credential's device>",
    "expectedRevision": 12,
    "scorerEpoch": 1,
    "issuedAt": "2026-11-15T20:00:00.000Z",
    "operation": { "type": "award_point", "side": "home" }
}
```

Operations:

| `type`               | Fields                                     |
| -------------------- | ------------------------------------------ |
| `award_point`        | `side`: `home` (team 1) or `away` (team 2) |
| `undo`               |                                            |
| `end_set`            | `winner?`, `overrideReason?`               |
| `end_match`          | `reason`                                   |
| `take_over`          | (become the scorer)                        |
| `start_match`        | (start an upcoming match, as its scorer)   |
| `set_scorebug_style` | `style`                                    |

The outcome is `{ commandId, accepted, error, snapshot, stream }`. `gameId` and `deviceId`
must match the credential (else `403 forbidden`). A retry of the same `commandId`
replays its first outcome, and `GET /v1/matches/:id/commands/:commandId` looks it
up after a lost response. Only the current scorer can score; another device sends
`take_over` with the snapshot's `scorer.epoch` first. `start_match` on an upcoming match works
from any device with a credential and takes the scorer seat. A refusal's `error` is one of
`scoring_access_required`, `match_ended`, `clock_skew`, `command_expired` (older than 14 h),
`revision_conflict`, `scorer_changed`, or a scoring rule's own code.

The scoring phone queues commands while offline and replays them in order, with
their original `issuedAt`, when the network returns. A command is accepted up to
14 hours after `issuedAt` (else `command_expired`) and at most 5 s ahead of the
server clock (else `clock_skew`). `GET /v1/matches/:id/scoring` returns the full
scoring state, including undo history, so the phone can score and undo offline.

### Snapshot

`MatchSnapshot` (`packages/protocol/src/matches.ts`) has `id`, `createdAt`,
`revision`, `teams`, `rules`, `score`, `completedSets`, `status` (`upcoming`, `active` or
`ended`), `endReason`, `canUndo`, `scorer: { deviceId, epoch }`, `scorebugStyle`,
`pendingSetEnd`, `scheduledAt`, `order`, `tournament`, `court`, `startedAt` and `endedAt`.

- A match is `upcoming` until it is started (`start_match`, or its first scoring command) and
  `ended` when scoring ends. `startedAt` and `endedAt` are stamped from the starting or ending
  command's `issuedAt` (clamped to `[createdAt, now]` and `[startedAt, now]`) so offline starts and
  ends keep their real times and the camera phone can trim late-arriving ends retroactively.
- `pendingSetEnd: { winner } | null` is set when the current set is won under the
  rules. The apps prompt the scorer to confirm with `end_set`. Further points stay
  allowed and recompute it.

### What is on air

The team stream has at most one match on air, `onAirMatchId`, set by the match commands:

- Creating a match with `start: true`, `start_match`, or the first scoring command on an
  upcoming match puts that match on air.
- A scoring command on an active match puts it on air only when nothing is on air.
- When the on-air match ends, nothing is on air until the next match starts.

`onAirMatchId` is kept while the stream is off, so the camera phone can still name a recording.

## Match join codes

An adult member mints a code so other eligible phones can score without joining the team.

| Method | Path                                    | Auth         | Response                                |
| ------ | --------------------------------------- | ------------ | --------------------------------------- |
| POST   | `/v1/teams/:teamId/matches/:id/invites` | adult member | `201 { invite, code, link, expiresAt }` |
| GET    | `/v1/teams/:teamId/matches/:id/invites` | adult member | `{ invites, serverTime }` (no codes)    |
| DELETE | `.../invites/:inviteId`                 | adult member | `{ invite }`; `404 invite_not_found`    |
| POST   | `/v1/invites/redeem`                    | session      | `{ credential, snapshot, serverTime }`  |

A match credential on `/v1/matches/:id/invites` gets `403 forbidden`: only adult members mint codes.

- Create body: optional `{ "expiresInMinutes": 1-1440 }`, default 6 hours. At most
  16 live codes per match; more gets `409 invite_limit`. An ended match gets
  `410 match_ended`.
- `invite` is `{ id, gameId, createdAt, expiresAt, revokedAt, redemptions }`.
- `code` is 6 characters shown as `K7P-4QX`; `link` is
  `https://scorebug.live/join/K7P4QX`. The code appears only in the create response.
- Codes are multi-use until they expire, are revoked, or the match ends. Revoking a
  code also removes the `score` credentials handed out through it.
- `POST /v1/invites/redeem` `{ "code": "k7p 4qx", "deviceId": "…" }` returns a
  `score` credential. Redeeming again from the same device returns the same
  credential. The new device is not the scorer until it sends `take_over`.
- Redeem errors: `404 invite_invalid` (no live code), `410 invite_expired`,
  `410 invite_revoked`, `410 match_ended`, `409 device_id_taken` (the device ID
  already holds another credential for this match).

## Team stream

A team has one stream, all day. These routes need a session token and go to the team object.
Every response is `{ stream: TeamStreamView, serverTime }`.

| Method | Path                              | Who          | Body                                 |
| ------ | --------------------------------- | ------------ | ------------------------------------ |
| POST   | `/v1/teams/:teamId/stream/start`  | adult member |                                      |
| POST   | `/v1/teams/:teamId/stream/end`    | owner        |                                      |
| POST   | `/v1/teams/:teamId/stream/extend` | owner        |                                      |
| PATCH  | `/v1/teams/:teamId/stream`        | owner        | `{ showCameraBetweenMatches: bool }` |

An adult member can start the stream. Only an adult owner can end or extend it or change
"Show camera between matches".

- **Start.** Needs no camera and no YouTube channel. With a team channel it also makes the
  stream's YouTube broadcast (public, titled `<tournament> · <Team>` for the on-air or next match's
  tournament, else `<Team> · <Mon D>`) and the Stream live output that feeds it. A refusal
  undoes everything the start made and answers `409 { error }`:

    | Error                     | Meaning                                                             |
    | ------------------------- | ------------------------------------------------------------------- |
    | `stream_live`             | The stream is already starting, live or ending                      |
    | `busy`                    | `LIVE_STREAM_CAP` team streams are already running across all teams |
    | `container_unavailable`   | The runtime has no container                                        |
    | `stream_unavailable`      | A Stream input or output could not be created                       |
    | `youtube_needs_reconnect` | The channel's owner must connect it again                           |
    | `youtube_live_disabled`   | Live streaming is not enabled on the channel                        |
    | `youtube_unavailable`     | A YouTube API call failed                                           |

- **End.** Stops the container, removes the live output, ends the YouTube broadcast and frees the
  live slot. The two Stream inputs stay. Ending an off stream does nothing.
- **Extend.** Moves `endsAt` to two hours past the later of itself and now. `409 stream_off` when
  the stream is not starting or live. The app offers it from 30 minutes before `endsAt`.
- **Show camera between matches** is kept across streams. With it off, the stream shows a
  background and the "Next" card between matches; with it on, the camera.

`TeamStreamView` (`packages/protocol/src/team-stream.ts`):

```json
{
    "id": "…",
    "state": "live",
    "startedAt": "2026-12-12T16:00:00.000Z",
    "endsAt": "2026-12-13T06:00:00.000Z",
    "endingSoon": false,
    "onAirMatchId": "…",
    "nextMatchId": "…",
    "showCameraBetweenMatches": false,
    "camera": { "deviceId": "…", "deviceName": "Bench iPhone", "epoch": 2, "lastSeenAt": "…" },
    "health": { "status": "good", "rung": "1080p", "backlogMs": 120, "updatedAt": "…" },
    "youtube": {
        "broadcastId": "…",
        "watchUrl": "https://youtube.com/watch?v=…",
        "channelTitle": "…",
        "channelThumbnail": null
    },
    "posterUrl": "https://customer-….cloudflarestream.com/…/thumbnails/thumbnail.jpg?height=360"
}
```

- `id` is `null` while the stream is off. `state` is `off`, `starting` (the container is coming
  up), `live` (the container's first live report) or `ending`.
- `endsAt` is 14 hours after the start. The stream ends itself then. `endingSoon` is true within
  30 minutes of `endsAt` while the stream runs.
- `onAirMatchId` and `nextMatchId` (the first match not ended, other than the on-air one) are
  match IDs, or `null`.
- `camera` is the latest phone to claim the camera, or `null`. It survives the stream ending.
- `health` is `null` unless the stream runs. `status` is `good`, `fair`, `poor` or `offline`;
  `rung` and `backlogMs` come from the camera phone's latest report. It is `offline` without a
  fresh (10 s) report from both the camera and the container, or when the container has no
  camera. It is `poor` when the output is not live, the camera is at 360p, the phone's send
  backlog is 1.5 s or more, or it is dropping video; `fair` at 540p or a 0.5 s backlog.
- `youtube` is the stream's broadcast, or `null` without one. The link does not change for
  the life of the stream.
- `posterUrl` is the `view` input's live thumbnail URL while the stream is live, else `null`.
  Temporary recordings on the `view` input are deleted automatically shortly after the stream ends
  (with the daily sweep as a backstop).

## Camera phone

One phone at a time is the team's camera: the latest to claim it. Only an adult member can
claim it, send heartbeats or upload preview frames. Approved teens may read the preview.
All these routes need a session token.

| Method | Path                                 | Body / Query                               |
| ------ | ------------------------------------ | ------------------------------------------ |
| POST   | `/v1/teams/:teamId/camera`           | `{ deviceId, deviceName }`                 |
| POST   | `/v1/teams/:teamId/camera/heartbeat` | `{ deviceId, epoch, stats? }`              |
| PUT    | `/v1/teams/:teamId/camera/frame`     | `?deviceId=…&epoch=…`, raw JPEG (`≤60 KB`) |
| GET    | `/v1/teams/:teamId/camera/frame`     | `?fps=1\|2`, optional `If-None-Match`      |

- **Claim.** Makes this phone the camera with the next `epoch` and forgets the old camera's stats.
  `deviceName` is 1–60 characters. The old camera hears `role: "moved"` on its next heartbeat.
- **Heartbeat.** Every 2 seconds while the phone is the camera. `stats` goes with it while the
  phone publishes:

    ```json
    {
        "publishingAttemptId": "<lowercase UUID, one per SRT connection>",
        "rung": "1080p",
        "thermal": "nominal",
        "rttMs": 40,
        "sendRateMbps": 6.1,
        "senderBufferMs": 120,
        "sentPackets": 1000,
        "retransmittedPackets": 3,
        "droppedPackets": 0,
        "queueDropped": 0
    }
    ```

    `rung` is `360p`, `540p`, `720p` or `1080p`; `thermal` is `nominal`, `fair`, `serious` or
    `critical`. Packet counts are cumulative for one `publishingAttemptId`. A heartbeat from a
    phone that is not the current camera changes nothing.

- **Preview frames.** Held in memory only (one frame per team, never persisted, expires after
  10 s). A team member polls `GET .../camera/frame?fps=1|2`, which opens a 10 s demand window at
  the highest requested rate and answers `200 image/jpeg` with `ETag` and `X-Frame-Age-Ms`, `304`
  when `If-None-Match` matches, or `204` when there is no fresh frame. Only while demand is active
  does `CameraState.preview` become `{ fps: 1 | 2 }`, telling the camera phone to upload JPEGs via
  `PUT .../camera/frame?deviceId=…&epoch=…` (raw bytes, at most 60 000 bytes, JPEG magic `FF D8`).
  `PUT` answers `200 { preview }`, `409 not_camera` if another phone took over, or
  `400 invalid_frame`.

`CameraState`:

```json
{
    "role": "camera",
    "movedTo": null,
    "epoch": 2,
    "publishUrl": "srt://…",
    "onAir": { "matchId": "…", "title": "Eagles vs Hawks" },
    "next": { "matchId": "…", "title": "Eagles vs Bears", "scheduledAt": null },
    "teamName": "Eagles",
    "stream": {},
    "preview": { "fps": 2 },
    "serverTime": "…"
}
```

- `role` is `camera`, or `moved` when another phone took over; `movedTo` then names that phone.
- `publishUrl` is the SRT URL of the team's persistent camera input, with its stream ID and
  passphrase. It is set only for the current camera while the stream is starting or live, so a
  phone publishes whenever it has one. It asks for 6 s of SRT latency.
- `onAir` and `next` are what the phone names its recordings and live screen after.
- `stream` is the [team stream](#team-stream).
- `preview` is `{ fps: 1 | 2 }` while a scorer phone or Apple Watch is looking, else `null`.

## Team watch page

Every team has a permanent, unlisted watch page at `https://scorebug.live/<slug>`. These routes
require no auth and always return `Cache-Control: no-store` and `X-Robots-Tag: noindex, nofollow`.

| Method | Path            | Response                                                           |
| ------ | --------------- | ------------------------------------------------------------------ |
| GET    | `/:slug`        | Server-rendered watch page (`frame-ancestors 'none'`)              |
| GET    | `/:slug/now`    | JSON polled by the page (`{ live, player, status, stage, below }`) |
| GET    | `/:slug/player` | Bare player stage HTML (embedded in the iOS app's web view)        |

- Mixed-case slugs and previous slugs from a rename 301-redirect to the team's current lowercase
  slug (old-slug redirects carry `Cache-Control: no-store`). Unknown slugs return `404` (`noindex`).
- `/:slug/now` returns `{ live, player, status, stage, below }`, where `player` is
  `{ youtube, hls, poster }` while live (else `null`), `stage` is the off-air HTML when not live,
  and `below` is the updated schedule/results HTML. The page swaps between the player and off-air
  card in place without reloading, preferring YouTube when connected and falling back to Stream HLS
  (native on Safari, `hls.js` elsewhere).

## Agent API (MCP)

AI agents (Claude, Muse or any MCP client) read and change a team's schedule through a remote
MCP server at `https://scorebug.live/mcp`: streamable HTTP, stateless, with JSON responses
(`src/worker/agent-*.ts`). The tools call the same team-object code as the app's schedule
routes, with the same validation and membership checks.

### Connecting

- A request to `/mcp` without a token gets `401` with
  `WWW-Authenticate: Bearer resource_metadata="https://scorebug.live/.well-known/oauth-protected-resource/mcp"`.
- Metadata: `/.well-known/oauth-protected-resource/mcp` (RFC 9728) and
  `/.well-known/oauth-authorization-server` (RFC 8414). The issuer is `https://scorebug.live`.
- Clients register at `POST /oauth/register` (RFC 7591), or use a client ID metadata document
  URL as their `client_id`. Public clients use PKCE (S256) and must send
  `resource=https://scorebug.live/mcp`. Tokens come from `POST /oauth/token`. The authorization
  response carries `iss` (RFC 9207).
- Scopes are `matches:read` and `matches:write`. A request that names neither gets both.
  `offline_access` is accepted. Each scope is separate: `matches:write` doesn't grant reads.
- Access tokens last an hour. A grant lasts a year, and each refresh moves its expiry to 90 days
  out. Grants, clients and tokens live in the `OAUTH_KV` namespace.

### Sign-in and consent

`GET /authorize` shows a consent page naming the app and what it may do, with "Continue with
Apple" and "Continue with Google". Sign-in finds the person who already uses that Apple or
Google account in the app. It never creates an account, so a person whose account is still
only on their iPhone links Apple or Google in the app first (Settings → AI agent says so).
Google returns through `/v1/auth/google/callback`, and Apple through `/oauth/apple/callback`.
The Apple button shows only when `APPLE_WEB_SERVICES_ID` is set.

Deleting the account revokes every agent grant.

### Tools

| Tool           | Scope           | Input                                                                                                  | Result                                                                                        |
| -------------- | --------------- | ------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------- |
| `list_teams`   | `matches:read`  |                                                                                                        | `{ teams: [{ id, name, shortName, role }] }`                                                  |
| `list_matches` | `matches:read`  | `team` (ID or exact name), `include_ended?`                                                            | `{ team, matches: [{ id, status, home, away, scheduledAt, … }] }`                             |
| `add_matches`  | `matches:write` | `team`, `tournament?`, `matches: [{ home, away, scheduledAt?, court?, order?, format? }]` (at most 50) | `{ created: [{ id, … }], skipped: [{ existingId, …, reason: 'duplicate' \| 'time_taken' }] }` |
| `update_match` | `matches:write` | `match` (ID), `home?`, `away?`, `scheduledAt?`, `court?`, `tournament?`, `format?`                     | the match                                                                                     |
| `remove_match` | `matches:write` | `match` (ID)                                                                                           | `{ removed: id }`                                                                             |

- `scheduledAt` is ISO 8601 with the venue's UTC offset, for example
  `2026-12-12T08:00:00-07:00`. A time without an offset is refused. Times come back in UTC.
- `format` is `{ bestOf: 3 | 5, pointsToWin?, decidingPointsToWin? }` over the team's latest
  rules.
- One side of each match must be the team. Names compare without case, accents, apostrophes or
  punctuation. The team's full name beats its short name, which beats a name that contains the
  full name or is contained in it, word for word. A match where neither side is the team, or
  both are equally, is refused. The team's side gets the team's colour and short name, and the
  other side gets the app's opponent colour.
- `add_matches` checks the whole call before adding anything. A timed match is skipped when the
  team already has an upcoming or active match at that instant (or an earlier one in the call):
  `duplicate` against the same opponent, else `time_taken`. An untimed match is skipped as a
  `duplicate` of an untimed one against the same opponent in the same tournament. Repeating a
  call is safe.
- `update_match` and `remove_match` work only on upcoming matches. A match on another team reads
  as not found.

## Watch link and frames

The phone mirrors the open Scorer or Camera day to the Apple Watch over WatchConnectivity
(`WatchRemote` in ScorebugCore). This is the phone-to-Watch link, not an HTTP route.

- `WatchRemote.Envelope` carries the active match `state` (nil between matches), the team `stream`
  summary (`state`, `health`, `rung`, `backlogMs`, `cameraName`, `canWatchCamera`), today's
  non-ended `matches` (`Next` first, then `Later`), `hasDay`, and `sentAt`.
- Intents from the Watch (`WatchRemote.Intent`) cover scoring (`point`, `undo`, `swapSides`,
  `confirmSetEnd`, `declineSetEnd`, `answerSwap`, `endSet`, `endMatch`), `takeOver`,
  `startMatch(matchId)`, `acknowledgeDiscarded`, `hello`, and `watchCamera`.
- The Watch sends `WatchRemote.Intent.watchCamera` (`{"type": "watchCamera"}`) at least every 5 s
  while the Stream page is visible. The phone replies to each `watchCamera` intent with the normal
  envelope, and sends frames as separate WatchConnectivity messages with no reply and no `type`
  field.
- Frame messages have the shape `["frame": Data, "frameAt": Double]`, sent at up to ~1 fps (only
  new frames are sent) for 10 s after the latest request, then the phone stops polling. `frame` is
  a JPEG of at most 60 000 bytes (about 480×270); `frameAt` is when it was captured, in seconds
  since 1970.
- Decode them with `WatchRemote.decodeFrame(_:)`, which gives `(jpeg, capturedAt)`, or nil for a
  malformed or oversized frame. The phone builds them with `WatchRemote.frameMessage(jpeg:capturedAt:)`.
- Frames only go out while the Watch is reachable and the phone has a team open. A match joined with a
  code has no camera access, so it sends none.
- When the camera goes stale or turns off, frames simply stop arriving with no "gone" signal — the
  Watch keeps its last frame and lets its age tick up.

### Watch offline state

`WatchRemote.State` (carried inside `WatchRemote.Envelope` under `scorebug.remote.v1`) also sends
the phone's offline scoring state to the Watch:

- `connection`: `"online"`, `"offline"` or `"failing"` (defaults to `"online"` when absent).
- `queuedCount`: number of local operations waiting to sync to the server (defaults to `0`).
- `discarded`: `{ title, detail, count, scoredElsewhere }` when queued offline operations were
  rejected by the server (e.g. `"Scored on another device while you were offline"` with
  `"CASCADE point ×2, Undo"`), or `null` once acknowledged.
- `note`: short status string (e.g. `"Offline · 3 to sync"`, `"Syncing · 3"`,
  `"Scored elsewhere · check iPhone"`).
- `WatchRemote.Intent.acknowledgeDiscarded` (`{"type": "acknowledgeDiscarded"}`) dismisses the
  sticky discard notice on the phone.

## Worker endpoints

The team stream container uses these. They are not public: the container reaches them only at
`http://api.internal/v1/worker/...`, an outbound intercept that forwards to its own team
object. The bearer is a fixed placeholder (`Authorization: Bearer <HOME_TOKEN>`) that every
request must carry; the intercept is the authentication. A wrong one gets `401 unauthorized`.

| Method | Path                | Body                                   | Response                |
| ------ | ------------------- | -------------------------------------- | ----------------------- |
| GET    | `/v1/worker/state`  |                                        | `{ state, serverTime }` |
| POST   | `/v1/worker/status` | `{ streamId, output, camera, frames }` | `204`                   |

- `state` is `null` unless the stream is starting or live. Otherwise it is
  `{ streamId, cameraUrl, publishUrl, scene, serverTime }`: `cameraUrl` is the camera input's
  RTMPS playback URL (`null` before the input exists), `publishUrl` the view input's RTMPS ingest
  URL with its stream key, and `scene` what to draw.
- `scene` is `{ kind: "match", revision, overlay }`, the on-air match's scorebug, or
  `{ kind: "between", showCamera, card }`. `card` is
  `{ kind: "next", title, scheduledAt, detail }` for the next match, else
  `{ kind: "team", name }`.
- `status` is `output`: `starting`, `live` or `retrying`; `camera`: `connected` or `absent`;
  `frames`: frames encoded. The worker sends it about every 2 seconds. The first `live` report
  makes a starting stream live. A report for another stream's ID is ignored.
