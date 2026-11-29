import FinderCoreFFI
import StoreKit
import SwiftUI

/// The subscription offer. It describes only features that ship today, shows each plan's price and
/// period, and mentions a free trial only when the App Store reports one this account can still use.
struct SubscriptionPaywallView: View {
    @EnvironmentObject private var purchaseManager: PurchaseManager
    @State private var selectedID: String?

    /// Shown in the purchase flow as App Review requires. One place to change when the website's
    /// privacy page is live.
    static let privacyPolicyURL = URL(string: "https://github.com/DrDavidL/quietclerk/blob/main/PRIVACY.md")!
    static let termsOfUseURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "magnifyingglass.circle.fill")
                .font(.system(size: 56))
                .foregroundColor(.accentColor)
            Text("Unlock QuietClerk")
                .font(.title2)
                .bold()
            Text("Find any file from your menu bar, search inside PDFs and Word documents, and sort results your way. Everything stays on your Mac.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if purchaseManager.products.isEmpty {
                unavailable
            } else {
                VStack(spacing: 8) {
                    ForEach(purchaseManager.products, id: \.id) { product in
                        planRow(product)
                    }
                }
                purchaseButton
            }

            Button("Restore Purchases") {
                Task { await purchaseManager.restorePurchases() }
            }
            .buttonStyle(.bordered)
            .disabled(purchaseManager.isProcessing)

            if let error = purchaseManager.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }

            Text("Payment is charged to your Apple Account. The subscription renews automatically unless cancelled at least 24 hours before the end of the current period. Manage or cancel it in your App Store account settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Link("Privacy Policy", destination: Self.privacyPolicyURL)
                Link("Terms of Use", destination: Self.termsOfUseURL)
            }
            .font(.caption)
        }
        .padding(32)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.regularMaterial)
        )
        .shadow(radius: 16)
        .padding()
        .task {
            // The catalog loads in the background at launch; load it here if that failed.
            if purchaseManager.products.isEmpty {
                await purchaseManager.reloadStore()
            } else {
                await purchaseManager.refreshIntroOfferEligibility()
            }
        }
    }

    private var unavailable: some View {
        VStack(spacing: 8) {
            Text(purchaseManager.productsUnavailable && !purchaseManager.isLoadingProducts
                 ? "Subscriptions aren't available right now."
                 : "Loading subscription details…")
                .font(.footnote)
                .foregroundColor(.secondary)
            if purchaseManager.productsUnavailable || purchaseManager.isLoadingProducts {
                Button("Try Again") {
                    Task { await purchaseManager.reloadStore() }
                }
                .disabled(purchaseManager.isProcessing || purchaseManager.isLoadingProducts)
            }
        }
    }

    /// The selected plan: the user's choice while it is still offered, else yearly, else the first.
    private var selectedProduct: Product? {
        let products = purchaseManager.products
        return products.first { $0.id == selectedID }
            ?? products.first { $0.id == PurchaseManager.yearlyProductID }
            ?? products.first
    }

    private func planRow(_ product: Product) -> some View {
        let isSelected = product.id == selectedProduct?.id
        return Button {
            selectedID = product.id
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(product.displayName)
                        .fontWeight(.semibold)
                    Text(Self.terms(for: product, eligible: purchaseManager.introOfferEligible))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var purchaseButton: some View {
        let product = selectedProduct
        let freeTrial = product.map { Self.hasFreeTrial($0, eligible: purchaseManager.introOfferEligible) } ?? false
        return Button {
            guard let product else { return }
            Task { await purchaseManager.purchase(product) }
        } label: {
            HStack {
                if purchaseManager.isProcessing { ProgressView().controlSize(.small) }
                Text(purchaseManager.isProcessing ? "Processing…" : (freeTrial ? "Start Free Trial" : "Subscribe"))
                    .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(purchaseManager.isProcessing || product == nil || awaitingOfferTerms(product))
    }

    /// A plan with an introductory offer cannot be bought until this account's eligibility is
    /// known, so the terms shown always match what StoreKit will charge.
    private func awaitingOfferTerms(_ product: Product?) -> Bool {
        product?.subscription?.introductoryOffer != nil && !purchaseManager.introOfferEligibilityKnown
    }

    // MARK: - Wording

    static func hasFreeTrial(_ product: Product, eligible: Bool) -> Bool {
        eligible && product.subscription?.introductoryOffer?.paymentMode == .freeTrial
    }

    /// The plan's price per period, preceded by its introductory offer when this account can use it.
    static func terms(for product: Product, eligible: Bool) -> String {
        guard let subscription = product.subscription, let regular = unit(subscription.subscriptionPeriod.unit) else {
            return product.displayPrice
        }
        let regularValue = subscription.subscriptionPeriod.value
        if eligible, let offer = subscription.introductoryOffer, let offerUnit = unit(offer.period.unit),
           let mode = mode(offer.paymentMode) {
            return SubscriptionTerms.offerLine(
                mode: mode, offerPrice: offer.displayPrice, offerValue: offer.period.value, offerUnit: offerUnit,
                periodCount: offer.periodCount, regularPrice: product.displayPrice,
                regularValue: regularValue, regularUnit: regular)
        }
        return SubscriptionTerms.priceLine(price: product.displayPrice, value: regularValue, unit: regular)
    }

    private static func unit(_ unit: Product.SubscriptionPeriod.Unit) -> SubscriptionTerms.Unit? {
        switch unit {
        case .day: return .day
        case .week: return .week
        case .month: return .month
        case .year: return .year
        @unknown default: return nil
        }
    }

    /// An offer type this paywall does not know how to describe is not shown at all.
    private static func mode(_ mode: Product.SubscriptionOffer.PaymentMode) -> SubscriptionTerms.OfferMode? {
        switch mode {
        case .freeTrial: return .freeTrial
        case .payAsYouGo: return .payAsYouGo
        case .payUpFront: return .payUpFront
        default: return nil
        }
    }
}

#Preview {
    SubscriptionPaywallView()
        .environmentObject(PurchaseManager())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.gray.opacity(0.4))
}
