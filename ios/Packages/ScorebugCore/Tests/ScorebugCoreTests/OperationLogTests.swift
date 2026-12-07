import Foundation
import XCTest
@testable import ScorebugCore

final class OperationLogTests: XCTestCase {
    private let gameId = "fixture-game"
    private let deviceId = "fixture-phone"
    /// Server time. The phone's clock is deliberately one hour ahead of it.
    private let date = Date(timeIntervalSince1970: 1_789_347_600)
    /// The phone's clock.
    private var local: Date { date.addingTimeInterval(3600) }
    /// Server clock minus the phone's, as a cached schedule response reports it.
    private let offset: TimeInterval = -3600

    // MARK: Projection and submit

    func testProjectionAppliesPendingCommandsThroughTheEngine() async throws {
        let server = try server()
        await server.prime(score: MatchScore(home: 23, away: 20, set: 1, homeSets: 0, awaySets: 0), revision: 43)
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)

        var state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.score, MatchScore(home: 24, away: 20, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertNil(state.match?.pendingSetEnd)
        state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.pendingSetEnd, PendingSetEnd(winner: .home))
        state = try await log.submitAndFlush(.endSet(winner: nil, overrideReason: nil))
        XCTAssertEqual(state.match?.score, MatchScore(home: 0, away: 0, set: 2, homeSets: 1, awaySets: 0))
        XCTAssertEqual(state.match?.completedSets, [MatchSetResult(set: 1, home: 25, away: 20, winner: .home, overrideReason: nil)])
        XCTAssertNil(state.match?.pendingSetEnd)
        XCTAssertEqual(state.match?.revision, 46)
        XCTAssertEqual(state.queued, 3)
        XCTAssertEqual(state.connection, .offline)
        XCTAssertTrue(state.canUndo)
        XCTAssertEqual(state.match?.canUndo, true)

        state = try await log.submitAndFlush(.undo)
        XCTAssertEqual(state.match?.score, MatchScore(home: 25, away: 20, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(state.match?.completedSets, [])
        XCTAssertEqual(state.match?.revision, 47)
        state = try await log.submitAndFlush(.endMatch(reason: "Rain"))
        XCTAssertEqual(state.match?.status, .ended)
        XCTAssertEqual(state.match?.endReason, "Rain")
        XCTAssertFalse(state.canUndo)
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    func testSubmitBeforeAnySyncThrowsNotSynced() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        do { _ = try await log.submitAndFlush(.awardPoint(side: .home)); XCTFail("Needs a base") }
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
            do { _ = try await log.submitAndFlush(operation); XCTFail("Must reject \(operation)") }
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
        do { _ = try await log.submitAndFlush(.awardPoint(side: .home)); XCTFail("Not the scorer") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "scorer_changed") }

        await server.setNetwork(.offline)
        var state = try await log.submitAndFlush(.takeOver)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 3))
        XCTAssertEqual(state.match?.revision, 2)
        XCTAssertEqual(state.match?.score.home, 0)
        state = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        do { _ = try await log.submitAndFlush(.awardPoint(side: .home)); XCTFail("Must report storage failure") }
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
        var state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertEqual(state.match?.revision, 1)
        XCTAssertTrue(state.canUndo)
        XCTAssertEqual(store.value?.base?.scoring.history.count, 1)
        XCTAssertEqual(store.value?.base?.snapshot.revision, 1)
        state = try await log.submitAndFlush(.undo)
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
        var state = try await log.submitAndFlush(.awardPoint(side: .home))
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
        var state = try await log.submitAndFlush(.awardPoint(side: .home))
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
        var state = try await log.submitAndFlush(.awardPoint(side: .home))
        var scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 2, "A revision gap refetches")
        XCTAssertEqual(state.match?.revision, 2)
        await server.setSkipRevision(false)

        await server.driftNextApply()
        state = try await log.submitAndFlush(.awardPoint(side: .home))
        scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 3, "A score disagreement refetches")
        XCTAssertEqual(state.match?.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(store.value?.base?.scoring.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
    }

    func testSubmitReturnsAtOnceWhileTheTransportIsBlocked() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.holdNextExecute()
        // Guards the test from hanging: releases the transport if submit waits on it.
        let watchdog = Task<Bool, Error> {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            await server.releaseHeldExecute()
            return true
        }
        var state = try await log.submit(.awardPoint(side: .home))
        watchdog.cancel()
        let waited = (try? await watchdog.value) ?? false
        XCTAssertFalse(waited, "submit waited on the network")
        XCTAssertEqual(state.queued, 1)
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertEqual(store.value?.pending.count, 1, "Committed before it returned")
        guard !waited else { return }

        await server.waitForHeldExecute()
        await server.releaseHeldExecute()
        await log.flushed()
        state = await log.state()
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        let applied = await server.applied
        XCTAssertEqual(applied.count, 1)
    }

    func testASecondSubmitWaitsBehindTheUnconfirmedFirst() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.holdNextExecute()
        _ = try await log.submit(.awardPoint(side: .home))
        await server.waitForHeldExecute()
        let second = try await log.submit(.awardPoint(side: .away))
        XCTAssertEqual(second.queued, 2)
        XCTAssertEqual(second.match?.score, MatchScore(home: 1, away: 1, set: 1, homeSets: 0, awaySets: 0))
        var sent = await server.sent
        XCTAssertEqual(sent.count, 1, "Command 2 never leaves before command 1 is confirmed")
        await server.releaseHeldExecute()
        await log.flushed()
        let state = await log.state()
        XCTAssertEqual(state.queued, 0)
        sent = await server.sent
        XCTAssertEqual(sent.map(\.operation), [.awardPoint(side: .home), .awardPoint(side: .away)])
        XCTAssertEqual(sent.map(\.expectedRevision), [0, 1])
    }

    func testSyncWaitsForTheBackgroundFlush() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.holdNextExecute()
        _ = try await log.submit(.awardPoint(side: .home))
        await server.waitForHeldExecute()
        let syncing = Task { await log.sync() }
        await server.releaseHeldExecute()
        let state = await syncing.value
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        let sent = await server.sent
        XCTAssertEqual(sent.count, 1, "Never sent twice")
    }

    // MARK: Rejection

    func testMetadataBumpRebasesTheQueueWithFreshIds() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.setNetwork(.offline)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        _ = try await log.submitAndFlush(.awardPoint(side: .away))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await log.submitAndFlush(.takeOver)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        await server.otherDeviceTakesOver()
        await server.setNetwork(.online)
        var state = await log.sync()
        XCTAssertEqual(state.discarded?.reason, .scoredElsewhere)

        // Take the seat back, then lose an expired point without acknowledging the first notice.
        _ = try await log.submitAndFlush(.takeOver)
        await server.setNetwork(.offline)
        _ = try await log.submitAndFlush(.awardPoint(side: .away))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        _ = try await log.submitAndFlush(.awardPoint(side: .away))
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
        _ = try await log.submitAndFlush(.takeOver)
        let state = try await log.submitAndFlush(.undo)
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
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
        _ = try await first.submitAndFlush(.awardPoint(side: .home))
        _ = try await first.submitAndFlush(.awardPoint(side: .away))
        _ = try await first.submitAndFlush(.undo)
        let stored = try XCTUnwrap(JSONFileOperationLogStore(url: url).load()).pending
        XCTAssertEqual(stored.count, 3)
        let tokens = await server.issuedTokens
        XCTAssertFalse(tokens.isEmpty)
        for token in tokens { XCTAssertFalse(try String(contentsOf: url).contains(token)) }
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
        _ = try await first.submitAndFlush(.awardPoint(side: .home))
        let saved = store.value
        await server.setNetwork(.online)
        let before = await server.requests
        for mismatch in ["scope", "game", "device"] {
            let log = log(server, store: store, scope: mismatch == "scope" ? "other-account" : "server/account",
                          gameId: mismatch == "game" ? "other-game" : gameId,
                          deviceId: mismatch == "device" ? "other-device" : deviceId)
            do { _ = try await log.submitAndFlush(.awardPoint(side: .home)); XCTFail("Must block \(mismatch)") }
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
            discarded: DiscardedOperations(reason: .rejected(code: "match_ended"), operations: [.undo]),
            creation: try fixtureCreation())
        try store.save(record)
        XCTAssertEqual(try store.load(), record)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path),
                       [url.lastPathComponent], "No temporary files remain")
        let corrupt = Data("not JSON".utf8)
        try corrupt.write(to: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    // MARK: Match lifecycle

    func testProjectionMirrorsTheServerLifecycle() async throws {
        let server = try server()
        await server.makeUpcoming(scorer: "fixture-phone")
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.setNetwork(.offline)

        var state = try await log.submitAndFlush(.takeOver)
        XCTAssertEqual(state.match?.status, .upcoming, "A take-over does not start it")
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 2))
        XCTAssertNil(state.match?.startedAt)
        state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.status, .active, "Its first point starts it")
        XCTAssertEqual(state.match?.startedAt, date, "At the command's time")
        XCTAssertEqual(state.match?.scorer.epoch, 2)
        XCTAssertTrue(state.canUndo)
        state = try await log.submitAndFlush(.startMatch)
        XCTAssertEqual(state.match?.scorer.epoch, 2, "Starting an active match takes no seat")
        XCTAssertEqual(state.match?.revision, 3)
        state = try await log.submitAndFlush(.endMatch(reason: "Rain"))
        XCTAssertEqual(state.match?.status, .ended)
        XCTAssertEqual(state.match?.endedAt, date)
        XCTAssertFalse(state.canUndo)
        do { _ = try await log.submitAndFlush(.startMatch); XCTFail("Ended") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "match_ended") }

        await server.setNetwork(.online)
        state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        let live = await server.currentSnapshot()
        XCTAssertEqual(state.match, live, "The projection was the server's answer")
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.takeOver, .awardPoint(side: .home), .startMatch, .endMatch(reason: "Rain")])
    }

    func testSeededUpcomingMatchStartsOfflineAndSyncsAsTheScorer() async throws {
        let server = try server()
        await server.makeUpcoming()
        let cached = await server.currentSnapshot()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        await server.setNetwork(.offline)

        var state = try await log.seed(cached, serverOffset: offset)
        XCTAssertEqual(state.match, cached)
        XCTAssertEqual(store.value?.base?.scoring, .initial)
        do { _ = try await log.submitAndFlush(.awardPoint(side: .home)); XCTFail("Its creator holds the seat until it starts") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "scorer_changed") }

        state = try await log.submitAndFlush(.startMatch)
        XCTAssertEqual(state.match?.status, .active)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 2))
        XCTAssertEqual(state.match?.startedAt, date)
        XCTAssertEqual(state.match?.revision, 1)
        state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.match?.score.home, 1)
        XCTAssertTrue(state.canUndo)
        XCTAssertEqual(state.queued, 2)
        XCTAssertEqual(state.connection, .offline)

        await server.setNetwork(.online)
        state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.startMatch, .awardPoint(side: .home)])
        let live = await server.currentSnapshot()
        XCTAssertEqual(state.match, live)
        XCTAssertEqual(live.startedAt, date)
    }

    func testSeededActiveMatchUndoesOnlyItsOwnPointsUntilTheServerHistoryArrives() async throws {
        let server = try server()
        for side in [MatchSide.home, .away, .home] { await server.otherDeviceScores(side) }
        let cached = await server.currentSnapshot()
        XCTAssertTrue(cached.canUndo)
        let store = MemoryLogStore()
        let log = log(server, store: store)
        await server.setNetwork(.offline)

        var state = try await log.seed(cached, serverOffset: offset)
        XCTAssertEqual(state.match?.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertEqual(store.value?.base?.scoring.history, [])
        XCTAssertFalse(state.canUndo, "No history offline")
        _ = try await log.submitAndFlush(.awardPoint(side: .away))
        state = try await log.submitAndFlush(.undo)
        XCTAssertEqual(state.match?.score, MatchScore(home: 2, away: 1, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertFalse(state.canUndo)
        do { _ = try await log.submitAndFlush(.undo); XCTFail("Undo reaches only this device's points") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "nothing_to_undo") }

        await server.setNetwork(.online)
        state = await log.sync()
        XCTAssertEqual(state.queued, 0)
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring)
        XCTAssertTrue(state.canUndo)
    }

    func testSyncFetchesTheHistoryASeededActiveMatchLacks() async throws {
        let server = try server()
        for side in [MatchSide.home, .away] { await server.otherDeviceScores(side) }
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = try await log.seed(await server.currentSnapshot(), serverOffset: offset)
        let state = await log.sync()
        let serverScoring = await server.scoring
        XCTAssertEqual(store.value?.base?.scoring, serverScoring, "Same revision, but the server can undo")
        XCTAssertTrue(state.canUndo)
    }

    func testSeededServerOffsetKeepsAFastClockInsideTheServerWindow() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        await server.setNetwork(.offline)
        _ = try await log.seed(await server.currentSnapshot(), serverOffset: offset)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(store.value?.pending.first?.issuedAt, iso(date), "Stamped in server time")
        await server.advance(seconds: 30)
        await server.setNetwork(.online)
        let state = await log.sync()
        XCTAssertNil(state.discarded)
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(store.value?.serverOffset, offset + 30, "A sync's offset replaces the cached one")

        // Without the offset, the phone's fast clock is an hour in the server's future.
        let unsynced = MemoryLogStore()
        let skewed = self.log(server, store: unsynced)
        _ = try await skewed.seed(await server.currentSnapshot(), serverOffset: nil)
        _ = try await skewed.submitAndFlush(.awardPoint(side: .home))
        let skewedState = await skewed.state()
        XCTAssertEqual(skewedState.discarded?.reason, .rejected(code: "clock_skew"))
    }

    func testSeedRefusesEndedAndUnknownMatchesAndKeepsAnExistingBase() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        var cached = await server.currentSnapshot()
        for status in [MatchStatus.ended, .unknown] {
            cached.status = status
            do { _ = try await log.seed(cached, serverOffset: offset); XCTFail("Must refuse \(status)") }
            catch let error as ScoringError { XCTAssertEqual(error.code, "not_scorable") }
            let state = await log.state()
            XCTAssertNil(state.match)
        }
        cached.status = .active
        cached.id = "other-game"
        do { _ = try await log.seed(cached, serverOffset: offset); XCTFail("Another match") }
        catch let error as OperationLogError { XCTAssertEqual(error, .scopeMismatch) }

        _ = await log.sync()
        let base = try XCTUnwrap(store.value?.base)
        cached.id = gameId
        cached.teams.home.name = "Stale"
        let state = try await log.seed(cached, serverOffset: offset)
        XCTAssertEqual(store.value?.base, base)
        XCTAssertEqual(state.match?.teams.home.name, "Spikers")
    }

    func testSubmitRefusesAnUnknownOrEndedMatch() async throws {
        let server = try server()
        var ended = ScoringState.initial
        ended.status = .ended
        ended.endReason = "Rain"
        for (status, scoring, code) in [(MatchStatus.unknown, ScoringState.initial, "not_scorable"), (.ended, ended, "match_ended")] {
            var snapshot = try fixtureSnapshot()
            snapshot.status = status
            let store = MemoryLogStore()
            try store.save(OperationLogRecord(endpointScope: "server/account", gameId: gameId, deviceId: deviceId,
                                              base: ConfirmedMatch(snapshot: snapshot, scoring: scoring),
                                              pending: [], serverOffset: nil, discarded: nil))
            let log = log(server, store: store)
            for operation in [MatchOperation.startMatch, .takeOver, .awardPoint(side: .home)] {
                do { _ = try await log.submitAndFlush(operation); XCTFail("\(status) refuses \(operation)") }
                catch let error as ScoringError { XCTAssertEqual(error.code, code) }
            }
            let state = await log.state()
            XCTAssertFalse(state.canUndo)
            XCTAssertEqual(store.value?.pending, [])
        }
        let requests = await server.requests
        XCTAssertEqual(requests, 0)
    }

    func testOfflineStartRebasesOverAnEditToTheUpcomingMatch() async throws {
        let server = try server()
        await server.makeUpcoming()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        _ = await log.sync()
        let scoringRequests = await server.scoringRequests
        XCTAssertEqual(scoringRequests, 1, "An upcoming match agrees with its scoring state")
        await server.setNetwork(.offline)
        _ = try await log.submitAndFlush(.startMatch)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        await server.editMetadata()
        await server.setNetwork(.online)

        let state = await log.sync()
        XCTAssertNil(state.discarded)
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.match?.teams.home.name, "Renamed")
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "fixture-phone", epoch: 2))
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.startMatch, .awardPoint(side: .home)])
    }

    func testFirstClaimWinsWhenTwoDevicesStartTheSameUpcomingMatchOffline() async throws {
        let server = try server()
        await server.makeUpcoming()
        let cached = await server.currentSnapshot()
        let first = log(server, store: MemoryLogStore(), deviceId: "phone-a")
        let second = log(server, store: MemoryLogStore(), deviceId: "phone-b")
        await server.setNetwork(.offline)
        for log in [first, second] {
            _ = try await log.seed(cached, serverOffset: offset)
            _ = try await log.submitAndFlush(.startMatch)
            _ = try await log.submitAndFlush(.awardPoint(side: .home))
        }
        _ = try await second.submitAndFlush(.awardPoint(side: .away))
        await server.setNetwork(.online)

        var state = await first.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        state = await second.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .scoredElsewhere,
                                                            operations: [.startMatch, .awardPoint(side: .home), .awardPoint(side: .away)]))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: "phone-a", epoch: 2))
        XCTAssertEqual(state.match?.score, MatchScore(home: 1, away: 0, set: 1, homeSets: 0, awaySets: 0))
        XCTAssertFalse(state.canUndo)
        let applied = await server.applied
        XCTAssertEqual(applied.map(\.deviceId), ["phone-a", "phone-a"])
    }

    func testExpiredOfflineStartIsRejectedNotScoredElsewhere() async throws {
        let server = try server()
        await server.makeUpcoming()
        await server.setExpiry(10)
        let log = log(server, store: MemoryLogStore())
        await server.setNetwork(.offline)
        _ = try await log.seed(await server.currentSnapshot(), serverOffset: offset)
        _ = try await log.submitAndFlush(.startMatch)
        await server.advance(seconds: 11)
        await server.setNetwork(.online)
        let state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .rejected(code: "command_expired"), operations: [.startMatch]))
        XCTAssertEqual(state.match?.status, .upcoming)
        XCTAssertEqual(state.match?.scorer.deviceId, "owner-phone")
    }

    func testOfflineStartLostToTheCreatorScoringIsScoredElsewhere() async throws {
        let server = try server()
        await server.makeUpcoming()
        let log = log(server, store: MemoryLogStore())
        await server.setNetwork(.offline)
        _ = try await log.seed(await server.currentSnapshot(), serverOffset: offset)
        _ = try await log.submitAndFlush(.startMatch)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        await server.otherDeviceScores(.away)
        await server.setNetwork(.online)
        let state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .scoredElsewhere,
                                                            operations: [.startMatch, .awardPoint(side: .home)]))
        XCTAssertEqual(state.match?.score.away, 1)
    }

    func testOfflineCreationIsSentOnceBeforeTheFirstCommandAndSurvivesRelaunch() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let server = try server()
        await server.removeMatch()
        await server.setNetwork(.offline)
        let creation = try fixtureCreation()
        let first = log(server, store: JSONFileOperationLogStore(url: url))

        var state = try await first.create(creation, createdAt: local, serverOffset: offset)
        XCTAssertEqual(state.match?.id, gameId)
        XCTAssertEqual(state.match?.status, .active)
        XCTAssertEqual(state.match?.scorer, MatchScorer(deviceId: deviceId, epoch: 1))
        XCTAssertEqual(state.match?.revision, 0)
        XCTAssertEqual(state.match?.startedAt, date)
        XCTAssertEqual(state.match?.teams, creation.teams)
        XCTAssertEqual(state.match?.rules, creation.rules)
        _ = try await first.submitAndFlush(.awardPoint(side: .home))
        state = try await first.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.queued, 2)
        XCTAssertEqual(state.connection, .offline)
        state = await first.sync()
        XCTAssertEqual(state.connection, .offline)
        XCTAssertEqual(state.queued, 2, "A failed credential keeps the queue")
        var sent = creation
        sent.startedAt = date
        XCTAssertEqual(try JSONFileOperationLogStore(url: url).load()?.creation, sent)

        let second = log(server, store: JSONFileOperationLogStore(url: url))
        await server.setNetwork(.online)
        state = await second.sync()
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.match?.score.home, 2)
        XCTAssertNil(try JSONFileOperationLogStore(url: url).load()?.creation, "Dropped once the server has the match")
        let applied = await server.applied.map(\.operation)
        XCTAssertEqual(applied, [.awardPoint(side: .home), .awardPoint(side: .home)])
        let created = await server.createRequests
        XCTAssertEqual(created.map(\.startedAt), [date], "When it really started, in server time")
        XCTAssertEqual(state.match?.startedAt, date)
        _ = await second.sync()

        let third = log(server, store: JSONFileOperationLogStore(url: url))
        state = await third.sync()
        XCTAssertEqual(state.connection, .online)
        let requests = await server.credentialRequests
        XCTAssertEqual(requests.map(\.creating), [sent, nil], "Created once, then joined")
    }

    func testCreatedMatchTakesTheServerSnapshotOnSync() async throws {
        let server = try server()
        await server.removeMatch()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        var state = try await log.create(try fixtureCreation(), createdAt: local, serverOffset: offset)
        XCTAssertEqual(state.match?.order, 0)
        state = await log.sync()
        let live = await server.currentSnapshot()
        XCTAssertEqual(state.match, live, "Same revision and scoring: the server's details win")
        XCTAssertEqual(store.value?.base?.snapshot, live)
        XCTAssertNil(store.value?.creation)
    }

    func testCreationWhoseReplyWasLostIsResentIdenticallyAfterRelaunch() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let server = try server()
        await server.removeMatch()
        await server.setNetwork(.offline)
        let first = log(server, store: JSONFileOperationLogStore(url: url))
        // Finer than the wire's milliseconds: the resend after relaunch must still be identical.
        _ = try await first.create(try fixtureCreation(), createdAt: local.addingTimeInterval(0.1234567), serverOffset: offset)
        _ = try await first.submitAndFlush(.awardPoint(side: .home))
        _ = try await first.submitAndFlush(.awardPoint(side: .away))
        await server.setNetwork(.online)
        await server.loseNextIssueReply()
        var state = await first.sync()
        XCTAssertEqual(state.connection, .offline)
        XCTAssertEqual(state.queued, 2)
        XCTAssertNotNil(try JSONFileOperationLogStore(url: url).load()?.creation, "Kept until the server answers")

        let second = log(server, store: JSONFileOperationLogStore(url: url))
        state = await second.sync()
        XCTAssertEqual(state.connection, .online)
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.discarded)
        XCTAssertNil(try JSONFileOperationLogStore(url: url).load()?.creation)
        let created = await server.createRequests
        XCTAssertEqual(created.count, 2)
        XCTAssertEqual(created.first, created.last, "The same request, so the server answers idempotently")
        let sent = await server.sent
        XCTAssertEqual(sent.map(\.operation), [.awardPoint(side: .home), .awardPoint(side: .away)], "Sent exactly once")
        let applied = await server.applied
        XCTAssertEqual(applied, sent)
    }

    func testCreationRefusedForGoodDiscardsItAndTheQueueWithANotice() async throws {
        let server = try server()
        await server.removeMatch()
        await server.setNetwork(.offline)
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = try await log.create(try fixtureCreation(), createdAt: local, serverOffset: offset)
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        _ = try await log.submitAndFlush(.awardPoint(side: .home))
        await server.setNetwork(.online)

        await server.refuseCreation(.http(status: 503, code: nil))
        var state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        XCTAssertEqual(state.queued, 2, "A server failure keeps everything")
        XCTAssertNil(state.discarded)
        XCTAssertNotNil(store.value?.creation)

        await server.refuseCreation(.http(status: 400, code: "invalid_request"))
        state = await log.sync()
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .rejected(code: "invalid_request"),
                                                            operations: [.awardPoint(side: .home), .awardPoint(side: .home)]))
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.match, "The match was never made")
        XCTAssertNil(store.value?.creation)
        XCTAssertEqual(store.value?.discarded, state.discarded)
        let sent = await server.sent
        XCTAssertTrue(sent.isEmpty)
    }

    func testOtherNotFoundDiscardsTheQueueButKeepsTheMatch() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        await server.refuseExecute(.http(status: 404, code: "not_found"))
        let state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .rejected(code: "not_found"),
                                                            operations: [.awardPoint(side: .home)]))
        XCTAssertEqual(state.match?.id, gameId, "Only match_not_found means the match is gone")
    }

    func testCommandForADeletedMatchDiscardsTheQueueWithANotice() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        _ = await log.sync()
        await server.removeMatch()
        let state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.discarded, DiscardedOperations(reason: .rejected(code: "match_not_found"),
                                                            operations: [.awardPoint(side: .home)]))
        XCTAssertEqual(state.queued, 0)
        XCTAssertNil(state.match)
        XCTAssertEqual(store.value?.pending, [])
    }

    func testCreateRefusesAnotherMatchOrAnExistingOne() async throws {
        let server = try server()
        let store = MemoryLogStore()
        let log = log(server, store: store)
        var creation = try fixtureCreation()
        creation.id = "other-game"
        do { _ = try await log.create(creation, createdAt: local, serverOffset: offset); XCTFail("Another match") }
        catch let error as OperationLogError { XCTAssertEqual(error, .scopeMismatch) }
        creation.id = gameId
        creation.rules.bestOf = 4
        do { _ = try await log.create(creation, createdAt: local, serverOffset: offset); XCTFail("Invalid rules never reach the server") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "invalid_rules") }
        XCTAssertNil(store.value)

        creation.rules.bestOf = 3
        _ = try await log.create(creation, createdAt: local, serverOffset: offset)
        let saved = store.value
        XCTAssertEqual(saved?.creation?.startedAt, date, "createdAt in server time")
        XCTAssertEqual(saved?.creation?.court, creation.court)
        _ = try await log.create(creation, createdAt: local, serverOffset: offset)
        XCTAssertEqual(store.value, saved, "Repeating it is a no-op")
        let repeated = try await log.create(creation, createdAt: local.addingTimeInterval(60), serverOffset: offset)
        XCTAssertEqual(store.value, saved, "A later tap repeats it too, keeping the first start")
        XCTAssertEqual(repeated.match?.startedAt, date)
        creation.court = "Court 9"
        do { _ = try await log.create(creation, createdAt: local, serverOffset: offset); XCTFail("The log already holds this match") }
        catch let error as ScoringError { XCTAssertEqual(error.code, "match_id_reused") }
        XCTAssertEqual(store.value, saved)
    }

    func testUnauthorizedAsksForAFreshCredentialOnce() async throws {
        let server = try server()
        let log = log(server, store: MemoryLogStore())
        _ = await log.sync()
        var requests = await server.credentialRequests.count
        XCTAssertEqual(requests, 1, "Asked once, then held")

        await server.revokeTokens()
        var state = try await log.submitAndFlush(.awardPoint(side: .home))
        XCTAssertEqual(state.queued, 0)
        XCTAssertEqual(state.connection, .online)
        requests = await server.credentialRequests.count
        XCTAssertEqual(requests, 2)
        let applied = await server.applied
        XCTAssertEqual(applied.count, 1)

        await server.setRejectsTokens(true)
        state = await log.sync()
        XCTAssertEqual(state.connection, .failing)
        requests = await server.credentialRequests.count
        XCTAssertEqual(requests, 3, "One fresh credential, never a loop")
    }

    // MARK: Helpers

    private func log(_ server: FakeScoringServer, store: any OperationLogStore, scope: String = "server/account",
                     gameId: String = "fixture-game", deviceId: String = "fixture-phone") -> OperationLog {
        let local = self.local
        return OperationLog(client: server, credentials: FakeCredentials(server: server, deviceId: deviceId),
                            gameId: gameId, deviceId: deviceId, endpointScope: scope, store: store, now: { local })
    }

    private struct Fixture: Decodable { let creation: MatchCreation; let snapshot: MatchSnapshot }

    private func fixture() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "match-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func fixtureSnapshot() throws -> MatchSnapshot { try fixture().snapshot }
    private func fixtureCreation() throws -> MatchCreation { try fixture().creation }

    private func server() throws -> FakeScoringServer {
        FakeScoringServer(match: try fixtureSnapshot(), date: date)
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("log.json")
    }
}

private extension OperationLog {
    /// `submit`, then the flush it starts: the state once the network has answered.
    func submitAndFlush(_ operation: MatchOperation) async throws -> OperationLogState {
        _ = try submit(operation)
        await flushed()
        return state()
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

private struct CredentialRequest: Equatable {
    var deviceId: String
    var creating: MatchCreation?
}

/// One device's credential source over the fake server: creates when asked, else joins.
private struct FakeCredentials: MatchCredentialSource {
    let server: FakeScoringServer
    let deviceId: String

    func credential(gameId: String, creating: MatchCreation?) async throws -> MatchCredential {
        try await server.issue(gameId: gameId, deviceId: deviceId, creating: creating)
    }
}

/// A scoring server with the real rules (dedupe by command ID, then revision and scorer checks,
/// scoring through the engine, part 3's seat and start rules, match times from the command).
/// It can go offline, lose a reply, revoke tokens, and play a second device.
private actor FakeScoringServer: MatchScoringClient, ScoringStateClient {
    enum Network { case online, offline }
    private var match: MatchSnapshot
    private var exists = true
    private var creation: MatchCreation?
    private var tokens: Set<String> = []
    private var rejectsTokens = false
    private(set) var issuedTokens: [String] = []
    private(set) var credentialRequests: [CredentialRequest] = []
    /// Creation requests that reached the store.
    private(set) var createRequests: [MatchCreation] = []
    private var createRefusal: MatchClientError?
    private var executeRefusal: MatchClientError?
    private var losesNextIssueReply = false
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
    func currentSnapshot() -> MatchSnapshot { current }
    /// Scheduled by `scorer` (its creator) and not started.
    func makeUpcoming(scorer: String = "owner-phone") {
        match.startedAt = nil
        match.scorer = MatchScorer(deviceId: scorer, epoch: 1)
    }
    func removeMatch() { exists = false }
    func revokeTokens() { tokens = [] }
    func setRejectsTokens(_ rejects: Bool) { rejectsTokens = rejects }
    func refuseCreation(_ refusal: MatchClientError?) { createRefusal = refusal }
    func refuseExecute(_ refusal: MatchClientError?) { executeRefusal = refusal }
    /// The next credential is issued (and any creation made), but its reply never arrives.
    func loseNextIssueReply() { losesNextIssueReply = true }

    func issue(gameId: String, deviceId: String, creating: MatchCreation?) throws -> MatchCredential {
        try reachable()
        credentialRequests.append(CredentialRequest(deviceId: deviceId, creating: creating))
        if let creating {
            if let createRefusal { throw createRefusal }
            try create(creating)
        }
        guard exists, gameId == match.id else { throw MatchClientError.http(status: 404, code: "match_not_found") }
        let token = UUID().uuidString
        tokens.insert(token)
        issuedTokens.append(token)
        if losesNextIssueReply { losesNextIssueReply = false; throw URLError(.networkConnectionLost) }
        return MatchCredential(gameId: gameId, deviceId: deviceId, role: .score, token: token)
    }

    /// `MatchStore.create`: idempotent on the ID for an identical request.
    private func create(_ request: MatchCreation) throws {
        createRequests.append(request)
        if exists {
            guard request == creation else { throw MatchClientError.http(status: 409, code: "match_id_reused") }
            return
        }
        creation = request
        exists = true
        scoring = .initial
        match = MatchSnapshot(id: request.id, createdAt: iso(date), revision: 0, teams: request.teams, rules: request.rules,
                              score: scoring.score, completedSets: [], status: .active, endReason: nil, canUndo: false,
                              scorer: MatchScorer(deviceId: request.deviceId, epoch: 1),
                              scorebugStyle: request.scorebugStyle ?? .bar, scheduledAt: request.scheduledAt, order: 1,
                              tournament: request.tournament, court: request.court,
                              startedAt: request.start ? request.startedAt ?? date : nil)
    }

    private func authorize(_ credential: MatchCredential) throws {
        guard !rejectsTokens, tokens.contains(credential.token) else { throw MatchClientError.unauthorized }
        guard exists else { throw MatchClientError.http(status: 404, code: "match_not_found") }
    }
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
        snapshot.status = scoring.status == .ended ? .ended : match.startedAt == nil ? .upcoming : .active
        snapshot.endReason = scoring.endReason
        snapshot.canUndo = snapshot.status == .active && scoring.canUndo
        snapshot.pendingSetEnd = ScoringEngine.pendingSetEnd(scoring, rules: match.rules)
        return snapshot
    }

    private func reachable() throws {
        requests += 1
        if network == .offline { throw URLError(.notConnectedToInternet) }
    }

    func snapshot(credential: MatchCredential) async throws -> MatchSnapshotResponse {
        try reachable()
        try authorize(credential)
        return MatchSnapshotResponse(snapshot: current, serverTime: iso(date))
    }

    func scoringState(credential: MatchCredential) async throws -> ScoringStateResponse {
        try reachable()
        try authorize(credential)
        scoringRequests += 1
        if failScoringState { throw FakeFailure() }
        return ScoringStateResponse(revision: match.revision, scoring: scoring)
    }

    func receipt(commandId: String, credential: MatchCredential) async throws -> CommandOutcome? {
        try reachable()
        try authorize(credential)
        return outcomes[commandId]
    }

    func execute(_ command: MatchCommand, credential: MatchCredential) async throws -> CommandOutcome {
        try reachable()
        try authorize(credential)
        if failExecute { throw FakeFailure() }
        if let executeRefusal { throw executeRefusal }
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
        let issuedAt = ISO8601DateFormatter.fractional.date(from: command.issuedAt)!
        let age = date.timeIntervalSince(issuedAt)
        let status = current.status
        let seat = command.operation == .takeOver || (command.operation == .startMatch && status == .upcoming)
        if credential.role != .score { error = "scoring_access_required" }
        else if scoring.status == .ended { error = "match_ended" }
        else if age < -5 { error = "clock_skew" }
        else if let expiry, age > expiry { error = "command_expired" }
        else if command.expectedRevision != match.revision { error = "revision_conflict" }
        else if command.scorerEpoch != match.scorer.epoch || (!seat && command.deviceId != match.scorer.deviceId) {
            error = "scorer_changed"
        } else {
            do {
                if seat { match.scorer = MatchScorer(deviceId: command.deviceId, epoch: match.scorer.epoch + 1) }
                if command.operation != .takeOver && command.operation != .startMatch {
                    if drifts { drifts = false; scoring.score.away += 1 }
                    scoring = try ScoringEngine.apply(command.operation, to: scoring, rules: match.rules)
                }
                // Part 3's start rule; times are the command's (task 3b).
                if status == .upcoming && command.operation != .takeOver { match.startedAt = issuedAt }
                if scoring.status == .ended { match.endedAt = issuedAt }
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
