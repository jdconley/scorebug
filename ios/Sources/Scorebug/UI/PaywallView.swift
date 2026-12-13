import ScorebugCore
import SwiftUI

/// Adult-only Team Streaming subscription paywall (Team HD 720p & Team Pro 1080p, Monthly & Yearly).
/// Never presented to teen accounts (`!app.isAdult`).
struct PaywallView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    var onSubscribed: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var yearly = true
    @State private var selectedPro: Bool
    @State private var signingIn = false

    init(app: AppModel, store: StoreModel, highlightPro: Bool = false, onSubscribed: (() -> Void)? = nil) {
        self.app = app
        self.store = store
        self.onSubscribed = onSubscribed
        let upgradingFromHD = app.me?.entitlement?.active == true && app.me?.entitlement?.tier == .hd
        _selectedPro = State(initialValue: highlightPro || upgradingFromHD)
    }

    private var selectedProductID: String {
        switch (selectedPro, yearly) {
        case (false, false): SubscriptionProductID.teamHDMonthly
        case (false, true): SubscriptionProductID.teamHDYearly
        case (true, false): SubscriptionProductID.teamProMonthly
        case (true, true): SubscriptionProductID.teamProYearly
        }
    }

    private var selectedProduct: StoreProduct? {
        store.product(for: selectedProductID)
    }

    private var currentTier: EntitlementView.Tier {
        guard let entitlement = app.me?.entitlement, entitlement.active else { return .free }
        return entitlement.tier
    }

    var body: some View {
        if !app.isAdult {
            Color.clear.onAppear { dismiss() }
        } else {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        hero
                        billingPicker
                        tierCards
                        bullets
                        if !app.canSignOut { deviceAccountNudge }
                        legalFooter
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    stickyFooter
                }
                .screenBackground()
                .navigationTitle("Team Streaming")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                            .accessibilityIdentifier("paywall.close")
                    }
                }
                .sheet(isPresented: $signingIn) {
                    SignInSheet(app: app).presentationDetents([.medium, .large])
                }
                .task {
                    store.error = nil
                    store.statusMessage = nil
                    await store.loadProducts(app: app)
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: Sections

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("STREAM EVERY MATCH LIVE")
                .font(Theme.score(36))
                .foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
            Text("Every family always watches free on your team's link.")
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
    }

    private var billingPicker: some View {
        HStack(spacing: 8) {
            periodButton(title: "Yearly", badge: "Best value", selected: yearly) { yearly = true }
                .accessibilityIdentifier("paywall.period.yearly")
            periodButton(title: "Monthly", badge: nil, selected: !yearly) { yearly = false }
                .accessibilityIdentifier("paywall.period.monthly")
        }
        .padding(4)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func periodButton(title: String, badge: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(selected ? Theme.ground : Theme.ok)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((selected ? Theme.ground.opacity(0.14) : Theme.ok.opacity(0.16)), in: Capsule())
                }
            }
            .foregroundStyle(selected ? Theme.ground : Theme.muted)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(selected ? Theme.text : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var tierCards: some View {
        VStack(spacing: 12) {
            planCard(
                title: "Team HD",
                resolution: "720p",
                subtitle: "Crisp 720p live stream with scoreboard overlay",
                product: store.product(isPro: false, isYearly: yearly),
                fallbackPrice: yearly ? "$69.99" : "$9.99",
                isCurrent: currentTier == .hd,
                isSelected: !selectedPro,
                accentResolution: false
            ) { selectedPro = false }
                .accessibilityIdentifier("paywall.tier.hd")

            planCard(
                title: "Team Pro",
                resolution: "1080p",
                subtitle: "Full 1080p HD live stream with scoreboard overlay",
                product: store.product(isPro: true, isYearly: yearly),
                fallbackPrice: yearly ? "$129.99" : "$19.99",
                isCurrent: currentTier == .pro,
                isSelected: selectedPro,
                accentResolution: true
            ) { selectedPro = true }
                .accessibilityIdentifier("paywall.tier.pro")
        }
    }

    private func planCard(
        title: String,
        resolution: String,
        subtitle: String,
        product: StoreProduct?,
        fallbackPrice: String,
        isCurrent: Bool,
        isSelected: Bool,
        accentResolution: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let priceText = product?.displayPrice ?? fallbackPrice
        let periodSuffix = yearly ? "/year" : "/month"
        return Button(action: action) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isSelected ? Theme.ok : Theme.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(resolution)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accentResolution ? Theme.ok : Theme.text)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(accentResolution ? Theme.ok.opacity(0.16) : Theme.raised, in: Capsule())
                    }
                    if isCurrent {
                        Text("Current")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Theme.raised, in: Capsule())
                    }
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 1) {
                    if store.loadingProducts && product == nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(priceText)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(Theme.text)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(periodSuffix)
                            .font(.caption)
                            .foregroundStyle(Theme.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(isSelected ? Theme.ok : Theme.line, lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var bullets: some View {
        VStack(alignment: .leading, spacing: 10) {
            bullet("person.3.fill", "Covers up to 3 of your teams (1 live stream at a time)")
            bullet("cloud.fill", "Resilient cloud scoreboard stream — keeps running if your phone drops")
            bullet("video.fill", "Local match recordings and scoring are always free")
            bullet("play.rectangle.fill", "Optional YouTube live broadcast included")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.ok)
                .frame(width: 20, alignment: .center)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deviceAccountNudge: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Theme.warn)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Using a device account")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.text)
                Text("Sign in with Apple or Google so your streaming pass stays with you on a new phone.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Sign in") { signingIn = true }
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.ground)
                .padding(.horizontal, 12).frame(minHeight: 34)
                .background(Theme.text, in: Capsule())
                .accessibilityIdentifier("paywall.signIn")
        }
        .padding(14)
        .card()
    }

    private var stickyFooter: some View {
        VStack(spacing: 0) {
            Theme.line.frame(height: 1)
            VStack(spacing: 6) {
                feedbackBanner
                subscribeButton
                restoreRow
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 6)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Theme.ground.opacity(0.92)
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    @ViewBuilder private var feedbackBanner: some View {
        if let error = store.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("paywall.error")
        } else if let status = store.statusMessage {
            Text(status)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("paywall.status")
        }
    }

    private var subscribeButton: some View {
        Button {
            Task {
                if selectedProduct == nil {
                    await store.loadProducts(app: app)
                }
                guard store.product(for: selectedProductID) != nil else { return }
                if await store.purchase(selectedProductID, app: app) {
                    onSubscribed?()
                    dismiss()
                }
            }
        } label: {
            if store.purchasingProductID != nil {
                ProgressView().tint(Theme.ground)
            } else {
                Text(ctaTitle)
            }
        }
        .buttonStyle(BigButtonStyle(kind: .primary, height: 56))
        .disabled(store.busy || store.loadingProducts)
        .accessibilityIdentifier("paywall.subscribe")
    }

    private var ctaTitle: String {
        let action = currentTier == .hd && selectedPro ? "Upgrade to Pro" : "Subscribe"
        let period = yearly ? "year" : "month"
        if let product = selectedProduct {
            return "\(action) · \(product.displayPrice)/\(period)"
        }
        return action
    }

    private var restoreRow: some View {
        Button {
            Task {
                if await store.restore(app: app) {
                    onSubscribed?()
                    dismiss()
                }
            }
        } label: {
            if store.restoring {
                ProgressView().controlSize(.small)
            } else {
                Text("Restore purchases")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 36)
        .disabled(store.busy)
        .accessibilityIdentifier("paywall.restore")
    }

    private var legalFooter: some View {
        VStack(spacing: 10) {
            Text("Payment is charged to your Apple Account at confirmation of purchase. Subscriptions automatically renew unless cancelled at least 24 hours before the end of the current period. Manage or cancel anytime in your Apple Account settings.")
                .font(.caption)
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 24) {
                Link("Terms of Use", destination: ScorebugService.url.appendingPathComponent("terms"))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("paywall.terms")
                Link("Privacy Policy", destination: ScorebugService.url.appendingPathComponent("privacy"))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("paywall.privacy")
            }
            .font(.footnote.weight(.medium))
            .tint(Theme.muted)
        }
    }
}
