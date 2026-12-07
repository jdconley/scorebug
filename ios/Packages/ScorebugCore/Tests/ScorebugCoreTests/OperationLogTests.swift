import Foundation
import XCTest
@testable import ScorebugCore

final class OperationLogTests: XCTestCase {
    private let credential = MatchCredential(gameId: "fixture-game", deviceId: "fixture-phone", role: .score, token: "scoped-secret")
    /// Server time. The phone's clock is deliberately one hour ahead of it.
    private let date = Date(timeIntervalSince1970: 1_789_347_600)

    // MARK: Projection and submit

    func testProjectionAppliesPendingCommandsThroughTheEngine() async throws {
        let server = try server()
        await server.prime(score: MatchScore(home: 23, away: 20, set: 1, homeSets: 0, awaySets: 0), revision: 43)
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)

        var state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.score, MatchScore(home: 24, away: 20, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertNil(state.match?.pendingSetEnd)
        state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.pendingSetEnd, PendingSetEnd(winner: .home))
        state = try await log.submit(.endSet(winner: nil, overrideReason: nil))
        XCTAssertEqual(state.match?.score, MatchScore(home: 0, away: 0, set: 2, homeSets: 1, awaySets: 0))
        XCTAssertEqual(state.match?.completedSets, [MatchSetResult(set: 1, home: 25, away: 20, winner: .home, overrideReason: nil)])
        XCTAssertNil(state.match?.pendingSetEnd)
        XCTAssertEqual(state.match?.revision, 46)
        XCTAssertEqual(state.queued, 3)
        XCTAssertEqual(state.connection, .offline)
        XCTAssertTrue(state.canUndo)
        XCTAssertEqual(state.match?.canUndo, true)

        state = try await log.submit(.undo)
        XCTAssertEqual(state.match?.score, MatchScore(home: 25, away: 20, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(state.match?.completedSets, [])
        XCTAssertEqual(state.match?.revision, 47)
        state = try await log.submit(.endMatch(reason: "Rain"))
        XCTAssertEqual(state.match?.status, .ended)
        XCTAssertEqual(state.match?.endReason, "Rain")
        XCTAssertFalse(state.canUndo)
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    func testSubmitBeforeAnySyncThrowsNotSynced() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        do { _ = try await log.submit(.awardPoint(side: .home)); XCTFail("Needs a base") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "not_synced") }
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    func testInvalidOperationThrowsItsScoringErrorAndQueuesNothing() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        for (operation, code) in [(MatchOperation.undo, "nothing_to_undo"), (.endSet(winner: nil, overrideReason: nil), "tied_set")] {
            do { _ = try await log.submit(operation); XCTFail("Must reject \(operation)") }
            catch let error as ScoringError { XCTAssertEqual(error.code, code) }
        }
        let state = await log.state()
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(store.value?.pending, [])
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    func testOnlyTheScorerScoresAndTakeOverProjectsTheNextEpoch() async throws {
        let server = try server()
        await server.otherDeviceTakesOver()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        do { _ = try await log.submit(.awardPoint(side: .home)); XCTFail("Not the scorer") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "scorer_changed") }

        await server.setNetwork(.offline)
        var state = try await log.submit(.takeOver)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 3))
        XCTAssertEqual(state.match?.revision, 2)
        XCTAssertEqual(state.match?.score.home, 0)
        state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertEqual(state.match?.revision, 3)

        await server.setNetwork(.online)
        state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 3))
        XCTAssertEqual(state.match?.score.home, 1)
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.takeOver, .awardPoint(side: .home)])
    }

    func testCommandIsPersistedBeforeItIsSentWithServerClockTime() async throws {
        let server = try server()
        let store = MemoryLogStore()
        await server.observeExecute { command in store.value?.pending.contains(command) == true }
        let log = log(server, store: store)
        _ = await log.sync()
        _ = try await log.submit(.awardPoint(side: .home))
        let observations = await server.observations
        XCTAssertEqual(observations, [true])
        let sent = await server.sent
        let command = try XCTUnwrap(sent.first)
        XCTAssertEqual(command.issuedAt, iso(date))
        XCTAssertNotNil(UUID(uuidString: command.commandId))
        XCTAssertEqual(command.expectedRevision, 0)
        XCTAssertEqual(command.scorerEpoch, 1)
        XCTAssertEqual(command.deviceId, "fixture-phone")
        XCTAssertEqual(command.gameId, "fixture-game")
    }

    func testStorageFailureOnSubmitSendsNothingAndQueuesNothing() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        store.failSave = true
        do { _ = try await log.submit(.awardPoint(side: .home)); XCTFail("Must report storage failure") }
        catch let error as OperationLogError { XCTAssertEqual(error, .storageFailure) }
        let state = await log.state()
        XCTAssertEqual(state.queued, 0)
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: Flush

    func testOnlineSubmitConfirmsAndAdvancesTheBase() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        var state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertEqual(state.match?.revision, 1)
        XCTAssertTrue(state.canUndo)
        XCTAssertEqual(store.value?.base?.scoring.history.count, 1)
        XCTAssertEqual(store.value?.base?.snapshot.revision, 1)
        state = try await log.submit(.undo)
        XCTAssertEqual(state.match?.score.home, 0)
        XCTAssertFalse(state.canUndo)
        let scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 1, "Agreeing outcomes need no refetch")
    }

    func testThrownErrorsStopTheFlushAndKeepEverythingQueued() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        var state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.connection, .offline)
        XCTAssertEqual(state.queued, 1)
        XCTAssertEqual(store.value?.pending.count, 1)

        await server.setNetwork(.online)
        await server.setFailExecute(true)
        state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        XCTAssertEqual(state.queued, 1)
        XCTAssertEqual(store.value?.pending.count, 1)

        await server.setFailExecute(false)
        state = await log.sync()
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.queued, 0)
        let applied = await server.applied
        XCTAssertEqual(applied.count, 1)
    }

    func testLostResponseIsResentWithTheSameIdAndAppliesOnce() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.loseNextReply()
        var state = try await log.submit(.awardPoint(side: .home))
        XCTAssertEqual(state.connection, .offline)
        XCTAssertEqual(state.queued, 1)
        state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertEqual(state.match?.revision, 1)
        let sent = await server.sent
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last)
        let applied = await server.applied
        XCTAssertEqual(applied.count, 1)
    }

    func testDisagreeingOutcomeRefetchesTheScoringState() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()

        await server.setSkipRevision(true)
        var state = try await log.submit(.awardPoint(side: .home))
        var scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 2, "A revision gap refetches")
        XCTAssertEqual(state.match?.revision, 2)
        await server.setSkipRevision(false)

        await server.driftNextApply()
        state = try await log.submit(.awardPoint(side: .home))
        scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 3, "A score disagreement refetches")
        XCTAssertEqual(state.match?.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(store.value?.base?.scoring.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
    }

    func testASecondSubmitWaitsBehindTheUnconfirmedFirst() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.holdNextExecute()
        let first = Task { try await log.submit(.awardPoint(side: .home)) }
        await server.waitForHeldExecute()
        let second = try await log.submit(.awardPoint(side: .away))
        XCTAssertEqual(second.queued, 2)
        XCTAssertEqual(second.match?.score, MatchScore(home: 1, away: 1, set: 1, homeSets: 0, awaySets: 0))
        var sent = await server.sent
        XCTAssertEqual(sent.count, 1, "Command 2 never leaves before command 1 is confirmed")
        await server.releaseHeldExecute()
        let state = try await first.value
        XCTAssertEqual(state.queued, 0)
        sent = await server.sent
        XCTAssertEqual(sent.map(\.operation), [.awardPoint(side: .home), .awardPoint(side: .away)])
        XCTAssertEqual(sent.map(\.expectedRevision), [0, 1])
    }

    // MARK: Rejection

    func testMetadataBumpRebasesTheQueueWithFreshIds() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        _ = try await log.submit(.awardPoint(side: .away))
        let originals = try XCTUnwrap(store.value?.pending)
        await server.editMetadata()
        await server.setNetwork(.online)

        let state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.match?.score, MatchScore(home: 1, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(state.match?.teams.home.name, "Renamed")
        XCTAssertEqual(state.match?.revision, 3)
        let sent = await server.sent
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[0], originals[0])
        XCTAssertEqual(sent[1...].map(\.expectedRevision), [1, 2])
        XCTAssertEqual(sent[1...].map(\.operation), originals.map(\.operation))
        XCTAssertEqual(sent[1...].map(\.issuedAt), originals.map(\.issuedAt))
        XCTAssertTrue(Set(sent[1...].map(\.commandId)).isDisjoint(with: originals.map(\.commandId)))
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.awardPoint(side: .home), .awardPoint(side: .away)])
    }

    func testTakeOverElsewhereDiscardsTheWholeQueueWithANotice() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        _ = try await log.submit(.awardPoint(side: .home))
        await server.otherDeviceTakesOver()
        await server.otherDeviceScores(.away)
        await server.setNetwork(.online)

        var state = await log.sync()
        let notice = DiscardedOperations(reason: .scoredElsewhere,
                                         operations: [.awardPoint(side: .home), .awardPoint(side: .home)])
        XCTAssertEqual(state.discarded, notice)
        XCTAssertEqual(store.value?.discarded, notice)
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(store.value?.pending, [])
        XCTAssertEqual(state.match?.scorer.deviceId, "other-phone")
        XCTAssertEqual(state.match?.score, MatchScore(home: 0, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(state.match?.canUndo, true)
        XCTAssertFalse(state.canUndo, "Only the scorer can undo")
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
        let applied = await server.applied
        XCTAssertTrue(applied.isEmpty)

        state = try await log.acknowledgeDiscarded()
        XCTAssertNil(state.discarded)
        XCTAssertNil(store.value?.discarded)
    }

    func testOtherRejectionDiscardsWithItsCode() async throws {
        let server = try server()
        await server.setExpiry(10)
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        await server.advance(seconds: 11)
        await server.setNetwork(.online)
        let state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .rejected(code: "command_expired"),
                                                            operations: [.awardPoint(side: .home)]))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.match?.score.home, 0)
        let sent = await server.sent
        XCTAssertEqual(sent.count, 1, "Never retried in a loop")
    }

    func testTakeOverLostToAnotherDeviceAtTheSameEpochDiscardsInsteadOfRebasing() async throws {
        let server = try server()
        await server.otherDeviceTakesOver()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.takeOver)
        _ = try await log.submit(.awardPoint(side: .home))
        // A third device claimed the seat from the same epoch first, scored, and undid: the
        // scoring fields match the base, so only the epoch shows the seat was taken.
        await server.otherDeviceTakesOver("third-phone")
        await server.otherDeviceScores(.away)
        await server.otherDeviceApplies(.undo)
        await server.setNetwork(.online)

        let state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .scoredElsewhere,
                                                            operations: [.takeOver, .awardPoint(side: .home)]))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.match?.scorer.deviceId, "third-phone")
        let sent = await server.sent
        XCTAssertEqual(sent.count, 1)
        let applied = await server.applied
        XCTAssertTrue(applied.isEmpty)
    }

    func testStackedDiscardsKeepScoredElsewhere() async throws {
        let server = try server()
        await server.setExpiry(10)
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        await server.otherDeviceTakesOver()
        await server.setNetwork(.online)
        var state = await log.sync()
        XCTAssertEqual(state.discarded?.reason, .scoredElsewhere)

        // Take the seat back, then lose an expired point without acknowledging the first notice.
        _ = try await log.submit(.takeOver)
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .away))
        await server.advance(seconds: 11)
        await server.setNetwork(.online)
        state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .scoredElsewhere,
                                                            operations: [.awardPoint(side: .home), .awardPoint(side: .away)]))
    }

    func testRecordWithPendingButNoBaseStopsInsteadOfSpinning() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let command = MatchCommand(commandId: UUID().uuidString, gameId: "fixture-game", deviceId: "fixture-phone",
                                   expectedRevision: 0, scorerEpoch: 1, issuedAt: iso(date), operation: .awardPoint(side: .home))
        try store.save(OperationLogRecord(endpointScope: "server/account", gameId: "fixture-game", deviceId: "fixture-phone",
                                          base: nil, pending: [command], serverOffset: nil, discarded: nil))
        let log = log(server, store: store)
        let state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        XCTAssertEqual(state.queued, 1)
        let sent = await server.sent
        XCTAssertEqual(sent, [command], "Sent once, never in a loop")
    }

    // MARK: Sync

    func testSyncAdoptsANewerSnapshotWhenNothingIsPending() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.editMetadata()
        var state = await log.sync()
        XCTAssertEqual(state.match?.teams.home.name, "Renamed")
        XCTAssertEqual(state.match?.revision, 1)
        var scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 2, "A newer revision always refetches")

        await server.otherDeviceTakesOver()
        await server.otherDeviceScores(.away)
        state = await log.sync()
        XCTAssertEqual(state.match?.score.away, 1)
        XCTAssertEqual(state.match?.revision, 3)
        scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 3)
        XCTAssertEqual(store.value?.base?.scoring.history.count, 1)
        _ = await log.sync()
        scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 3, "An unchanged revision needs no refetch")
    }

    func testSyncRefetchesUndoHistoryWhenTheSameScoreWasReachedDifferently() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        _ = try await log.submit(.awardPoint(side: .home))
        _ = try await log.submit(.awardPoint(side: .away))
        // Another device rewinds and replays to the same 1-1 by the other order.
        await server.otherDeviceTakesOver()
        for operation in [MatchOperation.undo, .undo, .awardPoint(side: .away), .awardPoint(side: .home)] {
            await server.otherDeviceApplies(operation)
        }
        let serverScoring = await server.scoring
        XCTAssertEqual(serverScoring.score, store.value?.base?.scoring.score)
        XCTAssertNotEqual(serverScoring.history, store.value?.base?.scoring.history)

        _ = await log.sync()
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
        _ = try await log.submit(.takeOver)
        let state = try await log.submit(.undo)
        XCTAssertEqual(state.match?.score, MatchScore(home: 0, away: 1, set: 1, homeSets: 0, awaySets: 0),
                       "Undo restores the server's history, not the local one")
        XCTAssertEqual(state.queued, 0)
    }

    func testFailedScoringRefetchAfterADiscardIsRepairedByTheNextSync() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        await server.otherDeviceTakesOver()
        await server.otherDeviceScores(.away)
        await server.setNetwork(.online)
        await server.setFailScoringState(true)
        var state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        XCTAssertEqual(state.discarded?.reason, .scoredElsewhere)
        XCTAssertEqual(store.value?.base?.scoring.score.away, 0, "Scoring is stale until refetched")

        await server.setFailScoringState(false)
        state = await log.sync()
        XCTAssertEqual(state.connection, .online)
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
    }

    func testSyncKeepsTheBaseWhileCommandsArePending() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submit(.awardPoint(side: .home))
        await server.setNetwork(.online)
        await server.setFailExecute(true)
        await server.editMetadata()
        let state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        XCTAssertEqual(state.match?.teams.home.name, "Spikers")
        XCTAssertEqual(state.match?.score.home, 1)
    }

    // MARK: Persistence

    func testNewLogOverTheSameFileResumesTheQueueOnceInOrder() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let server = try server()
        let first = log(server, store: JSONFileOperationLogStore(url: url))
        _ = await first.sync()
        await server.setNetwork(.offline)
        _ = try await first.submit(.awardPoint(side: .home))
        _ = try await first.submit(.awardPoint(side: .away))
        _ = try await first.submit(.undo)
        let stored = try XCTUnwrap(JSONFileOperationLogStore(url: url).load()).pending
        XCTAssertEqual(stored.count, 3)
        XCTAssertFalse(try String(contentsOf: url).contains(credential.token))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let second = log(server, store: JSONFileOperationLogStore(url: url))
        let resumed = await second.state()
        XCTAssertEqual(resumed.queued, 3)
        XCTAssertEqual(resumed.match?.score.away, 0)
        XCTAssertEqual(resumed.match?.score.home, 1)
        await server.setNetwork(.online)
        let state = await second.sync()
        XCTAssertEqual(state.queued, 0)
        let sent = await server.sent
        let applied = await server.applied
        XCTAssertEqual(sent, stored)
        XCTAssertEqual(applied, stored)
        XCTAssertEqual(state.match?.score, MatchScore(home: 1, away: 0, set: 1, homeSets: 0, awaySets: 0))
    }

    func testMismatchedRecordIsNeverUsed() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let first = log(server, store: store)
        _ = await first.sync()
        await server.setNetwork(.offline)
        _ = try await first.submit(.awardPoint(side: .home))
        let saved = store.value
        await server.setNetwork(.online)
        let before = await server.requests
        for mismatch in ["scope", "game", "device"] {
            var other = credential
            if mismatch == "game" { other.gameId = "other-game" }
            if mismatch == "device" { other.deviceId = "other-device" }
            let log = log(server, store: store, scope: mismatch == "scope" ? "other-account" : "server/account", credential: other)
            do { _ = try await log.submit(.awardPoint(side: .home)); XCTFail("Must block \(mismatch)") }
            catch let error as OperationLogError { XCTAssertEqual(error, .scopeMismatch) }
            let state = await log.sync()
            XCTAssertNil(state.match)
            XCTAssertEqual(state.connection, .failing)
            let requests = await server.requests
            XCTAssertEqual(requests, before, "A mismatched log never reaches the server")
            XCTAssertEqual(store.value, saved)
        }
    }

    func testJSONFileStoreRoundTripsAndFailsClosed() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = JSONFileOperationLogStore(url: url)
        XCTAssertNil(try store.load())
        let snapshot = try fixtureSnapshot()
        let record = OperationLogRecord(
            endpointScope: "server/account", gameId: "fixture-game", deviceId: "fixture-phone",
            base: ConfirmedMatch(snapshot: snapshot, scoring: .initial),
            pending: [MatchCommand(commandId: "c1", gameId: "fixture-game", deviceId: "fixture-phone", expectedRevision: 0,
                                   scorerEpoch: 1, issuedAt: iso(date), operation: .endSet(winner: .home, overrideReason: "Forfeit"))],
            serverOffset: -3600,
            discarded: DiscardedOperations(reason: .rejected(code: "match_ended"), operations: [.undo]))
        try store.save(record)
        XCTAssertEqual(try store.load(), record)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path),
                       [url.lastPathComponent], "No temporary files remain")
        let corrupt = Data("not JSON".utf8)
        try corrupt.write(to: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    // MARK: Helpers

    private func log(_ server: FakeScoringServer, store: any OperationLogStore,
                     scope: String = "server/account", credential: MatchCredential? = nil) -> OperationLog {
        let local = date.addingTimeInterval(3600)
        return OperationLog(client: server, credential: credential ?? self.credential, endpointScope: scope,
                            store: store, now: { local })
    }

    private func fixtureSnapshot() throws -> MatchSnapshot {
        struct Fixture: Decodable { let snapshot: MatchSnapshot }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "match-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).snapshot
    }

    private func server() throws -> FakeScoringServer {
        FakeScoringServer(match: try fixtureSnapshot(), date: date)
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("log.json")
    }
}

private func iso(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private struct FakeFailure: Error {}

private final class MemoryLogStore: OperationLogStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: OperationLogRecord?
    private var shouldFail = false
    var value: OperationLogRecord? { lock.lock(); defer { lock.unlock() }; return stored }
    var failSave: Bool {
        get { lock.lock(); defer { lock.unlock() }; return shouldFail }
        set { lock.lock(); defer { lock.unlock() }; shouldFail = newValue }
    }
    func load() throws -> OperationLogRecord? { value }
    func save(_ record: OperationLogRecord) throws {
        lock.lock(); defer { lock.unlock() }
        if shouldFail { throw CocoaError(.fileWriteNoPermission) }
        stored = record
    }
}

/// A scoring server with the real rules (dedupe by command ID, then revision and scorer checks,
/// scoring through the engine). It can go offline, lose a reply, and play a second device.
private actor FakeScoringServer: MatchScoringClient, ScoringStateClient {
    enum Network { case online, offline }
    private var match: MatchSnapshot
    private(set) var scoring = ScoringState.initial
    private var date: Date
    private var network = Network.online
    private var failExecute = false
    private var failScoringState = false
    private var losesNextReply = false
    private var skipRevision = false
    private var drifts = false
    private var expiry: TimeInterval?
    private var observer: (@Sendable (MatchCommand) -> Bool)?
    private var holdsNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var holdWaiter: CheckedContinuation<Void, Never>?
    private var outcomes: [String: CommandOutcome] = [:]
    private(set) var sent: [MatchCommand] = []
    private(set) var applied: [MatchCommand] = []
    private(set) var observations: [Bool] = []
    private(set) var scoringRequests = 0
    private(set) var requests = 0

    init(match: MatchSnapshot, date: Date) { self.match = match; self.date = date }

    func setNetwork(_ network: Network) { self.network = network }
    func setFailExecute(_ fail: Bool) { failExecute = fail }
    func loseNextReply() { losesNextReply = true }
    func setSkipRevision(_ skip: Bool) { skipRevision = skip }
    func driftNextApply() { drifts = true }
    func setExpiry(_ seconds: TimeInterval) { expiry = seconds }
    func advance(seconds: TimeInterval) { date.addTimeInterval(seconds) }
    func holdNextExecute() { holdsNext = true }
    func waitForHeldExecute() async {
        if held != nil { return }
        await withCheckedContinuation { holdWaiter = $0 }
    }
    func releaseHeldExecute() { held?.resume(); held = nil }
    func observeExecute(_ observer: @escaping @Sendable (MatchCommand) -> Bool) { self.observer = observer }
    func prime(score: MatchScore, revision: Int) { scoring.score = score; match.revision = revision }
    func editMetadata() { match.teams.home.name = "Renamed"; match.revision += 1 }
    func setFailScoringState(_ fail: Bool) { failScoringState = fail }
    func otherDeviceTakesOver(_ deviceId: String = "other-phone") {
        match.scorer = MatchScorer(deviceId: deviceId, epoch: match.scorer.epoch + 1)
        match.revision += 1
    }
    func otherDeviceScores(_ side: MatchSide) { otherDeviceApplies(.awardPoint(side: side)) }
    func otherDeviceApplies(_ operation: MatchOperation) {
        scoring = try! ScoringEngine.apply(operation, to: scoring, rules: match.rules)
        match.revision += 1
    }

    private var current: MatchSnapshot {
        var snapshot = match
        snapshot.score = scoring.score
        snapshot.completedSets = scoring.completedSets
        snapshot.status = scoring.status
        snapshot.endReason = scoring.endReason
        snapshot.canUndo = scoring.canUndo
        snapshot.pendingSetEnd = ScoringEngine.pendingSetEnd(scoring, rules: match.rules)
        return snapshot
    }

    private func reachable() throws {
        requests += 1
        if network == .offline { throw URLError(.notConnectedToInternet) }
    }

    func snapshot(credential: MatchCredential) async throws -> MatchSnapshotResponse {
        try reachable()
        return MatchSnapshotResponse(snapshot: current, serverTime: iso(date))
    }

    func scoringState(credential: MatchCredential) async throws -> ScoringStateResponse {
        try reachable()
        scoringRequests += 1
        if failScoringState { throw FakeFailure() }
        return ScoringStateResponse(revision: match.revision, scoring: scoring)
    }

    func receipt(commandId: String, credential: MatchCredential) async throws -> CommandOutcome? {
        try reachable()
        return outcomes[commandId]
    }

    func execute(_ command: MatchCommand, credential: MatchCredential) async throws -> CommandOutcome {
        try reachable()
        if failExecute { throw FakeFailure() }
        sent.append(command)
        if let observer { observations.append(observer(command)) }
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                holdWaiter?.resume(); holdWaiter = nil
            }
        }
        if let stored = outcomes[command.commandId] { return try reply(stored) }
        var error: String?
        let age = date.timeIntervalSince(ISO8601DateFormatter.fractional.date(from: command.issuedAt)!)
        if credential.role != .score { error = "scoring_access_required" }
        else if scoring.status == .ended { error = "match_ended" }
        else if age < -5 { error = "clock_skew" }
        else if let expiry, age > expiry { error = "command_expired" }
        else if command.expectedRevision != match.revision { error = "revision_conflict" }
        else if command.scorerEpoch != match.scorer.epoch
                    || (command.operation != .takeOver && command.deviceId != match.scorer.deviceId) {
            error = "scorer_changed"
        } else {
            do {
                if command.operation == .takeOver {
                    match.scorer = MatchScorer(deviceId: command.deviceId, epoch: match.scorer.epoch + 1)
                } else {
                    if drifts { drifts = false; scoring.score.away += 1 }
                    scoring = try ScoringEngine.apply(command.operation, to: scoring, rules: match.rules)
                }
                match.revision += skipRevision ? 2 : 1
                applied.append(command)
            } catch let rejection as ScoringError { error = rejection.code }
        }
        let outcome = CommandOutcome(commandId: command.commandId, accepted: error == nil, error: error, snapshot: current)
        outcomes[command.commandId] = outcome
        return try reply(outcome)
    }

    private func reply(_ outcome: CommandOutcome) throws -> CommandOutcome {
        if losesNextReply { losesNextReply = false; throw URLError(.networkConnectionLost) }
        return outcome
    }
}

private extension ISO8601DateFormatter {
    static var fractional: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
