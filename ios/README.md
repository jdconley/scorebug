# Scorebug Live for iOS

The iPhone and iPad app films volleyball, keeps score and streams to a team watch link with
a scoreboard on the video. YouTube is optional. The iPhone app includes Apple Watch scoring.
`Project.yml` (XcodeGen) defines these targets:

- **Scorebug**: the iPhone and iPad app, bundle `live.scorebug.app`. iOS 17 or later.
- **ScorebugWatch**: the Watch app, embedded in the iPhone app. watchOS 10 or later.
- **ScorebugModelTests**: macOS unit tests for the app's view models, capture, streaming and
  recording (`AppModelTests` and `FilmModelTests`). No simulator needed.
- **ScorebugAppUITests**: a screenshot tour of the screens against a local Worker (see below).

Swift packages in `Packages/`:

- `ScorebugCore`: the API client (accounts and sign-in, teams, invites, matches, YouTube), links and
  codes, the scoring outbox, team names and colors, court sides, set point, the Watch protocol and
  the stream quality ladder.
- `ScorebugMedia`: camera capture, the segmented local recording (with a playable MP4 mirror) and the publishing
  session that feeds the stream.
- `ScorebugStreaming`: the SRT publisher ([README](Packages/ScorebugStreaming/README.md)).

## What the app does

The app talks to the hosted service at `https://scorebug.live`, the Worker in
`apps/control-plane/src/worker`. The app never says home or away: the match editor and the
scoring screens use Team 1, Team 2 and the team names.

1. **Welcome.** The app checks age before signup, including for invitation links. Under 13
   can watch on the web with an adult. Ages 13–17 need a signed-in parent or legal guardian to
   issue a code in Settings → Parent permissions. Teens can join teams and score. Adults can also
   manage teams, edit schedules, film, broadcast and connect services. After acceptance, App
   Attest proves to the Worker it's the real app on a real iPhone, and the session token goes in the
   Keychain. **Create a team** and **Join a team** work at once; Join takes a team invite code (and
   asks the name teammates will see) or a six-character code to score one match. **Sign in** (Sign
   in with Apple, or Google in a system sheet) is for someone who has teams elsewhere or wants to
   keep these: it links to this phone's account or, when that Apple ID or Google account already
   has an account, signs in to it and moves this phone's teams there. An account with no team comes
   back to Welcome.
2. **Home (the Schedule).** One team's day; tap the team name to switch teams, **Join with a code**
   or make a **New team**. The people button opens Team and the gear opens Settings. At the top, the
   team's one stream, kept short: a status row (**OFF**, **STARTING**, or **LIVE** with health
   `Good · 1080p` and when it ends, `Ends 10:45 PM` or `Ends in 25 min` in amber), a watch row in
   every state (a 16:9 live poster tile with play glyph while live that opens the full-screen
   `/:slug/player` stream viewer, or the team's crest tile when off that opens the watch link
   sheet; the team's `scorebug.live/<slug>` link; and a Share circle), and then the camera phone
   row while running (or **Open camera** when no camera is connected yet) or **Start stream** (adult
   member) while off. Tap the status row (or active camera row) for the stream's details: **Open
   camera** / **Take over camera**, **Also on YouTube**, **Show camera between matches**, **Add 2
   hours** and **End stream** (owners). Below, matches are grouped by day (**Today**, **Tomorrow**,
   **Yesterday**, etc.): the match on air, the next one, later ones (time, court, tournament) and
   those ended in the last day with their final score. Tap a match to score it; swipe or hold an
   upcoming one to edit or delete it; **Reorder** drags the ones at any time (timed ones keep time
   order). **Add matches** opens the compact match entry sheet. **Recordings** is at the end.
   **Score** and **Camera** stay at the bottom edge.
3. **Team.** Tap the people button on Home. Near the top, **Watch link** shows the team's permanent
   `scorebug.live/<slug>` URL, a scannable QR code (tap for the full-screen sheet), **Share** and
   (for owners) **Change link**. Below, the owner can optionally connect a YouTube channel with
   **Connect a YouTube channel**, and can switch channels, **Reconnect YouTube**, or **Check
   again** while a new channel waits out YouTube's 24 hours before it can stream. Adult members go live
   on that channel with no YouTube setup of their own. The owner also renames the team, invites
   people (**Invite people**, by email or with a link and an eight-character code), revokes invites
   and removes members. Anyone can **Leave team**.
4. **Links.** `https://scorebug.live/invite/<code>` opens a team invite and
   `https://scorebug.live/join/<code>` joins one match as a scorer. The app always asks before it
   joins. The Worker serves the `apple-app-site-association` file for these universal links.
5. **Match editor.** Compact entry built for both pool play (batching several matches ahead of time)
   and bracket play (one match at a time). Shared tournament-day settings sit in a collapsible header
   (your team, day, court, tournament, format and scoreboard style, prefilled from the team and latest
   match). Each compact opponent card collects only opponent name, short name (auto-filled from the
   name), color and optional time, with **Add another match** to queue multiple matches at once.
   **Add to schedule** / **Add N matches** schedules them in order; a single match also offers
   **Start now**. An upcoming match opens the same editor with **Save changes** and **Delete match**.
6. **Camera (landscape).** Opening it makes this phone the team's camera (a relaunch resumes the
   claim without taking it back). Over the picture: at the top, leave (until filming), the status
   (**LIVE** when the team stream is live and this phone is sending it, **REC** when it only
   records, **OFF**), the time filmed and the stream's health (`Good · 1080p`) or a word on it
   (`Stream off`, `Reconnecting…`), the format chip (`1080p · 30`: resolution, frame rate,
   stabilization and a grid; fixed while filming) and **•••**. On the right, the lens buttons (or a
   pinch, or a drag on them) and the shutter, which starts and stops the camera session: it
   records, and publishes SRT to the team's camera input whenever the stream is starting or live,
   at 30 frames a second whatever is recorded. At the bottom, the match on air with its score, or
   between matches the next one with **Start match** (one phone can film and score). Tap to focus,
   hold to lock, drag up or down for exposure; once a match is going, tap the left or right half
   of the picture to give the team on that side a point, and the arrow undoes. When the match on
   air changes, the recording rolls over to a new file (splitting retroactively at the nearest 2 s
   segment when an offline match end arrives late) and a toast says "Saved to Photos: Eagles
   vs Hawks" (a problem, like a video that didn't save, stays up until dismissed). Scoring offline
   shows an `Offline · N to sync` pill above the score strip and any discarded-changes notice under
   the status bar. When another
   phone takes the camera, the status reads "Streaming moved to <phone>" with **Take over**; this
   phone keeps recording (REC, still rolling over at each match end) until its shutter stops it.
   **•••** has **Switch sides**, **End set**,
   **End match**, **Invite scorer** (a QR code, a six-character code and a share link), **Share
   watch link** (the team's permanent `scorebug.live/<slug>` link and QR code) and **How it works**,
   the animation shown the first time. While a teammate has the camera preview open on a scoring
   phone or Watch, the camera phone also uploads small 480×270 preview JPEGs at 1–2 fps.
7. **Set point.** The scorer confirms the set ("Cascade wins set 3?"): **End set** or **End match**,
   **Undo last point**, or **Keep playing**. Switching sides is rare, so it lives in **•••** rather
   than interrupting between sets.
8. **Scorer.** A team member taps **Score** on Home (or a match in the list). Anyone else joins one
   match with the code or the link. The scorer is portrait. At the top: leave, the stream's status
   (`Live · Good`, `Live · Poor`, `Starting…`, `Off` or `No camera`) and **•••** (**Switch sides**,
   **End set**, **End match**, **Share watch link**). Below, the match picker: every match not over,
   the one on air or else the next one first (a code scorer has only its match). For team members, a
   collapsible **Camera** preview sits between the picker and the board (collapsed by default;
   expanded, it polls at 2 fps only while open, stays capped at 180 pt so the score halves keep
   their room on SE, and offers **Watch stream** while live). Once the match has started,
   two large team-colored halves, **Undo** and the set-point prompt. Between
   matches, the next one ("Next · 9:30 AM · Court 3") with **Start match**, which puts it on air;
   if another match is still going it asks "End Eagles vs Hawks first?" (**End it** or **Keep
   both**). After a match ends, **Done** moves on to the next one. Scoring works offline: taps
   apply immediately through the local scoring engine and persisted operation log, the match header
   shows `Online`, `Syncing…` or `Offline · N to sync`, and a cached day survives an offline
   relaunch. If another device took over while this phone was offline, a sticky notice ("Scored on
   another device while you were offline") lists what was discarded until **OK** is tapped. Scoring
   moves to the phone that last took it; the other phone shows **Take over**.
9. **Recordings.** Each recording, grouped by day, with its teams and result, time, length and
   resolution, and one state: **In Photos**, **Saving to Photos…**, **Not saved** (with **Save to
   Photos**) or **Interrupted** (with **Recover**). Every recording moves into Photos when it stops,
   named like `2026-12-06 0855 Eagles vs Hawks.mp4`; only a small row stays in the app. Tapping a
   row plays it (from Photos once it's there), in any orientation. Each row can also be deleted
   in-app (removing local files after confirmation, or requesting PhotoKit deletion for saved videos),
   and rows whose videos were removed in Apple Photos are pruned automatically when the list loads.
10. **Settings.** The account: the name teammates see (tap to change) and how it's kept. A device
    account offers Sign in with Apple or Google to keep its teams. A signed-in one lists its Apple
    and Google sign-ins, can add the other, and has **Sign out**, which starts the phone fresh on a
    new device account. Then the team tools: **Camera** (the format, stabilization, grid and the
    lens the camera opens at) and **AI agent**, which explains how to connect Claude or Muse to
    `https://scorebug.live/mcp` so it adds a team's matches from a tournament link (a device account
    is asked to sign in with Apple or Google first, since the agent signs in on the web). Last,
    **Delete account**, which asks first, deletes the account on the server (`DELETE /v1/me`),
    disconnects its agents and starts the phone fresh. Recordings stay in Photos.

Debug builds can use another server: the **Server** button on Welcome, Settings → Developer, or the
`SCOREBUG_TEST_API_URL` environment variable. Changing the server starts the phone fresh on it. The
Simulator has no App Attest, so a Debug Simulator build sends a stand-in attestation that only the
local Worker (`AppUITests/LocalWorker`) accepts.

### Watch

The Watch needs no setup and works across every size from 40 to 49 mm. While the paired iPhone has
Scorer or Camera open, the Watch is a two-page horizontal swipe (**Score** or **Matches** on the
left, **Stream** on the right, with no page dots):

- **Score:** toolbar **Undo** (top-leading), **•••** match menu (top-trailing), plain `Set N` title
  centered beside the clock, two team-colored targets with dynamically scaled points and set pips
  (`setsToWin`), and a quiet **Live** or **Stream off** button that opens the **Stream** page.
  **Poor stream** and **Stream down** appear as soon as the phone reports trouble. The Digital
  Crown never changes the score.
- **Prompts:** non-scrolling Set Point (winner-colored card `SET 2 TO WILDCATS? 25–23`, `[Play on]`
  / `[End set]`, Undo top-leading) fits 40 mm without scrolling.
- **Match menu (`•••`):** End set N (with leader detail and confirmation), Change match, Switch sides,
  End match (with confirmation), and Take over scoring when another device holds the seat.
- **Match picker:** shown between matches or via Change match — a **Next** hero card (time, court,
  team color bars, green **Start match** button) and **Later** rows that promote to the hero on tap.
- **Stream:** 16:9 live camera preview frame (up to ~1 fps, relayed by the paired iPhone only while
  this page is visible) with an age badge, stream health word + dot, Quality (rung and bitrate),
  Backlog, and iPhone / offline queue status (plus an OK-dismissible notice if offline taps were
  discarded).

Taps go to the iPhone over WatchConnectivity (`WatchBridge` / `PhoneWatchLink`) and run through the
iPhone's own match day and operation logs, so the Watch holds no server credential. It needs the
iPhone in range. The Watch persists only the last live state it received from the iPhone (ignoring
lagged WatchConnectivity `applicationContext` updates that could revert the score after a relaunch).
On launch or wake it shows that last-known state (or a loading state if none is cached) marked
**Updating…** until a live reply arrives, and gives the phone five seconds to respond before showing
**iPhone away**. A live update clears that warning. Brief waits for the iPhone to sync a score
with the server stay off the Score page. The Stream page shows the queue in detail.

If you tap before the phone link wakes up, the Watch holds one unsent point for up to four
seconds, even if you lower your wrist. The phone awards it only if it still shows the
same match, set, sides and score. If the tap expires or the score changes, the Watch tells
you the point did not count. If a reply goes missing after sending, check the score before
tapping again. The Watch never automatically resends a point.

## Build and test

Install XcodeGen and use Xcode 27.0, the version CI uses. If you have several Xcodes, point
`DEVELOPER_DIR` at 27.0. Run these from the repository root; they are the steps in
`.github/workflows/native.yml`.

```sh
brew install xcodegen
xcodegen generate --spec ios/Project.yml

swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core
swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media
swift test --package-path ios/Packages/ScorebugStreaming --scratch-path ios/.build/streaming

xcodebuild test -project ios/Scorebug.xcodeproj -scheme ScorebugModelTests \
  -destination 'platform=macOS' -derivedDataPath ios/DerivedData/Model \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-

xcodebuild build -project ios/Scorebug.xcodeproj -scheme Scorebug \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath ios/DerivedData/NativeCI \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO
```

The last command builds the iPhone app with the embedded Watch app. To run it, open
`ios/Scorebug.xcodeproj` and run the **Scorebug** scheme. Simulator builds that use the Keychain
need ad hoc signing (`CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`).

Debug Simulator builds record a generated test picture and tone through the same recorder as the
camera, and show a drawn court in place of the camera preview.

Debug builds read these environment variables. Release builds ignore them.

| Variable                | What it does                                      | Where                  |
| ----------------------- | ------------------------------------------------- | ---------------------- |
| `SCOREBUG_TEST_API_URL` | The server to use                                 | Debug builds           |
| `SCOREBUG_TEST_LINK`    | A team invite or match join link to open on start | Debug builds           |
| `SCOREBUG_TEST_RESET`   | `1` starts signed out, with no open match         | Debug Simulator builds |

Passing the `-ScorebugOfflineSwitch` launch argument in Debug builds adds a **Go offline / Go
online (Debug)** toggle to the scorer and camera menus that fails all `MatchHTTPClient` requests
with `URLError.notConnectedToInternet` and persists across relaunches, used by
`AppUITests/OfflineScoringTests.swift`.

To try the Watch on simulators, run the **Scorebug** scheme on an iPhone simulator that has a paired
Watch simulator, then run the **ScorebugWatch** scheme on that Watch from Xcode, and open a match on
the phone.

### Screenshot tour against a local Worker

`AppUITests/AccountScreensTests.swift` walks Welcome, the sign-in sheet, Create a team, joining by
team code, and Settings and its AI agent screen before and after signing in. `AppUITests/ScreenTourTests.swift` signs in with
a new account, creates a team, connects
YouTube, invites a member, joins a second team by code, scores its match and goes live. Its
`testScheduleTour` shows the Schedule on its own: an empty day, the match editor, and a live day with
a healthy stream (the local Worker's `POST /dev/teams/<teamId>/worker-status` stands in for the
stream container), the stream's details, and Reorder dragging two matches at any time. It checks
that the match on air and the next one show above the Score bar, then ends the stream. It uses new
accounts each run, so it can repeat in light and dark on each phone. `testScorerTour` does the same
for the scorer: between matches with the next one, the match picker, a match on air with the stream
good, poor and without a camera, the menu and End set, Start match while another match is going
("End it"), End match and the final, the empty day, and a guest scoring one match with its code.
`testCameraTour` films in landscape: before filming, live between matches with the next one, a
match on air, the rollover toast after End match, and "Streaming moved to Bench iPhone" (still
recording) after a second claim through the API, then the shutter saving that video. It needs the clip and the SRT listener `ios/AppStore/capture.sh`
sets up: stage `input.mov` in the app's `Library/Application Support/Scorebug/QA/`, run
`srt-live-transmit "srt://:9000?mode=listener" file://con > /dev/null` and start the Worker with
`--var "DEV_PUBLISH_URL:srt://127.0.0.1:9000?streamid=tour"`.
It saves a screenshot of each screen. It runs against `AppUITests/LocalWorker`: the real Worker app with a
stand-in Google that signs in as whoever `POST /dev/identity` (`{"email": …, "name": …}`) names, and
the Worker tests' in-memory YouTube, Stream and team stream container. Starting the stream returns
a watch link, but the SRT stream goes nowhere. Use `127.0.0.1`, not `localhost`.

Start the local Worker:

```sh
pnpm --filter @scorebug/protocol build
cd ios/AppUITests/LocalWorker
W=../../../apps/control-plane/node_modules/.bin/wrangler
rm -rf .state   # each tour starts from an empty database
$W d1 migrations apply scorebug-dev --local --persist-to .state
$W dev --ip 127.0.0.1 --port 8787 --persist-to .state
```

Then, from the repository root:

```sh
xcodebuild test -project ios/Scorebug.xcodeproj -scheme Scorebug \
  -destination 'platform=iOS Simulator,name=<phone>' -derivedDataPath ios/DerivedData/Sim \
  -only-testing:ScorebugAppUITests/ScreenTourTests \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
  SCOREBUG_TEST_TOUR=/tmp/scorebug-shots SCOREBUG_TEST_API_URL=http://127.0.0.1:8787
```

`SCOREBUG_TEST_TOUR` is the folder for the PNGs. Without it the test is skipped.

## Release

Every push to `main` that changes `ios/**`, `vendor/HaishinKit/**` or `native.yml` runs the
**TestFlight upload** job in `.github/workflows/native.yml` after the tests and build pass. It runs
`release/testflight.sh` with an App Store Connect API key from the `ASC_KEY_ID`, `ASC_ISSUER_ID` and
`ASC_KEY_P8` secrets; without them the upload is skipped with a notice. Afterwards it revokes the
development certificate the archive created on the runner (`release/certs.swift`). The internal
TestFlight group gets every build once Apple has processed it, and any build can be submitted for
App Store review from App Store Connect.

`release/testflight.sh` does the same by hand. It needs an Admin App Store Connect API key at
`~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8` (or `ASC_KEY_PATH`):

```sh
TEAM_ID=… ASC_KEY_ID=… ASC_ISSUER_ID=… ios/release/testflight.sh
```

The build number is the UTC time (`YYYYMMDDHHMM`) unless `BUILD_NUMBER` is set. The version users
see is `MARKETING_VERSION` in `Project.yml`.

The App Store page itself (listing copy, screenshots, the preview video and the scripts that make
and upload them) lives in [`AppStore/`](AppStore/README.md).

## Needs a real device

- Camera capture, lens switching and zoom, every format, focus, the landscape preview, and heat over
  a full match in 4K.
- Universal links from Messages or Safari.
- SRT streaming over a real network, and the stream banner on a weak network.
- WatchConnectivity between a physical iPhone and Watch: taps score within a second, haptics play,
  toolbar Undo and the Match menu work, the set-point and swap prompts appear, Start match launches
  the next match from the picker, and the Stream page relays live frames. Raise your wrist, tap
  once, lower it immediately, and check that the phone adds exactly one point. Repeat after
  several seconds with your wrist down. Check for a steady footer on each wake. Walk out of
  range with the screen active until **iPhone away** appears, then return and verify it clears.
- Save to Photos (the permission prompt) and the share sheet.
