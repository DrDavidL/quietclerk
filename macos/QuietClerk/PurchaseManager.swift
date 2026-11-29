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
    /// True when the App Store returned no products or could not be reached; the paywall then
    /// offers to try again instead of showing nothing to buy.
    @Published private(set) var productsUnavailable = false
    /// True while the product catalog is being fetched (one fetch at a time).
    @Published private(set) var isLoadingProducts = false
    /// Whether this Apple Account may still use the subscription group's introductory offer.
    /// False until StoreKit has answered, so no trial is ever promised before that.
    @Published private(set) var introOfferEligible = false
    /// True once the eligibility answer for the current group has arrived; checkout for a plan
    /// with an introductory offer waits for it, so its terms are shown before purchase.
    @Published private(set) var introOfferEligibilityKnown = false
    @Published private(set) var isReady = false
    @Published var isProcessing = false
    @Published var lastError: String?

    /// One subscription group: yearly (level 1) and monthly (level 2).
    static let yearlyProductID = "app.quietclerk.subscription.yearly"
    static let monthlyProductID = "app.quietclerk.subscription.monthly"
    private static let productIDs: Set<String> = [yearlyProductID, monthlyProductID]
    private var hasStarted = false
    private var updatesTask: Task<Void, Never>? = nil
    /// Each entitlement check gets a number; only the newest one may publish, so an older check
    /// that finishes late cannot undo a newer revocation.
    private var refreshSequence = 0
    private var expiryTask: Task<Void, Never>?

    /// Debug builds skip the paywall so the app can be used locally without a purchase; set the
    /// environment variable QC_TEST_PURCHASES=1 (with the StoreKit configuration selected in the
    /// scheme) to test purchases. Release, the configuration Archive uses, never skips it.
    #if DEBUG
    private let debugBypassPaywall = ProcessInfo.processInfo.environment["QC_TEST_PURCHASES"] != "1"
    #else
    private let debugBypassPaywall = false
    #endif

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

        // Listen first, then settle access from local entitlements; the product catalog (only the
        // paywall needs it) loads separately, so a slow or offline App Store never delays access.
        listenForTransactions()
        await refreshEntitlements()
        Task { await self.loadProducts() }
    }

    /// The subscription group of the loaded products.
    private var groupID: String? {
        products.first?.subscription?.subscriptionGroupID
    }

    /// Reloads products, eligibility and entitlements (the paywall's Try Again).
    func reloadStore() async {
        guard !isLoadingProducts else { return }
        lastError = nil
        await loadProducts()
        await refreshEntitlements()
    }

    private var eligibilitySequence = 0

    /// Re-reads whether the introductory offer is still available to this account. No trial is
    /// shown while the answer is pending, and only the newest request for the current group may
    /// publish, so a late or stale answer can never bring back a used trial.
    func refreshIntroOfferEligibility() async {
        eligibilitySequence += 1
        let sequence = eligibilitySequence
        introOfferEligible = false
        introOfferEligibilityKnown = false
        guard let groupID else { return }
        let eligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: groupID)
        guard sequence == eligibilitySequence, groupID == self.groupID else { return }
        introOfferEligible = eligible
        introOfferEligibilityKnown = true
    }

    func purchase(_ product: Product) async {
        guard !isProcessing else { return }
        lastError = nil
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
        guard !isProcessing else { return }
        lastError = nil
        isProcessing = true
        defer { isProcessing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
        await refreshIntroOfferEligibility()
    }

    private func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        productsUnavailable = false
        defer { isLoadingProducts = false }
        do {
            let storeProducts = try await Product.products(for: Self.productIDs)
            // Longest period first, so yearly leads.
            products = storeProducts.sorted { Self.periodDays($0) > Self.periodDays($1) }
            productsUnavailable = products.isEmpty
        } catch {
            productsUnavailable = true
            lastError = error.localizedDescription
        }
        await refreshIntroOfferEligibility()
    }

    private static func periodDays(_ product: Product) -> Int {
        guard let period = product.subscription?.subscriptionPeriod else { return 0 }
        switch period.unit {
        case .day: return period.value
        case .week: return period.value * 7
        case .month: return period.value * 30
        case .year: return period.value * 365
        @unknown default: return 0
        }
    }

    /// Re-reads the current entitlements and publishes the result if no newer check has started
    /// meanwhile. Returns whether the subscription is active, or nil if a newer check superseded
    /// this one (its answer may be stale and must not be used).
    @discardableResult
    func refreshEntitlements() async -> Bool? {
        // Runs in a task the manager owns: a caller that is cancelled (a closing paywall or panel)
        // stops waiting, but the scan it started still finishes and publishes, so a cancelled
        // check can never supersede a live one and then publish nothing.
        await Task { await self.performEntitlementRefresh() }.value
    }

    private func performEntitlementRefresh() async -> Bool? {
        if debugBypassPaywall {
            subscriptionActive = true
            activeUntil = nil
            isReady = true
            return true
        }
        refreshSequence += 1
        let sequence = refreshSequence

        // Access runs until the latest deadline among the current entitlements: verified, one of
        // ours, not revoked, and not superseded by an upgrade within the group. The deadline is the
        // transaction's expiry, extended to the grace-period end while billing is in grace. If the
        // status cannot be read, the plain expiry applies. Only deadlines still in the future count.
        let now = Date()
        var latestDeadline: Date?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                Self.productIDs.contains(transaction.productID),
                transaction.revocationDate == nil,
                !transaction.isUpgraded
            else { continue }
            var deadline = transaction.expirationDate ?? .distantFuture
            if let status = await transaction.subscriptionStatus,
               status.state == .inGracePeriod,
               case .verified(let renewal) = status.renewalInfo,
               let graceEnd = renewal.gracePeriodExpirationDate,
               graceEnd > deadline {
                deadline = graceEnd
            }
            guard deadline > now else { continue }
            if deadline > (latestDeadline ?? .distantPast) { latestDeadline = deadline }
        }
        guard sequence == refreshSequence else { return nil }
        // The scan awaited StoreKit; a deadline that passed meanwhile no longer grants access.
        if let deadline = latestDeadline, deadline <= Date() { latestDeadline = nil }
        let active = latestDeadline != nil
        activeUntil = latestDeadline == .distantFuture ? nil : latestDeadline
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
        await refreshIntroOfferEligibility()
    }
}
