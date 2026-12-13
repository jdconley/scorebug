import Foundation
import ScorebugCore
import XCTest

/// In-memory `StoreBackend` test double for macOS `ScorebugModelTests`.
actor FakeStoreBackend: StoreBackend {
    var availableProducts: [StoreProduct] = [
        StoreProduct(id: SubscriptionProductID.teamHDMonthly, displayName: "Team HD (Monthly)", description: "720p monthly", displayPrice: "$9.99", price: 9.99, isYearly: false, isPro: false),
        StoreProduct(id: SubscriptionProductID.teamHDYearly, displayName: "Team HD (Yearly)", description: "720p yearly", displayPrice: "$69.99", price: 69.99, isYearly: true, isPro: false),
        StoreProduct(id: SubscriptionProductID.teamProMonthly, displayName: "Team Pro (Monthly)", description: "1080p monthly", displayPrice: "$19.99", price: 19.99, isYearly: false, isPro: true),
        StoreProduct(id: SubscriptionProductID.teamProYearly, displayName: "Team Pro (Yearly)", description: "1080p yearly", displayPrice: "$129.99", price: 129.99, isYearly: true, isPro: true),
    ]
    var productRequests: [[String]] = []
    var purchaseCalls: [(productID: String, appAccountToken: UUID?)] = []
    var syncAppStoreCalls = 0
    var finishedTransactions: [String] = []
    var nextPurchaseOutcome: Outcome = .success(jws: "jws-pro-1")
    var entitlementsToReturn: [(productID: String, jws: String)] = []
    var failProductsLoad = false
    var failSyncAppStore = false
    var updatesStreamCreatedCount = 0

    private var updatesContinuation: AsyncStream<VerifiedStoreTransaction>.Continuation?

    enum Outcome: Sendable {
        case success(jws: String)
        case pending
        case userCancelled
        case failure(Error)
    }

    func setOutcome(_ outcome: Outcome) { nextPurchaseOutcome = outcome }
    func setEntitlements(_ list: [(productID: String, jws: String)]) { entitlementsToReturn = list }
    func setFailProductsLoad(_ value: Bool) { failProductsLoad = value }
    func setFailSyncAppStore(_ value: Bool) { failSyncAppStore = value }

    func products(for ids: [String]) async throws -> [StoreProduct] {
        productRequests.append(ids)
        if failProductsLoad { throw StoreBackendError.productUnavailable }
        return availableProducts.filter { ids.contains($0.id) }
    }

    func purchase(productID: String, appAccountToken: UUID?) async throws -> StorePurchaseResult {
        purchaseCalls.append((productID, appAccountToken))
        switch nextPurchaseOutcome {
        case .success(let jws):
            return .success(VerifiedStoreTransaction(
                productID: productID,
                jwsRepresentation: jws,
                finish: { [weak self] in await self?.recordFinish(jws) }
            ))
        case .pending:
            return .pending
        case .userCancelled:
            return .userCancelled
        case .failure(let error):
            throw error
        }
    }

    func syncAppStore() async throws {
        syncAppStoreCalls += 1
        if failSyncAppStore { throw StoreBackendError.productUnavailable }
    }

    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        entitlementsToReturn.map { item in
            VerifiedStoreTransaction(
                productID: item.productID,
                jwsRepresentation: item.jws,
                finish: { [weak self] in await self?.recordFinish(item.jws) }
            )
        }
    }

    nonisolated func transactionUpdates() -> AsyncStream<VerifiedStoreTransaction> {
        AsyncStream { continuation in
            Task { await self.registerUpdates(continuation) }
        }
    }

    private func registerUpdates(_ continuation: AsyncStream<VerifiedStoreTransaction>.Continuation) {
        updatesStreamCreatedCount += 1
        updatesContinuation = continuation
    }

    func emitUpdate(productID: String, jws: String) {
        updatesContinuation?.yield(VerifiedStoreTransaction(
            productID: productID,
            jwsRepresentation: jws,
            finish: { [weak self] in await self?.recordFinish(jws) }
        ))
    }

    private func recordFinish(_ jws: String) {
        finishedTransactions.append(jws)
    }
}

@MainActor final class StoreModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var backend: FakeStoreBackend!
    private var secureStore: MemorySecureStore!

    override func setUp() async throws {
        server = FakeScorebugServer()
        backend = FakeStoreBackend()
        secureStore = MemorySecureStore()
    }

    private func makeAdultApp(personID: String = "11111111-2222-3333-4444-555555555555") async throws -> AppModel {
        let person = await server.signedInAdult(id: personID, email: "coach@example.com", token: "adult-token", team: "t1")
        try secureStore.setValue(Account(token: "adult-token", person: person), for: StoreKey.account)
        let app = makeTestApp(server: server, store: secureStore)
        await app.refreshMe()
        return app
    }

    private func makeTeenApp() async throws -> AppModel {
        let teen = await server.signedInTeen(id: "22222222-2222-3333-4444-555555555555", token: "teen-token", team: "t1")
        try secureStore.setValue(Account(token: "teen-token", person: teen), for: StoreKey.account)
        let app = makeTestApp(server: server, store: secureStore)
        await app.refreshMe()
        return app
    }

    func testAdultLoadsAllFourProducts() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)
        await store.loadProducts(app: app)
        XCTAssertEqual(store.products.count, 4)
        XCTAssertEqual(store.product(isPro: false, isYearly: false)?.displayPrice, "$9.99")
        XCTAssertEqual(store.product(isPro: false, isYearly: true)?.displayPrice, "$69.99")
        XCTAssertEqual(store.product(isPro: true, isYearly: false)?.displayPrice, "$19.99")
        XCTAssertEqual(store.product(isPro: true, isYearly: true)?.displayPrice, "$129.99")
        let requested = await backend.productRequests
        XCTAssertEqual(requested, [SubscriptionProductID.all])
    }

    func testTeenIsStrictlyBlockedFromStoreKitFlows() async throws {
        let teen = try await makeTeenApp()
        XCTAssertFalse(teen.isAdult)
        let store = StoreModel(backend: backend)

        store.startObserving(app: teen)
        await store.loadProducts(app: teen)
        let purchased = await store.purchase(SubscriptionProductID.teamProYearly, app: teen)
        let restored = await store.restore(app: teen)

        XCTAssertFalse(purchased)
        XCTAssertFalse(restored)
        XCTAssertTrue(store.products.isEmpty)
        let productRequests = await backend.productRequests
        let purchaseCalls = await backend.purchaseCalls
        let syncCalls = await backend.syncAppStoreCalls
        let updateStreams = await backend.updatesStreamCreatedCount
        XCTAssertTrue(productRequests.isEmpty)
        XCTAssertTrue(purchaseCalls.isEmpty)
        XCTAssertEqual(syncCalls, 0)
        XCTAssertEqual(updateStreams, 0)
    }

    func testPurchasePassesAppAccountTokenSyncsFinishesAndRefreshesMe() async throws {
        let personUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let app = try await makeAdultApp(personID: personUUID.uuidString.lowercased())
        let store = StoreModel(backend: backend)
        await backend.setOutcome(.success(jws: "jws-pro-yearly"))

        let ok = await store.purchase(SubscriptionProductID.teamProYearly, app: app)

        XCTAssertTrue(ok)
        XCTAssertNil(store.error)
        let calls = await backend.purchaseCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].productID, SubscriptionProductID.teamProYearly)
        XCTAssertEqual(calls[0].appAccountToken, personUUID)
        let synced = await server.syncedTransactions
        XCTAssertEqual(synced, [["jws-pro-yearly"]])
        let finished = await backend.finishedTransactions
        XCTAssertEqual(finished, ["jws-pro-yearly"])
        XCTAssertEqual(app.me?.entitlement?.active, true)
        XCTAssertEqual(app.me?.entitlement?.tier, .pro)
    }

    func testPurchaseDoesNotFinishTransactionWhenServerSyncFails() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)
        await backend.setOutcome(.success(jws: "jws-hd-unsynced"))
        await server.set(failSubscriptionSyncStatus: 503)

        let ok = await store.purchase(SubscriptionProductID.teamHDMonthly, app: app)

        XCTAssertFalse(ok)
        XCTAssertNotNil(store.error)
        let finished = await backend.finishedTransactions
        XCTAssertTrue(finished.isEmpty, "transaction must stay unfinished until server sync succeeds")
    }

    func testPurchaseCancellationAndPendingOutcomes() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)

        await backend.setOutcome(.userCancelled)
        let cancelled = await store.purchase(SubscriptionProductID.teamHDMonthly, app: app)
        XCTAssertFalse(cancelled)
        XCTAssertNil(store.error)
        XCTAssertNil(store.statusMessage)

        await backend.setOutcome(.pending)
        let pending = await store.purchase(SubscriptionProductID.teamHDMonthly, app: app)
        XCTAssertFalse(pending)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.statusMessage, "Your purchase is waiting for approval.")
    }

    func testRestoreSyncsCurrentEntitlementsAndFinishesThem() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)
        await backend.setEntitlements([
            (SubscriptionProductID.teamHDMonthly, "jws-hd-old"),
            (SubscriptionProductID.teamProYearly, "jws-pro-current"),
        ])

        let restored = await store.restore(app: app)

        XCTAssertTrue(restored)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.statusMessage, "Purchases restored.")
        let syncCalls = await backend.syncAppStoreCalls
        XCTAssertEqual(syncCalls, 1)
        let synced = await server.syncedTransactions
        XCTAssertEqual(synced, [["jws-hd-old", "jws-pro-current"]])
        let finished = await backend.finishedTransactions
        XCTAssertEqual(finished, ["jws-hd-old", "jws-pro-current"])
        XCTAssertEqual(app.me?.entitlement?.tier, .pro)
    }

    func testRestoreWithNoEntitlementsReportsClearStatus() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)
        await backend.setEntitlements([])

        let restored = await store.restore(app: app)

        XCTAssertFalse(restored)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.statusMessage, "No active App Store subscriptions found.")
    }

    func testTransactionUpdatesSyncAndFinishForAdults() async throws {
        let app = try await makeAdultApp()
        let store = StoreModel(backend: backend)
        store.startObserving(app: app)
        await eventually { await self.backend.updatesStreamCreatedCount == 1 }

        await backend.emitUpdate(productID: SubscriptionProductID.teamProMonthly, jws: "jws-pro-renewal")
        await eventually { await self.backend.finishedTransactions == ["jws-pro-renewal"] }

        XCTAssertEqual(app.me?.entitlement?.active, true)
        XCTAssertEqual(app.me?.entitlement?.tier, .pro)
        store.stopObserving()
    }
}
