import Combine
import Foundation
import ScorebugCore
import StoreKit

/// A StoreKit product reduced to what the paywall and model need, testable without StoreKit runtime.
struct StoreProduct: Equatable, Identifiable, Sendable {
    let id: String
    let displayName: String
    let description: String
    let displayPrice: String
    let price: Decimal
    let isYearly: Bool
    let isPro: Bool
}

/// One verified StoreKit 2 transaction waiting to be synced with the server and finished.
struct VerifiedStoreTransaction: Sendable {
    let productID: String
    let jwsRepresentation: String
    let finish: @Sendable () async -> Void
}

enum StorePurchaseResult: Sendable {
    case success(VerifiedStoreTransaction)
    case pending
    case userCancelled
}

enum StoreBackendError: Error, Equatable, Sendable {
    case productUnavailable
    case unverifiedTransaction
}

/// StoreKit 2 abstraction so macOS `ScorebugModelTests` can test purchase, sync, restore,
/// renewal observation, and adult-gating without a StoreKit simulator runtime.
protocol StoreBackend: Sendable {
    func products(for ids: [String]) async throws -> [StoreProduct]
    func purchase(productID: String, appAccountToken: UUID?) async throws -> StorePurchaseResult
    func syncAppStore() async throws
    func currentEntitlements() async -> [VerifiedStoreTransaction]
    func transactionUpdates() -> AsyncStream<VerifiedStoreTransaction>
}

/// Production StoreKit 2 backend.
actor StoreKitBackend: StoreBackend {
    private var cachedProducts: [String: Product] = [:]

    func products(for ids: [String]) async throws -> [StoreProduct] {
        let loaded = try await Product.products(for: ids)
        for product in loaded { cachedProducts[product.id] = product }
        return loaded
            .map(Self.mapProduct)
            .sorted { ($0.isPro ? 1 : 0, $0.isYearly ? 1 : 0, $0.id) < ($1.isPro ? 1 : 0, $1.isYearly ? 1 : 0, $1.id) }
    }

    func purchase(productID: String, appAccountToken: UUID?) async throws -> StorePurchaseResult {
        let product: Product
        if let existing = cachedProducts[productID] {
            product = existing
        } else {
            let loaded = try await Product.products(for: [productID])
            guard let found = loaded.first else { throw StoreBackendError.productUnavailable }
            cachedProducts[found.id] = found
            product = found
        }
        var options: Set<Product.PurchaseOption> = []
        if let appAccountToken { options.insert(.appAccountToken(appAccountToken)) }
        let result = try await product.purchase(options: options)
        switch result {
        case .success(let verification):
            guard case .verified(let transaction) = verification else {
                throw StoreBackendError.unverifiedTransaction
            }
            return .success(VerifiedStoreTransaction(
                productID: transaction.productID,
                jwsRepresentation: verification.jwsRepresentation,
                finish: { await transaction.finish() }
            ))
        case .pending:
            return .pending
        case .userCancelled:
            return .userCancelled
        @unknown default:
            return .userCancelled
        }
    }

    func syncAppStore() async throws {
        try await AppStore.sync()
    }

    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        var verified: [VerifiedStoreTransaction] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result {
                verified.append(VerifiedStoreTransaction(
                    productID: transaction.productID,
                    jwsRepresentation: result.jwsRepresentation,
                    finish: { await transaction.finish() }
                ))
            }
        }
        return verified
    }

    nonisolated func transactionUpdates() -> AsyncStream<VerifiedStoreTransaction> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates {
                    if case .verified(let transaction) = result {
                        continuation.yield(VerifiedStoreTransaction(
                            productID: transaction.productID,
                            jwsRepresentation: result.jwsRepresentation,
                            finish: { await transaction.finish() }
                        ))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func mapProduct(_ product: Product) -> StoreProduct {
        StoreProduct(
            id: product.id,
            displayName: product.displayName,
            description: product.description,
            displayPrice: product.displayPrice,
            price: product.price,
            isYearly: SubscriptionProductID.isYearly(product.id),
            isPro: SubscriptionProductID.isPro(product.id)
        )
    }
}

/// Manages StoreKit 2 products, purchases, transaction updates, and server entitlement sync.
///
/// Hard age-gate rule: teens (`!app.isAdult`) must never load products, observe transactions,
/// see paywalls, or invoke StoreKit purchase/restore flows.
@MainActor final class StoreModel: ObservableObject {
    @Published private(set) var products: [StoreProduct] = []
    @Published private(set) var loadingProducts = false
    @Published private(set) var purchasingProductID: String?
    @Published private(set) var restoring = false
    @Published var error: String?
    @Published var statusMessage: String?

    var busy: Bool { purchasingProductID != nil || restoring }

    private let backend: any StoreBackend
    private var updatesTask: Task<Void, Never>?
    private var observedToken: String?

    init(backend: any StoreBackend = StoreKitBackend()) {
        self.backend = backend
    }

    deinit {
        updatesTask?.cancel()
    }

    func product(for id: String) -> StoreProduct? {
        products.first { $0.id == id }
    }

    func product(isPro: Bool, isYearly: Bool) -> StoreProduct? {
        products.first { $0.isPro == isPro && $0.isYearly == isYearly }
    }

    /// Starts observing `Transaction.updates` for an adult account. Stops immediately if the
    /// account is not an adult or has signed out.
    func startObserving(app: AppModel) {
        guard app.isAdult, let token = app.account?.token else {
            stopObserving()
            return
        }
        guard observedToken != token || updatesTask == nil else { return }
        updatesTask?.cancel()
        observedToken = token
        let stream = backend.transactionUpdates()
        updatesTask = Task { [weak self, weak app] in
            for await transaction in stream {
                guard !Task.isCancelled, let self, let app else { break }
                await self.handleUpdate(transaction, app: app)
            }
        }
    }

    /// Stops observing `Transaction.updates` and clears cached store state.
    func stopObserving() {
        updatesTask?.cancel()
        updatesTask = nil
        observedToken = nil
        products = []
        error = nil
        statusMessage = nil
    }

    /// Loads Team HD and Team Pro products for adults. No-ops for teens.
    func loadProducts(app: AppModel) async {
        guard app.isAdult else {
            products = []
            return
        }
        guard !loadingProducts else { return }
        loadingProducts = true
        defer { loadingProducts = false }
        do {
            products = try await backend.products(for: SubscriptionProductID.all)
            if error == Self.productsUnavailableMessage { error = nil }
        } catch {
            if products.isEmpty { self.error = Self.productsUnavailableMessage }
        }
    }

    /// Purchases a subscription product for an adult account, syncs the JWS with the server,
    /// finishes the transaction ONLY after server sync succeeds, and refreshes `/v1/me`.
    @discardableResult func purchase(_ productID: String, app: AppModel) async -> Bool {
        guard app.isAdult, let account = app.account else { return false }
        guard !busy else { return false }
        purchasingProductID = productID
        error = nil
        statusMessage = nil
        defer { purchasingProductID = nil }
        let appAccountToken = UUID(uuidString: account.person.id)
        let result: StorePurchaseResult
        do {
            result = try await backend.purchase(productID: productID, appAccountToken: appAccountToken)
        } catch {
            self.error = Self.purchaseErrorMessage(error)
            return false
        }
        switch result {
        case .userCancelled:
            return false
        case .pending:
            statusMessage = "Your purchase is waiting for approval."
            return false
        case .success(let transaction):
            do {
                _ = try await app.client.syncSubscription(signedTransactions: [transaction.jwsRepresentation],
                                                          token: account.token)
            } catch MatchClientError.http(409, "subscription_in_use") {
                self.error = FriendlyError.message(code: "subscription_in_use", status: 409)
                return false
            } catch {
                // Never finish the transaction until the server confirms it; StoreKit will redeliver.
                self.error = "Your purchase went through, but Scorebug couldn't confirm it yet. Tap Restore purchases when you're back online."
                return false
            }
            await transaction.finish()
            await app.refreshMe()
            statusMessage = nil
            return true
        }
    }

    /// Syncs with the App Store (`AppStore.sync()`) and posts all current entitlements to the server.
    @discardableResult func restore(app: AppModel) async -> Bool {
        guard app.isAdult, let account = app.account else { return false }
        guard !busy else { return false }
        restoring = true
        error = nil
        statusMessage = nil
        defer { restoring = false }
        do {
            try await backend.syncAppStore()
        } catch {
            self.error = Self.restoreErrorMessage(error)
            return false
        }
        let entitlements = await backend.currentEntitlements()
        guard !entitlements.isEmpty else {
            await app.refreshMe()
            if app.me?.entitlement?.active == true {
                statusMessage = "Your streaming plan is active."
                return true
            }
            statusMessage = "No active App Store subscriptions found."
            return false
        }
        do {
            let synced = try await app.client.syncSubscription(
                signedTransactions: entitlements.map(\.jwsRepresentation),
                token: account.token
            )
            for transaction in entitlements { await transaction.finish() }
            await app.refreshMe()
            if synced.active {
                statusMessage = "Purchases restored."
                return true
            } else {
                statusMessage = "No active App Store subscriptions found."
                return false
            }
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
    }

    private func handleUpdate(_ transaction: VerifiedStoreTransaction, app: AppModel) async {
        guard app.isAdult, let account = app.account else { return }
        do {
            _ = try await app.client.syncSubscription(signedTransactions: [transaction.jwsRepresentation],
                                                      token: account.token)
            await transaction.finish()
            await app.refreshMe()
        } catch {
            // Leave unfinished so StoreKit redelivers once the server is reachable.
        }
    }

    private static let productsUnavailableMessage = "Couldn't load subscription options from the App Store. Try again."

    private static func purchaseErrorMessage(_ error: Error) -> String {
        if let storeError = error as? StoreBackendError {
            switch storeError {
            case .productUnavailable:
                return "This plan isn't available from the App Store right now. Try again."
            case .unverifiedTransaction:
                return "Couldn't verify the App Store purchase. Try again."
            }
        }
        if error is StoreKitError {
            return "The App Store couldn't complete the purchase. Try again."
        }
        return FriendlyError.message(error)
    }

    private static func restoreErrorMessage(_ error: Error) -> String? {
        if let storeError = error as? StoreKitError, case .userCancelled = storeError {
            return nil
        }
        if error is StoreKitError {
            return "Couldn't sync with the App Store. Try again."
        }
        return FriendlyError.message(error)
    }
}
