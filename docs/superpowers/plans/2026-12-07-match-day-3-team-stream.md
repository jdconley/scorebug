# Match Day Part 3: Schedule and Team Stream, Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A team sets up its day's matches, starts one stream that stays live all day, and scores
match after match: the scorebug swaps between matches, viewers stay on one YouTube broadcast, the
camera phone rolls its recording over to a new file in Photos at each match end, and every scoring
device shows the stream's health.

**Architecture:** The TeamObject gains a schedule (matches are `upcoming | active | ended`) and one
team stream (`off | starting | live | ending`, `onAirMatchId`) that replaces per-match media. Two
persistent Stream inputs per team: the camera phone publishes SRT to `camera:<team>`; one container
per team stream pulls it, composes the output frame itself in Node (camera or dead-time background,
scorebug or "Next" card, audio or silence) and pushes one never-interrupted RTMPS stream to
`view:<team>`. A Stream live output simulcasts `view:<team>` to the team's YouTube broadcast. The
camera phone holds a team-level camera claim, follows the stream, and rolls its recording on
`onAirMatchId` changes.

**Tech Stack:** Cloudflare Workers + Hono + Durable Objects (SQLite) + D1 + Containers + Stream
(live inputs, live outputs); Node 22 + FFmpeg + resvg in the container; Vitest (node and
workerd); SwiftUI, ScorebugCore/ScorebugMedia/ScorebugStreaming packages, XcodeGen, XCTest/XCUITest.

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md` ("Model", "Media pipeline", "Dead
time", "Camera phone and recordings", "Stream status everywhere", "Screens"; delivery item 3 without
3b). Part 1's plan (`2026-12-06-match-day-1-recordings.md`) built the save-as-you-go mirror and
auto-save to Photos this plan reuses.

## Global Constraints

- Hosted only; no legacy paths or back-compat shims. Server, container and app change together in
  one PR. Delete what the new model replaces (per-match media, broadcast commands, capture
  credentials, worker sessions/observations, the old ffmpeg pipeline, BroadcastCommandCoordinator).
- Match rules and the scorer's end-set/end-match overrides stay exactly as they are (`scoring.ts`
  and its Swift mirror are not changed).
- SRT latency stays 2 s; score delay stays 3 s (`SCORE_DELAY_MS`), now applied to every scene
  change in the container.
- Persistent inputs: Stream live inputs named `scorebug:<teamId>:camera` and
  `scorebug:<teamId>:view`, created on first use, never deleted by the sweep, deleted only when the
  team is deleted.
- Safety cap 14 h from stream start; a warning 30 min before the cap; owners can extend.
- Any team member may start a stream and take over the camera; only an owner may end, extend, or
  change "Show camera between matches".
- The container never restarts its output encoder on match or camera changes, and keeps sending
  video while the camera is absent.
- Copy is terse and plain English. Screens touched are redesigned whole (SE and Pro Max, light and
  dark) and verified with screenshots, never with a control bolted on.
- Do not build part 4 (viewing page, scorer video preview, Watch frames) or part 6 (Watch
  redesign); the Watch keeps working with the new model.
- Never commit `ios/AppUITests/DeviceDriverTests.swift`, `DeviceCheckTests.swift`, or an
  `INFOPLIST_KEY_NSLocalNetworkUsageDescription` line. Never commit device screenshots or video
  showing JD's home or minors.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Test commands (all must pass before the PR):
    - `pnpm -r typecheck && pnpm test && pnpm --filter @scorebug/control-plane test:worker && pnpm format:check`
    - `docker build -f apps/home-daemon/Dockerfile -t scorebug/home-daemon:ci . && node scripts/test-worker-container.mjs scorebug/home-daemon:ci`
    - `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core` (and
      `ScorebugMedia` → `ios/.build/media`, `ScorebugStreaming` → `ios/.build/streaming`)
    - `xcodegen generate --spec ios/Project.yml && xcodebuild test -project ios/Scorebug.xcodeproj -scheme ScorebugModelTests -destination 'platform=macOS' -derivedDataPath ios/DerivedData/Model CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`
    - `xcodebuild build -project ios/Scorebug.xcodeproj -scheme Scorebug -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath ios/DerivedData/NativeCI ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO`

## Decisions (builder's calls)

- **Upcoming → active.** `start_match` (a new match operation) or the first scoring operation on
  an upcoming match makes it active and sets `startedAt`. `start_match` on an upcoming match is
  allowed from any device with a score credential and makes that device the scorer (epoch + 1):
  starting a scheduled match is the take-over. On an active match it requires the current scorer.
  "New match now" is a create with `start: true`.
- **On air.** `onAirMatchId` lives on the team stream row and exists while the stream is off (so
  rollover and naming work for record-only). `start_match` puts its match on air. A scoring
  operation that starts an upcoming match puts it on air. A scoring operation on an active match
  puts it on air only when nothing is on air. A match that ends clears on air if it was on air.
- **Record-only is not a mode.** The camera phone records whenever its camera session runs; with
  the stream off it simply doesn't publish. On air, rollover and naming work the same. There is no
  `recordOnly` anywhere.
- **Next match** = the earliest non-ended match that is not on air, ordered by `scheduledAt` (nulls
  last), then `order`, then `createdAt`. Scorers preselect the on-air match, else next.
- **Schedule list** = every non-ended match plus matches that ended in the last 24 h.
- **Order** = `max(order) + 1` at create. `POST …/schedule/order {ids}` renumbers the given upcoming
  matches in that sequence after every other match's order. Timed matches still sort by time.
- **Default format** = the rules of the most recently created match (`defaultRules`, null before
  the first).
- **Edits:** teams, rules, `scheduledAt`, `tournament`, `court` are editable and the match deletable
  only while `upcoming` (409 `match_started` otherwise).
- **Camera credential:** the camera phone uses its member session plus a team camera claim
  `{deviceId, epoch}`. Claiming (`POST …/camera`) is the take-over: epoch + 1. A heartbeat with an
  old epoch answers `role: "moved"` with the new phone's name. Heartbeats every 2 s carry the
  phone's `StreamStatsReport` while it publishes.
- **Publish URL** is returned only to the current camera while the stream is `starting` or `live`.
- **Health** (`good | fair | poor | offline`), from the latest camera stats (≤ 10 s old) and
  container status (≤ 10 s old): `offline` when either is missing or stale, or the container has
  no camera; `poor` when the container output isn't live, the rung is 360p, the send backlog is
  ≥ 1500 ms, or dropped packets grew since the previous report; `fair` when the rung is 540p or the
  backlog ≥ 500 ms; else `good`. `health` is null while the stream is off.
- **Stream start** needs no camera and no YouTube. If the team has a YouTube channel, start creates
  one broadcast (title `<tournament of the next match> · <Team>` or `<Team> · <Mon D>`, embeddable,
  public as today) and a Stream live output from `view:<team>` to it; a YouTube failure refuses the
  start with today's codes. Without a channel the stream goes to `view:<team>` only (part 4 shows
  it).
- **Cap:** `endsAt = startedAt + 14 h`; extend sets `endsAt = max(endsAt, now) + 2 h`;
  `endingSoon` is true within 30 min of `endsAt`; the alarm ends the stream at `endsAt`.
- **Service cap:** `LIVE_STREAM_CAP` (was `LIVE_MATCH_CAP`) concurrent team streams; `live_slots`
  is keyed by stream ID.
- **Container scene when a match is on air but no camera is connected:** dead-time background with
  the scorebug (not the Next card). Audio is silence whenever the camera isn't shown with a match
  on air.
- **Container composition in Node:** decoder FFmpeg (camera RTMPS → raw yuv420p at the output
  canvas + s16le 48 kHz stereo) → Node compositor (30 fps clock, camera or dead-time frame, alpha
  blend of the overlay layer, audio or silence) → encoder FFmpeg (raw video + PCM → H.264/AAC FLV
  → RTMPS `view:<team>`). Only the decoder restarts when the camera drops; the encoder runs from
  stream start to end. The scorebug and the Next card are rendered with resvg as before and
  blended in Node (BT.709 limited range), which replaces the matroska overlay feed, decoded-PTS
  telemetry and the frame-rate cap filter.
- **Rollover:** the camera phone closes its recording when `onAirMatchId` changes from a match to
  anything else (that match ended or another went on air) and opens the next file without stopping
  the camera or SRT. A file is named after the last match that was on air during it, else
  `<Team> warmup`.

## Contracts

These are the shapes every task shares. Types live in `packages/protocol/src/`; the JSON fixtures in
`packages/protocol/fixtures/` are decoded by both the TypeScript and Swift tests.

### Matches (`matches.ts`)

```ts
export type MatchStatus = 'upcoming' | 'active' | 'ended';
export type MatchSnapshot = {
    id: string;
    createdAt: string;
    revision: number;
    teams: Teams;
    rules: MatchRules;
    score: Score;
    completedSets: SetResult[];
    status: MatchStatus;
    endReason: string | null;
    canUndo: boolean;
    scorer: { deviceId: string; epoch: number };
    scorebugStyle: ScorebugStyle;
    pendingSetEnd: { winner: Side } | null;
    scheduledAt: string | null;
    order: number;
    tournament: string | null;
    court: string | null;
    startedAt: string | null;
    endedAt: string | null;
};
// MatchOperation gains { type: 'start_match' }. MatchCredential.role is 'score' only.
// Removed: MatchSnapshot.broadcast, MatchSnapshot.output, MatchOutput, recordOnly.
```

### Team stream (`team-stream.ts`, new)

```ts
export type StreamState = 'off' | 'starting' | 'live' | 'ending';
export type StreamRung = '360p' | '540p' | '720p' | '1080p';
export type StreamHealth = {
    status: 'good' | 'fair' | 'poor' | 'offline';
    rung: StreamRung | null;
    backlogMs: number | null;
    updatedAt: string | null;
};
export type TeamCamera = {
    deviceId: string;
    deviceName: string;
    epoch: number;
    lastSeenAt: string | null;
};
export type StreamYouTube = {
    broadcastId: string;
    watchUrl: string;
    channelTitle: string;
    channelThumbnail: string | null;
};
export type TeamStreamView = {
    id: string | null;
    state: StreamState;
    startedAt: string | null;
    endsAt: string | null;
    endingSoon: boolean;
    onAirMatchId: string | null;
    nextMatchId: string | null;
    showCameraBetweenMatches: boolean;
    camera: TeamCamera | null;
    health: StreamHealth | null;
    youtube: StreamYouTube | null;
};
export type ScheduleResponse = {
    matches: MatchSnapshot[];
    stream: TeamStreamView;
    defaultRules: MatchRules | null;
    serverTime: string;
};
export type StreamStatsReport = {
    /* unchanged from today's media.ts */
};
export type CameraHeartbeat = { deviceId: string; epoch: number; stats?: StreamStatsReport };
export type CameraState = {
    role: 'camera' | 'moved';
    movedTo: string | null;
    epoch: number;
    publishUrl: string | null;
    onAir: { matchId: string; title: string } | null;
    next: { matchId: string; title: string; scheduledAt: string | null } | null;
    teamName: string;
    stream: TeamStreamView;
    serverTime: string;
};
// Container ↔ team object (through the api.internal intercept)
export type NextCard =
    | { kind: 'next'; title: string; scheduledAt: string | null; detail: string | null }
    | { kind: 'team'; name: string };
export type TeamScene =
    | { kind: 'match'; revision: number; overlay: ScorebugOverlay }
    | { kind: 'between'; showCamera: boolean; card: NextCard };
export type WorkerTeamState = {
    streamId: string;
    cameraUrl: string | null;
    publishUrl: string;
    scene: TeamScene;
    serverTime: string;
};
export type WorkerStatusReport = {
    streamId: string;
    output: 'starting' | 'live' | 'retrying';
    camera: 'connected' | 'absent';
    frames: number;
};
```

`match.title` everywhere is `"<home name> vs <away name>"`. `NextCard.detail` is
`[court, tournament].filter(Boolean).join(' · ') || null`.

### HTTP (Worker, member session unless noted)

| Route                                     | Who              | Body → response                                                                                                                                               |
| ----------------------------------------- | ---------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `GET /v1/teams/:teamId/schedule`          | member           | → `ScheduleResponse`                                                                                                                                          |
| `POST /v1/teams/:teamId/matches`          | member           | today's create + `scheduledAt?`, `tournament?`, `court?`, `start: boolean` → `201 {snapshot, credential, serverTime}`                                         |
| `PATCH /v1/teams/:teamId/matches/:id`     | member           | `{teams?, rules?, scheduledAt?, tournament?, court?}` → `{snapshot, serverTime}`; `409 match_started`                                                         |
| `DELETE /v1/teams/:teamId/matches/:id`    | member           | → 204; `409 match_started`                                                                                                                                    |
| `POST /v1/teams/:teamId/schedule/order`   | member           | `{ids: string[]}` → `ScheduleResponse`                                                                                                                        |
| `POST /v1/teams/:teamId/stream/start`     | member           | `{}` → `{stream, serverTime}`; `409 {error}` with today's refusal codes (`busy`, `youtube_*`, `stream_unavailable`, `container_unavailable`) or `stream_live` |
| `POST /v1/teams/:teamId/stream/end`       | owner            | → `{stream, serverTime}`                                                                                                                                      |
| `POST /v1/teams/:teamId/stream/extend`    | owner            | → `{stream, serverTime}`; `409 stream_off`                                                                                                                    |
| `PATCH /v1/teams/:teamId/stream`          | owner            | `{showCameraBetweenMatches: boolean}` → `{stream, serverTime}`                                                                                                |
| `POST /v1/teams/:teamId/camera`           | member           | `{deviceId, deviceName}` → `CameraState` (take-over)                                                                                                          |
| `POST /v1/teams/:teamId/camera/heartbeat` | member           | `CameraHeartbeat` → `CameraState`                                                                                                                             |
| `GET /v1/matches/:id`, command outcomes   | match credential | gain top-level `stream: TeamStreamView` (replaces `youtube`)                                                                                                  |
| `GET /v1/worker/state`                    | container        | → `{state: WorkerTeamState \| null, serverTime}`                                                                                                              |
| `POST /v1/worker/status`                  | container        | `WorkerStatusReport` → 204                                                                                                                                    |

Removed: `GET …/matches/active`, `/v1/matches/:id/media/*`, `/v1/worker/{sessions,observations,snapshot,connection}`.

### Dead-time background (the part 3b seam)

`apps/home-daemon/src/media/dead-time.ts`:

```ts
export type DeadTimeContext = {
    width: number;
    height: number;
    fps: number;
    /** Frames since this dead-time period began (0 on its first frame). */
    frame: number;
    /** Where the Next card sits this frame, to draw around it; null when no card. */
    card: PixelRect | null;
};
/** Fills `out` (width*height*3/2 bytes, yuv420p planar, BT.709 limited range) with one frame. */
export type DeadTimeBackground = (context: DeadTimeContext, out: Buffer) => void;
export function deadTimeBackground(size: {
    width: number;
    height: number;
    fps: number;
}): DeadTimeBackground;
```

The compositor calls the returned function once per output frame whenever the camera is not shown
(no match on air and "Show camera between matches" off, or no camera connected). A new dead-time
period starts `frame` at 0 again. Part 3 ships a placeholder; part 3b replaces only this file's
body (and adds `src/media/screensaver/` if it wants).

## Review Focus

1. **Camera drops or is swapped mid-match** → output keeps running at 30 fps with the dead-time
   background and the scorebug; the encoder process is never restarted. (Task 6
   `camera loss keeps the encoder running`.)
2. **Two phones claim the camera within a second** → the later claim wins, the earlier phone's next
   heartbeat answers `moved` with the later phone's name, and only the later phone gets a publish
   URL. (Task 4 `a second claim moves the camera`.)
3. **A match is started while another is still active and on air** → the started match goes on air,
   the old one stays active and off air, and the next-match pointer skips the on-air match. (Task 1
   `starting a second match takes the air`.)
4. **Stream left running overnight** → `endingSoon` at 13.5 h, ended at 14 h by the alarm with the
   broadcast completed and the live output removed; persistent inputs remain. (Task 3
   `the cap ends a forgotten stream`.)
5. **End match arrives while the camera phone is offline for a minute** → on reconnect the phone
   sees `onAirMatchId` changed and rolls over then, naming the closed file after the ended match.
   (Task 10 `late on-air change still rolls over with the old match's name`.)

---

## Server

### Task 1: The schedule in the match store

**Files:**

- Modify: `packages/protocol/src/matches.ts`, `packages/protocol/src/setup.ts` (drop `MatchOutput`,
  `WorkerOutputAssignment`), `packages/protocol/src/index.ts`, `packages/protocol/fixtures/match-v1.json`
- Modify: `apps/control-plane/src/matches-store.ts`, `apps/control-plane/src/routes/matches.ts`
- Delete: `apps/control-plane/src/{media-store,media-state,media-lifecycle,worker-observations}.ts`,
  `apps/control-plane/src/routes/media.ts`, `packages/protocol/src/worker-status.ts`, the
  broadcast/recording/publish types in `packages/protocol/src/media.ts` (move `StreamStatsReport`
  to the new `team-stream.ts`; Task 3 fills in the rest of that file),
  `packages/protocol/fixtures/{media-v1,worker-status-v1}.json`, and their tests under
  `apps/control-plane/test/` (`media-*.test.ts`, `worker-observations.test.ts`,
  `worker-status-contract.test.ts`)
- Test: `apps/control-plane/test/matches-store.test.ts`, `apps/control-plane/test/matches-routes.test.ts`,
  `scripts/test/contracts.test.mjs`

**Interfaces:**

- Produces (`MatchStore`):
    - `create(input: CreateMatch): MatchSnapshot` where `CreateMatch` gains `start: boolean`,
      `scheduledAt?: string | null`, `tournament?: string | null`, `court?: string | null`, and
      loses `recordOnly`.
    - `update(id: string, change: MatchEdit): MatchSnapshot` — `MatchEdit = Partial<{teams, rules, scheduledAt, tournament, court}>`;
      throws `MatchStoreError('match_started')` unless upcoming.
    - `remove(id: string): void` — upcoming only; deletes its credentials, invites and commands.
    - `reorder(ids: string[]): void` — `invalid_order` unless every id is an upcoming match.
    - `schedule(now: number): MatchSnapshot[]` — non-ended plus ended in the last 24 h, non-ended
      first in next order, ended newest first.
    - `nextMatch(excluding: string | null): MatchSnapshot | undefined`.
    - `defaultRules(): MatchRules | null`.
    - `MatchStoreOptions.onApplied?: (change: { match: MatchSnapshot; operation: MatchOperation; started: boolean; ended: boolean }) => void`,
      called inside the command transaction after an accepted operation (and after a `start: true`
      create with `operation: { type: 'start_match' }`).
    - `active()` and the `one_active_match` index are gone.
- Produces (routes, mounted at `/v1/matches` inside the team object): `POST /` (create),
  `PATCH /:id`, `DELETE /:id`, `POST /order` (`{ids}`), `GET /schedule` (matches + `defaultRules`;
  Task 3 adds `stream`). `/:id/join` takes `{deviceId}` (role is always `score`).

- [ ] **Step 1: Write the failing tests** in `matches-store.test.ts`:

```ts
it('creates upcoming matches in order and starts one now', () => {
    const a = store.create({
        ...creation('a'),
        start: false,
        scheduledAt: '2026-12-07T17:00:00.000Z',
        court: 'Court 3',
    });
    const b = store.create({ ...creation('b'), start: false });
    const c = store.create({ ...creation('c'), start: true });
    expect([a.status, b.status, c.status]).toEqual(['upcoming', 'upcoming', 'active']);
    expect([a.order, b.order, c.order]).toEqual([1, 2, 3]);
    expect(c.startedAt).not.toBeNull();
    expect(store.nextMatch(null)?.id).toBe('a'); // timed first
    expect(store.nextMatch('a')?.id).toBe('b');
});
it('several matches may be active at once', () => {
    /* start a and c; both active; no throw */
});
it('the first point starts an upcoming match', () => {
    // award_point on upcoming b → accepted, status 'active', startedAt set, onApplied.started true
});
it('start_match from another device takes the scorer seat of an upcoming match', () => {
    // device 'phone-2' with a score credential sends start_match (scorerEpoch 1) → scorer {phone-2, 2}
});
it('start_match on an active match needs the scorer', () => {
    /* other device → 'scorer_changed' */
});
it('starting a second match takes the air', () => {
    // onApplied receives start_match for b while a is active: started true; a stays active
});
it('edits, reorders and deletes only upcoming matches', () => {
    // update(b, {court: '2'}) ok; update(c) → 'match_started'; remove(c) → 'match_started';
    // reorder(['b','a']) → nextMatch(null) still 'a' (timed), b.order > a.order of untimed peers
});
it('schedule keeps today: non-ended plus ended in the last 24 h', () => {
    /* end c; advance clock 25 h → gone */
});
it('the default format is the last created match’s rules', () => {
    /* null, then rules of latest create */
});
it('migrates a version 5 database', () => {
    // seed a v5 row (status 'active', broadcast/output fields, one_active_match index) through the
    // raw SqlDb, open MatchStore → snapshot has status 'active', startedAt = createdAt, order 1,
    // no broadcast/output keys; a second active match can be created
});
```

`matches-routes.test.ts` gets: create with `start:false` → 201 status `upcoming`; `PATCH` an active
match → 409 `match_started`; `DELETE` upcoming → 204 then `GET /:id` 404; `POST /order` with an
active id → 409 `invalid_order`; `POST /:id/join {deviceId, role:'capture'}` → 400.

- [ ] **Step 2: Run them and confirm they fail**

Run: `pnpm --filter @scorebug/control-plane test -- matches`
Expected: FAIL (`start`, `update`, `schedule` … don't exist).

- [ ] **Step 3: Implement**

`SCHEMA_VERSION = 6`. The v5→v6 step (inside the constructor's transaction, when the stored version
is below 6): `DROP INDEX IF EXISTS one_active_match`, drop the `recordings`, `media_broadcasts` and
`media_commands` tables, and rewrite every `matches.data` row: delete `broadcast` and `output`, set
`startedAt = createdAt`, `endedAt` (the last command's time for ended rows, else null), `order` =
rowid order from 1, `scheduledAt/tournament/court = null`. Stored rows keep a `startedAt`/`endedAt`;
`status` is derived (`ended` if scoring ended, else `active` if `startedAt`, else `upcoming`) and
written to the `status` column. Default rules live in `schema_meta` under `default_rules`.
`tournament` and `court` are trimmed, 1–80 characters or null; `scheduledAt` is an ISO datetime
with offset or null.

Delete the per-match media modules listed above and every import of them; remove the `capture`
role. The worker side (`team-object.ts`, `hosted-media.ts`, `routes/media.ts` users) will not
typecheck until Task 3; the node tests must pass now.

- [ ] **Step 4: Run the tests and confirm they pass**

Run: `pnpm --filter @scorebug/control-plane test && node --test scripts/test/contracts.test.mjs`
Expected: PASS.

- [ ] **Step 5: Commit** — `Matches: a schedule (upcoming, active, ended) replaces the one active match`.

### Task 2: Persistent Stream inputs, live outputs, embeddable broadcasts

**Files:**

- Modify: `apps/control-plane/src/worker/stream.ts`, `apps/control-plane/src/worker/youtube.ts`,
  `apps/control-plane/src/worker/sweep.ts`, `apps/control-plane/src/worker/channels.ts`
  (slots by stream ID), `apps/control-plane/src/worker/env.ts`, `apps/control-plane/wrangler.jsonc`
  (`LIVE_STREAM_CAP` replaces `LIVE_MATCH_CAP`; comments say team stream)
- Create: `apps/control-plane/migrations/0006_team_stream.sql`
- Modify: `apps/control-plane/test-worker/fake-media.ts`
- Test: `apps/control-plane/test-worker/stream.test.ts`, `apps/control-plane/test-worker/migrations.test.ts`

**Interfaces:**

- Produces (`stream.ts`):
    - `export type InputKind = 'camera' | 'view'`; `teamInputName(teamId, kind) => 'scorebug:<teamId>:<kind>'`;
      `parseInputName(name) => { teamId: string; kind: InputKind | null } | null` (`kind` null for
      any other suffix, e.g. a leftover per-match input).
    - `LiveInput` = `{ uid, publishUrl /* SRT, for the phone */, readUrl /* RTMPS playback */, ingestUrl /* RTMPS publish with key, for the container */ }`.
    - `StreamApi` gains `input(uid): Promise<LiveInput | null>`,
      `addOutput(inputUid: string, url: string, streamKey: string): Promise<string /* output uid */>`,
      `deleteOutput(inputUid: string, outputUid: string): Promise<void>` (missing is fine).
- Produces (`youtube.ts`): `LiveStreamInfo` = `{ id, ingestUrl, rtmpsUrl, streamKey }`
  (`rtmpsUrl` = `rtmpsIngestionAddress`, `streamKey` = `streamName`); `createBroadcast` sends
  `contentDetails.enableEmbed: true`.
- Produces (`channels.ts`): `claimSlot(streamId, teamId, cap)`, `releaseSlot(streamId)`.
- Migration `0006_team_stream.sql`: `DROP TABLE live_slots; CREATE TABLE live_slots(stream_id TEXT PRIMARY KEY, team_id TEXT NOT NULL, claimed_at INTEGER NOT NULL, renewed_at INTEGER NOT NULL);`

- [ ] **Step 1: Write the failing tests** in `stream.test.ts` (it drives `realStream` with a fake
      `fetch`):

```ts
it('adds a live output to YouTube and removes it', async () => {
    // addOutput('in1', 'rtmps://a.rtmps.youtube.com/live2', 'key-1') → POST
    //   …/stream/live_inputs/in1/outputs  body {url, streamKey, enabled: true} → returns result.uid
    // deleteOutput('in1', 'out1') → DELETE …/live_inputs/in1/outputs/out1; a 404 resolves
});
it('reads an input with its container ingest URL', async () => {
    // input('in1') maps rtmps {url:'rtmps://live.cloudflare.com:443/live/', streamKey:'k'} →
    //   ingestUrl 'rtmps://live.cloudflare.com:443/live/k'
});
it('names persistent inputs per team and kind', () => {
    expect(teamInputName('t1', 'camera')).toBe('scorebug:t1:camera');
    expect(parseInputName('scorebug:t1:view')).toEqual({ teamId: 't1', kind: 'view' });
    expect(parseInputName('scorebug:t1:game-9')).toEqual({ teamId: 't1', kind: null });
});
it('the sweep keeps persistent inputs and deletes leftovers', async () => {
    // fakes list camera+view inputs for t1 and an old 'scorebug:t1:game-9' input (2 h old);
    // the team object's sweep reports the camera and view uids → only game-9 is deleted
});
```

`migrations.test.ts`: after all migrations, `live_slots` has `stream_id` and no `game_id`.

- [ ] **Step 2: Run them and confirm they fail** — `pnpm --filter @scorebug/control-plane test:worker -- stream migrations` → FAIL.

- [ ] **Step 3: Implement.** `createInput` also maps `rtmps` (`url` + `streamKey`) into
      `ingestUrl`. Live output calls use `…/live_inputs/{uid}/outputs`. The sweep visits teams from
      `live_slots`, recent `match_index` rows and input names; a team's `sweep()` returns the uids to
      keep (Task 3 makes those the persistent inputs). Update `FakeStream` in `fake-media.ts`:
      `inputs` map with `connected` flags, `outputs: Map<inputUid, {uid,url,streamKey}[]>`, the new
      methods, and `calls` entries `addOutput`/`deleteOutput`.

- [ ] **Step 4: Run the tests and confirm they pass** (same command).

- [ ] **Step 5: Commit** — `Stream: persistent team inputs and live outputs; embeddable broadcasts`.

### Task 3: The team stream in the team object

**Files:**

- Create: `apps/control-plane/src/worker/team-stream.ts` (replaces `hosted-media.ts`, deleted)
- Create: `packages/protocol/src/team-stream.ts` (the Contracts types)
- Modify: `apps/control-plane/src/worker/team-object.ts`, `apps/control-plane/src/worker/match-forwarding.ts`,
  `apps/control-plane/src/worker/sweep.ts`, `apps/control-plane/src/worker/media-adapters.ts`
  (`MatchContainer` → `StreamContainer`), `apps/control-plane/src/routes/matches.ts`
  (`GET /schedule` adds `stream`)
- Test: `apps/control-plane/test-worker/team-stream.test.ts` (replaces `go-live.test.ts`, deleted),
  `apps/control-plane/test-worker/matches.test.ts`

**Interfaces:**

- Consumes: Task 1's `MatchStore` (`onApplied`, `nextMatch`, `schedule`), Task 2's `StreamApi`,
  `YouTubeApi`, `Channels.claimSlot`.
- Produces (`TeamStream`, constructed like `HostedMedia` was):
    - `view(): TeamStreamView`
    - `start(timeZone: string | null): Promise<{ ok: true } | { ok: false; error: StartRefusal }>`
      where `StartRefusal = 'stream_live' | 'busy' | 'container_unavailable' | 'stream_unavailable' | 'youtube_needs_reconnect' | 'youtube_live_disabled' | 'youtube_unavailable'`
    - `end(reason: 'owner' | 'time_limit' | 'team_deleted'): Promise<void>`, `extend(): void`
      (throws `stream_off`), `setShowCamera(on: boolean): void`
    - `applyMatchChange(change)` — the on-air rules from Decisions; wired as the store's `onApplied`
    - `alarm()`, `sweep(): Promise<{ inputs: string[] }>`, `releaseConnections(ids)`, `erase()`
      (ends the stream and deletes both persistent inputs)
    - `ensureInputs(): Promise<{ camera: LiveInput; view: LiveInput }>` (created on first use,
      kept in the row)
    - Constants: `MAX_STREAM_MS = 14 * 60 * 60 * 1000`, `WARNING_MS = 30 * 60 * 1000`,
      `EXTEND_MS = 2 * 60 * 60 * 1000`, `ALARM_MS = 30 * 1000`, `CONTAINER_TIMEOUT_MS = 5 * 60 * 1000`.
- Produces (Worker): `teamStreamRoutes()` mounted before `/v1/teams`, forwarding
  `/v1/teams/:teamId/{schedule,schedule/order,stream,stream/*,camera,camera/*}` and the match
  `PATCH`/`DELETE` to the team object with `x-scorebug-role: owner|member` set by the Worker
  (stripped from clients); the object answers `403 owner_required` for owner routes otherwise.
  `DELETE` of a match also deletes its `match_index` and `match_codes` rows on 204.
  `GET /v1/matches/:id` and command outcomes carry `stream: TeamStreamView`.

Row: one JSON document in table `team_stream(id INTEGER PRIMARY KEY CHECK(id=1), data TEXT)`
holding `{ streamId, state, startedAt, endsAt, onAirMatchId, showCamera, teamName, inputs: {camera, view}, broadcast, outputUid, container: 'stopped'|'running', camera, stats, previousDropped, workerStatus }`.

- [ ] **Step 1: Write the failing tests** in `team-stream.test.ts` (fakes from `fake-media.ts`,
      `runDurableObjectAlarm` for the alarm, a fake container that records `start`/`destroy`/`renew`):

```ts
it('any member starts the stream; the container and YouTube follow', async () => {
    // liveReadyTeam(); a member (not owner) POST /stream/start → 200, stream.state 'starting',
    // fakes: one broadcast created with enableEmbed, bound; addOutput(view uid, rtmpsUrl, streamKey);
    // container.start called once; second start → 409 stream_live
});
it('without a YouTube channel the stream still starts', async () => {
    /* youtube null, no addOutput */
});
it('a YouTube failure refuses the start and leaves nothing running', async () => {
    // revoked refresh token → 409 youtube_needs_reconnect; no container, no slot, state 'off'
});
it('only an owner ends, extends or changes the camera setting', async () => {
    // member → 403 owner_required for /stream/end, /stream/extend, PATCH /stream
});
it('ending completes the broadcast, removes the output and keeps the inputs', async () => {
    // owner /stream/end → state 'off'; broadcast 'complete'; deleteOutput called; container destroyed;
    // slot released; persistent inputs still in fakes.stream.inputs
});
it('the cap ends a forgotten stream', async () => {
    // start; clock +13.5 h + alarm → endingSoon true; /stream/extend → endsAt +2 h, endingSoon false;
    // clock past endsAt + alarm → state 'off', broadcast complete
});
it('start match and the first point put a match on air; match end clears it', async () => {
    // create upcoming a, b; start_match a → onAirMatchId a, nextMatchId b; end_match a → onAir null;
    // award_point on upcoming b → onAir b
});
it('match reads carry the team stream', async () => {
    /* GET /v1/matches/:id → body.stream.state */
});
it('deleting the team ends the stream and deletes both inputs', async () => {
    /* erase */
});
it('the alarm restarts a crashed container while live', async () => {
    /* running=false → start again */
});
```

`matches.test.ts`: `GET /v1/teams/:t/schedule` lists upcoming and active matches with `stream`
and `defaultRules`; `DELETE` removes the `match_index` row; `GET …/matches/active` → 404.

- [ ] **Step 2: Run them and confirm they fail** — `pnpm --filter @scorebug/control-plane test:worker` → FAIL.

- [ ] **Step 3: Implement.** Start: refuse `stream_live` unless `off`; `ensureInputs()`; if the team
      has a channel, create and bind a broadcast (`broadcastTitle(teamName, nextMatch?.tournament,
timeZone, now)`, see Decisions) then `addOutput(view.uid, stream.rtmpsUrl, stream.streamKey)`;
      claim a slot (`busy`); new `streamId` (UUID), `state 'starting'`, `startedAt`, `endsAt`; start
      the container with today's env minus the per-match tuning that no longer applies
      (`CONTROL_PLANE_URL`, `HOME_TOKEN`, `VIDEO_PROFILE`, `SCORE_DELAY_MS`, `LOG_LEVEL`); set the
      alarm. Any refusal undoes what it created (output, broadcast, slot). The team name comes from
      D1 (`SELECT name FROM teams WHERE id=?`) at start and is kept in the row. `ending` is the state
      while `end` runs. The alarm: renew container and slot while `starting|live`, restart a stopped
      container, end at `endsAt`, reschedule every 30 s while not off.

- [ ] **Step 4: Run the tests and confirm they pass** — `pnpm --filter @scorebug/control-plane test:worker && pnpm -r typecheck`.

- [ ] **Step 5: Commit** — `Team stream: one stream per team, all day, with a 14-hour cap`.

### Task 4: Camera claim, heartbeats, health and the container API

**Files:**

- Create: `apps/control-plane/src/stream-health.ts` (pure)
- Modify: `apps/control-plane/src/worker/team-stream.ts`, `apps/control-plane/src/worker/team-object.ts`
- Create: `packages/protocol/fixtures/team-stream-v1.json` (`schedule`, `cameraState`,
  `workerState` examples)
- Modify: `packages/protocol/src/scorebug.ts` (move `scorebugOverlay(match)` here from
  `apps/home-daemon/src/scorebug/state.ts`; the server builds the overlay)
- Test: `apps/control-plane/test/stream-health.test.ts`, `apps/control-plane/test-worker/camera.test.ts`,
  `scripts/test/contracts.test.mjs`

**Interfaces:**

- Produces:
    - `streamHealth(input: { stats: { report: StreamStatsReport; at: number } | null; previousDropped: number | null; worker: { report: WorkerStatusReport; at: number } | null; now: number }): StreamHealth`
    - `TeamStream.claimCamera(deviceId, deviceName): CameraState`,
      `TeamStream.heartbeat(body: CameraHeartbeat): CameraState`,
      `TeamStream.workerState(): WorkerTeamState | null` (null unless `starting|live`),
      `TeamStream.workerStatus(report: WorkerStatusReport): void` (ignored unless `streamId`
      matches; the first `output: 'live'` moves `starting` → `live`).
    - Worker routes inside the object: `GET /v1/worker/state`, `POST /v1/worker/status`
      (replacing `workerRoutes`; bearer is still `WORKER_TOKEN`).
    - `stream_stats` log line kept: `{event:'stream_stats', teamId, streamId, deviceId, ...report}`.

- [ ] **Step 1: Write the failing tests.** `stream-health.test.ts`:

```ts
const stats = (over = {}) => ({ report: { ...base, rung: '1080p', senderBufferMs: 100, droppedPackets: 0, ...over }, at: now - 1000 });
const worker = (over = {}) => ({ report: { streamId: 's', output: 'live', camera: 'connected', frames: 9, ...over }, at: now - 1000 });
it('is good on a clean 1080p stream', () => expect(streamHealth({ stats: stats(), previousDropped: 0, worker: worker(), now }).status).toBe('good'));
it('is fair at 540p or a 500 ms backlog', ...);        // rung '540p' → fair; senderBufferMs 500 → fair
it('is poor at 360p, 1500 ms, new drops, or no output', ...); // each → poor
it('is offline without fresh stats or camera at the container', ...); // stats at now-11000 → offline; camera 'absent' → offline; worker null → offline
it('reports rung, backlog and the newest report time', ...);  // rung '1080p', backlogMs 100, updatedAt ISO of stats.at
```

`camera.test.ts`:

```ts
it('a second claim moves the camera', async () => {
    // phone A claims (epoch 1), phone B claims (epoch 2); A heartbeat {epoch 1} → role 'moved',
    // movedTo 'B phone', publishUrl null; B heartbeat → role 'camera'
});
it('the camera gets a publish URL only while the stream runs', async () => {
    // off → publishUrl null; after /stream/start → srt:// URL of camera:<team>
});
it('heartbeat stats feed health on match reads and the schedule', async () => {
    // heartbeat with stats + worker status live/connected → schedule.stream.health.status 'good'
});
it('the camera hears on-air and next matches by title', async () => {
    /* onAir.title 'Spikers vs Diggers' */
});
it('the container reads its scene', async () => {
    // via TeamObject.workerApi: off → state null; live with nothing on air → scene between with
    // card {kind:'next', title, scheduledAt, detail:'Court 3'}; nothing upcoming → card {kind:'team', name};
    // start_match → scene {kind:'match', overlay.teams.home.name 'Spikers'}; cameraUrl rtmps playback;
    // publishUrl = view ingestUrl; showCamera follows PATCH /stream
});
it('the first live report makes the stream live', async () => {
    /* starting → live */
});
```

- [ ] **Step 2: Run them and confirm they fail** —
      `pnpm --filter @scorebug/control-plane test -- stream-health && pnpm --filter @scorebug/control-plane test:worker -- camera` → FAIL.

- [ ] **Step 3: Implement** per the Decisions (Health, Camera credential, Publish URL). The
      heartbeat stores `stats` with its receipt time and `previousDropped`, updates
      `camera.lastSeenAt`, logs `stream_stats`. `deviceName` is trimmed, 1–60 characters.

- [ ] **Step 4: Run the tests and confirm they pass** — `pnpm test && pnpm --filter @scorebug/control-plane test:worker && pnpm -r typecheck`.

- [ ] **Step 5: Commit** — `Team stream: camera take-over, heartbeats, health, and the container's scene`.

## Container

The container's new code lives in `apps/home-daemon/src/media/`. Output canvas and pacing come from
`VIDEO_PROFILE` (`1080p30`: 1920×1080 at 30 fps, 6000 kbps). Frames are yuv420p planar, BT.709
limited range, `width*height*3/2` bytes; audio is s16le, 48 kHz, stereo, 1600 frames (6400 bytes)
per video frame at 30 fps.

### Task 5: Overlay layer, Next card and scene plan

**Files:**

- Create: `apps/home-daemon/src/media/overlay-layer.ts`, `apps/home-daemon/src/media/next-card.ts`,
  `apps/home-daemon/src/media/scene.ts`, `apps/home-daemon/src/media/delay.ts`
- Modify: `apps/home-daemon/src/scorebug/layout.ts` (keep `buildScorebugSvg`, `fitText`,
  `escapeXml`, `contrastText`; drop `overlayRegions`/`packRegions`), `apps/home-daemon/src/scorebug/render.ts`
  (add `renderSvgRgba(svg: string, size): Promise<Buffer>` straight RGBA; keep `demultiply`)
- Test: `apps/home-daemon/test/media-overlay-layer.test.ts`, `media-next-card.test.ts`,
  `media-scene.test.ts`, `media-delay.test.ts`

**Interfaces:**

- Produces:
    - `type OverlayLayer = { bounds: PixelRect | null; y: Uint8Array; u: Uint8Array; v: Uint8Array; alpha: Uint8Array; chromaAlpha: Uint8Array }`
      (planes cover only `bounds`, even-aligned).
    - `overlayLayer(rgba: Buffer, size: OverlaySize): OverlayLayer` — straight RGBA → BT.709
      limited-range YUVA over the tight bounds of non-zero alpha.
    - `blend(frame: Buffer, size: OverlaySize, layer: OverlayLayer): void` — in place.
    - `nextCardSvg(card: NextCard, now: number, size: OverlaySize): { svg: string; rect: PixelRect }`
      and `cardLines(card: NextCard, now: number): { eyebrow: string; title: string; detail: string | null }`.
    - `type FramePlan = { background: 'camera' | 'dead'; audio: 'camera' | 'silence'; overlay: { kind: 'scorebug'; overlay: ScorebugOverlay } | { kind: 'card'; card: NextCard } }`
    - `planFrame(scene: TeamScene, cameraConnected: boolean): FramePlan`
    - `class Delayed<T> { constructor(delayMs: number, now: () => number); push(value: T, key: string): void; current(): T | undefined }`
      — a value becomes current `delayMs` after it was pushed; pushing the same `key` again is a
      no-op; the first value is current immediately.

- [ ] **Step 1: Write the failing tests**

```ts
// media-scene.test.ts
const match = { kind: 'match', revision: 3, overlay } as const;
const between = (showCamera: boolean) => ({ kind: 'between', showCamera, card: { kind: 'team', name: 'Eagles' } }) as const;
it('shows camera, sound and scorebug for the match on air', () =>
  expect(planFrame(match, true)).toEqual({ background: 'camera', audio: 'camera', overlay: { kind: 'scorebug', overlay } }));
it('keeps the scorebug over dead time when the camera is gone', () =>
  expect(planFrame(match, false)).toMatchObject({ background: 'dead', audio: 'silence', overlay: { kind: 'scorebug' } }));
it('mutes and hides the camera between matches by default', () =>
  expect(planFrame(between(false), true)).toMatchObject({ background: 'dead', audio: 'silence', overlay: { kind: 'card' } }));
it('shows the muted camera between matches when asked', () =>
  expect(planFrame(between(true), true)).toMatchObject({ background: 'camera', audio: 'silence' }));
it('falls back to dead time when asked but no camera', () =>
  expect(planFrame(between(true), false).background).toBe('dead'));

// media-next-card.test.ts — now = 2026-12-07T16:35:00Z
it('counts down to a scheduled start', () =>
  expect(cardLines({ kind: 'next', title: 'Eagles vs Hawks', scheduledAt: '2026-12-07T17:00:00Z', detail: 'Court 3' }, now))
    .toEqual({ eyebrow: 'Next · in 25 min', title: 'Eagles vs Hawks', detail: 'Court 3' }));
it('says Next when unscheduled or overdue', ...);  // scheduledAt null → 'Next'; past → 'Next'
it('uses hours past an hour', ...);                 // 17:50 → 'Next · in 1 h 15 min'
it('shows the team name when nothing is next', () =>
  expect(cardLines({ kind: 'team', name: 'Eagles' }, now)).toEqual({ eyebrow: 'Scorebug', title: 'Eagles', detail: null }));

// media-overlay-layer.test.ts
it('blends an opaque white box exactly and leaves the rest', ...);   // 16x16 frame Y=16; 4x4 white at (4,4) → Y 235 inside, 16 outside
it('half alpha mixes halfway', ...);                                  // alpha 128 over Y 16 with white → Y ≈ 126 ±1
it('has no bounds for a transparent image', ...);
// media-delay.test.ts
it('holds a change for the delay and shows the first value at once', ...);
```

- [ ] **Step 2: Run them and confirm they fail** — `pnpm --filter @scorebug/home-daemon test -- media-` → FAIL.

- [ ] **Step 3: Implement.** The card is a rounded dark panel (#0B0D10 at 85%) centered in the
      lower third, Barlow Condensed (the bundled fonts), eyebrow in the team-neutral accent `#E5372C`
      only for "Next", title fit with `fitText`, detail muted; drawn from `nextCardSvg` at the output
      size. Minutes round up; "in 1 h", "in 1 h 15 min".

- [ ] **Step 4: Run the tests and confirm they pass** (same command).

- [ ] **Step 5: Commit** — `Container: scene plan, Next card and overlay blending`.

### Task 6: Media engine (camera source, encoder, compositor, dead-time seam)

**Files:**

- Create: `apps/home-daemon/src/media/camera-source.ts`, `apps/home-daemon/src/media/encoder.ts`,
  `apps/home-daemon/src/media/compositor.ts`, `apps/home-daemon/src/media/dead-time.ts`,
  `apps/home-daemon/src/media/process.ts` (spawn FFmpeg with stop → SIGTERM → SIGKILL after 2 s;
  never log argv, which holds stream keys)
- Test: `apps/home-daemon/test/media-camera-source.test.ts`, `media-encoder.test.ts`,
  `media-compositor.test.ts`, `media-dead-time.test.ts`

**Interfaces:**

- Consumes: Task 5 (`planFrame`, `OverlayLayer`, `blend`).
- Produces:
    - `buildDecoderArgs({ url, width, height, fps }): string[]` — `-rw_timeout 4000000`, fast probe
      (`-probesize 2000000 -analyzeduration 2500000`), `-i url`, video `-vf scale=W:H:force_original_aspect_ratio=decrease,pad=W:H:(ow-iw)/2:(oh-ih)/2,fps=FPS,format=yuv420p` (out_color_matrix bt709, tv range) `-f rawvideo pipe:1`, audio `-ac 2 -ar 48000 -f s16le pipe:3`.
    - `class CameraSource` — `constructor({ url: () => string | null; size; spawn?; now? })`;
      `start()`, `stop()`; `latestFrame(): Buffer | null` (null when no frame within 1 s);
      `takeAudio(bytes: number): Buffer` (zero-filled when short; drops anything beyond 500 ms
      buffered); `connected: boolean`. Restarts the decoder 1 s after it exits, and immediately
      when `url()` changes.
    - `buildEncoderArgs({ publishUrl, width, height, fps, bitrateKbps }): string[]` — rawvideo
      `-f rawvideo -pix_fmt yuv420p -s WxH -r FPS -i pipe:0`, `-f s16le -ar 48000 -ac 2 -i pipe:3`,
      `libx264 -preset veryfast -tune zerolatency -b:v Nk -maxrate Nk -bufsize 2Nk -g 2*FPS -pix_fmt yuv420p`
      tagged bt709, `aac 128k 44100`, `-f flv publishUrl`.
    - `class Encoder` — `start()`, `stop()`, `write(frame: Buffer, audio: Buffer): void` (drops the
      frame when more than 1 s is queued), `state: 'starting' | 'live' | 'retrying'`,
      `frames: number` (from `-progress pipe:1`). Restarts 2 s after an exit; a stall of 15 s
      without progress kills and restarts it.
    - `class Compositor` — `constructor({ size, fps, camera, encoder, background: DeadTimeBackground, plan: () => FramePlan, layer: () => OverlayLayer, cardRect: () => PixelRect | null, now? , schedule? })`,
      `start()`, `stop()`; every tick writes exactly the frames due since start (catching up at
      most 5 at once), each with 6400 bytes of audio (camera when `plan.audio === 'camera'`, else
      zeros).
    - `deadTimeBackground(size)` per Contracts: placeholder is a slow vertical gradient from
      `#10141A` to `#05070A` with a soft vignette, precomputed once and copied each frame.

- [ ] **Step 1: Write the failing tests**

```ts
// media-compositor.test.ts (fake clock, fake camera/encoder, 64x36 at 30 fps)
it('writes 30 frames a second with 6400 bytes of audio each', ...);
it('uses the dead-time background and silence between matches', ...);
it('starts a dead-time period at frame 0 each time', ...);   // background sees frame 0,1,2 then camera, then 0 again
it('never writes the camera while it is disconnected', ...);
// media-camera-source.test.ts (real ffmpeg, lavfi testsrc+sine written to a temp .flv as the url)
it('delivers whole frames and audio from a real decoder', ...);   // latestFrame().length === 64*36*1.5
it('reports disconnected within a second of the source ending', ...);
// media-encoder.test.ts (real ffmpeg; publishUrl = temp .flv path)
it('encodes written frames to H.264 and AAC', ...);               // ffprobe: h264 64x36, aac
// review focus 1
it('camera loss keeps the encoder running', async () => {
  // real CameraSource on a 2 s clip + real Encoder to a file + Compositor for 4 s:
  // the encoder process pid never changes, encoder.frames ≥ 100, output duration ≥ 3.5 s
});
// media-dead-time.test.ts
it('fills a full yuv420p frame', ...);  // length W*H*1.5, luma within 16..235
```

- [ ] **Step 2: Run them and confirm they fail** — `pnpm --filter @scorebug/home-daemon test -- media-` → FAIL.

- [ ] **Step 3: Implement** per the interfaces. Frame assembly reads stdout into one reusable
      buffer per frame (no per-chunk concatenation). Pacing uses `performance.now()` against the start
      time, not `setInterval` drift.

- [ ] **Step 4: Run the tests and confirm they pass** (same command; CI has ffmpeg).

- [ ] **Step 5: Commit** — `Container: camera source, encoder and compositor that never drop viewers`.

### Task 7: The team stream worker

**Files:**

- Create: `apps/home-daemon/src/team-client.ts`, `apps/home-daemon/src/team-worker.ts`
- Modify: `apps/home-daemon/src/index.ts`, `apps/home-daemon/src/config.ts`
  (`CONTROL_PLANE_URL`, `HOME_TOKEN`, `VIDEO_PROFILE`, `SCORE_DELAY_MS` default 3000, `FFMPEG_PATH`,
  `LOG_LEVEL`; nothing else), `scripts/test-worker-container.mjs`, `apps/home-daemon/README` if any
- Delete: `apps/home-daemon/src/{supervisor,pipeline,pipeline-guardian.mjs,decoded-pipe,decoded-pts,frame-rate-cap,score-file,worker-client,worker-reporter,worker-state-log}.ts`,
  `apps/home-daemon/src/scorebug/{feed,matroska,state}.ts` and their tests
- Test: `apps/home-daemon/test/team-client.test.ts`, `apps/home-daemon/test/team-worker.test.ts`

**Interfaces:**

- Consumes: Tasks 4–6.
- Produces:
    - `class TeamClient { constructor(base: string, token: string); state(): Promise<WorkerTeamState | null>; status(report: WorkerStatusReport): Promise<void> }`
      (zod-validated; `publishUrl` must be `rtmps:`, `cameraUrl` `rtmps:` or null).
    - `class TeamWorker` — polls every 500 ms; on the first non-null state starts the camera
      source, encoder and compositor for that `streamId`; keeps them across scene and camera URL
      changes; stops all three when the state goes null or the `streamId` changes; pushes
      `(scene, revision-or-card key)` through `Delayed` with `SCORE_DELAY_MS`; re-renders the
      layer only when the delayed plan's overlay or the card's minute text changes; reports
      `WorkerStatusReport` every 2 s.

- [ ] **Step 1: Write the failing tests**

```ts
// team-worker.test.ts (fake client, fake media factories)
it('starts once per stream and survives scene and camera changes', ...);   // encoder.start called once across 5 polls with changing scenes/cameraUrl
it('stops everything when the stream ends', ...);                         // state null → stop on all three
it('applies scene changes after the score delay', ...);                   // plan switches 3000 ms after the push, not before
it('reports output and camera state every 2 s', ...);
// team-client.test.ts
it('refuses an http publish URL', ...);  it('maps a null state', ...);
```

Update `scripts/test-worker-container.mjs`: keep the startup check (`worker_started` and
`control_unavailable` logged with no network), and replace the in-image program with one that runs
`Encoder` + `CameraSource` (a lavfi clip made in the image) + `Compositor` with a match scene for
2 s and a between scene for 2 s, writing FLV to a file; assert H.264 + AAC, the bar scorebug box
present in the first second (same crop check as today, at 1280×720), and absent with the card
panel present in the last second.

- [ ] **Step 2: Run them and confirm they fail** — `pnpm --filter @scorebug/home-daemon test` → FAIL.

- [ ] **Step 3: Implement**, delete the old pipeline, and update the Dockerfile only if a deleted
      file was referenced.

- [ ] **Step 4: Verify** — `pnpm -r typecheck && pnpm test && pnpm format:check && docker build -f apps/home-daemon/Dockerfile -t scorebug/home-daemon:ci . && node scripts/test-worker-container.mjs scorebug/home-daemon:ci`
      Expected: all pass; the container script prints `PASS`.

- [ ] **Step 5: Commit** — `Container: one worker per team stream; delete the per-match pipeline`.

## iPhone and Watch

The app is dark-only (`UIUserInterfaceStyle: Dark`, `.preferredColorScheme(.dark)`); screenshots are
still taken with the simulator in light and dark to prove it holds (part 1 ruling). Screenshot
devices: iPhone SE (3rd generation) and iPhone 17 Pro Max (both booted in this Mac's simulator).
Screenshots are taken through a local-only harness (as part 1 did) that is deleted before commit.

### Task 8: ScorebugCore speaks the schedule and team stream

**Files:**

- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/MatchModels.swift`, `MatchHTTPClient.swift`,
  `YouTube.swift` (`MatchYouTube` → `StreamYouTube`), `WatchRemote.swift` (`State` gains
  `streamHealth: StreamHealth.Status?`, optional so older payloads decode; `isLive` means "the
  team stream is live"; the Watch UI doesn't change until part 6)
- Create: `ios/Packages/ScorebugCore/Sources/ScorebugCore/TeamStream.swift` (the Contracts types,
  `StreamStatsReport` moved here, `MatchEdit`, `ScheduledMatch` helpers: `title`, `isNext`)
- Delete: `MediaModels.swift`, `BroadcastCommandCoordinator.swift`, and tests
  `BroadcastCoordinatorTests.swift`, `MediaClientTests.swift`; `PublishAccessTests.swift` becomes
  `CameraStateTests.swift`
- Test: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/TeamStreamClientTests.swift`, the
  fixture-driven `MatchClientTests`, `MatchCoordinatorTests`, `MatchScoringClientTests`

**Interfaces:**

- Produces:
    - `MatchStatus { upcoming, active, ended }`; `MatchSnapshot` gains `scheduledAt: Date?`,
      `order: Int`, `tournament: String?`, `court: String?`, `startedAt: Date?`, `endedAt: Date?`,
      loses `broadcast`, `output`; `MatchOperation.startMatch` (`{"type":"start_match"}`);
      `MatchRole` has only `.score`; `MatchCreation` gains `start: Bool`, `scheduledAt`,
      `tournament`, `court`, loses `recordOnly`; `MatchSnapshotResponse.stream: TeamStreamView?`.
    - `TeamStreamView`, `StreamHealth` (`status: .good/.fair/.poor/.offline`), `TeamCamera`,
      `StreamYouTube`, `ScheduleResponse`, `CameraHeartbeat`, `CameraState` (with
      `publishURL: URL?` validated as today's publish URL: `srt://`, host, port, exactly one
      `streamid`, no user/password/fragment — an invalid one decodes as nil).
    - `MatchHTTPClient.TeamClient` (from `client.team(id)`): `schedule(token:) -> ScheduleResponse`,
      `create(_:token:) -> MatchSessionResponse`, `edit(_ id:, _ edit: MatchEdit, token:) -> MatchSnapshot`,
      `delete(_ id:, token:)`, `reorder(_ ids:, token:) -> ScheduleResponse`, `join(_ id:, deviceId:, token:) -> MatchSessionResponse`,
      `startStream(token:) -> TeamStreamView` (throws `StreamRefusal(code)` on 409),
      `endStream(token:)`, `extendStream(token:)`, `setShowCamera(_:token:)` (all `-> TeamStreamView`),
      `claimCamera(deviceId:deviceName:token:) -> CameraState`,
      `heartbeat(_ beat: CameraHeartbeat, token:) -> CameraState`. `active()` and every
      `/media/*` call are removed.

- [ ] **Step 1: Write the failing tests.** `TeamStreamClientTests` decode every example in
      `packages/protocol/fixtures/team-stream-v1.json` and the updated `match-v1.json`; assert each
      method's method + path + body (e.g. `startStream` → `POST /v1/teams/t1/stream/start` with `{}`;
      `heartbeat` body equals the fixture's `cameraHeartbeat`); a 409 `{error:"busy"}` from
      `startStream` throws `StreamRefusal(code: "busy")`; `CameraState` with `publishUrl`
      `"rtmp://x"` decodes `publishURL == nil`.

- [ ] **Step 2: Run them and confirm they fail** — `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core` → FAIL.

- [ ] **Step 3: Implement.** Dates decode from ISO 8601 with or without fractional seconds (as
      `createdAt` does today).

- [ ] **Step 4: Run the tests and confirm they pass** (same command).

- [ ] **Step 5: Commit** — `ScorebugCore: schedule, team stream and camera clients`.

### Task 9: A recording rolls over without stopping the camera

**Files:**

- Create: `ios/Packages/ScorebugMedia/Sources/ScorebugMedia/RollingArchiveSink.swift`
- Test: `ios/Packages/ScorebugMedia/Tests/ScorebugMediaTests/RollingArchiveSinkTests.swift`

**Interfaces:**

- Produces: `public final class RollingArchiveSink: RecordingArchiveSink, @unchecked Sendable`
    - `public init(first: any RecordingArchiveSink)`
    - `public func roll(to next: any RecordingArchiveSink) async throws -> RecoveredArchive` —
      at the next video sample: `next.start(at:)` that sample's timestamp, route it and everything
      after to `next`, then finish the previous sink and return its archive. Audio samples before
      that video sample stay with the previous sink. A second `roll` while one is pending throws
      `RecordingSessionError.invalidState`.
    - `finish()` finishes the current sink; `cancel()` cancels both a pending next and the current.

- [ ] **Step 1: Write the failing tests** with a recording fake sink (records `start(at:)`, appended
      sample kinds/times, finish count):

```swift
func testRollSwitchesAtTheNextVideoSample() async throws  // a0 v0 a1 | roll | a2 v1 a3 → old [a0,v0,a1,a2], new starts at v1.time with [v1,a3]
func testRollReturnsTheFinishedArchiveOfTheOldFile() async throws
func testFinishAfterRollFinishesOnlyTheNewFile() async throws
func testSecondRollWhilePendingIsRefused() async throws
func testRealWritersProduceTwoPlayableFiles() async throws  // two SegmentedArchiveWriters fed synthetic H.264-free raw buffers as the existing writer tests do; both RecoveredArchive.mirror non-nil, durations sum to input
```

- [ ] **Step 2: Run them and confirm they fail** — `swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media --filter RollingArchiveSinkTests` → FAIL.

- [ ] **Step 3: Implement** with a lock-protected pending `next`; the switch happens inside
      `append`, which must stay prompt (finish the old sink on a detached task and resolve `roll`'s
      continuation from it).

- [ ] **Step 4: Run the tests and confirm they pass** — the whole ScorebugMedia suite.

- [ ] **Step 5: Commit** — `Recording: roll over to a new file without stopping the camera`.

### Task 10: The camera follows the team stream

**Files:**

- Create: `ios/Sources/Scorebug/Capture/CameraStreamModel.swift` (replaces `CaptureStreamingModel.swift`, deleted)
- Modify: `ios/Sources/Scorebug/Capture/FilmModel.swift`, `RecordingLibrary.swift` (begin a draft
  whose sink joins a `RollingArchiveSink`), `CaptureSetup.swift` (saved camera claim:
  `{endpoint, sessionToken, teamId, deviceId, epoch}`; drop match credential, reports, stop IDs),
  `ios/Sources/Scorebug/App.swift` (wiring), `ios/Sources/Scorebug/Models/AppStorage.swift`
  (`recordingTitles: [String: String]` replaces `recordingMatches`)
- Test: `ios/FilmModelTests/CameraStreamModelTests.swift` (replaces `CaptureStreamingModelTests.swift`),
  `ios/FilmModelTests/FilmModelTests.swift`

**Interfaces:**

- Consumes: Task 8 `TeamClient.claimCamera/heartbeat`, `CameraState`; Task 9 `RollingArchiveSink`.
- Produces:
    - `FilmModel.rollover(closing title: String) async` — closes the current file (auto-saves it to
      Photos under `title` through part 1's `moveToPhotos`), keeps `currentCapture`, the tap and the
      camera running, and starts the next file; `FilmModel.stop(title:)` closes the last file.
      `onCaptureChanged` fires only at camera-session start and stop, never at rollover.
    - `@MainActor final class CameraStreamModel: ObservableObject`:
      `@Published state: CameraState?`, `@Published status: Status` (`.off | .recordingOnly |
.starting | .live | .reconnecting | .moved(String)`), `@Published quality: QualityLadder.Rung?`;
      `claim(access: TeamAccess, deviceName: String) async`, `poll() async` (heartbeat every 2 s,
      stats at most every 5 s while publishing), `pollLocalHealth()` (ladder + reconnect backoff,
      unchanged logic), `captureChanged(_ capture: CurrentCapture?)`, `release()`;
      `var onAirChanged: ((_ from: String?, _ to: String?) -> Void)?` fired when a heartbeat's
      `onAir?.matchId` differs from the previous one.
    - Naming rule in one function: `RecordingTitle.closing(lastOnAirTitle: String?, teamName: String) -> String`
      → the title, else `"<teamName> warmup"`.
- Behavior: publishes (attaches a `PublishingSession` to the capture's tap) exactly when
  `state.role == .camera`, `state.publishUrl != nil` and a capture is running; detaches when any of
  those stop. `moved(name)` detaches at once (within one poll). On `onAirChanged(from: X, to: _)`
  with X non-nil, the screen's model calls `film.rollover(closing: title of X)`.

- [ ] **Step 1: Write the failing tests** (`CameraStreamModelTests` with an in-memory
      `CameraTestServer` answering claim/heartbeat; `LadderTestPublisher` reused):

```swift
func testPublishesOnlyWhileTheStreamRuns()            // off → no publisher; server flips publishUrl → attached within one poll; nil again → detached
func testAnotherPhoneTakingOverStopsPublishingWithinAPoll()  // server answers role moved, movedTo "Bench iPhone" → status .moved("Bench iPhone"), publisher stopped
func testStatsRideTheHeartbeatAtMostEveryFiveSeconds()
func testOnAirChangesAreReported()                    // nil→A, A→nil fire (nil,A),(A,nil)
func testLateOnAirChangeStillRollsOverWithTheOldMatchName()  // review focus 5: heartbeats fail 60 s, then answer onAir nil → one rollover titled "Eagles vs Hawks"
```

`FilmModelTests`:

```swift
func testRolloverSavesTheFirstFileAndKeepsFilming()   // start; rollover(closing:"Eagles vs Hawks"); importer saw "… Eagles vs Hawks.mp4"; film.state == .recording; onCaptureChanged fired once
func testStopNamesTheLastFile()                        // stop(title:"Eagles warmup") → "… Eagles warmup.mp4"
func testWarmupNameWhenNothingWasOnAir()              // RecordingTitle.closing(nil, "Eagles") == "Eagles warmup"
```

- [ ] **Step 2: Run them and confirm they fail** — `xcodegen generate --spec ios/Project.yml && xcodebuild test … -scheme ScorebugModelTests … -only-testing:ScorebugModelTests/CameraStreamModelTests -only-testing:ScorebugModelTests/FilmModelTests` → FAIL.

- [ ] **Step 3: Implement.** Reuse `PublishingSession`, `SRTStreamPublisher`, `QualityLadder`,
      `StreamReconnectBackoff` unchanged. The publishing attempt ID stays a fresh UUID per SRT
      connection (stats are keyed by it). Device name: `UIDevice.current.name` through an injected
      closure (tests pass "Camera iPhone").

- [ ] **Step 4: Run the tests and confirm they pass** (same command, then the whole ScorebugModelTests scheme).

- [ ] **Step 5: Commit** — `Camera: follows the team stream, hands over, and rolls over per match`.

### Task 11: Match day model and routes

**Files:**

- Create: `ios/Sources/Scorebug/Models/MatchDayModel.swift`
- Modify: `ios/Sources/Scorebug/Models/AppModel.swift` (routes), `AppStorage.swift` (saved route),
  `HomeModel.swift` (teams list only; active-match code removed), `ScoreboardModel.swift`
  (`isLiveForWatch` from the stream), `ios/Sources/Scorebug/Watch/PhoneWatchLink.swift`
  (re-attach when the selected board changes)
- Delete: `ios/Sources/Scorebug/Models/NewMatchModel.swift`, `WatchLinkModel.swift` (the stream view
  carries the YouTube link), their tests
- Modify: `ios/AppModelTests/FakeScorebugServer.swift` (schedule, create/edit/delete/order,
  stream start/end/extend/setting, camera claim/heartbeat, `stream` on match reads, `start_match`)
- Test: `ios/AppModelTests/MatchDayModelTests.swift`, `AppModelTests.swift`, `HomeModelTests`

**Interfaces:**

- Consumes: Task 8 client; `ScoreboardModel` as today.
- Produces:
    - `AppModel.Route`: `.welcome`, `.home`, `.scorer(TeamAccess)`, `.camera(TeamAccess)`,
      `.guest(MatchSession)` (match-code scoring of one match). The last `.scorer`/`.camera` route
      is restored on relaunch.
    - `@MainActor final class MatchDayModel: ObservableObject`, `init(source: Source, …)` with
      `enum Source { case team(TeamAccess, teamName: String, role: TeamRole); case guest(MatchSession) }`;
      `@Published matches: [MatchSnapshot]`, `stream: TeamStreamView?`, `defaultRules: MatchRules?`,
      `selectedID: String?` (nil follows on air, else next), `board: ScoreboardModel?` (the selected
      match once it isn't upcoming), `problem: String?`, `busy: Bool`;
      `var selected: MatchSnapshot?`, `var onAir: MatchSnapshot?`, `var next: MatchSnapshot?`,
      `var canEndStream: Bool` (owner);
      `refresh() async`, `select(_ id: String?)`, `startMatch() async` (join + `start_match`; nudges
      with `problem` text "Eagles vs Hawks is still going. End it?" only as data for the UI when
      another match is active), `newMatchNow(_ draft: NewMatchDraft) async`,
      `save(_ draft: NewMatchDraft, scheduledAt: Date?, court: String?, tournament: String?, editing id: String?) async`,
      `delete(_ id: String) async`, `move(_ ids: [String]) async`, `startStream() async`,
      `endStream() async`, `extendStream() async`, `setShowCamera(_ on: Bool) async`.
    - Refusal copy (`problem`): `busy` "Scorebug is busy. Try again in a minute.",
      `youtube_needs_reconnect` "YouTube needs reconnecting." (owner) / "Ask your team owner to
      reconnect YouTube." (member), `youtube_live_disabled` "This YouTube channel can't stream yet.",
      `youtube_unavailable`/`stream_unavailable`/`container_unavailable` "Couldn't start the stream. Try again."

- [ ] **Step 1: Write the failing tests** (`MatchDayModelTests`, `FakeScorebugServer`):

```swift
func testSelectsOnAirElseNext()                 // two upcoming (one timed) → selected = timed one; start_match on other → selected follows on air
func testStartingAnUpcomingMatchJoinsAndStartsIt()   // board non-nil, server saw join + start_match, snapshot .active
func testScheduledMatchUsesTheDefaultFormat()   // save with draft built from defaultRules → server creation rules == defaultRules
func testOnlyUpcomingMatchesCanBeEditedOrDeleted()   // delete active → problem "This match has started."
func testStreamControlsFollowRole()             // member: canEndStream false; owner end → stream.state .off
func testRefusalCopy()                          // server 409 busy → problem "Scorebug is busy. Try again in a minute."
func testGuestSourceShowsOneMatchAndTheStream() // guest: matches == [that match], stream from GET /v1/matches/:id
func testRouteRestoresAfterRelaunch()           // AppModel saved .scorer(access) → new AppModel route == .scorer
```

- [ ] **Step 2: Run them and confirm they fail** (ScorebugModelTests, `-only-testing:ScorebugModelTests/MatchDayModelTests`).

- [ ] **Step 3: Implement.** Screens drive `refresh()` every 2 s while visible (the existing
      `ControlPollSchedule`). The Watch gets the selected board's state; with no board (an upcoming
      match selected) it gets nil and shows its idle view. `State.streamHealth` and `isLive` come from
      `stream`. The Watch is otherwise unchanged (part 6 redesigns it).

- [ ] **Step 4: Run the tests and confirm they pass** — the whole ScorebugModelTests scheme, then the
      simulator build command from Global Constraints (UI may be stubbed only as far as the next three
      tasks replace it; the app must build at the end of this task).

- [ ] **Step 5: Commit** — `App: match day model, team scorer and camera routes`.

### Task 12: Home becomes the Schedule (redesigned)

**Files:**

- Modify: `ios/Sources/Scorebug/UI/HomeView.swift` (rewritten), `ios/Sources/Scorebug/UI/NewMatchSheet.swift`
  → `MatchEditorSheet.swift`, `ios/Sources/Scorebug/UI/Theme.swift` (only additions the design needs)
- Modify: `ios/AppUITests/ScreenTourTests.swift` (walk the new screens)

**Interfaces:** Consumes `MatchDayModel` (team source) and `FilmModel` (Recordings row).

- [ ] **Step 1: Fresh look.** Screenshot today's Home, New match sheet and Team screen (SE and Pro
      Max). Then design the Schedule as a whole. It must hold, in this order of importance:
    - **Stream control** for the team: Start stream (any member) / live state with health dot, rung
      and "Ends 10:45 PM" (`endingSoon` → "Ends in 25 min · Extend" for owners), End stream (owners,
      confirm), camera phone name or "No camera", YouTube link (share) when present, "Show camera
      between matches" toggle (owners).
    - **Today's matches**: on air (marked), next (preselected, marked "Next"), upcoming (time,
      court, tournament), ended (final score, muted). Tap → scorer on that match. Swipe or menu:
      Edit, Delete (upcoming only). Reorder for upcoming (edit mode drag).
    - **Add match** → `MatchEditorSheet`: teams (as today's editor), format (defaults to
      `defaultRules`), time (optional), court, tournament; actions "Add to schedule" and "Start now".
    - **Score** and **Camera** entry points (the two roles a phone takes).
    - **Recordings** row; team switcher when the person has more than one team; Settings and Team.
- [ ] **Step 2: Implement** the design; keep `home.*` accessibility identifiers stable where they
      exist and add `schedule.startStream`, `schedule.endStream`, `schedule.addMatch`, `schedule.score`,
      `schedule.camera`, `schedule.match.<id>`.
- [ ] **Step 3: Verify.** Simulator screenshots (local harness against the local Worker) of: empty
      day, a day with on-air + next + 2 upcoming + 1 ended while live (good health), and the editor
      sheet — SE and Pro Max, light and dark. Fix anything cramped or truncated. The app builds and
      ScorebugModelTests pass.
- [ ] **Step 4: Commit** — `Home: the day's schedule with the team stream`.

### Task 13: Scorer screen (redesigned)

**Files:** Modify `ios/Sources/Scorebug/UI/ScorerScreen.swift` (rewritten),
`ios/Sources/Scorebug/UI/ScoringComponents.swift`; `ScreenTourTests.swift`.

- [ ] **Step 1: Fresh look** at today's scorer, then design the whole screen: a match picker
      (non-ended matches, on-air else next preselected), the score halves (unchanged scoring
      behavior, set point and swap prompts), a stream status chip (`Live · Good`, `Live · Poor`,
      `Starting…`, `Off`, `No camera`), and between matches (selected match upcoming, or nothing on
      air) a "Next: Eagles vs Hawks · 9:30 AM · Court 3" card with a **Start match** button
      (`scorer.startMatch`). When another match is still active, Start match asks "End Eagles vs
      Hawks first?" with End it / Keep both. Guest (match-code) scoring shows the same screen with no
      picker. Undo, swap, take over, end set/match stay reachable.
- [ ] **Step 2: Implement.** Keep `score.left`, `score.right`, `score.undo` identifiers.
- [ ] **Step 3: Verify** with screenshots (between matches with Next, mid-match live/poor, guest)
      on SE and Pro Max, light and dark. Build + ScorebugModelTests pass.
- [ ] **Step 4: Commit** — `Scorer: match picker, stream status and Start match`.

### Task 14: Camera live screen (redesigned)

**Files:** `ios/Sources/Scorebug/UI/LiveScreen.swift` → `CameraScreen.swift` (rewritten; landscape,
as today), `ios/Sources/Scorebug/UI/CameraControls.swift`; `ScreenTourTests.swift`.

- [ ] **Step 1: Fresh look** at today's LiveScreen, then design the whole screen over the
      preview: stream status (LIVE/REC/OFF pill + health + rung), the on-air match with its score, the
      next match, the shutter (starts and stops the camera session), camera settings, and rollover
      feedback as a transient toast "Saved to Photos: Eagles vs Hawks" (from `FilmModel.message`).
      "Streaming moved to Bench iPhone" replaces the status with a **Take over** button. Tap halves
      still score the selected match (so one phone, or its paired Watch, can film and score).
- [ ] **Step 2: Implement.** Opening the camera screen claims the camera (`CameraStreamModel.claim`);
      `onAirChanged` triggers `film.rollover(closing:)` with `RecordingTitle.closing`; stopping the
      shutter calls `film.stop(title:)` with the same rule. Keep `live.shutter`, `live.tap.left/right`.
- [ ] **Step 3: Verify** with screenshots (live with match on air, between matches with Next,
      moved, rollover toast) on SE and Pro Max, light and dark (landscape). Build + tests pass.
- [ ] **Step 4: Commit** — `Camera: live screen with on-air match, next match and rollover`.

## Proof and shipping

### Task 15: Prove it on real infrastructure

- [ ] **Step 1: Stream API shape.** With `STREAM_API_TOKEN` piped from the Keychain
      (`security find-generic-password -s scorebug-cf-stream-token -w`), against the real account:
      create a throwaway input `scorebug:qa-<uuid>:view`, `addOutput` with an `rtmps://` YouTube-shaped
      URL and a dummy key, read it back, delete the output and the input. Record the responses' shape
      (no secrets) in the PR. Never create a YouTube broadcast.
- [ ] **Step 2: Container on real Stream.** Run the built image locally (`docker run`) against a
      tiny local stand-in for `/v1/worker/state` that returns two throwaway real inputs (camera, view);
      publish a test pattern to the camera input with `ffmpeg -re … srt://…`; watch the view input's
      HLS: scorebug present on a match scene, Next card on a between scene, output continues when the
      publisher is killed and resumes when restarted. Delete the inputs afterwards.
- [ ] **Step 3: Whole system.** Local Worker (`wrangler dev`, containers enabled, real
      `STREAM_API_TOKEN` in `.dev.vars`, no YouTube channel set) + the app on JD's iPhone through the
      XCUITest device driver: start the stream, start the camera, start a match, score, end it — the
      Photos file appears named after the match and a new file starts; a second simulator claiming
      the camera moves the stream (the phone shows "Streaming moved to …"). Delete local screenshots
      or video showing JD's home or minors.
- [ ] **Step 4:** Write down what is unproven (YouTube live output end to end, which needs a real
      broadcast) for the PR and hand-over.

### Task 16: Ship

- [ ] Open the PR (body: what shipped, rulings from this plan's Decisions plus any made while
      building, what's unproven, the part 3b contract). Turn Auto-fix on. Run
      `gh pr checks N --watch --fail-fast`; when green, `gh pr merge N --squash --delete-branch`.
      Never merge on red. No TestFlight upload by hand.
- [ ] Watch `deploy.yml` finish and check production logs for `worker_started` on the first real
      stream.
