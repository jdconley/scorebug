# Match Day Part 5: Offline Scoring, Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Scoring keeps working when the network drops, and every point syncs when it returns,
never lost and never doubled.

**Architecture:** A Swift scoring engine in ScorebugCore mirrors `apps/control-plane/src/scoring.ts`
operation for operation. Shared JSON vectors in `packages/protocol/test-vectors/scoring/` pin both
implementations: the Vitest suite and the Swift suite each replay every vector. The phone keeps an
ordered, persisted operation log; each operation applies locally at once and is sent (online) or
queued (offline). On reconnect the log replays in order with the original command IDs, which the
server already dedupes. Only the device holding the scorer epoch can land queued operations; if
someone took over meanwhile, the queue is rejected and shown, never merged.

**Tech Stack:** TypeScript (Vitest, Cloudflare Worker + Durable Object), Swift 6 (XCTest,
ScorebugCore package, SwiftUI app, WatchConnectivity).

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md`, section "Offline scoring" and
"Delivery order" item 5. Phase B builds on part 3 ("schedule and team stream"); its tasks are
refined against part 3's hand-over once it merges.

## Global Constraints

- **Rules are untouched.** JD: keep the existing match rules and the operator's overrides exactly
  as they are. `scoring.ts` behavior does not change in this plan; the Swift engine copies it.
- **No drift:** every vector runs in both suites in CI. The Native Apple workflow must also trigger
  on `packages/protocol/test-vectors/**`, or a TS-side vector change would skip the Swift run.
- **Anti-goal:** "A point scored offline is lost or silently doubled."
- **Never silently merge.** A rejected queue shows "Scored on another device while you were
  offline" with what was discarded.
- **No legacy, no shims.** App and server change together.
- **Copy:** terse, plain English.
- **Fresh look:** any scorer UI change redesigns the whole scorer screen; verify with screenshots
  (light and dark, smallest and largest iPhone). No screenshots of JD's home or minors get
  committed or published.
- **Never commit** `ios/AppUITests/DeviceDriverTests.swift`, `DeviceCheckTests.swift`, or an
  `INFOPLIST_KEY_NSLocalNetworkUsageDescription` line.
- **Tests:** `pnpm --filter @scorebug/control-plane test`, `pnpm test:tools`, `pnpm format:check`,
  `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core`.

## Review Focus

1. **Whitespace-only reasons.** JS `String.prototype.trim` strips Unicode whitespace including
   U+00A0, U+FEFF and U+2028; Swift's `.whitespacesAndNewlines` differs on U+FEFF. A reason of
   only such characters must be `invalid_end_reason` / `invalid_override` on both sides. Vectors
   cover `" ﻿"`, and the Swift engine trims with the JS set.
2. **Undo across a set boundary and after the match is won.** Undo restores the prior set's score
   and completed sets exactly, and works after the deciding `end_set`, before `end_match`. Vectors
   cover both.
3. **Points after the match is won but not ended.** `match_already_won`, state unchanged; undo
   and `end_match` still allowed. Vector covers it.
4. **A replayed command landing twice** (send succeeded, response lost, then replay). The server
   returns the stored outcome; the client must not apply it twice locally. Phase B log test.
5. **Replay after an hour offline.** Today the server rejects commands older than 10 s
   (`command_expired`). Queued operations must still land. Phase B server test.

---

## Phase A: engine and shared vectors

### Vector format

One JSON file per topic under `packages/protocol/test-vectors/scoring/`:

```json
{
  "vectors": [
    {
      "name": "win by 2: 25-24 is not a set",
      "rules": { "bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": null },
      "steps": [
        { "op": { "type": "award_point", "side": "home" }, "repeat": 25 },
        { "op": { "type": "award_point", "side": "away" }, "repeat": 24,
          "expect": { "score": {...}, "completedSets": [], "status": "active", "endReason": null,
                      "historyDepth": 49, "canUndo": true, "pendingSetEnd": null } },
        { "op": { "type": "end_set" }, "error": "set_not_won" }
      ]
    }
  ]
}
```

- `repeat` (default 1) applies the op that many times; `expect` is checked after the last.
- `error` means the op throws that code and leaves the state unchanged.
- `expect` holds the state without history (`score`, `completedSets`, `status`, `endReason`) plus
  `historyDepth`, `canUndo` (as the snapshot computes it: active and history non-empty) and
  `pendingSetEnd` (`{ "winner": side }` or null).
- Every step that changes state carries an `expect` (the writer fills them all), so the two
  engines are compared after every step, not just at the end.

### Task 1: Vectors and the TypeScript runner

**Files:**

- Create: `packages/protocol/test-vectors/scoring/{points,caps,deciding-set,undo,overrides,end-match,rules}.json`
- Create: `apps/control-plane/test/scoring-vectors.test.ts`

**Interfaces:**

- Produces: the vector files above, in the format above.

- [ ] **Step 1:** Write `scoring-vectors.test.ts`. It reads every `*.json` in the directory and,
      for each vector, `it(name)` replays its steps against `applyScoringOperation`,
      `initialScoringState` and `pendingSetEnd`, asserting each `error` (code, state unchanged) and
      each `expect`. Also assert the directory holds at least 7 files and 40 vectors, and that every
      step without `error` has an `expect`, so an empty or truncated vector set fails.
- [ ] **Step 2:** With `WRITE_SCORING_VECTORS=1`, the same test rewrites each file's `expect` and
      `error` fields from `scoring.ts` instead of asserting (authoring mode). Author the cases (ops
      only), run it in authoring mode, run `pnpm prettier --write packages/protocol/test-vectors`,
      then hand-check every expectation against the rules (25/15, win by 2, cap, best of 3/5) before
      committing. A wrong expectation found by hand is a test bug, not a rule change.
- [ ] **Step 3:** Cases to cover, at minimum:
    - points: fresh state; each side; 25-23 pending home; 25-24 not; 26-24 pending; 30-28 deep
      deuce; `set_not_won` at 24-22; `tied_set` at 25-25; best of 5 sets 1–4 to 25; custom target
      and win-by (21, win by 1).
    - caps: cap 27 accepts 27-26; no cap needs 2; tie at cap still `tied_set`; pending at cap.
    - deciding-set: best of 3 set 3 to 15 (15-13 pending, 15-14 not, 16-14 pending); best of 5
      set 5 to 15; deciding target with cap; `match_already_won` after 2-0 and 3-x; `pendingSetEnd`
      null once won.
    - undo: `nothing_to_undo` fresh; undo points to 0, never negative; undo across a set boundary
      restores the prior score and `completedSets`; undo after the deciding `end_set`; repeated undo
      to empty history.
    - overrides: early end with winner + reason at 10-8; override naming the trailing side;
      winner without reason and reason without winner → `invalid_override`; whitespace reason
      (including `" ﻿"`) → `invalid_override`; trimmed reason stored; override on a tie →
      `tied_set`; override ending the match.
    - end-match: reason trimmed; blank and `" ﻿"` → `invalid_end_reason`; every op after
      end → `match_ended`; `end_match` after the winning set; `end_match` mid-set.
    - rules: each invalid rule (bestOf 4, pointsToWin 0 and 100, winBy 0 and 11, non-integer
      points, cap below the targets, cap 200) → `invalid_rules`; boundaries accepted (1, 99, 10,
      cap equal to the larger target, 199).
- [ ] **Step 4:** `pnpm --filter @scorebug/control-plane test` passes; `pnpm format:check` passes.
- [ ] **Step 5:** Commit.

### Task 2: Swift scoring engine and the Swift runner

**Files:**

- Create: `ios/Packages/ScorebugCore/Sources/ScorebugCore/ScoringEngine.swift`
- Create: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/ScoringVectorTests.swift`
- Modify: `.github/workflows/native.yml` (add `packages/protocol/test-vectors/**` to both
  `paths` lists)

**Interfaces:**

- Consumes: Task 1's vectors; existing `MatchScore`, `MatchSetResult`, `MatchRules`, `MatchSide`,
  `MatchStatus`, `PendingSetEnd`, `MatchOperation`.
- Produces:

    ```swift
    public struct ScoringFrame: Codable, Equatable, Sendable { score: MatchScore; completedSets: [MatchSetResult] }
    public struct ScoringState: Codable, Equatable, Sendable {
        score, completedSets, history: [ScoringFrame], status: MatchStatus, endReason: String?
        public static let initial: ScoringState
        public var canUndo: Bool   // active && !history.isEmpty
    }
    public struct ScoringError: Error, Equatable, Sendable { public let code: String }
    public enum ScoringEngine {
        static func validate(_ rules: MatchRules) throws
        static func setWinner(_ score: MatchScore, rules: MatchRules) -> MatchSide?
        static func pendingSetEnd(_ state: ScoringState, rules: MatchRules) -> PendingSetEnd?
        static func apply(_ operation: MatchOperation, to state: ScoringState, rules: MatchRules) throws -> ScoringState
    }
    ```

    `apply` with `.takeOver` throws `match_ended` on an ended match and otherwise returns the state
    unchanged (take-over touches the scorer, not the score, as on the server).

- [ ] **Step 1:** Write `ScoringVectorTests.swift`: locate the vectors from `#filePath` (five
      directories up is the repo root, then `packages/protocol/test-vectors/scoring`), decode every
      file, replay every vector with the same assertions as Task 1, report failures with the vector
      name and step index, and assert at least 7 files and 40 vectors.
- [ ] **Step 2:** Run `swift test --package-path ios/Packages/ScorebugCore --scratch-path ios/.build/core --filter ScoringVectorTests`; expect a compile failure (no engine).
- [ ] **Step 3:** Implement `ScoringEngine.swift`, a line-for-line port of `scoring.ts`: the same
      check order (ended → rules → end_match → undo → match won → point / end_set), the same error
      codes, and a `jsTrimmed` helper that strips exactly the ECMAScript WhiteSpace and
      LineTerminator set (U+0009–000D, U+0020, U+00A0, U+1680, U+2000–200A, U+2028, U+2029, U+202F,
      U+205F, U+3000, U+FEFF).
- [ ] **Step 4:** The whole ScorebugCore suite passes.
- [ ] **Step 5:** Commit, then open the phase A PR (see Shipping).

---

## Phase B: operation log, epoch, offline UI (after part 3 merges)

Refine these against part 3's hand-over and code before starting; part 3 changes match status,
the scorer screen and may add operations (e.g. `start_match`). New operations go into the engine
and get vectors in the same PR.

### Task 3: Server accepts queued operations (after part 3 merges)

- Replace the 10 s `command_expired` window: a command is accepted up to 14 hours old (the team
  stream cap), so a queue from a long dropout still lands. Keep `clock_skew` (> 5 s in the future).
- Add `GET /v1/matches/:gameId/scoring` (score credential) → `{ revision, scoring: ScoringState }`,
  the full state including undo history. The scoring phone fetches it once when it starts scoring
  (and when the server moved without its commands), then advances it locally with the engine.
  Snapshots stay small; the overlay and pages keep polling them.
- Match IDs chosen offline (new match now) are claimed on first sync; part 3's create route must
  be idempotent on the client ID.
- Tests (`apps/control-plane/test/matches-store.test.ts`, routes tests): a 1-hour-old command
  lands; a 15-hour-old one is `command_expired`; a replayed command ID returns the stored outcome
  without applying twice; the scoring route returns history that the engine's undo restores; it
  needs a score credential.

### Task 4: Operation log in ScorebugCore (core, built before part 3 merges)

**Files:**

- Create: `ios/Packages/ScorebugCore/Sources/ScorebugCore/OperationLog.swift` (actor, record,
  projection), `OperationLogStore.swift` (protocol + atomic JSON file store)
- Test: `ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/OperationLogTests.swift`

**Interfaces:**

- Consumes: `ScoringEngine`, `ScoringState` (Task 2); `MatchScoringClient` (`snapshot`,
  `execute`); `MatchSnapshot`, `MatchCommand`, `CommandOutcome`, `MatchCredential`.
- Produces:
    ```swift
    public struct ScoringStateResponse: Codable, Equatable, Sendable { revision: Int; scoring: ScoringState }
    public protocol ScoringStateClient: Sendable {
        func scoringState(credential: MatchCredential) async throws -> ScoringStateResponse
    }
    public struct ConfirmedMatch: Codable, Equatable, Sendable { snapshot: MatchSnapshot; scoring: ScoringState }
    public struct DiscardedOperations: Codable, Equatable, Sendable {
        public enum Reason: Codable, Equatable, Sendable { case scoredElsewhere, rejected(code: String) }
        reason: Reason; operations: [MatchOperation]
    }
    public struct OperationLogRecord: Codable, Equatable, Sendable {
        endpointScope: String; gameId: String; deviceId: String
        base: ConfirmedMatch?           // last server-confirmed state
        pending: [MatchCommand]         // in order, never sent past the first unconfirmed one
        serverOffset: TimeInterval?     // last known server clock offset, so offline issuedAt stays honest
        discarded: DiscardedOperations? // shown until acknowledged
    }
    public protocol OperationLogStore: Sendable { func load() throws -> OperationLogRecord?; func save(_ record: OperationLogRecord) throws }
    public struct JSONFileOperationLogStore: OperationLogStore { public init(url: URL) }
    public enum Connection: Equatable, Sendable { case online, offline, failing }
    public struct OperationLogState: Equatable, Sendable {
        match: MatchSnapshot?   // projected: base + pending
        canUndo: Bool; queued: Int; connection: Connection; discarded: DiscardedOperations?
    }
    public actor OperationLog {
        public init(client: any MatchScoringClient & ScoringStateClient, credential: MatchCredential,
                    endpointScope: String, store: any OperationLogStore, now: @escaping @Sendable () -> Date = { Date() })
        public func state() -> OperationLogState
        public func submit(_ operation: MatchOperation) async throws -> OperationLogState
        public func sync() async -> OperationLogState
        public func acknowledgeDiscarded() throws -> OperationLogState
    }
    ```

Behavior (each bullet is at least one test, using a fake client that can go offline, lose
responses, and play a second device):

- **Projection.** `match` = base snapshot with every pending command applied: scoring operations
  through `ScoringEngine` (score, completedSets, status, endReason, canUndo, pendingSetEnd from
  the resulting state), `.takeOver` → scorer `(deviceId, epoch + 1)`, revision + 1 per command.
- **submit.** Needs a base (else `ScoringError("not_synced")`-style error; a first `sync` online
  fetches snapshot + scoring state). Checks the operation against the projection with the engine
  first: an invalid operation throws its `ScoringError` and queues nothing. Then builds the command
  (new UUID, `expectedRevision`/`scorerEpoch` from the projection, `issuedAt` = now + serverOffset),
  persists the record before sending, then flushes.
- **flush (inside submit and sync).** Sends the oldest pending command; on an accepted outcome
  drops it and advances the base: scoring = engine applied to base scoring; snapshot = outcome's.
  If the outcome's snapshot score/completedSets/status disagree with the advanced scoring, or its
  revision isn't base + 1, refetch the scoring state. Then the next command. A thrown error stops
  the flush and keeps everything queued: `URLError` → `.offline`, anything else → `.failing`.
- **Resend is safe.** A command whose response was lost is resent with the same ID; the server
  returns the stored outcome and it applies once (test: fake applies, then drops the response).
- **Rejection.** If nobody took the seat (outcome snapshot scorer epoch == command's epoch) and the
  outcome's scoring fields equal the base's, the rejection was a metadata bump (e.g. an edit to an
  upcoming match): rebase — reissue the remaining commands with fresh IDs and revisions from the
  outcome snapshot (they were never sent) and continue. Otherwise drop the whole queue, adopt the
  outcome snapshot, refetch scoring, and set `discarded` with every dropped operation; reason
  `.scoredElsewhere` when the outcome's scorer is another device or a higher epoch, else
  `.rejected(code)`. Never silent.
- **sync.** Fetches the snapshot (updates serverOffset), adopts it as base when it is newer than
  the base and nothing is pending (refetching scoring when its scoring fields differ from the
  local state), then flushes.
- **Persistence.** Every change to pending/base/discarded is saved before it's reported; a new
  actor over the same store resumes the queue (test: submit offline, new actor, sync online →
  server has the commands once, in order). Load mismatching endpointScope/gameId/deviceId → error,
  never used.

- [ ] Step 1: tests above (RED). Step 2: implement. Step 3: whole ScorebugCore suite. Step 4: commit.

### Task 5: App wiring, Watch, offline match start and new match

- The scorer view model reads the log's local state; buttons stay live offline.
- The Watch keeps talking to the phone; the phone's log handles its commands.
- Any non-ended match in the cached schedule can be started offline; "New match now" creates the
  match locally with its client ID and queues the create.
- Offline scoring is allowed only for matches whose status is explicitly `upcoming` or `active`.
  Part 3 decodes unknown statuses as `.unknown`; an allow-list (not "refuse `.ended`") keeps an
  unknown match from being scored offline. Test: a cached `.unknown` match refuses offline submit.

### Task 6: Recording rollover after an offline end

- **The end time is when it happened, not when it synced.** A match ended offline reaches the
  server at sync, possibly minutes later. The server records the match's end time from the
  accepted `end_match` command's `issuedAt` (clamped to no later than now and no earlier than the
  match's start), and the snapshot exposes it (`endedAt`, from part 3's model if present).
- **Retroactive split on the camera phone.** Part 3's `RollingArchiveSink.roll(to:)` splits at the
  next video sample (now). Add a split at a past time: segments whose start is after the end time
  move from the closing recording to the next one (part 1's per-segment archive is kept until the
  save, so they still exist); the closing recording's mirror file is truncated at that segment
  boundary and the next recording's mirror is rebuilt from its init segment plus the moved
  segments. The split point is the 2 s segment boundary nearest the end time.
- Tests in ScorebugMedia with real writers: end time 5 s in the past → the closed file's duration
  drops by those whole segments, the next file starts with them, both play, and the total frame
  count is unchanged. End time older than the current recording's start → no split (the whole
  recording belongs to the next file's name rules), never negative.
- Refine against part 1's `SegmentedArchiveWriter` and part 3's rollover code once part 3 merges.

### Task 7: Scorer screen fresh look with offline state

- The whole scorer screen is redesigned with the offline state and queued count built in, plus
  the discarded-operations notice. Screenshots in light and dark, smallest and largest iPhone.

### Task 8: Proof

- Simulator and device (XCUITest device driver), with a stubbed network layer that drops all
  requests on a launch argument toggle: score offline, reconnect, check the server snapshot
  matches; take over from a second device while offline and check the notice.

## Shipping

- Each PR: Auto-fix on, rebase on main before merging, `gh pr checks N --watch --fail-fast`, then
  `gh pr merge N --squash --delete-branch`. Never merge on red. No TestFlight upload.
- Rulings go in each PR description.
