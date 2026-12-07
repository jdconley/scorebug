# Match Day Part 6: Apple Watch Redesign, Implementation Plan

> **For agentic workers:** Execute task-by-task after rebasing onto `main` once Part 5 (Offline Scoring) merges. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Redesign the Apple Watch app whole for every size from 40 mm to 49 mm — zero overlapping controls, zero clipping, live match scoring with set pips, non-scrolling Set Point and Swap prompts, Match Menu sheet, Match Picker (`Next` + `Later` with `Start match`), and a Stream page showing the 16:9 live camera frame, stream health, quality rung, backlog, and iPhone/offline queue status.

**Architecture:**

- **`ScorebugCore` (`WatchRemote.swift`)** extends the Phone ↔ Watch contract with full match-day context at the `Envelope` level (`stream: StreamInfo?`, `matches: [MatchItem]`, `hasDay: Bool`), richer active-match fields (`setsToWin`, winner metadata on `Prompt`, plus Part 5's offline queue/discarded fields), and `.startMatch(String)` (plus `.takeOver`) intents.
- **Phone bridge (`WatchBridge.swift` + thin `PhoneWatchLink.swift`)** extracts envelope assembly, reactive subscription (`$board`, `$matches`, `$stream`, `$selectedID`, `$busy`, `$problem`, plus Part 5 offline state), payload deduplication, identity-checked `unfollow`, and intent routing into `Sources/Scorebug/Models/WatchBridge.swift` so 100% of phone-side Watch logic is unit-tested on macOS in `ScorebugModelTests`. `PhoneWatchLink.swift` remains a thin `WCSession` adapter alongside `WatchFrameRelay`.
- **Watch app (`ios/Sources/ScorebugWatch/`)** is rebuilt whole as a horizontal `TabView` (`[Score or Picker][Stream]`, `.tabViewStyle(.page(indexDisplayMode: .never))`) backed by clean single-responsibility SwiftUI views, dynamic point scaling, Digital Crown safety (scrolls lists/Stream only, never scores), complete watchOS haptics, and a simulator-only demo harness covering every screen and state for automated 40–49 mm visual verification.

**Tech Stack:** Swift 5.10 / SwiftUI (watchOS 10+ / watchOS 27 SDK, iOS 17+ / iOS 27 SDK), WatchConnectivity, WatchKit haptics, ScorebugCore SPM package, XcodeGen, XCTest.

**Spec & Design Notes:**

- `docs/superpowers/specs/2026-12-06-match-day-design.md` ("Watch redesign", "Stream status everywhere", "Viewing link → Watch preview", "Offline scoring")
- `docs/api.md` ("Watch frames")
- `.superpowers/sdd/2026-12-07-match-day-6-watch/proto-notes.md` (watchOS 27.0 simulator layout findings & tokens)

---

## Global Constraints & watchOS 27.0 Rules

- **No overlapping controls, no clipping on 40–49 mm.** Verified visually across 40, 41, 42, 45, 46, and 49 mm simulators.
- **Never use `.tabViewStyle(.verticalPage)` with `NavigationStack`** — it crashes at launch on watchOS 27.0 simulator. Use horizontal `TabView` with `.tabViewStyle(.page(indexDisplayMode: .never))`.
- **Never put color or inline SF Symbols in `.navigationTitle(...)`** — watchOS strips them. Keep `.navigationTitle("Set \(state.set)")` plain; put colored status in the bottom inset status line.
- **Never combine `.navigationTitle(...)` with a lone `.topBarLeading` button on non-scrolling prompt views** — watchOS overlaps the title with content at 40 mm. Put prompt headings inside the content `VStack`.
- **Digital Crown never changes the score.** Score and prompt screens contain no `ScrollView`, no `List`, and no `.digitalCrownRotation`. Crown scrolls only Match Menu (`List`), Match Picker (`List`), and Stream (`ScrollView`).
- **Camera frames poll only while Stream is visible.** Call `WatchLink.watchCamera()` from `.task(id: isVisible)` gated on `page == .stream && canWatchCamera` so the phone stops fetching frames 10 s after swiping back to Score.
- **Watch is dark-only.** `TeamPalette.prefersDarkText(on:)` picks dark `#0B0D10` ink vs `.white` ink on every team-colored surface (score targets, Set Point card, Swap chips).
- **No legacy shims.** App and Watch ship together; keep `ios/AppStore/capture-watch.sh` updated to the new schema.

---

## Task 0: Rebase on `main` & Reconcile Part 5 Offline Fields (Completed)

Rebased onto `origin/main` (`337f6fc`, Part 5 PR #82). Exact Part 5 fields on `WatchRemote.State` reused throughout this plan:

- `connection: Connection` (`.online`, `.offline`, `.failing`)
- `queuedCount: Int` (pending offline ops on phone, e.g. `3` → `"● Offline · 3 waiting"`)
- `discarded: WatchRemote.DiscardedSummary?` (`title`, `detail`, `count`, `scoredElsewhere`)
- `busy: Bool` (`queued > 0`), `note: String?`
- `WatchRemote.Intent.acknowledgeDiscarded` (clears sticky discard notice on phone)

Rulings applied:

1. Keep `HomeView` (`ScheduleView`) detached from `PhoneWatchLink` (only `ScorerScreen` and `CameraScreen` follow `MatchDayModel`).
2. Starting a match from Watch picker is one-tap (`day.select(id)` + `await day.startMatch(ending: nil)` for upcoming; `day.select(id)` for already-active).
3. Add `.takeOver` intent + conditional `"Take over scoring"` row in Match Menu when `!state.canScore`; surface `discarded` with an OK button sending `.acknowledgeDiscarded`.
4. Format Stream Quality from `QualityLadder.Rung` (`"1080p · 6 Mbps"` etc. using `rung.videoBitRate`, `"—"` when nil).

- [x] **Step 1:** Rebased `claude/md-part6-watch-ce695e` onto `origin/main` (`337f6fc`).
- [x] **Step 2:** Reconciled Part 5's `WatchRemote`, `ScoreboardModel`, `MatchDayModel`, and `PhoneWatchLink` fields.

---

## Task 1: Extend `WatchRemote` Protocol in `ScorebugCore`

**Files:**

- Modify: `ios/Packages/ScorebugCore/Sources/ScorebugCore/WatchRemote.swift`
- Modify: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/ScoreboardTests.swift`
- Modify: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/WatchRemoteFrameTests.swift`

**Contract additions:**

1. **`WatchRemote.Prompt`** — carry winner & set metadata for the winner-colored Set Point card:
    ```swift
    public struct Prompt: Codable, Equatable, Sendable {
        public var winner: TeamSlot
        public var set: Int
        public var winnerPoints: Int
        public var loserPoints: Int
        public var decidesMatch: Bool
        public var title: String
        public var scoreLine: String
        public var confirmLabel: String
    }
    ```
    Constructed directly from `SetPointPrompt` inside `WatchRemote.State.init(snapshot:...)`.
2. **`WatchRemote.StreamInfo`** — full team-stream summary carried on `Envelope` (available both during a match and between matches):
    ```swift
    public struct StreamInfo: Codable, Equatable, Sendable {
        public var state: StreamState
        public var health: StreamHealth.Status?
        public var rung: QualityLadder.Rung?      // encoded/decoded via `rung.label`
        public var backlogMs: Int?
        public var cameraName: String?
        public var canWatchCamera: Bool           // true for .team, false for .guest
        public init(stream: TeamStreamView?, canWatchCamera: Bool)
    }
    ```
3. **`WatchRemote.MatchItem`** — compact row for the Watch Match Picker (`Next` hero + `Later` list):
    ```swift
    public struct MatchItem: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var homeShortName: String
        public var homeColor: String
        public var awayShortName: String
        public var awayColor: String
        public var scheduledAt: Double?           // seconds since 1970
        public var court: String?
        public var status: MatchStatus            // .upcoming or .active
        public var isNext: Bool
        public var isOnAir: Bool
        public var set: Int?                      // populated for .active matches
        public var homeSets: Int?
        public var awaySets: Int?
        public init(snapshot: MatchSnapshot, stream: TeamStreamView?)
    }
    ```
4. **`WatchRemote.State`** — add:
    - `public var setsToWin: Int` (`(snapshot.rules.bestOf + 1) / 2`, decoded with default `2`)
    - Keep all Part 5 offline fields intact (`connection: Connection`, `queuedCount: Int`, `discarded: DiscardedSummary?`, `busy: Bool`, `note: String?`).
    - Add helper `public func team(for slot: TeamSlot) -> Team { left.slot == slot ? left : right }`.
5. **`WatchRemote.Envelope`** — carry day-level context alongside optional active match:
    ```swift
    public struct Envelope: Codable, Equatable, Sendable {
        public var state: State?
        public var stream: StreamInfo?
        public var matches: [MatchItem]
        public var hasDay: Bool
        public var sentAt: Double
    }
    ```
    Include a `WatchRemote.Payload` (or equality helper ignoring `sentAt`) so the phone bridge deduplicates pushes cleanly.
6. **`WatchRemote.Intent`** — add:
    - `case startMatch(String)` (`{"type": "startMatch", "matchId": "..."}`) — selects & starts an upcoming match (or selects an already-active match).
    - `case takeOver` (`{"type": "takeOver"}`) — allows taking over scoring from the Watch when another device holds the scorer seat.

**Steps:**

- [ ] **Step 1:** Write failing unit tests in `ScoreboardTests.swift` covering:
    - `WatchRemote.State.setsToWin` for best-of-3 (2) and best-of-5 (3), and `Prompt` carrying `winner`, `set`, `winnerPoints`, `loserPoints`, `decidesMatch`.
    - `WatchRemote.StreamInfo` round-trip with `.live` + `.good` + `.p1080` + `backlogMs: 120`, `.off` with nil health, and `canWatchCamera: false`.
    - `WatchRemote.MatchItem` built from upcoming (timed + court + `isNext`) and active (`isOnAir`, `set`, `homeSets`/`awaySets`) snapshots.
    - `WatchRemote.Envelope` round-trip with active state, between-matches (`state == nil`, non-empty `matches`, live `stream`), and idle (`hasDay == false`).
    - `WatchRemote.Intent.startMatch("m2")` and `.takeOver` JSON round-trip.
- [ ] **Step 2:** Implement the additions in `WatchRemote.swift`, preserving `WatchRemote.frameMessage` / `decodeFrame` and the 64 KB envelope limit.
- [ ] **Step 3:** Run `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core` and confirm all tests pass.

---

## Task 2: Testable Phone Bridge (`WatchBridge`) & `PhoneWatchLink` Wiring

**Files:**

- Create: `ios/Sources/Scorebug/Models/WatchBridge.swift` (compiled into both `Scorebug` and `ScorebugModelTests`)
- Modify: `ios/Sources/Scorebug/Models/ScoreboardModel.swift`
- Modify: `ios/Sources/Scorebug/Watch/PhoneWatchLink.swift`
- Modify: `ios/Sources/Scorebug/UI/ScorerScreen.swift` (use identity-checked `watch.unfollow(day)`)
- Modify: `ios/Sources/Scorebug/UI/CameraScreen.swift` (use identity-checked `watch.unfollow(day)`)
- Create: `ios/AppModelTests/WatchBridgeTests.swift`

**Design details:**

1. **`ScoreboardModel` fixes:**
    - In `handle(_ intent: WatchRemote.Intent)`:
        - `.undo`: call `if flow.prompt != nil { undoFromPrompt() } else { undo() }` so Undo from the Watch Set Point prompt hides the prompt immediately.
        - `.takeOver`: call `takeOver()`.
        - `.startMatch`: handled at `WatchBridge` / `MatchDayModel` level (no-op on `ScoreboardModel`).
    - Update `ScoreboardModel.stream` `didSet` to also trigger `onChange()` when `stream?.state`, `stream?.health?.rung`, or `stream?.health?.backlogMs` changes (not just `isLive` and `health?.status`).
    - Ensure Part 5's offline queue count / offline flag / discarded notice flow into `watchState` and fire `onChange()`.
2. **`WatchBridge` (`@MainActor final class WatchBridge` in `Sources/Scorebug/Models/`):**
    - Owns Combine subscriptions to `day.$board`, `day.$matches`, `day.$stream`, `day.$selectedID`, `day.$busy`, `day.$problem` (and `board.onChange`).
    - Provides `follow(_ day: MatchDayModel?)` and identity-checked `unfollow(_ day: MatchDayModel)` (`guard self.day === day else { return }; follow(nil)`), preventing SwiftUI route-transition `.onDisappear` races.
    - Builds `WatchRemote.Envelope`:
        - `state`: `board?.watchState`
        - `stream`: `day.map { WatchRemote.StreamInfo(stream: $0.stream, canWatchCamera: $0.isTeam) }`
        - `matches`: for `.team` days, `day.matches.filter { $0.status != .ended }.prefix(20).map { WatchRemote.MatchItem(snapshot: $0, stream: day.stream) }`, ordered with `isNext` / `isOnAir` first per server schedule order; for `.guest`, `[]`.
        - `hasDay`: `day != nil`
    - Deduplicates outbound sends by comparing `(state, stream, matches, hasDay)` (ignoring `sentAt`). Provides `forcePush()` for WCSession activation / reachability transitions.
    - Handles incoming `WatchRemote.Intent`:
        - `.watchCamera` → calls `onCameraRequested()` (wired to `WatchFrameRelay.requested()`), returns current `Envelope`.
        - `.startMatch(let id)` → spawns `Task { await startOrSelectMatch(id) }` and immediately returns current `Envelope`:
            - Looks up `id` in `day.matches`.
            - Calls `day.select(id)`.
            - If match is `.upcoming`, calls `await day.startMatch()` (note: after Part 5, this works offline too!).
            - Reactive subscriptions push the new active `Envelope` as soon as `day.board` is installed.
        - `.endMatch` → delegates to `board?.handle(.endMatch)`; when `board` ends, Watch receives `state.ended == true` alongside remaining `matches` and transitions to the Match Picker.
        - All other intents → delegates to `board?.handle(intent)` and returns the fresh `Envelope`.
3. **`PhoneWatchLink` (`Sources/Scorebug/Watch/PhoneWatchLink.swift`):**
    - Delegates all state/intent work to `WatchBridge`, keeping only `WCSession` activation, `updateApplicationContext`, `sendMessage`, `WatchFrameRelay`, and `WCSessionDelegate` callbacks.
    - _(Decision point for coordinator — see summary)_: Optionally wire `HomeView` / `ScheduleView` if Watch should also see the schedule & stream before the user opens Scorer/Camera on iPhone.

**Steps:**

- [ ] **Step 1:** Write failing unit tests in `ios/AppModelTests/WatchBridgeTests.swift` covering:
    - Following a `MatchDayModel` between matches pushes `Envelope(state: nil, stream: ..., matches: [next, later...], hasDay: true)`.
    - Payload deduplication skips duplicate pushes and pushes when `stream.health.rung`, `backlogMs`, `matches`, or `board` score changes.
    - `.startMatch(upcomingId)` selects and starts the upcoming match on `MatchDayModel` and pushes an active `WatchRemote.State`.
    - `.startMatch(activeId)` switches selection to another active match.
    - `.undo` during a Set Point prompt clears `flow.prompt` immediately.
    - `.takeOver` claims scoring when another device holds the seat.
    - `unfollow(oldDay)` after `follow(newDay)` does not detach `newDay`.
    - Guest `MatchDayModel` produces `canWatchCamera == false` and empty `matches`.
    - Part 5 offline queue count & discarded notice propagate into `Envelope.state`.
- [ ] **Step 2:** Implement `WatchBridge.swift`, update `ScoreboardModel.swift`, `PhoneWatchLink.swift`, `ScorerScreen.swift`, and `CameraScreen.swift`.
- [ ] **Step 3:** Run `xcodegen generate --spec ios/Project.yml` and `ScorebugModelTests` on macOS; confirm all tests pass (including `PhoneWatchRelayTests`, `ScoreboardModelTests`, `MatchDayModelTests`, and `WatchBridgeTests`).

---

## Task 3: Watch Link, Haptics & Simulator Screenshot Harness

**Files:**

- Modify: `ios/Sources/ScorebugWatch/WatchLink.swift`

**Details:**

1. Expose full envelope state on `WatchLink`:
    - `@Published private(set) var state: WatchRemote.State?`
    - `@Published private(set) var stream: WatchRemote.StreamInfo?`
    - `@Published private(set) var matches: [WatchRemote.MatchItem] = []`
    - `@Published private(set) var hasDay = false`
    - `@Published private(set) var connection: Connection = .starting`
    - `@Published private(set) var sending = false`
    - `@Published private(set) var frame: (jpeg: Data, capturedAt: Date)?`
2. **State-driven haptics** inside `apply(_ message:)` when `!demo`:
    - Prompt arrives (`previous?.prompt == nil && next.prompt != nil`, or `previous?.asksToSwap == false && next.asksToSwap == true`) → `WKInterfaceDevice.current().play(.notification)`.
    - Set won observed on incoming state (`previous?.matchId == next.matchId`, total sets increased, and we didn't just trigger it locally) → `WKInterfaceDevice.current().play(.success)`.
    - Reachability / send failure → `WKInterfaceDevice.current().play(.failure)` (already in `send`, ensure only user-initiated intents play `.failure`, not `.hello` or `.watchCamera`).
3. **`watchCamera()` behavior:**
    - Clears stale `frame = nil` on entry when `!demo` (Part 4 contract).
    - Sends `.watchCamera` immediately and every 5 s while task is alive and `WCSession.default.isReachable`.
4. **Simulator Demo Harness (`#if DEBUG && targetEnvironment(simulator)`):**
    - `SCOREBUG_WATCH_ENVELOPE`: decodes full `WatchRemote.Envelope` JSON.
    - Backwards support for `SCOREBUG_WATCH_STATE`: wraps decoded `WatchRemote.State` in an `Envelope` so existing invocations keep working.
    - `SCOREBUG_WATCH_DEMO_SCREEN`: optional initial UI route override (`"score"`, `"stream"`, `"menu"`, `"picker"`, `"away"`) read by `WatchRootView` in Debug Simulator builds.
    - `SCOREBUG_WATCH_DEMO_FRAME`: `"1"` (or age in seconds, e.g. `"2"`) synthesizes a crisp 480×270 volleyball-court JPEG in memory via `CGContext` + `ImageIO` so Stream-page simulator screenshots verify real 16:9 JPEG rendering and the age badge without needing a live camera!

**Steps:**

- [ ] **Step 1:** Update `WatchLink.swift` with envelope properties, state-transition haptics (`.notification` on prompt arrival), and the simulator demo harness.
- [ ] **Step 2:** Verify `WatchLink` compiles cleanly (verified together with Task 9 build).

---

## Task 4: Theme, Root Navigation & Horizontal `TabView` Shell

**Files:**

- Modify: `ios/Sources/ScorebugWatch/App.swift`

**Details:**

1. **`WatchTheme`** enum with shared visual tokens from prototype verification:
    - `ink0 = Color(hex: "#0B0D10")`
    - `surface = Color(hex: "#15191F")`
    - `muted = Color(hex: "#9AA3AE")`
    - `statusText = Color(hex: "#C9CED6")`
    - `good = Color(hex: "#34C759")`
    - `fair = Color(hex: "#FFCC00")`
    - `poor = Color(hex: "#FF6B60")`
    - `inkOn(_ hex: String) -> Color` using `TeamPalette.prefersDarkText(on:)`.
    - `Color(hex:)` helper.
2. **`WatchRootView`:**
    - `@State private var page: WatchPage = .score` (`enum WatchPage { case score, stream }`).
    - Routing:
        - Active match with prompt (`let state = link.state, !state.ended, let prompt = state.prompt`): show `WatchSetPointView(link: link, state: state, prompt: prompt)` full-screen (no horizontal swipe away from an active prompt).
        - Active match asking to swap (`let state = link.state, !state.ended, state.asksToSwap`): show `WatchSwapView(link: link, state: state)` full-screen.
        - Otherwise, if active match (`state != nil && !state.ended`) OR picker/day available (`!link.matches.isEmpty || link.stream != nil || link.hasDay`):

            ```swift
            TabView(selection: $page) {
                Group {
                    if let state = link.state, !state.ended {
                        WatchScoreView(link: link, state: state, onOpenStream: { withAnimation { page = .stream } })
                    } else if !link.matches.isEmpty {
                        WatchMatchPickerView(link: link, isSheet: false)
                    } else {
                        WatchIdleView(link: link, ended: link.state?.ended == true)
                    }
                }
                .tag(WatchPage.score)

                WatchStreamView(link: link, isVisible: page == .stream)
                    .tag(WatchPage.stream)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            ```

        - Otherwise (no day open on iPhone): `WatchIdleView(link: link, ended: false)`.

    - On `state?.matchId` changing to a new active match (e.g. after starting a match from Picker): reset `page = .score`.
    - In `#if DEBUG && targetEnvironment(simulator)`, honor `SCOREBUG_WATCH_DEMO_SCREEN` (`"stream"` starts on `.stream`, `"menu"` opens the Match Menu sheet on launch, `"picker"` shows the Match Picker).

**Steps:**

- [ ] **Step 1:** Implement `WatchTheme` and `WatchRootView` in `ios/Sources/ScorebugWatch/App.swift`.

---

## Task 5: Score Page (`WatchScoreView`)

**Files:**

- Create: `ios/Sources/ScorebugWatch/WatchScoreView.swift`

**Details:**

- Wrapped in `NavigationStack`:
    - `.navigationTitle("Set \(state.set)")` (plain text, `.navigationBarTitleDisplayMode(.inline)` — watchOS renders clock + `"Set N"` centered between toolbar items).
    - `.toolbar`:
        - `.topBarLeading`: Undo button (`Image(systemName: "arrow.uturn.backward")`), `.disabled(!state.canUndo)`, sends `.undo` with haptic `.directionDown`.
        - `.topBarTrailing`: Match menu button (`Image(systemName: "ellipsis")`), opens `WatchMatchMenuView` sheet.
- Content `VStack(spacing: 5).padding(.horizontal, 2).ignoresSafeArea(edges: .bottom)`:
    - **Team targets** (`target(state.left)` then `target(state.right)`):
        - Each fills `maxWidth: .infinity, maxHeight: .infinity`, `RoundedRectangle(cornerRadius: 20, style: .continuous)`, fill = `Color(hex: team.color)`, foreground = `WatchTheme.inkOn(team.color)`.
        - Uses `GeometryReader` inside the button label to scale the point numeral dynamically with target height (`fontSize = min(64, max(36, floor(geo.size.height * 0.78)))`), `BarlowCondensed-Bold`, `.monospacedDigit()`, `.minimumScaleFactor(0.5)`.
        - Left `VStack(alignment: .leading, spacing: 3)`:
            - `team.shortName` (`BarlowCondensed-Bold`, scaled `min(22, max(17, floor(geo.size.height * 0.30)))`, `.lineLimit(1)`, `.minimumScaleFactor(0.6)`).
            - Set pips: `HStack(spacing: 4)` of `0..<max(1, state.setsToWin)` circles (`6×6`, `ink` when `i < team.sets`, `ink.opacity(0.3)` otherwise).
        - Tap sends `link.send(.point(team.slot), haptic: .click)`. Disabled when `!state.canScore`.
        - No long-press gesture, no `ScrollView`, no Crown handler.
        - Accessibility: `"Point to \(team.shortName)"`, value `"\(team.points), \(team.sets) sets"`.
    - **Bottom inset status line** (`Button(action: onOpenStream)`):
        - Single line (`height: 20`, `.padding(.bottom, 2)`): `Circle().fill(dotColor).frame(width: 7, height: 7)` + `Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(textColor).lineLimit(1).minimumScaleFactor(0.8)`.
        - Priority order:
            1. `link.connection == .phoneAway` → `(poor, "iPhone away", poor)`
            2. `state.discarded != nil` → `(fair, state.discarded!.scoredElsewhere ? "Scored elsewhere" : state.discarded!.title, fair)`
            3. `state.connection != .online` → `(fair, state.queuedCount > 0 ? "Offline · \(state.queuedCount) waiting" : "Offline", fair)`
            4. `state.queuedCount > 0` → `(fair, "Syncing · \(state.queuedCount)", fair)`
            5. `!state.canScore` → `(fair, "Other device", fair)`
            6. `link.stream?.state == .live` → `(healthColor, "Live · \(healthWord)", statusText)` (e.g. `"Live · Good"`, `"Live · Fair"`, `"Live · Poor"`, `"Live · No signal"`)
            7. `link.stream?.state == .starting` → `(fair, "Stream starting", statusText)`
            8. Otherwise → `(muted, "Stream off", muted)`
        - Tapping switches horizontally to the Stream page (`.click` haptic optional or silent).
- **Part 5 Discarded Notice**: If `state.discarded` is non-nil, surface it cleanly on the Stream page (as an amber card with `"OK"` button sending `.acknowledgeDiscarded`) AND via an alert/sheet on Score when it arrives so the user never misses discarded offline taps without breaking the Score page geometry.

**Steps:**

- [ ] **Step 1:** Create `ios/Sources/ScorebugWatch/WatchScoreView.swift`.

---

## Task 6: Set Point & Swap Prompts (`WatchPromptsView`)

**Files:**

- Create: `ios/Sources/ScorebugWatch/WatchPromptsView.swift`

**Details:**

1. **`WatchSetPointView`** (guaranteed no-scroll fit at 40 mm):
    - `NavigationStack` with `.topBarLeading` Undo button (`arrow.uturn.backward`, `.disabled(!state.canUndo)`, sends `.undo` with haptic `.directionDown`). **No `.navigationTitle`**.
    - `VStack(spacing: 6).padding(.horizontal, 2).ignoresSafeArea(edges: .bottom)`:
        - Winner-colored card (`winner = state.team(for: prompt.winner)`):
            - Background: `Color(hex: winner.color)`, `RoundedRectangle(cornerRadius: 20, style: .continuous)`.
            - Foreground: `WatchTheme.inkOn(winner.color)`.
            - `VStack(spacing: 0)`:
                - `Text("SET \(prompt.set) TO \(winner.shortName.uppercased())?")` (`12pt bold`, `opacity(0.85)`, `.lineLimit(1)`, `.minimumScaleFactor(0.65)`, `.padding(.horizontal, 8)`).
                - `Text("\(prompt.winnerPoints)–\(prompt.loserPoints)")` (`BarlowCondensed-Bold`, `46pt`, `.monospacedDigit()`, `.minimumScaleFactor(0.55)`).
            - `.frame(maxWidth: .infinity, maxHeight: .infinity)`.
        - Bottom `HStack(spacing: 6).fixedSize(horizontal: false, vertical: true)`:
            - Secondary button `"Play on"` (`14pt semibold`, `.lineLimit(1).minimumScaleFactor(0.75)`, `.frame(maxWidth: .infinity)`): sends `.declineSetEnd`, haptic `.click`.
            - Primary button `prompt.confirmLabel` (`"End set"` or `"End match"`, `14pt semibold`, `.lineLimit(1).minimumScaleFactor(0.75)`, `.frame(maxWidth: .infinity)`, `.buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)`): sends `.confirmSetEnd`, haptic `.success`.
2. **`WatchSwapView`** (guaranteed no-scroll fit at 40 mm):
    - `NavigationStack` with **no `.navigationTitle`** and no toolbar items.
    - `VStack(spacing: 6).padding(.horizontal, 2).ignoresSafeArea(edges: .bottom)`:
        - Top `VStack(spacing: 6).frame(maxHeight: .infinity)`:
            - `Text("SWITCH SIDES?").font(.system(size: 12, weight: .bold)).foregroundStyle(WatchTheme.muted)`
            - `HStack(spacing: 4)`:
                - `teamChip(state.right)` (team moving to left)
                - `Image(systemName: "arrow.left.arrow.right").font(.system(size: 14, weight: .bold)).foregroundStyle(WatchTheme.muted)`
                - `teamChip(state.left)` (team moving to right)
            - Each chip: `team.shortName` (`BarlowCondensed-Bold 18pt`, `.lineLimit(1).minimumScaleFactor(0.5)`), foreground `WatchTheme.inkOn(team.color)`, background `Color(hex: team.color)` in `RoundedRectangle(cornerRadius: 14, style: .continuous)`, `frame(maxWidth: .infinity, minHeight: 54)`.
        - Bottom `HStack(spacing: 6).fixedSize(horizontal: false, vertical: true)`:
            - `"Keep"` (`14pt semibold`): sends `.answerSwap(false)`, haptic `.click`.
            - `"Switch"` (`14pt semibold`, `.buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)`): sends `.answerSwap(true)`, haptic `.click`.

**Steps:**

- [ ] **Step 1:** Create `ios/Sources/ScorebugWatch/WatchPromptsView.swift`.

---

## Task 7: Match Menu Sheet & Match Picker (`WatchMatchMenuView`, `WatchMatchPickerView`)

**Files:**

- Create: `ios/Sources/ScorebugWatch/WatchMatchMenuView.swift`
- Create: `ios/Sources/ScorebugWatch/WatchMatchPickerView.swift`

**Details:**

1. **`WatchMatchMenuView` (sheet presented from Score toolbar `•••`):**
    - `NavigationStack` + `List`, `.navigationTitle("Match")`:
        - _(If `!state.canScore && !state.ended`)_: `"Take over scoring"` (`hand.raised`, amber `fair` tint) → sends `.takeOver`, haptic `.click`, dismisses.
        - **Switch sides** (`arrow.left.arrow.right`) → sends `.swapSides`, haptic `.click`, dismisses.
        - **End set N** (`checkmark`, subtitle: leader `"\(leader.shortName) \(hi)–\(lo)"` or `"Tied"`): disabled when tied or `!state.canScore`. Tapping sets `confirmsEndSet = true` → `.confirmationDialog("End set \(state.set)?", ...)` with destructive/confirm button `"\(leader.shortName) wins \(hi)–\(lo)"` sending `.endSet` with haptic `.success` and dismissing.
        - **End match** (`flag.checkered`, subtitle: `"Sets \(state.left.sets)–\(state.right.sets)"`, tint `WatchTheme.poor`): tapping sets `confirmsEndMatch = true` → `.confirmationDialog("End the match?", ...)` sending `.endMatch` with haptic `.success` and dismissing.
        - **Change match** (`list.bullet`, subtitle: `otherCount > 0 ? "\(otherCount) more today" : nil`): shown when `!link.matches.isEmpty`; pushes `WatchMatchPickerView(link: link, isSheet: true, onStarted: { dismiss() })` onto the sheet's `NavigationStack`.
2. **`WatchMatchPickerView` (root between matches OR pushed from Match Menu):**
    - When `isSheet == false`, wraps in `NavigationStack`; when `isSheet == true`, uses the parent sheet's `NavigationStack`. Sets `.navigationTitle("Matches")`.
    - `@State private var promotedID: String?`.
    - Hero match: `link.matches.first { $0.id == promotedID } ?? link.matches.first { $0.isNext } ?? link.matches.first`.
    - Later matches: `link.matches.filter { $0.id != hero?.id }`.
    - `ScrollViewReader` + `List`:
        - **Hero section** (`.id("hero")`):
            - Eyebrow line (`12pt semibold`, uppercase, `.lineLimit(1)`, `.minimumScaleFactor(0.75)`, `WatchTheme.good` when `hero.isNext` or `hero.isOnAir`, else `WatchTheme.muted`): e.g. `"NEXT · 8:55 · CT 3"`, `"ON AIR · SET 2"`, `"LATER · 10:05 · CT 1"`.
            - Team 1 row: `4×18` rounded bar in `hero.homeColor` + `hero.homeShortName` (`BarlowCondensed-Bold 20pt`, `.lineLimit(1)`, `.minimumScaleFactor(0.65)`).
            - Team 2 row: `4×18` rounded bar in `hero.awayColor` + `hero.awayShortName` (`BarlowCondensed-Bold 20pt`, `.lineLimit(1)`, `.minimumScaleFactor(0.65)`).
            - Prominent green CTA button (`.buttonStyle(.borderedProminent).tint(WatchTheme.good).foregroundStyle(.black)`):
                - `Label(hero.status == .active ? "Score match" : "Start match", systemImage: "play.fill").font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity)`.
                - Sends `.startMatch(hero.id)` with haptic `.start`; invokes `onStarted?()`.
                - Disabled while `link.sending || link.connection == .phoneAway`.
        - **"Later" section** (shown when `!later.isEmpty`):
            - Each row is a `Button` setting `withAnimation { promotedID = match.id; proxy.scrollTo("hero", anchor: .top) }` + `.click` haptic.
            - Row content: `"\(match.homeShortName) vs \(match.awayShortName)"` (`15pt semibold`, `.lineLimit(1)`) + subtitle `"10:05 · Ct 3"` or `"Set \(set)"` (`13pt`, `WatchTheme.muted`, `.lineLimit(1)`).
    - Shared compact time formatter: `"8:55"` (12h/24h locale-shortened without verbose day when today; abbreviated weekday when not today).

**Steps:**

- [ ] **Step 1:** Create `ios/Sources/ScorebugWatch/WatchMatchMenuView.swift`.
- [ ] **Step 2:** Create `ios/Sources/ScorebugWatch/WatchMatchPickerView.swift`.

---

## Task 8: Stream Page (`WatchStreamView`)

**Files:**

- Create: `ios/Sources/ScorebugWatch/WatchStreamView.swift`

**Details:**

- `NavigationStack` + `ScrollView`, `.navigationTitle("Stream")`:
- Frame polling lifecycle:
    ```swift
    .task(id: shouldPollCamera) {
        guard shouldPollCamera else { return }
        await link.watchCamera()
    }
    ```
    where `shouldPollCamera = isVisible && (link.stream?.canWatchCamera ?? true)`.
- Content `VStack(alignment: .leading, spacing: 8).padding(.horizontal, 4)`:
    1. **16:9 Camera Frame Card**:
        - `ZStack(alignment: .bottomLeading)` clipped to `RoundedRectangle(cornerRadius: 12, style: .continuous)` with `.aspectRatio(16.0 / 9.0, contentMode: .fit)`:
            - When `let frame = link.frame, let image = UIImage(data: frame.jpeg)`:
                - `Image(uiImage: image).resizable().scaledToFill()`
                - Bottom-leading age badge via `TimelineView(.periodic(from: .now, by: 1))`: `"\(age)s ago"` (`11pt semibold`, `.monospacedDigit()`, `.padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.6), in: Capsule()).padding(5)`).
            - Else:
                - `WatchTheme.surface` overlay with centered `13pt` `WatchTheme.muted` text:
                    - `link.connection == .phoneAway` → `"iPhone away"`
                    - `link.stream?.canWatchCamera == false` → `"No camera access"`
                    - Else → `"No picture yet"`
    2. **Health Header Row**:
        - `HStack(spacing: 6)`:
            - `Circle().fill(healthDotColor).frame(width: 10, height: 10)`
            - `Text(healthWord).font(.system(size: 20, weight: .bold))` (`"Good"`, `"Fair"`, `"Poor"`, `"No signal"`, `"Starting"`, `"Stream off"`)
            - `Spacer()`
            - If `link.stream?.state == .live`: `Text("LIVE").font(.system(size: 12, weight: .bold)).foregroundStyle(WatchTheme.poor)`
    3. **Stats Stack**:
        - **Quality**: `rung.map { "\($0.label) · \(bitrateLabel($0))" } ?? "—"` (e.g. `"1080p · 6 Mbps"`, `"720p · 3 Mbps"`, `"540p · 1.6 Mbps"`, `"360p · 0.8 Mbps"` — or `"—"` when stream is off/no report).
        - **Backlog**: `backlogMs.map(formatBacklog) ?? "—"` (`"120 ms"` under 1 s; `"1.5 s"` at `>= 1000 ms`).
        - **iPhone / Sync**:
            - `link.connection == .phoneAway` → `"Out of reach"` (`WatchTheme.poor`)
            - Part 5 offline with queued count > 0 → `"Offline · \(count) waiting"` (`WatchTheme.fair`)
            - Part 5 offline with 0 queued → `"Offline"` (`WatchTheme.fair`)
            - Else → `"Connected"` (`.white`)
        - _(If Part 5 discarded notice present)_: compact amber/red callout row showing the discarded-operations summary.

**Steps:**

- [ ] **Step 1:** Create `ios/Sources/ScorebugWatch/WatchStreamView.swift`.
- [ ] **Step 2:** Update `ios/AppStore/capture-watch.sh` to emit the new `WatchRemote.Envelope` fields (`setsToWin`, `prompt.winner`, `prompt.set`, `prompt.winnerPoints`, `prompt.loserPoints`, `prompt.decidesMatch`, `stream`, `matches`).

---

## Task 9: Verification — Unit Tests, NativeCI Build & 40–49 mm Visual Matrix

**Files:**

- Scratch script (gitignored): `.superpowers/sdd/2026-12-07-match-day-6-watch/verify-watch-sizes.sh`

**Steps:**

- [ ] **Step 1: Project generation & Core tests**
    ```bash
    xcodegen generate --spec ios/Project.yml
    swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core
    ```
- [ ] **Step 2: Model & Watch Bridge tests (macOS)**
    ```bash
    xcodebuild test -project ios/Scorebug.xcodeproj \
      -scheme ScorebugModelTests -destination 'platform=macOS' \
      -derivedDataPath ios/DerivedData/Model \
      CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
    ```
- [ ] **Step 3: Complete iPhone + embedded Watch build (matches `NativeCI`)**
    ```bash
    xcodebuild build -project ios/Scorebug.xcodeproj -scheme Scorebug \
      -configuration Debug -destination 'generic/platform=iOS Simulator' \
      -derivedDataPath ios/DerivedData/NativeCI \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO
    ```
- [ ] **Step 4: Watch Simulator Screenshot Matrix (40, 41, 42, 45, 46, 49 mm)**
    - Build `ScorebugWatch` once for `generic/platform=watchOS Simulator`.
    - Resolve (or create from installed watchOS device types) simulators covering all six sizes: **40 mm, 41 mm, 42 mm, 45 mm, 46 mm, and 49 mm**.
    - Capture the full screen matrix on every size into `.superpowers/sdd/2026-12-07-match-day-6-watch/screenshots/<size>/`:
        1. `score.png` — Live · Good, best-of-3 (2 pips), bright + dark team colors (e.g. gold `#eab308` vs blue `#2563eb` to verify dark/light ink contrast).
        2. `score-bo5-offline.png` — Best-of-5 (3 pips), `● Offline · 3 waiting` amber status line.
        3. `stream-frame.png` — Stream page with synthetic 16:9 camera JPEG + `"2s ago"` age badge, Good, `1080p · 6 Mbps`, `120 ms`, Connected.
        4. `stream-empty.png` — Stream page with `"No picture yet"`, stream off / iPhone away state.
        5. `setpoint.png` — Winner-colored card `"SET 2 TO WILDCATS? 25–23"`, `[Play on][End set]`, Undo top-leading.
        6. `swap.png` — `"SWITCH SIDES?"` + color chips + `⇄`, `[Keep][Switch]`.
        7. `menu.png` — Match menu sheet (`Switch sides`, `End set 2`, `End match`, `Change match`).
        8. `picker.png` — Match picker (`NEXT · 8:55 · CT 3` hero card + green `Start match` + `Later` rows).
- [ ] **Step 5: Visual Inspection (`read_file`)**
    - Open and inspect **all 8 screens at 40 mm (smallest) and 49 mm (largest)** plus representative checks across **41, 42, 45, and 46 mm** via `read_file`.
    - Check explicitly for:
        - Zero toolbar/clock/title overlap with score targets
        - Zero clipping on bottom status line and rounded bezels
        - Both Set Point and Swap prompts fit completely on 40 mm with zero scrolling and unclipped button labels
        - Point numerals scale gracefully and stay legible across 40–49 mm
        - Dark ink on bright team colors (e.g. gold/yellow) has high contrast on targets, Set Point card, and Swap chips
        - 16:9 camera frame, age badge, and stats are crisp and readable on Stream page
        - Match Menu and Match Picker rows are clean and unclipped
    - Fix any visual defects discovered, re-run affected builds/captures, and re-inspect before committing.
- [ ] **Step 6: Final Cleanliness & Commit**
    - Ensure `.superpowers/` scratch files remain untracked/uncommitted, `git diff` is clean, and all CI checks pass before PR creation.
