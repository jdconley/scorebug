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

### Task 3: Server accepts queued operations

- Replace the 10 s `command_expired` window: a command is accepted up to 14 hours old (the team
  stream cap), so a queue from a long dropout still lands. Keep `clock_skew` (> 5 s in the future).
- Revision: the queued command's `expectedRevision` is the revision the device saw when it was
  issued (log base revision + accepted ops before it). A mismatch from another device's activity
  means the epoch changed too (`scorer_changed`); report that, not `revision_conflict`, so the
  client shows the take-over notice.
- Match IDs chosen offline (new match now) are claimed on first sync; part 3's create route must
  be idempotent on the client ID.
- Tests in `apps/control-plane/test/matches-store.test.ts`: a 1-hour-old command lands; a replayed
  command ID returns the stored outcome without applying twice; a queue behind a take-over gets
  `scorer_changed` on its first op and every later op is rejected.

### Task 4: Operation log in ScorebugCore

- `OperationLog` (persisted per match, JSON in Application Support): entries
  `{commandId, operation, issuedAt, expectedRevision}`, a `base` snapshot (last server-confirmed),
  and the local state computed by `ScoringEngine` over `base + pending`.
- Online: append, apply locally, send; on accept drop the entry and adopt the server snapshot
  when its revision ≥ the base's. Offline (transport error): keep it queued. Reconnect: send in
  order, one at a time; stop at the first rejection.
- Rejection with `scorer_changed`: drop the whole queue, adopt the server snapshot, and publish a
  `DiscardedOperations` notice (the ops, in words: "Home point", "Undo", "End set 2").
- Replaces `PendingCommandStore`'s single in-flight command for scoring; no parallel path.

### Task 5: App wiring, Watch, offline match start and new match

- The scorer view model reads the log's local state; buttons stay live offline.
- The Watch keeps talking to the phone; the phone's log handles its commands.
- Any non-ended match in the cached schedule can be started offline; "New match now" creates the
  match locally with its client ID and queues the create.

### Task 6: Recording rollover after an offline end

- The camera phone learns of an end late; it splits the recording at the 2 s segment nearest the
  server's `endedAt`, using part 1's per-segment archive (segments after the split move to the
  next recording).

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
