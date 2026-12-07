# Scorebug iOS

The iPhone app films a volleyball match, keeps score and streams it live to YouTube with the score
burned onto the video. It embeds an Apple Watch app for scoring from the wrist. `Project.yml`
(XcodeGen) defines these targets:

- **Scorebug**: the iPhone app, bundle `live.scorebug.app`. iOS 17 or later.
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

1. **Welcome.** No sign-in wall. The first time, the app makes a device account for this phone: App
   Attest proves to the Worker it's the real app on a real iPhone, and the session token goes in the
   Keychain. **Create a team** and **Join a team** work at once; Join takes a team invite code (and
   asks the name teammates will see) or a six-character code to score one match. **Sign in** (Sign
   in with Apple, or Google in a system sheet) is for someone who has teams elsewhere or wants to
   keep these: it links to this phone's account or, when that Apple ID or Google account already
   has an account, signs in to it and moves this phone's teams there. An account with no team comes
   back to Welcome.
2. **Home (the Schedule).** One team's day; tap the team name to switch teams, **Join with a code**
   or make a **New team**. The people button opens Team and the gear opens Settings. At the top, the
   team's one stream, kept short: **Start stream** (any member), then one line with LIVE, its
   health (`Good · 1080p`) and when it ends (`Ends 10:45 PM`, or `Ends in 25 min` in amber), and
   one with the camera phone (or **No camera**) and **Share** for the YouTube link. Tap the card
   for the stream's details: **Show camera between matches**, **Add 2 hours** and **End stream**
   (owners). Below, **Today**: the match on air, the next one, later ones (time, court,
   tournament) and those ended in the last day with their final score. Tap a match to score it;
   swipe or hold an upcoming one to edit or delete it; **Reorder** drags the ones at any time
   (timed ones keep time order). **Add match**
   opens the match editor. **Recordings** is at the end. **Score** and **Camera** stay at the
   bottom edge.
3. **Team.** Tap a team on Home. The owner connects the team's YouTube channel once with **Connect a
   YouTube channel**, and can switch channels, **Reconnect YouTube**, or **Check again** while a new
   channel waits out YouTube's 24 hours before it can stream. Members go live on that channel with no
   YouTube setup of their own. The owner also renames the team, invites people (**Invite people**, by
   email or with a link and an eight-character code), revokes invites and removes members. Anyone can
   **Leave team**.
4. **Links.** `https://scorebug.live/invite/<code>` opens a team invite and
   `https://scorebug.live/join/<code>` joins one match as a scorer. The app always asks before it
   joins. The Worker serves the `apple-app-site-association` file for these universal links.
5. **Match editor.** Team 1 starts as your team. Set each team's name, short name (up to 8
   characters, filled in from the name) and color, an optional time, court and tournament (the
   latest match's tournament to start), the format (best of 3 or best of 5, starting from the team's
   latest) and the scorebug style on the stream (Bar, Lower third or Set card). **Add to schedule**
   or **Start now** (scores it on this phone and puts it on air). An upcoming match opens the same
   editor with **Save changes** and **Delete match**.
6. **Live (landscape).** Opens on the camera preview. The lens buttons (or a pinch, or a drag on
   them) zoom across the back cameras, before and during filming. Tap to focus, hold to lock, drag
   up or down for exposure. The format chip (`1080p · 30`) sets resolution, frame rate (24 to 120,
   as the phone allows), stabilization and a grid; it's fixed while filming. The shutter starts the
   recording and, when streaming, the stream: SRT to the match's own Cloudflare Stream input, at 30
   frames a second whatever is recorded; the server burns in the score and sends it to YouTube. Once
   filming, tap the left or right half of the picture to give the team on that side a point; the
   arrow undoes. **•••** has **Swap sides**, **Invite scorer** (a QR code, a six-character code and a
   share link), **Share watch link** (the match's YouTube link) and **How it works**, the animation
   shown the first time. The shutter again offers **End match** or **Stop recording** (the match stays
   open). The video is saved at once; the match and its stream close in the background. A stream
   problem shows as a banner, sometimes with **Go live again**, and never stops the recording.
7. **Set point.** The scorer confirms the set ("Cascade wins set 3?"): **End set** or **End match**,
   **Undo last point**, or **Keep playing**. After a set ends: "Teams switching sides?" with **Yes,
   switch** or **Keep sides**.
8. **Scorer.** A team member taps **Score** on Home (or a match in the list). Anyone else joins one
   match with the code or the link. The scorer is portrait. At the top: leave, the stream's status
   (`Live · Good`, `Live · Poor`, `Starting…`, `Off` or `No camera`) and **•••** (**End set**,
   **End match**, **Share watch link**). Below, the match picker: every match not over, the one on
   air or else the next one first (a code scorer has only its match). Once the match has started,
   two large team-colored halves, **Undo**, **Swap sides** and the same set-point prompts. Between
   matches, the next one ("Next · 9:30 AM · Court 3") with **Start match**, which puts it on air;
   if another match is still going it asks "End Eagles vs Hawks first?" (**End it** or **Keep
   both**). After a match ends, **Done** moves on to the next one. Scoring moves to the phone that
   last took it; the other phone shows **Take over**.
9. **Recordings.** Each recording, grouped by day, with its teams and result, time, length and
   resolution, and one state: **In Photos**, **Saving to Photos…**, **Not saved** (with **Save to
   Photos**) or **Interrupted** (with **Recover**). Every recording moves into Photos when it stops,
   named like `2026-12-06 0855 Eagles vs Hawks.mp4`; only a small row stays in the app. Tapping a
   row plays it (from Photos once it's there), in any orientation.
10. **Settings.** The account: the name teammates see (tap to change) and how it's kept. A device
    account offers Sign in with Apple or Google to keep its teams. A signed-in one lists its Apple
    and Google sign-ins, can add the other, and has **Sign out**, which starts the phone fresh on a
    new device account. Then **Camera** (the format, stabilization, grid and the lens the camera
    opens at) and **Delete account**, which asks first, deletes the account on the server
    (`DELETE /v1/me`) and starts the phone fresh. Recordings stay in Photos.

Debug builds can use another server: the **Server** button on Welcome, Settings → Developer, or the
`SCOREBUG_TEST_API_URL` environment variable. Changing the server starts the phone fresh on it. The
Simulator has no App Attest, so a Debug Simulator build sends a stand-in attestation that only the
local Worker (`AppUITests/LocalWorker`) accepts.

### Watch

The Watch needs no setup. While the paired iPhone has a match open, filming or scoring, the Watch
shows two team-colored halves in court-side order: tap to score, long-press or the undo button to
undo, swap sides, the set-point prompt and a LIVE indicator. Taps go to the iPhone over
WatchConnectivity and run through the iPhone's own scoring outbox, so the Watch holds no server
credential. With no match open the Watch shows "No match yet". It needs the iPhone in range.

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

To try the Watch on simulators, run the **Scorebug** scheme on an iPhone simulator that has a paired
Watch simulator, then run the **ScorebugWatch** scheme on that Watch from Xcode, and open a match on
the phone.

### Screenshot tour against a local Worker

`AppUITests/AccountScreensTests.swift` walks Welcome, the sign-in sheet, Create a team, joining by
team code and Settings before and after signing in. `AppUITests/ScreenTourTests.swift` signs in with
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
It saves a screenshot of each screen. It runs against `AppUITests/LocalWorker`: the real Worker app with a
stand-in Google that signs in as whoever `POST /dev/identity` (`{"email": …, "name": …}`) names, and
the Worker tests' in-memory YouTube, Stream and match container. Go live returns a watch link, but
the SRT stream goes nowhere. Use `127.0.0.1`, not `localhost`.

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
- WatchConnectivity between a physical iPhone and Watch: taps score within a second, the haptic
  plays, long-press undoes and the set-point prompt appears. Walk away until the Watch says "iPhone
  out of reach", then come back.
- Save to Photos (the permission prompt) and the share sheet.
