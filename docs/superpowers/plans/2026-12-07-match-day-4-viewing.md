# Match day part 4: viewing — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Each team gets a permanent viewing page, `scorebug.live/<slug>`. The page, a player in the app and the share sheets all show the team stream. Scoring phones and the Watch get near-live camera frames.

**Architecture:**

- **Viewing page.** The Worker server-renders the page from D1 (team and slug) and from a new TeamObject RPC, `publicState()`. The RPC returns live state, the on-air and upcoming matches, the YouTube broadcast ID, and the view input's HLS and poster URLs.
- **Page script.** `public/team.js` polls `/<slug>/now` every 15 s. It swaps in server-rendered fragments, and builds the player: the YouTube IFrame API when the stream has a broadcast, else HLS (native, or vendored hls.js). It never reloads the page.
- **Camera frames.** Frames are JPEGs the camera phone PUTs to the TeamObject. The object keeps only the latest frame, in memory. The phone uploads only while a member's GET asked for frames in the last 10 s.

**Tech stack:**

- Hono on Cloudflare Workers, Durable Objects, D1 and Stream.
- Vitest with `@cloudflare/vitest-plugin`.
- SwiftUI on iOS 26 and watchOS, WatchConnectivity, CoreImage and ImageIO, WebKit.

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md`: "Viewing link", "Screens", "Delivery order" item 4.
Part 3's hand-over is in jdconley/scorebug PR 76. It defines `TeamStream`, `TeamStreamView`, the persistent inputs `scorebug:<teamId>:camera` and `:view`, the camera claim and heartbeat, and `MatchDayModel`.

## Facts measured on 2026-12-07 (real Stream account, throwaway input, now deleted)

- **Recording mode.** A live input plays as HLS only with `recording.mode: "automatic"`:
    - `https://customer-<code>.cloudflarestream.com/<inputUid>/manifest/video.m3u8` returns 200 while it is live.
    - It returns 204 when the input is idle.
- **Playback URL.** The live input resource carries `playback.hls`, including the customer host, so no new env var is needed.
- **Poster.** `https://<host>/<inputUid>/thumbnails/thumbnail.jpg?height=N` returns a near-live frame while the input is live, and 204 when it is idle.
- **Lifecycle.** `https://<host>/<inputUid>/lifecycle` needs no auth and sends `access-control-allow-origin: *`. It returns `{isInput, videoUID, live, status}`.
- **Recordings.** Each broadcast is recorded as a video. `GET /stream/live_inputs/<uid>/videos` lists them, and `DELETE /stream/<videoUid>` deletes one.

## Rulings (builder's calls; repeat them in the PR)

1. **Slug format.**
    - The base is the team name, ASCII-folded and lowercased. Runs of anything else become `-`. It is cut to at most 24 characters at a hyphen when possible, and falls back to `team`.
    - Then `-` and 5 characters from `23456789abcdefghjkmnpqrstuvwxyz`, for example `eagles-14-black-k3f9x`.
    - A slug the owner chooses matches `^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])$`, has no `--`, and is not reserved.
    - Teams created before this part get a slug the first time the Directory reads them.
2. **Old slugs keep working.** Every slug a team has had stays in `team_links` and 301-redirects to the current one. A slug another team ever used is taken.
3. **No live score on the page.** HLS runs 15–30 s behind, so a score below the player would spoil points. The page shows the on-air matchup, court, tournament and start time.
4. **YouTube embed by broadcast ID.** The page embeds `youtube-nocookie.com/embed/<broadcastId>` through the IFrame API, not `live_stream?channel=`, which fails on many small channels. The player falls back to our HLS on embed errors 100, 101, 150 and 153. A quiet link also offers "Use the Scorebug player".
5. **Plain HLS, not LL-HLS.** LL-HLS is beta and needs an encoder without B-frames. The view input records (`automatic`). Its recordings are deleted when the stream ends, and again in the daily sweep.
6. **The app's player is a web view of `/<slug>/player`.** That is one player implementation, with the same YouTube and HLS fallback. iOS WebKit plays HLS natively.
7. **Frame rates.** Scoring phones ask for 2 fps; the Watch relay asks for 1 fps. Frames are about 480×270 JPEG at quality 0.5, kept under 60 KB.
    - The camera uploads at the highest rate asked in the last 10 s.
    - It skips a frame while the previous upload is in flight.
    - Only members get frames; a guest scoring with a match code doesn't.
8. **The Watch relay goes through the server,** even when the phone is the camera. That keeps one path.
9. **The page is dark only,** like the app. Times are rendered in the viewer's time zone, from Cloudflare's `request.cf.timezone`, with UTC as the fallback.
10. **Open Graph image.** While live, `og:image` is the Stream poster. Otherwise it is a static brand card, `public/media/og-team.png` (1200×630).
11. **Upcoming list.** Matches that are not ended and not on air, next first, at most 10.

## Global Constraints

- Hosted only, with no back-compat shims: the app and the server change together.
- Every touched screen is redesigned as a whole. Verify with screenshots on iPhone SE and Pro Max, in light and dark. The app is dark-only, so the light screenshots render dark.
- Copy is terse plain English: "Not live right now", "Watch stream", "Share", "Camera", "Watch link".
- The page sends `noindex` (`X-Robots-Tag: noindex, nofollow` and `<meta name="robots">`). It never shows a live score.
- Never log a stream key, a passphrase or a frame.
- Don't commit `ios/AppUITests/DeviceDriverTests.swift` or `DeviceCheckTests.swift`, or a line with `INFOPLIST_KEY_NSLocalNetworkUsageDescription`.
- Never commit screenshots of JD's home or of minors. Use test patterns and the drawn court.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- CI must stay green:
    - `pnpm -r typecheck`, `pnpm test`, `pnpm --filter @scorebug/control-plane test:worker` and `pnpm format:check`.
    - The three `swift test` packages.
    - `ScorebugModelTests`.
    - The simulator build.

## Review Focus

1. **A team renamed after sharing.** The slug must not change on rename. Test: PATCH name keeps the slug (Task 1).
2. **A viewer opens the page before the stream starts and leaves it open.** It must switch to the player without a reload, and back to "Not live right now" at End stream. Test: `/now` for an off, a starting and a live stream (Task 3). Also check it by hand in the browser.
3. **A camera taken over mid-day.**
    - Frames from the old phone's epoch must be refused.
    - The old frame must not show as current.
    - Test: a PUT with an old epoch returns 409, and the frame is cleared on claim (Task 4).
4. **A frame request with no camera, or a camera that stopped.** The scorer must show "No picture from the camera", not a frozen old frame. Test: GET returns 204 when the frame is older than 10 s (Task 4); the model test covers a stale frame (Task 7).
5. **A slug that collides with a site route** (`/support`, `/admin`, `/v1`), or one in uppercase. Test: reserved slugs are refused, and uppercase redirects to lowercase (Tasks 1 and 3).

---

### Task 1: Team slugs (D1, Directory, PATCH, old links)

**Files:**

- Create: `apps/control-plane/migrations/0007_team_links.sql`
- Create: `apps/control-plane/src/worker/slug.ts`
- Modify: `apps/control-plane/src/worker/directory.ts`: `Team`, `TeamRow`, `teamView`, `createTeam`, `team`, the teams list, `updateTeam`, and team deletion around line 466
- Modify: `apps/control-plane/src/worker/team-routes.ts`: `patch` schema, 409 `slug_taken` and `slug_invalid`
- Test: `apps/control-plane/test/slug.test.ts` (new), `apps/control-plane/test-worker/teams.test.ts`

**Interfaces:**

- Produces:
    - `slugBase(name: string): string`, `newSlug(name: string, random?: (n: number) => number): string`, `validSlug(slug: string): boolean` and `RESERVED_SLUGS: ReadonlySet<string>`, all from `slug.ts`.
    - `Team.slug: string` on every team JSON. That covers `/v1/me` teams, `GET /v1/teams/:id`, create and patch.
    - `Directory.teamBySlug(slug: string): Promise<{ team: Team; current: boolean } | null>`. `current` is false for an old slug.
    - `PATCH /v1/teams/:teamId {slug}`, owner only. It returns `{team}`, or 409 `{error:'slug_taken'}`, or 400 `{error:'invalid_request'}`.

- [ ] **Step 1: Write the failing unit tests in `test/slug.test.ts`**
    - `slugBase('Eagles 14 Black')` is `'eagles-14-black'`.
    - `slugBase('Élan Volley Club — Ñandú 16U Rojo Grande')` is ASCII, at most 24 characters, and doesn't end with `-`.
    - `slugBase('🏐🏐')` is `'team'`.
    - `newSlug('Eagles', () => 0)` is `'eagles-22222'`.
    - `validSlug('eagles')` is true. `validSlug('a')`, `'-eagles'`, `'eagles--x'`, `'Eagles'`, `'support'` and `'v1'` are false.
    - `RESERVED_SLUGS` has at least: `admin api app assets auth fonts healthz help invite join live login mcp media oauth privacy robots.txt signin static support team teams terms v1 vendor watch well-known www favicon.ico`.
- [ ] **Step 2: Run** `pnpm --filter @scorebug/control-plane test -- slug`. Expect FAIL: the module is not found.
- [ ] **Step 3: Implement `slug.ts`.** NFKD, then strip combining marks.
- [ ] **Step 4: Write the failing worker tests in `teams.test.ts`**
    - A created team has a slug matching `^eagles-[2-9a-hjkmnp-z]{5}$`.
    - PATCH `{name:'Hawks'}` keeps the slug.
    - The owner PATCHes `{slug:'eagles-club'}`, and then `teamBySlug('eagles-club')` is current and the old slug is `current:false`.
    - A second team PATCHing to `'eagles-club'` or to the first team's old slug gets 409 `slug_taken`.
    - A member (not owner) gets 403.
    - `{slug:'support'}` gets 400.
    - A team row with `slug NULL`, inserted by raw SQL, gets a slug when read through `GET /v1/teams/:id`.
    - Deleting the team removes its `team_links` rows.
- [ ] **Step 5: Run** `pnpm --filter @scorebug/control-plane test:worker -- teams`. Expect FAIL.
- [ ] **Step 6: Write migration `0007_team_links.sql`.**
    ```sql
    ALTER TABLE teams ADD COLUMN slug TEXT;
    CREATE UNIQUE INDEX teams_slug ON teams(slug);
    -- Every slug a team has had: old links redirect to the current one; none is reused.
    CREATE TABLE team_links(slug TEXT PRIMARY KEY, team_id TEXT NOT NULL REFERENCES teams(id), created_at INTEGER NOT NULL);
    CREATE INDEX team_links_team ON team_links(team_id);
    ```
    Then update `test-worker/migrations.test.ts` if it lists tables.
- [ ] **Step 7: Implement the Directory side.**
    - `createTeam` inserts the slug in the same batch as the team.
    - Reads assign a missing slug (`ensureSlug(row)`): insert into `team_links`, then `UPDATE teams SET slug=? WHERE id=? AND slug IS NULL`, and retry with a new suffix on a unique conflict, up to 5 times.
    - `setSlug(teamId, slug)` returns `'ok' | 'taken'`.
    - `teamBySlug`.
    - Deletion removes the team's `team_links` rows before `teams`.
- [ ] **Step 8: Run** both test commands. Expect PASS.
- [ ] **Step 9: Commit** "Team slugs: a permanent watch link per team, old links kept".

### Task 2: The view input plays as HLS; recordings are cleaned up

**Files:**

- Modify: `apps/control-plane/src/worker/stream.ts`
- Modify: `apps/control-plane/src/worker/team-stream.ts`: `ensureInput`, `endNow`, `sweep`, `view()`
- Modify: `packages/protocol/src/team-stream.ts`: `TeamStreamView.posterUrl`
- Modify: `apps/control-plane/test-worker/fake-media.ts`
- Test: `apps/control-plane/test-worker/stream.test.ts`, `apps/control-plane/test-worker/team-stream.test.ts`

**Interfaces:**

- Produces:
    - `LiveInput.playbackUrl: string | null`. This is the HLS manifest URL, from the resource's `playback.hls`.
    - `LiveInput.recording: boolean`, true when `recording.mode === 'automatic'`.
    - `StreamApi.createInput(name, options: { record: boolean })`.
    - `StreamApi.setRecording(uid: string, record: boolean): Promise<LiveInput | null>`. It sends a PUT with the input's `recording.mode`.
    - `StreamApi.deleteRecordings(inputUid: string): Promise<number>`. It lists the input's videos, deletes each one, and returns the count.
    - `posterUrl(playbackUrl: string, height: number): string`, exported from `stream.ts`. It returns `<origin>/<inputUid>/thumbnails/thumbnail.jpg?height=<h>`.
    - `TeamStreamView.posterUrl: string | null`. It is non-null only while `state === 'live'` and the view input has a playback URL, with height 360.
    - `TeamStream.viewPlayback(): { hlsUrl: string; posterUrl: string } | null`. Task 3 uses it.

- [ ] **Step 1: Write the failing tests in `stream.test.ts`**, using the existing fetch-recorder pattern.
    - `createInput(name, {record:true})` POSTs `recording: {mode:'automatic'}`, and the result has `playbackUrl` from `playback.hls` and `recording: true`.
    - `{record:false}` POSTs mode `'off'`.
    - `setRecording('u', true)` PUTs to `/live_inputs/u` with `recording.mode: 'automatic'`.
    - `deleteRecordings('u')` GETs `/live_inputs/u/videos`, then DELETEs `/stream/<v1>` and `/stream/<v2>`, and returns 2. A 404 on a video counts as deleted.
    - `posterUrl('https://customer-x.cloudflarestream.com/abc/manifest/video.m3u8', 630)` is `'https://customer-x.cloudflarestream.com/abc/thumbnails/thumbnail.jpg?height=630'`.
- [ ] **Step 2: Write the failing tests in `team-stream.test.ts`**, with the fakes extended to match.
    - A new team's `view` input is created with `record:true`, and its `camera` input with `record:false`.
    - A stored view input with `recording:false` is switched on with `setRecording` at the next start, and the camera input is left alone.
    - End stream calls `deleteRecordings(view.uid)` after the container stops. A failure there is logged and the end still finishes.
    - `sweep()` while off calls `deleteRecordings`.
    - `view().posterUrl` is null while starting and set once live.
- [ ] **Step 3: Run** `pnpm --filter @scorebug/control-plane test:worker -- stream`. Expect FAIL.
- [ ] **Step 4: Implement it.**
    - `ensureInput(kind)` passes `{record: kind === 'view'}` to `createInput`, and calls `setRecording(uid, true)` when a view input comes back with `recording:false`.
    - Add a `'recordings'` step to `endNow`, after `'container'`.
    - The sweep runs `deleteRecordings` inside the off-state lock.
- [ ] **Step 5: Run** the worker tests and `pnpm -r typecheck`. Expect PASS.
- [ ] **Step 6: Commit** "Stream: the view input plays as HLS; its recordings go when the stream ends".

### Task 3: The team page `scorebug.live/<slug>`

**Files:**

- Create: `apps/control-plane/src/worker/team-page.ts`: routes and HTML
- Create: `apps/control-plane/public/team.js`: the page script, plain ES2020 with no build step
- Create: `apps/control-plane/public/vendor/hls.light.min.js`: hls.js 1.6.x `dist/hls.light.min.js`, copied from npm with its license header kept
- Create: `apps/control-plane/public/vendor/README.md`: the hls.js version and source
- Create: `apps/control-plane/public/media/og-team.png` (1200×630, the brand card) and `og-team.svg`, its source
- Modify: `apps/control-plane/src/worker/team-object.ts`: RPC `publicState()`
- Modify: `apps/control-plane/src/worker/app.ts`: mount `teamPageRoutes()` last, before `notFound`
- Modify: `apps/control-plane/src/worker/site.ts`: export `STYLE` tokens, `CONTACT_EMAIL`, `appStoreButton`
- Modify: `.prettierignore`: `apps/control-plane/public/vendor/`
- Test: `apps/control-plane/test-worker/team-page.test.ts` (new)

**Interfaces:**

- Consumes:
    - From Task 1: `Directory.teamBySlug` and `Team.slug`.
    - From Task 2: `TeamStream.viewPlayback()`.
- Produces:
    - `TeamObject.publicState(teamId: string): Promise<PublicTeamState>`.
        ```ts
        type PublicMatch = {
            id: string;
            teams: Teams;
            scheduledAt: string | null;
            court: string | null;
            tournament: string | null;
        };
        type PublicTeamState = {
            live: boolean; // stream.state === 'live'
            youtubeVideoId: string | null; // broadcast id, only while live
            hlsUrl: string | null; // only while live
            posterUrl: string | null; // only while live (height 720)
            onAir: PublicMatch | null;
            upcoming: PublicMatch[]; // ruling 11
        };
        ```
    - Routes, in `teamPageRoutes()`:
        - `GET /:slug` is the page.
        - `GET /:slug/now` returns JSON `{ live, player: {youtube, hls, poster} | null, status: string, stage: string | null, below: string }`. `stage` is the not-live card HTML, null while live; `below` is the sections under the player.
        - `GET /:slug/player` is the player-only page for the app.
    - The app opens `<PUBLIC_URL>/<slug>/player`.
- **Page content and design:** the prototype from the design pass (mobile first, the site's dark tokens, Barlow Condensed).
    - **Header:** a crest (`shortName` on the team color, 44pt, radius 12), the team name (2 lines max), and a status line: a dot, then "Live now · <tournament>" or "Not live right now". On the right is a Share button: icon only under 420px wide; Web Share API, or else copy with "Link copied".
    - **Stage:** a 16:9 stage, full-bleed on phones and rounded 18 from 720px up. It has no LIVE badge over the video, because the badge covers the scorebug.
    - **Off-air card:** team-color radial glows over `--surface` with a faint net grid, "NOT LIVE RIGHT NOW", then "NEXT · <day time> · Court 3" and "<Home> vs <Away>". With nothing upcoming, the second line is "<Team>'s next stream will play here".
    - **Live sections:** "On court now" (two color chips, names, VS, then court · tournament · "Started h:mm") and "Up next" (a list).
    - **Off sections:** "Schedule", the same list with the next row tinted in the team color.
    - **List row:** time in Barlow (`8:55`, plus `AM · SAT` below), or `Next` and `No time` for an untimed match; then the matchup; then court · tournament.
    - **Hint:** "This page plays the stream on its own when it starts. No need to reload." It shows only when not live.
    - **Footer:** the icon with "Streamed with Scorebug", linking to `/`.
    - **Empty schedule:** "No matches scheduled yet."
- **Headers:**
    - The page and `/player`:
        - `Cache-Control: no-store`, `X-Robots-Tag: noindex, nofollow`, `Referrer-Policy: strict-origin-when-cross-origin` (YouTube embeds need the referrer), `X-Content-Type-Options: nosniff`.
        - The CSP: `default-src 'none'; script-src 'self' https://www.youtube.com https://s.ytimg.com; style-src 'unsafe-inline'; img-src 'self' data: https://*.cloudflarestream.com https://i.ytimg.com; media-src 'self' blob: https://*.cloudflarestream.com; connect-src 'self' https://*.cloudflarestream.com; worker-src blob:; frame-src https://www.youtube-nocookie.com https://www.youtube.com; font-src 'self'; base-uri 'none'; form-action 'none'`. The page adds `frame-ancestors 'none'`; `/player` omits it.
    - `/now`: JSON, `Cache-Control: no-store`. It is also cached for 5 s per slug in `caches.default`, keyed by slug and the time zone, to protect the object.
- **Meta:**
    - `<meta name="robots" content="noindex, nofollow">`.
    - `og:title` is "<Team> · Live on Scorebug"; `og:description` is "Live now: Eagles vs Hawks", or "Next: Eagles vs Hawks · Sat 8:55 AM", or "Watch <Team>'s matches live."
    - `og:image` (ruling 10), `og:url`, `twitter:card summary_large_image`.
    - `<link rel=canonical>` is the current slug.
- **`team.js`:**
    - Every 15 s while `document.visibilityState === 'visible'` (and at once on becoming visible), fetch `location.pathname.replace(/\/player$/,'') + '/now'`.
    - Always replace the status, and the `#below` HTML (absent on /player).
    - Rebuild the stage only when `live`, or which player is used, changes.
    - **YouTube player:** load `https://www.youtube.com/iframe_api` once, then `new YT.Player(el, {host:'https://www.youtube-nocookie.com', videoId, playerVars:{autoplay:1, mute:1, playsinline:1, rel:0}, events:{onError}})`. `onError` with 100, 101, 150 or 153 switches to HLS when `hls` is set.
    - **HLS player:** `<video controls autoplay muted playsinline poster>`. Use native playback when `canPlayType('application/vnd.apple.mpegurl')`, else load `/vendor/hls.light.min.js` once. hls.js retries the manifest (the 204 just after start) with its default network retries.
    - Below a YouTube stage, a small link "Not playing? Use the Scorebug player" forces HLS for the session (sessionStorage).
    - The script starts from `data-*` attributes on `#stage` (`data-live`, `data-youtube`, `data-hls`, `data-poster`), so the first paint needs no fetch.
- **Unknown, old and uppercase slugs:**
    - An unknown slug gets a 404 HTML page, noindex: "This team link doesn't work. Ask the team for a new one." It has a link to `/`.
    - An old slug gets a 301 to `/<current>`, also for `/now` and `/player`.
    - A slug with uppercase gets a 301 to lowercase.
    - Paths not matching `^/[A-Za-z0-9-]{3,40}(/now|/player)?$` fall through to `notFound`.

- [ ] **Step 1: Write the failing tests in `team-page.test.ts`.**
    - **Setup:** the harness, a team through the API, and the fakes from Task 2. Use the local container fake so the stream goes live through `workerStatus`, as `team-stream.test.ts` does.
    - **Off page:**
        - GET `/<slug>` returns 200 with `text/html`, `x-robots-tag: noindex, nofollow`, and a CSP containing `frame-src https://www.youtube-nocookie.com`.
        - The body contains the team name, `NOT LIVE RIGHT NOW` (case-insensitive), the next upcoming match's teams, and `<meta name="robots" content="noindex, nofollow">`.
        - It has `og:image` `…/media/og-team.png`, and no `.m3u8`.
    - **Time zone:** with `cf.timezone = 'America/Los_Angeles'`, a match at `2026-12-12T16:55:00Z` renders `8:55` and `AM · SAT`.
    - **Live with no YouTube:**
        - `/now` returns `live:true`, `player.hls` ends with `/manifest/video.m3u8`, `player.youtube:null`, `stage:null`, and `below` contains "On court now" only when a match is on air.
        - The page's og:image is the Stream poster URL with `height=720`.
    - **Live with YouTube:** `player.youtube` is the fake broadcast ID.
    - **End stream:** after it, `/now` returns `live:false` and `stage` contains `NOT LIVE`.
    - **Score:** the page never contains the on-air match's points, for example after 3 points the HTML has no `>3<` inside the on-court card. Assert that the card has no score element.
    - **Old slug:** a slug changed with PATCH makes the old `/<old>` return 301 `Location: /<new>`, and the same for `/<old>/now`.
    - **Uppercase:** `/Eagles-…` returns 301 to lowercase.
    - **Unknown:** returns 404 HTML with noindex.
    - **Reserved paths:** `/support` still serves support, and `/v1/me` still returns 401 JSON.
    - **Player page:** `/<slug>/player` returns 200, has no `frame-ancestors` in its CSP, and has `#stage` with `data-live`.
    - **Upcoming list:** at most 10 matches, and none ended or on air.
- [ ] **Step 2: Run** `pnpm --filter @scorebug/control-plane test:worker -- team-page`. Expect FAIL.
- [ ] **Step 3: Implement `publicState` and `team-page.ts`.**
    - Reuse `page()`-style helpers from `site.ts`. Export what is needed; don't copy them.
    - Write the times formatter `formatWhen(iso, timeZone): {time, meridiem, day}` with `Intl.DateTimeFormat('en-US', …)`, falling back to UTC on a bad zone.
- [ ] **Step 4: Run** the tests. Expect PASS.
- [ ] **Step 5: Write `team.js`, vendor hls.js, and add the OG card.**
    - Render the OG card from `og-team.svg` with `rsvg-convert` or resvg. It shows the Scorebug icon, "LIVE VOLLEYBALL" in Barlow, and "scorebug.live".
    - Run `pnpm format:check`.
- [ ] **Step 6: Verify in a real browser against `wrangler dev`.**
    - Use the LocalWorker from `ios/README.md`, at phone width (375×812) and desktop width.
    - Check the off state, then go live with the test pattern pushed to a real Stream view input, then end.
    - The page must switch both ways without a reload. Save screenshots to the scratchpad.
- [ ] **Step 7: Commit** "scorebug.live/<team>: the team's permanent watch page".

### Task 4: Camera frames on the server

**Files:**

- Create: `apps/control-plane/src/worker/team-frames.ts`
- Modify: `apps/control-plane/src/worker/device-routes.ts`: `cameraRoutes` gains `PUT /frame` and `GET /frame`
- Modify: `apps/control-plane/src/worker/team-stream.ts`:
    - `cameraState` adds `preview`.
    - `claimCamera` clears the frame.
    - The current-camera check is exposed as `isCurrentCamera(deviceId, epoch): boolean`.
- Modify: `apps/control-plane/src/worker/team-camera.ts` and `packages/protocol/src/team-stream.ts`: `CameraState.preview: { fps: 1 | 2 } | null`
- Modify: `apps/control-plane/src/worker/match-forwarding.ts`: `forward()` sends the body as an `ArrayBuffer`, not text, so JPEG bytes survive
- Test: `apps/control-plane/test-worker/camera.test.ts`, plus a unit test `apps/control-plane/test/team-frames.test.ts`

**Interfaces:**

- Produces:
    - `class TeamFrames { constructor(now: () => number); put(frame: {bytes: Uint8Array; deviceId: string; epoch: number}): void; latest(): {bytes: Uint8Array; seq: number; receivedAt: number} | null; ask(fps: 1 | 2): void; wanted(): {fps: 1 | 2} | null; clear(): void }`.
        - `wanted()` is the highest fps asked within `PREVIEW_WINDOW_MS = 10_000`.
        - `latest()` is null when the frame is older than `FRAME_STALE_MS = 10_000`.
    - `PUT /v1/teams/:teamId/camera/frame?deviceId=<id>&epoch=<n>`, from any member, with body `image/jpeg`.
        - It must start `FF D8` and be at most `MAX_FRAME_BYTES = 60_000`, else 400 `invalid_frame`.
        - A phone that is not the current camera gets 409 `{error:'not_camera'}`.
        - It returns 200 `{preview: {fps} | null}`.
    - `GET /v1/teams/:teamId/camera/frame?fps=1|2`, from any member.
        - It records the ask, then returns 200 `image/jpeg` with `ETag: "<seq>"`, `X-Frame-Age-Ms: <now - receivedAt>` and `Cache-Control: no-store`.
        - It returns 304 when `If-None-Match` matches, and 204 when there is no fresh frame.
    - The heartbeat's and the claim's `CameraState.preview` equals `frames.wanted()`.

- [ ] **Step 1: Write the failing unit tests in `team-frames.test.ts`.**
    - `wanted()` is null at first.
    - After `ask(1)` it is `{fps:1}`; after `ask(2)` it is `{fps:2}`.
    - Ten seconds and one millisecond after the last ask it is null.
    - A 1 fps ask after a 2 fps one, while both are inside the window, still gives 2.
    - `latest()` after `put` has `seq` 1, then 2.
    - `latest()` is null 10 001 ms after the put.
    - `clear()` empties it.
- [ ] **Step 2: Write the failing route tests in `camera.test.ts`.**
    - A member claims the camera with phone A, then GETs the frame with `fps=2`, which returns 204. The next heartbeat returns `preview: {fps: 2}`.
    - Phone A PUTs a 1 KB JPEG (bytes `FF D8 … FF D9`) and gets 200 `{preview:{fps:2}}`.
    - The GET returns 200 with identical bytes and an `ETag`. A GET with `If-None-Match` set to that ETag returns 304.
    - Phone B claims the camera; phone A's PUT with the old epoch returns 409 `not_camera`, and the GET returns 204 because the claim cleared the frame.
    - A body without `FF D8`, or larger than 60 000 bytes, returns 400.
    - A non-member gets 404 `team_not_found`.
    - Ten seconds and one millisecond with no ask (fake clock), the heartbeat's `preview` is null.
- [ ] **Step 3: Run** `pnpm --filter @scorebug/control-plane test:worker -- camera` and `pnpm --filter @scorebug/control-plane test -- team-frames`. Expect FAIL.
- [ ] **Step 4: Implement it.**
    - `TeamFrames` lives in the TeamObject's memory, not SQLite. The object constructs it with `Date.now`, or the test clock its deps already use.
    - Read the JPEG with `c.req.arrayBuffer()`.
- [ ] **Step 5: Run** the tests and `pnpm -r typecheck`. Expect PASS.
- [ ] **Step 6: Commit** "Camera frames: the latest JPEG, only while someone is looking".

### Task 5: ScorebugCore: slug, watch link, frames, preview request, Watch frame message

**Files:**

- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/Account.swift`: `Team.slug`, `TeamMembership.slug`, `TeamMembership.watchURL(base:)`
- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/AccountClient.swift`: `setTeamSlug`
- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/MatchHTTPClient.swift`: `TeamClient.uploadFrame`, `TeamClient.frame`
- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/TeamStream.swift`: `CameraState.preview`, `TeamStreamView.posterURL`
- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/WatchRemote.swift`: `Intent.watchCamera`, frame message
- Test: `AccountClientTests.swift`, `TeamStreamClientTests.swift`, `CameraStateTests.swift`, and a new `WatchRemoteFrameTests.swift`, all in `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/`

**Interfaces:**

- Produces:
    - `Team.slug: String` and `TeamMembership.slug: String`.
    - `TeamMembership.watchURL(base: URL) -> URL` returns `base/<slug>`. `watchPlayerURL(base:)` returns `base/<slug>/player`.
    - `AccountClient.setTeamSlug(_ teamId: String, slug: String, token: String) async throws -> Team`. A 409 `slug_taken` throws an error whose `code == "slug_taken"`; match how the client surfaces server codes today.
    - `TeamClient.uploadFrame(_ jpeg: Data, deviceId: String, epoch: Int, token: String) async throws -> PreviewRequest?`. It sends a PUT with `Content-Type: image/jpeg` and decodes `{preview}`.
    - `TeamClient.frame(fps: Int, ifNoneMatch: String?, token: String) async throws -> FrameFetch`, where:
        - `enum FrameFetch: Equatable { case frame(CameraFrame), unchanged, none }`.
        - `struct CameraFrame: Equatable, Sendable { let jpeg: Data; let age: Duration; let tag: String }`.
    - `struct PreviewRequest: Codable, Equatable, Sendable { let fps: Int }` and `CameraState.preview: PreviewRequest?`.
    - `TeamStreamView.posterURL: URL?`, decoded from `posterUrl`.
    - `WatchRemote.Intent.watchCamera` (JSON `{"type":"watchCamera"}`).
    - `WatchRemote.frameMessage(jpeg: Data, capturedAt: Date) -> [String: Any]?`. It returns nil when the JPEG is over 60 000 bytes. The keys are `"frame"` (Data) and `"frameAt"` (Double, seconds since 1970).
    - `WatchRemote.decodeFrame(_ message: [String: Any]) -> (jpeg: Data, capturedAt: Date)?`.

- [ ] **Step 1: Write the failing tests.**
    - Decoding `/v1/me` fixture teams with `"slug":"eagles-k3f9x"`.
    - `watchURL(base: URL(string:"https://scorebug.live")!)` is `https://scorebug.live/eagles-k3f9x`.
    - `setTeamSlug` sends `PATCH /v1/teams/t {"slug":…}`.
    - `uploadFrame` sends a PUT to `/v1/teams/t/camera/frame?deviceId=d&epoch=3` with the exact body bytes and the content type.
    - `frame(fps:2, ifNoneMatch:"\"4\"")` sends `If-None-Match`. A 304 gives `.unchanged`, a 204 gives `.none`, and a 200 with `X-Frame-Age-Ms: 1500` gives `.frame` with `age == .milliseconds(1500)` and `tag == "\"4\""`.
    - `CameraState` decodes `preview: {fps: 2}` and `preview: null`.
    - A `WatchRemote` frame round-trips, and a 70 000-byte JPEG gives nil.
    - `Intent.watchCamera` round-trips.
- [ ] **Step 2: Run** `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core`. Expect FAIL to compile.
- [ ] **Step 3: Implement it.** Follow the existing `send` helpers. Add a raw-body variant for the JPEG PUT and for the image GET; don't fork the error handling.
- [ ] **Step 4: Run** the tests. Expect PASS.
- [ ] **Step 5: Fix app call sites.**
    - Fix any `Team`/`TeamMembership` initializers in `ios/Sources` and `ios/AppModelTests` (for example `FakeScorebugServer`) so the app target and the model tests compile.
    - Run the `ScorebugModelTests` xcodebuild command from `ios/README.md`. Expect PASS.
- [ ] **Step 6: Commit** "ScorebugCore: watch links, camera frames and the Watch frame message".

### Task 6: The camera phone takes and uploads preview frames

**Files:**

- Create: `ios/Packages/ScorebugMedia/Sources/ScorebugMedia/PreviewFrameTap.swift`
- Modify: `ios/Packages/ScorebugMedia/Sources/ScorebugMedia/CaptureRecording.swift`: `CaptureRecording.init(source:session:publishingTap:frameTap:)`; `CaptureIngress.offer` hands accepted video samples to `frameTap?.offer(sample)` after `session.offer`
- Modify: `ios/Sources/Scorebug/Capture/FilmModel.swift`: `CurrentCapture.frames: PreviewFrameTap`, created next to `PublishingTap`
- Modify: `ios/Sources/Scorebug/Capture/CameraStreamModel.swift`: apply `answer.preview` to the tap's interval, and upload frames
- Test: `ios/Packages/ScorebugMedia/Tests/ScorebugMediaTests/PreviewFrameTapTests.swift` (new), `ios/FilmModelTests/CameraStreamModelTests.swift`

**Interfaces:**

- Consumes (Task 5): `TeamClient.uploadFrame` and `CameraState.preview`.
- Produces:
    - `public final class PreviewFrameTap: @unchecked Sendable`, with:
        - `public init(width: Int = 480, quality: Double = 0.5, clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now })`.
        - `public var fps: Int?`, locked. Nil means off.
        - `public var onFrame: (@Sendable (Data) -> Void)?`.
        - `public func offer(_ sample: CapturedMediaSample)`.
    - The tap emits at most one frame per `1/fps` s. It is busy while encoding on its own serial queue, and drops samples meanwhile.
    - Scaling keeps the aspect ratio to width 480: 1920×1080 becomes 480×270.
    - Encoding is CoreImage `CIContext.jpegRepresentation`, with the `kCGImageDestinationLossyCompressionQuality` option at 0.5. A frame over 60 000 bytes is re-encoded once at 0.3, and dropped if still too big.
- **CameraStreamModel:** after each claim or heartbeat answer, set `capture.frames.fps = answer.preview?.fps` for the current capture, and nil when not the camera (`moved`). Uploads:
    - `onFrame` hands the JPEG to the model on the main actor.
    - The model keeps only the newest pending frame.
    - It uploads with `uploadFrame` when none is in flight.
    - An answer's `preview` updates `fps` at once.
    - A 409 `not_camera` sets `fps = nil`. Errors are not shown to the user.

- [ ] **Step 1: Write the failing tests in `PreviewFrameTapTests`.**
    - Make `CMSampleBuffer`s from 1920×1080 BGRA `CVPixelBuffer`s at video kind, as other ScorebugMedia tests build samples.
    - With `fps = nil`, offering 10 samples gives no frames.
    - With `fps = 2` and a fake clock, two samples 100 ms apart give 1 frame, and a third at 600 ms gives a second.
    - The JPEG decodes with ImageIO to 480×270, starts with `FF D8`, and is at most 60 000 bytes.
    - Audio samples are ignored.
- [ ] **Step 2: Write the failing tests in `CameraStreamModelTests`**, using the fake server's camera routes and adding `frame` and `preview` support to `FakeScorebugServer`.
    - A heartbeat answer with `preview {fps:2}` sets the current capture's `frames.fps` to 2, and a later one with `preview: null` sets it to nil.
    - A frame produced while an upload is in flight is held. Only the newest of three is uploaded after the first finishes.
    - A `moved` answer turns frames off.
    - A 409 from the frame upload turns frames off.
- [ ] **Step 3: Run** `swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media` and the ScorebugModelTests command. Expect FAIL.
- [ ] **Step 4: Implement it.**
- [ ] **Step 5: Run** both. Expect PASS.
- [ ] **Step 6: Commit** "Camera phone: small preview frames, only while someone is looking".

### Task 7: CameraPreviewModel (scoring phones and the Watch relay)

**Files:**

- Create: `ios/Sources/Scorebug/Models/CameraPreviewModel.swift`
- Test: `ios/AppModelTests/CameraPreviewModelTests.swift` (new)

**Interfaces:**

- Consumes (Task 5): `TeamClient.frame` and `FrameFetch`.
- Produces: `@MainActor final class CameraPreviewModel: ObservableObject`, with:
    - `init(access: TeamAccess, fps: Int, client: @escaping (TeamAccess) -> MatchHTTPClient.TeamClient, now: @escaping () -> Date = Date.init)`.
    - `@Published private(set) var image: UIImage?`, plus `jpeg: Data?` for the Watch relay.
    - `@Published private(set) var capturedAt: Date?`.
    - `@Published private(set) var state: State`, where `enum State: Equatable { case waiting, showing, noCamera }`.
    - `func run() async` polls every `1/fps` s until cancelled, sending `ifNoneMatch` with the last tag.
        - `.frame` sets `capturedAt = now - age`.
        - `.none` for more than 3 s in a row, or a frame older than 5 s, gives `noCamera`.
        - A network error keeps the last image and, after 5 s, gives `noCamera`.
    - `var onFrame: ((Data, Date) -> Void)?` is for the Watch relay.

- [ ] **Step 1: Write the failing tests**, against `FakeScorebugServer` frames:
    - A frame shows and `state == .showing`.
    - The second poll sends `If-None-Match`, and `.unchanged` keeps the image.
    - Four `.none` polls at 1 fps give `.noCamera`, and the image becomes nil.
    - A frame with age 6 s gives `.noCamera`.
    - `onFrame` fires once per new tag.
    - Cancelling the task stops requests (the request count stays flat).
- [ ] **Step 2: Run** ScorebugModelTests. Expect FAIL.
- [ ] **Step 3: Implement it.** Use `ControlPollSchedule.run` if it fits the 500 ms interval; otherwise use a plain `Task.sleep` loop.
- [ ] **Step 4: Run** the tests. Expect PASS.
- [ ] **Step 5: Commit** "CameraPreviewModel: near-live camera frames for scoring phones".

### Task 8: App screens: watch link, player, scorer preview (redesigned whole)

**Files:**

- Create: `ios/Sources/Scorebug/UI/WatchLinkSheet.swift`
- Create: `ios/Sources/Scorebug/UI/WatchStreamView.swift`
- Create: `ios/Sources/Scorebug/UI/CameraPreview.swift`
- Modify: `ios/Sources/Scorebug/UI/StreamCard.swift`, redesigned whole
- Modify: `ios/Sources/Scorebug/UI/TeamView.swift`, redesigned whole with the link section
- Modify: `ios/Sources/Scorebug/UI/ScorerScreen.swift`, redesigned whole with the preview
- Modify: `ios/Sources/Scorebug/UI/CameraControls.swift` or `CameraScreen.swift`: the `•••` item "Share watch link" opens `WatchLinkSheet`
- Modify: `ios/Sources/Scorebug/UI/ScoringComponents.swift`: `WatchLinkMenuItem` opens the sheet with the team page, not YouTube
- Modify: `ios/AppUITests/ScreenTourTests.swift`: shots for the link sheet, the live card with poster, the player, and the scorer with the preview open and shut
- Modify: `ios/AppUITests/LocalWorker/dev-worker.ts` if needed: a dev route to put a test frame, `POST /dev/teams/:teamId/frame`

**Interfaces:**

- Consumes:
    - From Task 5: `TeamMembership.slug`, `watchURL`, `watchPlayerURL`, `TeamStreamView.posterURL` and `setTeamSlug`.
    - From Task 7: `CameraPreviewModel`.
- Produces:
    - `WatchLinkSheet(team: TeamMembership, base: URL, canEdit: Bool)`:
        - A large QR code (`QRCodeImage`), then the link in Barlow, for example "scorebug.live/eagles-k3f9x".
        - Under it: **Share** (a `ShareLink`, subject "Watch <Team> live", message "Watch <Team> live: <url>"), then **Copy**.
        - For owners, **Change link**, which edits the part after `scorebug.live/`. It validates as the server does and shows "That link is taken" on 409.
        - A note: "Parents can bookmark it. It plays whenever the team is live."
    - `WatchStreamView(url: URL, title: String)`: a full-screen cover with a black `WKWebView` (`allowsInlineMediaPlayback`, `mediaTypesRequiringUserActionForPlayback = []`) loading `watchPlayerURL`, and a top bar with close and Share.
    - `CameraPreviewPanel(model: CameraPreviewModel, canWatch: Bool, watch: () -> Void)`:
        - A collapsible card. Collapsed, it is one 44pt row: camera symbol, "Camera", the age ("Live", or "3 s ago" when older than 2 s), and a chevron.
        - Expanded, it is a 16:9 frame (rounded 14). "No picture from the camera" shows on `noCamera`. A **Watch stream** capsule sits bottom-right, only when the stream is live.
        - The open state persists with `@AppStorage("scorer.previewOpen")`, default false.
        - Polling runs only while it is open and on screen.
- **StreamCard redesign:**
    - **Row 1:** the status row, as now.
    - **Row 2:** the watch row, in every state.
        - On the left, a 16:9 tile (96×54, radius 10): the live poster (`AsyncImage(posterURL)`, refreshed every 20 s while live) with a play glyph; when not live, a team-color tile with the crest initials.
        - Then the link text ("scorebug.live/eagles-k3f9x") with a subtitle: "Watch now" while live, else "Your team's watch link".
        - A **Share** circle (`square.and.arrow.up`) opens `WatchLinkSheet`.
        - Tapping the tile or text while live opens `WatchStreamView`; when off it opens `WatchLinkSheet`.
    - **Row 3:** the camera row while live, and Start stream while off.
    - The YouTube share (`ShareWatchLink`) goes. YouTube is shown in the details sheet only as where the stream also goes.
    - The on-air and next matches must still show on SE without scrolling, as part 3 required. Check it in the tour.
- **TeamView:** a "Watch link" section near the top, with the link, Share, QR and (owners) Change link. Take a fresh look at the whole screen's order and grouping, and don't append a row to the bottom.
- **ScorerScreen:**
    - The preview panel sits between the match picker and the board, for members (`.team` source).
    - Its expanded height must leave the score halves at least 220pt on SE: cap the frame height at `min(width * 9/16, 180)`.
    - **Watch stream** opens `WatchStreamView`.

- [ ] **Step 1: Take before screenshots** of the Home live card, Team, Scorer and the Camera `•••`, from the tour against the LocalWorker on iPhone SE (3rd generation) and iPhone 17 Pro Max. Read them before designing.
- [ ] **Step 2: Build** the views and wire them in.
- [ ] **Step 3: Build the simulator app** with the `xcodebuild build … NativeCI` command from `ios/README.md`. Expect `BUILD SUCCEEDED`.
- [ ] **Step 4: Run the tour on SE and Pro Max, dark and light.**
    - Run `testScheduleTour`, `testScorerTour` and `testCameraTour`, with the new shots, using `TEST_RUNNER_SCOREBUG_TEST_TOUR` and `TEST_RUNNER_SCOREBUG_TEST_API_URL`.
    - Read every PNG.
    - Fix overlap, truncation and layouts that need scrolling on SE.
- [ ] **Step 5: Run ScorebugModelTests.** Expect PASS.
- [ ] **Step 6: Commit** "App: share the team's watch link, watch the stream, preview the camera".

### Task 9: Watch frames over WatchConnectivity

**Files:**

- Modify: `ios/Sources/Scorebug/Watch/PhoneWatchLink.swift`
- Modify: `ios/Sources/ScorebugWatch/WatchLink.swift`
- Modify: `ios/Sources/ScorebugWatch/App.swift`: a minimal `WatchCameraView`, reached from `WatchMoreView`
- Test: `ios/AppModelTests/PhoneWatchRelayTests.swift` (new), for the relay logic split out of WCSession

**Interfaces:**

- Consumes:
    - From Task 5: `WatchRemote.Intent.watchCamera`, `frameMessage` and `decodeFrame`.
    - From Task 7: `CameraPreviewModel`.
- Produces:
    - `@MainActor final class WatchFrameRelay`, with:
        - `init(makePreview: @escaping () -> CameraPreviewModel?, send: @escaping ([String: Any]) -> Void, now: @escaping () -> Date = Date.init)`.
        - `func requested()` (re)starts a 1 fps preview, for at most `RELAY_WINDOW = 10` s after the latest request.
        - Each new frame is sent with `WatchRemote.frameMessage`.
        - After the window the preview task is cancelled.
        - `makePreview` returns nil when no team is open, or when the open match was joined with a code; then nothing is sent.
    - `PhoneWatchLink` routes `.watchCamera` to `relay.requested()`. It sends frames only while `isReachable`, with `sendMessage(…, replyHandler: nil)`.
    - `WatchLink`:
        - `@Published private(set) var frame: (jpeg: Data, capturedAt: Date)?`.
        - `func watchCamera()` sends `.watchCamera` every 5 s while a view needs it.
    - `WatchCameraView` shows the frame fit to 16:9, "N s ago" under it, and "No picture yet" while empty.
- **API for part 6** (put it in `docs/api.md` under "Watch frames" and in the PR):
    - The Watch sends `WatchRemote.Intent.watchCamera` at least every 5 s while it shows a frame.
    - The phone answers with messages `["frame": Data(JPEG ≤ 60 000 bytes, ~480×270), "frameAt": Double]` at about 1 fps, for 10 s after the latest request.
    - Decode them with `WatchRemote.decodeFrame`.

- [ ] **Step 1: Write the failing tests for `WatchFrameRelay`.**
    - `requested()` starts the preview, and two frames give two sends with decodable frame messages.
    - 11 s with no request (fake clock, preview cancelled) sends nothing more.
    - A `nil` preview gives no sends.
    - A second request within the window does not start a second preview.
- [ ] **Step 2: Run** ScorebugModelTests. Expect FAIL.
- [ ] **Step 3: Implement it** and wire it in. Build the Watch app with the `NativeCI` build, which embeds it.
- [ ] **Step 4: Run it on the simulators.**
    - Run the phone simulator with a paired Watch simulator, against the LocalWorker with the dev frame route.
    - Open the camera view on the Watch, screenshot it at 41 mm and 49 mm, and read the screenshots.
- [ ] **Step 5: Commit** "Watch: the camera frame, relayed by the phone".

### Task 10: Docs, whole-system check and ship

**Files:**

- Modify: `docs/api.md`: team slug, the team page routes, `/now`, the camera frame routes, `CameraState.preview`, Watch frames
- Modify: `docs/architecture.md` (viewing path), `ios/README.md` (Home card, Team link, Scorer preview, Watch camera) and `apps/control-plane/README.md`
- Modify: `apps/control-plane/src/worker/site-legal.ts`, if the privacy policy must mention the public team page and camera preview frames. Frames are held in memory only and not stored. The page is unlisted (noindex).

- [ ] **Step 1: Update the docs.** Run `pnpm format:check`.
- [ ] **Step 2: Run the full CI set locally.**
    - `pnpm -r typecheck && pnpm test && pnpm --filter @scorebug/control-plane test:worker && pnpm -r build && pnpm format:check`.
    - The three `swift test` packages.
    - ScorebugModelTests.
    - The NativeCI build.
    - All must pass.
- [ ] **Step 3: Check the whole system locally.**
    - Run `wrangler dev` with containers on, and real Stream, as in part 3's on-device kit.
    - Start the stream and film on the simulator (test pattern).
    - Open `/<slug>` in a browser: it switches to the player without a reload and plays HLS.
    - The scorer simulator's preview shows frames at about 2 fps.
    - End the stream: the page returns to "Not live right now", and the view input's recordings are deleted (the Stream API lists none).
- [ ] **Step 4: Commit**, push, open the PR with the rulings and the part 6 frame API, turn Auto-fix on, rebase on main, wait for `gh pr checks --watch --fail-fast`, then `gh pr merge --squash --delete-branch`.
- [ ] **Step 5: Check production after the deploy.**
    - `curl -sI https://scorebug.live/<a real team slug>` returns 200 with noindex.
    - Open the page at phone width in a browser.
    - Check the Worker logs for errors.
