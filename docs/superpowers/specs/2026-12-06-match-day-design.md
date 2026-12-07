# Match day: a schedule, one team stream, and a recording per match

Status: design, 2026-12-06. Written after JD streamed three back-to-back games at a tournament.

## Why

JD films and scores his kid's volleyball team. At a tournament the team plays several matches in a row,
and today each match is its own island:

- Every match gets its own YouTube broadcast, so parents have to find a new link each time.
- Matches can't be set up ahead of time.
- Saving a recording takes a long time, and the files are named with UUIDs.
- The Watch has layout problems.
- The camera is often mounted high and out of reach, with no way to check it from the scoring devices.
- Nobody can see the stream's health except on the camera phone.

The goal is a match day that runs itself:

1. Set the day up beforehand, either in the app or by handing an AI agent the tournament link.
2. Start one stream.
3. Score match after match. The scorebug swaps between matches while viewers stay on one link.
4. Each match's video is already in Photos, with a readable name, as soon as the match ends.

App Store rules shape the accounts work. There is no forced sign-in, and Sign in with Apple is
required because Google sign-in is offered.

## Goals

1. **Schedule.** A team has upcoming matches, set ahead of time in the app or by an AI agent.
   Scoring devices pick from every match that isn't ended, with the next one selected by default.
2. **Team stream.** One stream per team, started and ended by the user. While it runs, the match
   being scored is on the scorebug. Between matches the scorebug shows the next match. Viewers
   never reconnect.
3. **A recording per match.** The camera phone keeps filming. Its recording rolls over to a new
   file whenever a match ends.
4. **Instant save.** Each finished recording moves into Photos automatically, within about a
   second, named like `2026-12-06 0855 Eagles vs Hawks.mp4`.
5. **Our own viewing link.** One permanent page per team on scorebug.live, also shown in the
   apps, that always plays the current stream with the scorebug. No Google account is needed to
   watch or share it. YouTube becomes optional and is sent a copy of the same stream; when it's
   connected, the page embeds YouTube's player so we don't pay for viewers.
   5a. **Dead time and Start match.** Between matches the stream shows a screensaver with the audio
   muted. The scorer taps Start match to bring back the camera, the audio and the scorebug.
6. **Stream status everywhere.** Scoring phones and the Watch show the stream's quality and health,
   as the camera phone already does.
7. **Preview the camera.** Scoring phones show the live video. The Watch shows a camera frame
   about once a second.
8. **Offline scoring.** Scoring keeps working when the network drops, and the points sync when it
   returns.
9. **Accounts without forced sign-in.** First launch creates a hidden account tied to the device.
   Signing in with Apple or Google later keeps everything. Google is still required to connect
   YouTube.
10. **Agent API.** An AI agent (Claude, Muse) can sign in as the user and add a team's upcoming
    matches from a tournament link. The transport is a remote MCP server with OAuth.
11. **Watch redesign.** A fresh design with no overlapping controls. It covers scoring, match
    picking, stream status and the camera frame.

## Non-goals

- Multiple cameras, or more than one stream per team at a time.
- Viewer accounts, chat or comments on the viewing page.
- Scraping tournament sites ourselves. The agent reads the tournament page; we take structured
  matches.
- Editing videos, or trimming between-match footage automatically.
- Charging users. JD will add pricing after this is tested. Don't design around Cloudflare Stream
  viewer-minute cost.

## Anti-goals (failure even if it "works")

- Viewers have to reload or follow a new link between matches.
- Any sign-in screen before you can score or record.
- A point scored offline is lost or silently doubled.
- Waiting on a Save button.
- A screen that grows a new button bolted onto the old layout. Every touched screen is redesigned
  as a whole: JD's standing rule is "take a fresh look at the design first, make it amazing".

## Constraints

- **Hosted only** (Cloudflare Workers, Durable Objects, Containers, Stream, D1). No legacy paths or
  back-compat shims: the app and server change together, and old TestFlight builds are expired.
- **Network:** gym Wi-Fi and cellular are lossy. Today's games resent about 8% of packets with an
  empty send buffer. The SRT latency is 2 s and the score delay is 3 s; both stay.
- **Platforms:** iOS 26+ and watchOS on JD's devices. The Watch has no server setup of its own
  today; it talks to the phone over WatchConnectivity.
- **Google:** the YouTube OAuth app is still unverified. That blocks public App Store release, not
  this work.
- **Proof on hardware:** verification includes the real iPhone, via the XCUITest device driver,
  and production logs (`stream_stats`).

## Approaches considered

- **A. Team stream (chosen by JD).** The stream belongs to the team and outlives matches. Matches
  are a schedule; the stream shows whichever one is on air. There is one permanent viewing link
  per team.
- **B. Tournament-day stream.** The stream and schedule hang off an "event" created per tournament,
  with one viewing link per event. Rejected: viewers would need a new link per event, and it adds a
  setup step. Tournament grouping survives as a label on matches.
- **C. Hand the per-match media off to the next match.** Keeps the current per-match wiring and
  transfers the input, broadcast and container at match end. Rejected: ownership gets murky, the
  viewing link still can't be permanent, and every edge case (gaps, ends, retries) becomes a
  handoff.

## Design

### Model

- **Match** gains:
    - `status: 'upcoming' | 'active' | 'ended'`
    - `scheduledAt?` (ISO time)
    - `order` (a stable sort key for matches without times)
    - `tournament?` (a free-text label)
    - `court?` (free text)

    Rules stay exactly as they are today: the existing match formats (best of 3 or 5, 25/15, win by
    2), plus the scoring operator's overrides to end a set or the match early. A scheduled match
    carries its format, which defaults to the team's last-used format and can be changed until the
    match starts. _(JD: reuse the existing rules and overrides.)_

    Lifecycle:
    - Created `upcoming`. The existing "new match now" flow creates it and immediately makes it
      active.
    - It becomes `active` when scoring starts on it, meaning the first operation or an explicit
      start.
    - It ends exactly as today.
    - Several matches may be non-ended. `upcoming` matches can be edited and deleted. `active` ones
      keep today's rules.
    - The one-active-match database rule is replaced by **at most one on-air match per team stream**
      (below). Several matches being `active` at once is allowed, for example one forgotten without
      ending, but the UI nudges you to end the previous match when you start the next.

- **Next match:** the earliest non-ended match by `scheduledAt`, then `order`. Scoring devices
  preselect it.
- **Team stream:** a team-level object in the TeamObject.
    - Fields: `id`, `state: 'off' | 'starting' | 'live' | 'ending'`, `startedAt`, `onAirMatchId?`,
      `outputs` (viewing; YouTube optional), `recordOnly`.
    - It owns the camera Stream input, the match container, the viewing Stream input, and the
      optional YouTube broadcast.
    - It replaces per-match `hosted_media` rows and the per-match teardown on `end_match`.
    - Only one exists per team.
- **Who's on the team.** Helper parents' phones join the team through the existing team invite
  (QR or link); a device account can be a member. First run offers **Create a team · Join a team ·
  Sign in**. Signing in is optional, and offering it up front keeps returning users from making a
  duplicate team. Match join codes stay for a one-off guest scoring a single match.
  _(Builder's call.)_
- **Record-only.** "On air" means the team's _current match_ and exists whether or not the stream
  is publishing. Record-only is a team stream with no outputs and no SRT publish; rollover and
  naming work the same. The per-match `recordOnly` field goes away. _(Builder's call.)_
- **On air is explicit: "Start match".** Between matches the stream is in dead time (screensaver,
  audio muted). The scorer taps **Start match** on the selected match. That puts it on air, brings
  back the camera and the audio, and shows its scorebug. The first point does the same if the
  scorer forgot. When the match ends, `onAirMatchId` clears and the stream returns to dead time
  with **"Next: Eagles vs Hawks"**, or the team name when nothing is upcoming. _(JD.)_

### Media pipeline (team stream)

```
camera phone --SRT (2 s)--> Stream input "camera:<team>" (persistent)
  --RTMPS pull--> match container (ffmpeg + scorebug, 3 s score delay)
  --push--> Stream input "view:<team>" (persistent)
               |--> HLS playback: scorebug.live page + in-app player + scorer preview
               '--> Stream live output (simulcast) --> YouTube, when a channel is connected
```

- **Persistent inputs, per team.** They are created on first use and reused across streams. The
  viewing link's playback URL therefore never changes. The daily sweep keeps them.
- **One container per team stream.** It runs from Start stream to End stream. The container stops
  following a single gameId. Instead it renders the team stream's overlay state: the on-air match
  score, or the "Next" card, or blank. It no longer restarts ffmpeg when matches change.
- **YouTube.** One broadcast per team stream, titled from the tournament label or team and date.
  It's fed by Stream's live output instead of ffmpeg pushing to YouTube directly. It's created
  when the stream starts if the team has a connected channel, and completed at End stream.
- **All day.** The stream stays live through gaps between matches. It ends only when a team owner
  ends it in the app, when the team is deleted, or at a safety cap of 14 hours. The owner's phones
  get a warning 30 minutes before the cap and can extend it. Ending stops the container, removes
  the live output, and completes the YouTube broadcast; the persistent inputs stay. _(JD: live all
  day, owner turns it off. The cap and warning are the builder's call.)_
- **Never drops viewers.** The container's output keeps running whether or not a camera is
  connected. With no camera, or while cameras are being swapped, it renders the dead-time screen
  (below) instead of failing and retrying. Losing the camera never ends the stream.

### Dead time

Whenever no match is on air, or no camera is connected, the output shows a full-frame **screensaver**
behind the **"Next: Eagles vs Hawks"** card. It shows the time until the scheduled start when there
is one, otherwise just "Next", or the team name when nothing is scheduled.

- **Screensavers** are our own riffs on classic screensavers, picked at random and rotated every
  few minutes. All art is original, not copies of the famous ones:
    - a volleyball bouncing off the edges, "DVD logo" style, with the corner hit as the payoff
    - a starfield fly-through
    - drifting line ribbons in the "mystify" style
    - growing pipes
    - other riffs, which are the builder's call
- **Rendering:** in the container at the output frame rate, using the spare CPU. On 2026-12-06 the
  container used about 1.7 of its 4 vCPUs. The approach (ffmpeg filter graphs versus our renderer)
  is the builder's call, and must keep encoding real-time.
- **Camera and audio between matches:** the camera is replaced by the screensaver and the audio is
  **muted** by default. This also stops filming and recording the sound of random kids between
  games. **Start match** brings both back. The owner can turn on "Show camera between matches",
  which puts the camera full-frame behind the card instead, still muted. _(JD: auto-mute and Start
  match; the toggle is the builder's call.)_

### Camera phone and recordings

- **Camera phone role.** It's a team member device. You start its camera session by hand before
  mounting it. From then on it follows the team stream: any member can start the stream, only an
  owner can end it, and the camera phone publishes whenever the stream is live. It uses a
  team-scoped camera credential instead of a per-match capture credential. _(Builder's call.)_
- **Swapping the camera mid-day.** Any team member with streaming rights can start a camera session
  on another phone and **take over** the stream, exactly like scorer take-over. The server makes
  the new phone the team's camera. The old phone stops publishing within a poll (about 2 s) and
  shows "Streaming moved to <phone>". It keeps its local recording until you stop it. The container
  bridges the gap with the dead-time screen, so viewers stay connected. _(JD: anyone with
  streaming rights takes over. The old phone's behavior is the builder's call.)_

- Recording becomes part of a **camera session** that runs while the camera phone is filming,
  whether streaming or record-only.
- **Rollover.** When the on-air match ends, the phone closes the current recording file and
  starts the next one without stopping the camera or the SRT stream.
- **Save as you go.** Each sealed 2-second fMP4 piece (the existing segment writer, unchanged) is
  appended to one growing `.mp4` export file as it's produced. The per-segment archive stays as
  the crash-safe source of truth. Closing a recording:
    1. Finish the last piece.
    2. Close the file.
    3. Move it into Photos with `PHAssetCreationRequest` and
       `PHAssetResourceCreationOptions.shouldMoveFile = true`, setting `originalFilename` to the
       readable name.

    There is no assemble pass, no remux and no full read-back.

- **Proven in the simulator on 2026-12-06.** An appended HLS-profile fMP4, 1080p H.264 with AAC,
  saved in 0.24 s. The source file was moved, Photos kept the filename and full duration, and all
  600 frames decoded. Still to confirm on the device: the move time for a full-length match.
- **Naming.** `YYYY-MM-DD HHmm <Home> vs <Away>.mp4`, using the recording's start time and the
  match that was on air in it. Footage with no match on air is named
  `YYYY-MM-DD HHmm <Team> warmup.mp4`.
- **Auto-save.** Every closed recording is saved to Photos automatically. This needs add-only
  Photos permission, asked the first time a recording closes. If permission is refused or the
  save fails, the recording stays in the app with a Save button and an explanation.
- **App copy after save.** Builder's call, but don't keep two full copies forever. After a
  verified save, remove the per-segment archive. The Recordings list then shows the Photos asset,
  which needs read access, or a thumbnail, duration and "In Photos" badge using only add-only
  access.

### Stream status everywhere

- The server keeps the latest `stream_stats` report per team stream, plus the container's output
  state, in the TeamObject.
- It derives a **health summary**: `good | fair | poor | offline`, the current rung, send backlog
  (ms), and `updatedAt`.
- The health summary rides on the match and team-stream snapshots, so scoring phones and the Watch
  show it.
- The camera phone shows the same summary, computed locally.
- The `stream_stats` log line stays.

### Viewing link

- **One permanent link per team: `scorebug.live/<team-slug>`.** It never changes, so parents
  bookmark it once and it works at every tournament. This is the answer to "what's the link?" The
  slug is the team name plus a short random suffix, so it isn't guessable; the team owner can
  change it. Because it's a youth team, the page is `noindex`. _(JD: long-lived and shareable;
  the suffix and `noindex` are the builder's call.)_
- **It always shows the current stream:**
    - **With YouTube connected:** the page embeds YouTube's player for the team's channel live
      stream (`embed/live_stream?channel=<id>`), so viewers cost us nothing. Broadcasts are created
      with embedding allowed. _(JD.)_
    - **Without YouTube:** an HLS player (hls.js, or native on Safari) plays our own Stream output
      with the scorebug.
    - **Below the player:** the on-air match and the next match.
    - **Not live:** the team's upcoming schedule and "Not live right now". It switches to the player
      on its own when the stream starts, with no reload.
- **Sharing:** sharing is easy everywhere the team appears in the app: a share button and a QR
  code for parents standing nearby, using the system share sheet, with Open Graph tags and a
  poster frame for message previews.
- **In the apps:** the same link appears on Home. It plays the YouTube embed when a channel is
  connected, otherwise our own stream.
- **Scorer preview:** the point is checking the framing of a camera that's out of reach, so it has
  to be close to live. HLS through a second Stream ingest runs 15–30 s behind. Scoring phones
  instead show the **camera frames** (next item) at a few frames per second, near live, with a
  "Watch stream" button that opens the real HLS output with the scorebug. _(Builder's call.)_
- **Watch preview:** the camera phone uploads a small JPEG (about 480×270) once a second, but only
  while some device has asked for a preview in the last 10 s. The server keeps only the latest
  frame in memory. The Watch gets it through the phone over WatchConnectivity.

### Offline scoring

- A **Swift scoring engine** in ScorebugCore applies operations exactly as `scoring.ts` does:
  points, undo, set and match end, pending set end, caps, deciding set.
- **Shared JSON test vectors** run in both the TypeScript and Swift suites, so the two
  implementations can't drift.
- The scoring device keeps an **ordered local log of operations**, each with a client op ID.
    - While online, an operation is applied locally right away and sent.
    - While offline, it is applied locally and queued.
    - On reconnect, the queue replays in order. The server dedupes by op ID.
- The device that holds the **scorer epoch** (existing `take_over`) is the only one whose offline
  operations can apply. If another device took over while this one was offline, the queued
  operations are rejected. The user sees "Scored on another device while you were offline", along
  with what was discarded. Nothing is silently merged.
- **The Watch** keeps working through the phone, which owns the engine and the queue.
- **What can be scored offline:** any non-ended match in the device's cached schedule, including
  starting an upcoming one. The epoch claim is optimistic: on sync the first claim wins, and the
  other device's queued operations are rejected with the notice above. "New match now" works
  offline too, because match IDs are already chosen by the client and the server claims them on
  sync. _(Builder's call.)_
- **Rollover after an offline end:** the camera phone hears about the end late, so it splits the
  recording retroactively at the 2 s segment nearest the server's end time. The per-segment archive
  is kept until the save, which makes this possible.
- **While offline**, the overlay and viewers simply don't get updates; there is no server to send
  them to. The camera phone keeps recording.

### Accounts

- **Device account.** On first launch the app calls `POST /v1/auth/device` and stores a session
  token in the Keychain. The server creates a person with no linked identity.
    - The app protects the call with App Attest; the server verifies it before minting a device
      person.
    - First run asks only for a team name, then lands on the schedule.
- **Sign in with Apple** (native on iOS). The identity token is verified by the Worker against
  Apple's public keys.
- **Google** (existing PKCE flow) works as before.
- **Linking.** Either sign-in **links** an identity to the current person.
    - If that identity already belongs to another person, the device signs into that person, and the
      device person's **team memberships move** to it. The device person is then deleted. Teams are
      not combined; the Sign in option at first run keeps duplicates rare. _(Builder's call.)_
    - Sign-out returns to a fresh device account.
- **YouTube** stays a per-team channel connection that needs Google. It's separate from which
  identity you signed in with.
- **Account deletion** (already shipped) covers device and linked accounts.
- **Web sign-in.** scorebug.live gets Sign in with Apple and Google for the OAuth consent page used
  by agents. Device-only accounts can't sign in on the web until they link Apple or Google; the app
  says so where the agent feature is offered.

### Agent API (remote MCP)

- **Endpoint:** `https://scorebug.live/mcp`, using streamable HTTP and OAuth 2.1 with dynamic
  client registration (Cloudflare's `workers-oauth-provider`).
- **Consent:** the scorebug.live web sign-in from the Accounts section, followed by a consent
  screen naming the scopes (`matches:read`, `matches:write`).
- **Tools:**
    - `list_teams`
    - `list_matches(team, include_ended?)`
    - `add_matches(team, tournament?, matches[{home, away, scheduledAt?, court?, order?, format?}])`, which
      returns created IDs and dedupes against existing upcoming matches with the same opponent and
      time
    - `update_match(match, fields)` for upcoming matches only
    - `remove_match(match)` for upcoming matches only
- **Agent workflow:** the user hands the agent a tournament link. The agent reads the page itself,
  finds the user's team's matches, and calls `add_matches`.
- **Same rules as the app:** the tools call the same server code as the app's schedule routes
  (shared validation, membership checks).

### Screens (each redesigned whole, never patched)

- **iPhone Home → Schedule.** It holds:
    - the team stream control (start or end, status, viewing link)
    - today's upcoming, current and ended matches, with "next" preselected
    - add, edit and reorder for upcoming matches
    - Recordings
- **iPhone scorer.** It holds:
    - a match picker (non-ended matches, next preselected)
    - the score halves
    - a stream status chip
    - the collapsible live preview
    - between matches, the "Next" match and a Start button
- **Camera live screen.** Stream status, the on-air match, the next match, and recording rollover
  feedback ("Saved to Photos: Eagles vs Hawks").
- **Watch.** A fresh layout for every size from 40 to 49 mm.
    - **Scoring:** two large score targets with no overlapping controls. Undo and the menu move into
      the layout, a toolbar or a secondary page, not a row on top of the score.
    - **Picker:** a match list with next preselected.
    - **Status:** stream status, plus the camera frame on a page or in a glance.
- **Verification:** screenshots on the smallest and largest Watch and on an iPhone, in light and
  dark.

## Delivery order

Each part ships as its own PR to TestFlight:

1. **Recordings:** save as you go, readable names, auto-save to Photos. Independent of the rest.
2. **Accounts:** device account, Sign in with Apple, linking and merging, App Attest.
3. **Schedule and team stream:** match states and ordering; the team stream object; persistent
   inputs; the container rendering team overlay state with a "Next" card; YouTube through Stream
   live output; all-day lifecycle with owner end and safety cap; camera take-over; recording
   rollover; stream status everywhere; the iPhone schedule and scorer redesign.
    - **3b. Dead-time screensavers:** the bouncing volleyball first, then the other riffs. Can follow
      part 3 as its own PR.
4. **Viewing:** the scorebug.live team page, the in-app player, the scorer preview, and Watch
   frames.
5. **Offline scoring:** Swift engine, shared vectors, operation log, replay.
6. **Watch redesign:** scoring, picker, status and frame. Needs parts 3 and 4.
7. **Agent API:** MCP with OAuth and web sign-in. Needs parts 2 and 3.

## Decided by JD

- Team stream (approach A), live all day, ended by a team owner in the app.
- Any member with streaming rights can take over the camera mid-day.
- A screensaver-style show in dead time (a volleyball "DVD" bounce, plus other classic riffs at
  random), using the container's spare CPU.
- Our own Cloudflare video for the viewing link, with cost accepted for now.
- A hidden device account that links to Apple, Google and future identities.
- Sign in with Apple offered.
- Google needed only for YouTube.
- Offline local scoring.
- Stream status on scoring devices.
- Watch camera preview.
- AI agent adds upcoming matches from a tournament link.
- Save during recording, not at the end.

## Left to the builder

- Visual design of every screen, within the fresh-look rule.
- Table and route shapes.
- The health thresholds for good, fair and poor.
- HLS versus LL-HLS.
- How the Watch gets frames (relay through the phone, or direct).
- The App Attest details.
- The slug rules.
- Whether the app keeps a thumbnail-only Recordings list or asks for full Photos read access.
- How the container receives overlay state (keep the 500 ms poll, just widened to the team stream).
