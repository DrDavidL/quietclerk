import Foundation
import StoreKit

@MainActor
final class PurchaseManager: ObservableObject {

    @Published private(set) var subscriptionActive = false
    /// End of the verified subscription period (nil: no expiry, or not subscribed).
    private(set) var activeUntil: Date?

    /// Access right now: an active subscription whose verified period has not ended. Checked at the
    /// moment of use, so access closes at the expiry instant even before StoreKit is re-read.
    var hasAccessNow: Bool {
        subscriptionActive && (activeUntil ?? .distantFuture) > Date()
    }
    @Published private(set) var products: [Product] = []
    @Published private(set) var isReady = false
    @Published var isProcessing = false
    @Published var lastError: String?

    private let subscriptionProductID = "app.quietclerk.subscription.yearly"
    private var hasStarted = false
    private var updatesTask: Task<Void, Never>? = nil
    /// Each entitlement check gets a number; only the newest one may publish, so an older check
    /// that finishes late cannot undo a newer revocation.
    private var refreshSequence = 0
    private var expiryTask: Task<Void, Never>?

    // Debug: Set to true to bypass paywall for local testing
    // Set to TRUE for TestFlight (free testing), FALSE for App Store release
    private let debugBypassPaywall = true

    private var clockObserver: NSObjectProtocol?

    init() {
        NSLog("[PurchaseManager] Initializing")
        // A clock change moves the expiry instant relative to "now": re-evaluate at once.
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clockChanged() }
        }
    }

    private func clockChanged() {
        guard subscriptionActive, let activeUntil else { return }
        if activeUntil <= Date() {
            subscriptionActive = false
            Task { await refreshEntitlements() }
        } else {
            scheduleExpiryCheck(at: activeUntil)
        }
    }

    deinit {
        updatesTask?.cancel()
        expiryTask?.cancel()
    }

    func start() async {
        NSLog("[PurchaseManager] start() called, hasStarted=%d, debugBypassPaywall=%d", hasStarted, debugBypassPaywall)
        guard !hasStarted else {
            NSLog("[PurchaseManager] Already started")
            // Don't refresh entitlements if debug bypass is enabled
            if !debugBypassPaywall {
                NSLog("[PurchaseManager] Refreshing entitlements")
                await refreshEntitlements()
            }
            return
        }
        hasStarted = true

        // Debug bypass for local testing
        if debugBypassPaywall {
            NSLog("[PurchaseManager] Debug bypass enabled, setting subscriptionActive=true, isReady=true")
            subscriptionActive = true
            isReady = true
            NSLog("[PurchaseManager] Debug bypass complete")
            return
        }

        await loadProducts()
        await refreshEntitlements()
        listenForTransactions()
    }

    var subscriptionProduct: Product? {
        products.first
    }

    func purchaseSubscription() async {
        guard !isProcessing else { return }
        guard let product = subscriptionProduct else {
            lastError = "Subscription not available yet."
            return
        }
        isProcessing = true
        defer { isProcessing = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verificationResult):
                await handle(transactionResult: verificationResult)
            case .userCancelled:
                break
            case .pending:
                lastError = "Purchase pending approval."
            @unknown default:
                lastError = "Unknown purchase state."
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func restorePurchases() async {
        do {
            try await AppStore.sync()
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func loadProducts() async {
        do {
            let storeProducts = try await Product.products(for: [subscriptionProductID])
            products = storeProducts.sorted(by: { $0.displayName < $1.displayName })
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Re-reads the current entitlements and publishes the result if no newer check has started
    /// meanwhile. Returns whether the subscription is active, or nil if a newer check superseded
    /// this one (its answer may be stale and must not be used).
    @discardableResult
    func refreshEntitlements() async -> Bool? {
        if debugBypassPaywall {
            subscriptionActive = true
            activeUntil = nil
            isReady = true
            return true
        }
        refreshSequence += 1
        let sequence = refreshSequence

        // The latest expiry among verified, unrevoked transactions (nil means no expiry).
        var latestExpiry: Date?
        var found = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                transaction.productID == subscriptionProductID,
                transaction.revocationDate == nil
            else { continue }
            let expiry = transaction.expirationDate ?? .distantFuture
            if !found || expiry > (latestExpiry ?? .distantPast) {
                latestExpiry = expiry
            }
            found = true
        }
        let active = found && (latestExpiry ?? .distantPast) > Date()

        guard sequence == refreshSequence else { return nil }
        activeUntil = active && latestExpiry != .distantFuture ? latestExpiry : nil
        subscriptionActive = active
        isReady = true
        scheduleExpiryCheck(at: activeUntil)
        return active
    }

    /// Closes access when the current period ends, then asks StoreKit whether it renewed, so
    /// access ends on time even if no transaction update arrives.
    private func scheduleExpiryCheck(at expiry: Date?) {
        expiryTask?.cancel()
        guard let expiry else { return }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            self.subscriptionActive = false
            await self.refreshEntitlements()
        }
    }

    private func listenForTransactions() {
        updatesTask?.cancel()
        updatesTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            for await update in Transaction.updates {
                await self.handle(transactionResult: update)
            }
        }
    }

    private func handle(transactionResult: VerificationResult<Transaction>) async {
        switch transactionResult {
        case .verified(let transaction):
            await transaction.finish()
        case .unverified(_, let error):
            lastError = error.localizedDescription
        }
        await refreshEntitlements()
    }
}
