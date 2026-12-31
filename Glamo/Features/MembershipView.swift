import SwiftUI
import StoreKit
import UIKit

struct MembershipView: View {
    enum RequiredBenefit: Equatable {
        case mediaExport
        case unlimitedViewing, storage, transfers, sharing, preview, adFree
    }

    var requiredBenefit: RequiredBenefit? = nil
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var quota: QuotaStore
    @EnvironmentObject private var ads: RewardedAds
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?
    @State private var loadingPrices = true
    @State private var priceRetry = 0
    private var pricesPending: Bool { loadingPrices || commerce.loadingProducts }
    @State private var attemptedPurchaseAction = false
    @State private var managingSubscriptions = false
    @State private var purchaseTask: Task<Void, Never>?

    private var plans: [CommerceConfiguration.Product] {
        (commerce.policy?.products ?? []).sorted { $0.period == .year && $1.period != .year }
    }
    private var selectedPlan: CommerceConfiguration.Product? {
        let available = plans.filter { appleProduct(for: $0) != nil }
        return available.first(where: { $0.id == selectedID }) ?? available.first(where: { $0.period == .year }) ?? available.first
    }
    private func appleProduct(for plan: CommerceConfiguration.Product) -> SKProduct? {
        commerce.products.first { $0.productIdentifier == plan.id }
    }
    private var purchasing: Bool { commerce.preparingPurchase || commerce.busy || purchaseTask != nil }
    private var interactionLocked: Bool { purchasing || ads.busy || ads.isPresenting }
    private var pricesUnavailable: Bool {
        api.session != nil && !commerce.hasPaidAccess && !pricesPending && selectedPlan == nil
    }
    private var canSubscribe: Bool { !commerce.hasPaidAccess && api.session != nil && selectedPlan != nil && !pricesPending && !interactionLocked }

    var body: some View {
        GeometryReader { container in
            let paneMargins = drivePaneMargins(in: container, includesHorizontalFold: true)
            let paneWidth = container.size.width - paneMargins.leading - paneMargins.trailing
            let paneHeight = container.size.height - paneMargins.top - paneMargins.bottom
            let wide = paneWidth >= 740 && !typeSize.isAccessibilitySize && !driveHasReservedRegion(container)
            let compact = verticalSizeClass == .compact || paneHeight < 670
            let pageWidth: CGFloat = wide ? 880 : 560
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: compact ? 12 : 19))
            let feedback = attemptedPurchaseAction ? (commerce.error ?? commerce.message) : nil
            VStack(spacing: 0) {
                closeButton
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DriveStyle.pageInset)
                    .frame(minHeight: compact ? 44 : 60)
                    .padding(.top, DriveStyle.headerClearance(container))
                    .frame(maxWidth: pageWidth).frame(maxWidth: .infinity)
                    .background(DriveStyle.background, ignoresSafeAreaEdges: [.horizontal, .top])
                ScrollViewReader { scroll in
                    let overlap = !compact && !driveHasReservedRegion(container) && !typeSize.isAccessibilitySize
                        ? min(34, container.safeAreaInsets.bottom) : 0
                    let footer = bottomBar(pageWidth: pageWidth, compact: paneHeight < 470 || typeSize.isAccessibilitySize)
                        .padding(.bottom, -overlap)
                    let scrollFooter = typeSize.isAccessibilitySize || paneHeight < 320
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            membershipHeader
                            layout {
                                benefits.frame(maxWidth: wide ? 300 : .infinity, alignment: .leading)
                                offerContent(compact: compact)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                if !commerce.hasPaidAccess, !pricesPending, selectedPlan != nil { renewalDisclosure }
                                purchaseFeedback
                                    .id("membership.purchaseFeedback")
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 12) { subscriptionLinks }
                                    VStack(spacing: 0) { subscriptionLinks }
                                }.frame(maxWidth: .infinity)
                                if paneHeight < 470 || typeSize.isAccessibilitySize { PolicyLinks(compact: true).frame(maxWidth: .infinity) }
                            }
                            .padding(.horizontal, 2)
                        }
                        .padding(.horizontal, DriveStyle.pageInset)
                        .padding(.top, 2).padding(.bottom, 12)
                        .frame(maxWidth: pageWidth).frame(maxWidth: .infinity)
                        if scrollFooter { footer }
                    }
                    .scrollBounceBehavior(.basedOnSize)

                    content.safeAreaInset(edge: .bottom, spacing: 0) {
                        if !scrollFooter {
                            footer
                                .background(DriveStyle.background, ignoresSafeAreaEdges: [.horizontal, .bottom])
                                .overlay(alignment: .top) {
                                    GlamoStyle.line.frame(height: 1).allowsHitTesting(false).accessibilityHidden(true)
                                }
                        }
                    }
                    .onChange(of: feedback) { _, value in
                        if value != nil { scroll.scrollTo("membership.purchaseFeedback", anchor: .bottom) }
                    }
                }
            }.padding(paneMargins)
        }
        .driveScreenBackground()
        .presentationBackground(DriveStyle.background)
        .task(id: "\(api.session?.userId.value ?? ""):\(priceRetry)") {
            loadingPrices = true
            if api.session != nil {
                await commerce.refresh()
                if !commerce.hasPaidAccess { await commerce.loadSubscriptionPrices() }
            }
            if !Task.isCancelled { loadingPrices = false }
        }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in quota.resetIfNeeded() }
        .onDisappear {
            purchaseTask?.cancel(); purchaseTask = nil
        }
        .manageSubscriptionsSheet(isPresented: $managingSubscriptions)
        .onChange(of: managingSubscriptions) { _, isPresented in
            if !isPresented { Task { await commerce.refresh() } }
        }
        .interactiveDismissDisabled(purchasing || ads.isPresenting)
    }

    private var closeButton: some View {
        IconButton(symbol: .back, label: "Close", tint: DriveStyle.ink, glass: true, glyphSize: 13) { dismiss() }
            .disabled(purchasing || ads.isPresenting)
    }

    private var focus: (String, String, GlamoGlyph?) {
        switch requiredBenefit {
        case .storage: ("More room for your files", "Up to 10 TB of cloud storage", .driveFolder)
        case .transfers: ("Transfer larger files", "Faster transfers with Plus", .driveActivity)
        case .sharing: ("Share more files", "Create more active links with Plus.", .driveFolder)
        case .preview: ("Preview before saving", "Preview supported shared files before saving", .eye)
        case .adFree, .unlimitedViewing: ("Watch without ads", "Ad-free", .adFree)
        case .mediaExport: ("Export your video", "Save a video or its audio with Plus.", nil)
        case nil: (commerce.premium && !commerce.hasPaidAccess ? "Keep your Plus benefits" : "Ecloud Plus", "", nil)
        }
    }

    private var membershipHeader: some View {
        VStack(spacing: 4) {
            LocalizedText(focus.0).driveFont(24.32, relativeTo: .title, weight: .bold).frame(minHeight: 28.7).accessibilityAddTraits(.isHeader)
            LocalizedText(focus.1.isEmpty ? "Up to 10 TB, faster transfers, and ad-free playback." : focus.1)
                .driveFont(13.44, relativeTo: .footnote).frame(minHeight: 18).foregroundStyle(DriveStyle.secondary)
        }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }

    private var benefits: some View {
        let limits = TransferLimits(plus: false, policy: commerce.release?.cloudStoragePolicy)
        let storage = capacity.baseGB.map { "\($0) GB" } ?? "—"
        let maximum = limits.maximum.map { driveBytes($0) } ?? "—"
        let links = limits.activeLinks.map { String($0) } ?? "—"
        return VStack(spacing: 0) {
            benefit("Benefits", nil, "Free", "Plus")
            benefit("Cloud space", .driveFolder, storage, "10 TB")
            benefit("Transfer speed", .driveActivity, "Standard", "Faster")
            benefit("Max file size", .upload, maximum, "Larger uploads")
            benefit("Share links", .driveShare, links, "Unlimited")
            benefit("Shared preview", .eye, "Save first", "Instant")
            benefit("Playback", .adFree, "With ads", "Ad-free")
        }
        .background(alignment: .trailing) { DriveStyle.link.opacity(0.065).frame(width: typeSize.isAccessibilitySize ? 0 : 94) }
        .driveCard(radius: 20)
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private func benefit(_ title: String, _ symbol: GlamoGlyph?, _ free: String, _ plus: String) -> some View {
        let narrow = typeSize.isAccessibilitySize
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            HStack(spacing: 8) {
                if let symbol {
                    Glyph(symbol: symbol, size: 13, tint: DriveStyle.link).frame(width: 26, height: 26)
                        .background(DriveStyle.link.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                LocalizedText(title).driveFont(symbol == nil ? 12.38 : 13.76, relativeTo: .subheadline, weight: .medium)
                    .foregroundStyle(symbol == nil ? DriveStyle.secondary : DriveStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(.leading, 14).padding(.trailing, 10).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                LocalizedText(free).driveFont(12, relativeTo: .caption, weight: symbol == nil ? .bold : .regular)
                    .foregroundStyle(DriveStyle.secondary).frame(width: narrow ? nil : 68)
                HStack(spacing: 4) {
                    if symbol == nil { Glyph(symbol: .crown, size: 12, tint: .white) }
                    LocalizedText(plus).driveFont(12, relativeTo: .caption, weight: .bold)
                        .foregroundStyle(symbol == nil ? Color.white : DriveStyle.link)
                }.padding(.horizontal, symbol == nil ? 9 : 2).padding(.vertical, 4)
                    .background(symbol == nil ? Color.blue : .clear, in: Capsule())
                    .frame(width: narrow ? nil : 94)
            }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, narrow ? 12 : 0)
        }.padding(.vertical, 5).frame(minHeight: symbol == nil ? 39 : 47)
            .background(symbol != nil && focus.2 == symbol ? DriveStyle.link.opacity(0.08) : .clear)
            .overlay(alignment: .top) { if symbol != nil { DriveStyle.separator.frame(height: 0.5) } }
            .accessibilityElement(children: .combine)
    }

    private func offerContent(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if commerce.premium {
                activeMembership
            }
            if !commerce.hasPaidAccess {
                if api.session == nil { ConnectionPanel() }
                if !pricesPending && !pricesUnavailable { planPicker(compact: compact) }
                if pricesPending {
                    VStack(spacing: 10) {
                        ForEach(0..<max(1, plans.count), id: \.self) { _ in
                            Color.secondary.opacity(0.08).frame(height: 68).clipShape(RoundedRectangle(cornerRadius: 18))
                        }
                    }.accessibilityHidden(true)
                    AccountLoadingIndicator(title: "Loading prices…")
                } else if pricesUnavailable {
                    VStack(alignment: .leading, spacing: 12) {
                        LocalizedText("Plans unavailable").driveFont(19.2, relativeTo: .headline, weight: .bold)
                            .frame(minHeight: 25).accessibilityAddTraits(.isHeader)
                        LocalizedText("This plan isn’t available from Apple yet. Please try again later.")
                            .driveFont(16, relativeTo: .body).foregroundStyle(DriveStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if selectedPlan != nil && plans.contains(where: { appleProduct(for: $0) == nil }) {
                    LocalizedText("This plan isn’t available from Apple yet. Please try again later.")
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                    Button { priceRetry += 1 } label: { LocalizedText("Retry") }
                        .buttonStyle(DriveEmptyActionStyle()).disabled(interactionLocked || api.session == nil)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var purchaseFeedback: some View {
        if attemptedPurchaseAction {
            if let error = commerce.error {
                ErrorNote(message: error)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let message = commerce.message {
                if commerce.busy && message == "Restoring purchases…" {
                    AccountLoadingIndicator(title: message)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LocalizedText(message)
                        .driveFont(15, relativeTo: .subheadline, weight: .medium)
                        .foregroundStyle(DriveStyle.link)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .driveCard()
                }
            }
        }
    }

    private var purchaseButtonTitle: String {
        if pricesPending { return "Loading prices…" }
        if commerce.preparingPurchase { return "Preparing subscription…" }
        if purchaseTask != nil { return "Waiting for Apple…" }
        if commerce.busy { return "Please wait…" }
        return commerce.premium && !commerce.hasPaidAccess ? "Subscribe" : "Upgrade Now"
    }

    private var activeMembership: some View {
        VStack(alignment: .leading, spacing: 12) {
            LocalizedText(commerce.hasPaidAccess ? "Plus is active" : "Email reward · Ecloud Plus")
                .driveFont(19.2, relativeTo: .headline, weight: .bold).frame(minHeight: 25)
                .foregroundStyle(Color(red: 0.01, green: 0.43, blue: 0.25)).accessibilityAddTraits(.isHeader)
            if let details = commerce.subscriptionDetails {
                LocalizedText(details.annual ? "Annual plan" : "Monthly plan").driveFont(16, relativeTo: .body)
                let date = details.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
                LocalizedText(details.renewal == true ? "Renews %@" : details.renewal == false ? "Expires %@" : "Access through %@", date)
                    .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
            } else if let expiration = commerce.expiration {
                let date = expiration.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
                LocalizedText("Access through %@", date)
                    .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
            }
            if commerce.hasReservedBonus {
                LocalizedText("Your 1 free day of Plus starts when your paid access ends.")
                    .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func planPicker(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 19) {
            ForEach(plans) { plan in
                if let product = appleProduct(for: plan) { planOption(plan, product: product) }
            }
        }
    }

    private func monthlyPrice(_ product: SKProduct) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = product.priceLocale
        let amount = product.price.dividing(by: 12)
        return formatter.string(from: amount) ?? amount.stringValue
    }

    private func annualSaving(_ annual: SKProduct) -> Int? {
        guard let plan = plans.first(where: { $0.period == .month }),
              let monthly = appleProduct(for: plan),
              let currency = annual.priceLocale.currency?.identifier,
              currency == monthly.priceLocale.currency?.identifier, monthly.price.doubleValue > 0 else { return nil }
        let saving = Int((100 * (1 - annual.price.doubleValue / (monthly.price.doubleValue * 12))).rounded(.down))
        return (1...99).contains(saving) ? saving : nil
    }

    private func planOption(_ plan: CommerceConfiguration.Product, product: SKProduct) -> some View {
        let selected = selectedPlan?.id == plan.id
        let price = commerce.price(product)
        let billing: String
        switch plan.period {
        case .week: billing = "Billed weekly"
        case .month: billing = "Billed monthly"
        case .year: billing = "Billed yearly"
        }
        let duration = L10n.text(plan.period.rawValue, language: AppLanguage.from(locale))
        let shape = RoundedRectangle(cornerRadius: DriveStyle.cardRadius)

        return Button { selectedID = plan.id } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    let labels = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
                    labels {
                        Text(verbatim: "\(price)/\(duration)")
                            .driveFont(18, relativeTo: .body, weight: .bold).monospacedDigit()
                            .foregroundStyle(selected ? DriveStyle.link : DriveStyle.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if plan.period == .year, let saving = annualSaving(product) {
                            LocalizedText("Save %@", "\(saving)%").padding(.horizontal, 7).padding(.vertical, 4)
                                .background(DriveStyle.link.opacity(0.10), in: Capsule())
                                .font(.glam(.caption, weight: .semibold)).foregroundStyle(DriveStyle.link)
                        }
                    }
                    if plan.period == .year {
                        LocalizedText("About %@ per month", monthlyPrice(product))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    }
                    LocalizedText(billing)
                        .driveFont(13, relativeTo: .caption)
                        .foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected { Glyph(symbol: .check, size: 18, tint: DriveStyle.link).accessibilityHidden(true) }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: plan.period == .year ? 97 : 73, alignment: .leading)
            .foregroundStyle(DriveStyle.ink)
            .background(selected ? Color(red: 0.94, green: 0.97, blue: 1) : GlamoStyle.surface, in: shape)
            .overlay { shape.strokeBorder(DriveStyle.separator, lineWidth: 1).allowsHitTesting(false) }
            .overlay {
                if selected {
                    shape.strokeBorder(DriveStyle.accent, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(PressStyle()).disabled(interactionLocked)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("membership.plan.\(plan.id)")
    }

    private var renewalDisclosure: some View {
        LocalizedText("Apple charges your account at confirmation. Subscriptions renew automatically unless canceled at least 24 hours before renewal. Manage them in your Apple Account settings.")
            .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bottomBar(pageWidth: CGFloat, compact: Bool) -> some View {
        VStack(spacing: 0) {
            if commerce.hasPaidAccess {
                Button { dismiss() } label: { LocalizedText("Done") }
                    .buttonStyle(DrivePrimaryButtonStyle()).disabled(purchasing || ads.isPresenting)
            } else if pricesUnavailable {
                Button { priceRetry += 1 } label: { LocalizedText("Try again") }
                    .buttonStyle(DrivePrimaryButtonStyle()).disabled(interactionLocked)
                    .accessibilityIdentifier("membership.retryPrices")
            } else {
                purchaseAction
            }
            if !compact { PolicyLinks(compact: true) }
        }
        .padding(.horizontal, DriveStyle.pageInset)
        .padding(.top, 10).padding(.bottom, compact ? 6 : 0)
        .frame(maxWidth: pageWidth).frame(maxWidth: .infinity)
    }

    private var purchaseAction: some View {
        Button(action: subscribe) {
            if let plan = selectedPlan, let product = appleProduct(for: plan), !interactionLocked, !pricesPending {
                Text(verbatim: "\(L10n.text(purchaseButtonTitle)) · \(commerce.price(product))/\(L10n.text(plan.period.rawValue))")
            } else { LocalizedText(purchaseButtonTitle) }
        }
        .buttonStyle(DrivePrimaryButtonStyle()).disabled(!canSubscribe)
        .accessibilityIdentifier("membership.subscribe")
    }

    private func subscribe() {
        guard canSubscribe, let plan = selectedPlan else { return }
        attemptedPurchaseAction = true
        purchaseTask = Task {
            await commerce.purchase(planID: plan.id)
            purchaseTask = nil
        }
    }

    @ViewBuilder private var subscriptionLinks: some View {
        if commerce.hasPaidAccess {
            Button { managingSubscriptions = true } label: {
                LocalizedText("Manage subscription")
                    .font(.glam(.footnote, weight: .semibold))
                    .foregroundStyle(DriveStyle.link)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(PressStyle()).disabled(interactionLocked)
        }
        restoreLink
    }

    private var restoreLink: some View {
        Button {
            attemptedPurchaseAction = true
            commerce.restore()
        } label: {
            LocalizedText("Restore purchases")
                .font(.glam(.footnote, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(minHeight: 44)
                .foregroundStyle(DriveStyle.link).contentShape(Rectangle())
                .contentShape(Rectangle())
        }.disabled(interactionLocked).buttonStyle(PressStyle())
            .accessibilityIdentifier("membership.restore")
    }
}

private var plusArtwork: some View {
    Image("DrivePlusArtwork").resizable().interpolation(.high).scaledToFit()
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false).accessibilityHidden(true)
}

struct AccountView: View {
    @EnvironmentObject private var email: EmailAccount
    @EnvironmentObject private var space: CloudSpaceStore
    @State private var showEmail = false
    @Environment(\.driveBottomOverlayInset) private var bottomOverlayInset
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @State private var cacheMessage: String?
    @State private var copiedAccountID = false
    @State private var paywall = false
    @State private var storagePresented = false
    @State private var cloudSpacePresented = false
    let showActivity: () -> Void
    let showShares: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DrivePageTitle(title: "Profile")
                .padding(.horizontal, DriveStyle.pageInset)
                .frame(minHeight: 60, alignment: .leading)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)

            if api.needsNewVisitor {
                ScrollView {
                    ZStack {
                        Color.clear.containerRelativeFrame(.vertical) { height, _ in max(0, height - bottomOverlayInset) }
                            .allowsHitTesting(false).accessibilityHidden(true)
                        NewVisitorButton()
                            .frame(maxWidth: 420)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 24)
                    }
                    .padding(.bottom, bottomOverlayInset)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                profileContent
            }
        }
        .driveScreenBackground()
        .onChange(of: api.needsNewVisitor) { _, deleted in
            if deleted {
                copiedAccountID = false
                cacheMessage = nil
                paywall = false
                cloudSpacePresented = false
                storagePresented = false
            }
        }
    }

    private var profileContent: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    identity
                    plusEntry
                    if email.owner == api.session?.userId, email.status == .unlinked {
                        Button { showEmail = true } label: {
                            HStack(spacing: 10) {
                                Glyph(symbol: .lock, size: 18, tint: DriveStyle.link)
                                LocalizedText(commerce.canOfferEmailBonus ? "Guest account · Link email to keep cloud files safe & get 1 free day of Plus." : "Guest account · Link email (optional)")
                                    .driveFont(13.12, relativeTo: .footnote).tracking(0.12).lineSpacing(3.75)
                                    .foregroundStyle(Color(red: 27/255, green: 72/255, blue: 136/255))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                                LocalizedText("Link").driveFont(11.3, relativeTo: .caption, weight: .medium)
                                    .foregroundStyle(.white).padding(.horizontal, 9).frame(minWidth: 44, minHeight: 33)
                                    .background(DriveStyle.link, in: Capsule()).layoutPriority(1)
                            }.padding(.horizontal, 12).padding(.vertical, 10)
                                .background(Color(red: 238/255, green: 245/255, blue: 1), in: RoundedRectangle(cornerRadius: 14))
                                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DriveStyle.link.opacity(0.12), lineWidth: 0.7))
                                .contentShape(Rectangle())
                        }.buttonStyle(PressStyle()).accessibilityIdentifier("account.linkEmail").fullScreenCover(isPresented: $showEmail) { AccountEmailPage(startEditing: true) }
                    }
                    VStack(spacing: 0) {
                        Button { cloudSpacePresented = true } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    LocalizedText("Cloud storage").driveFont(16, relativeTo: .subheadline, weight: .semibold)
                                    Spacer(minLength: 8)
                                    if !commerce.premium, let base = space.baseCapacityBytes, let total = space.capacityBytes, total > base {
                                        Text(verbatim: "+" + driveBytes(total - base))
                                            .driveFont(12, relativeTo: .caption, weight: .semibold)
                                            .foregroundStyle(.green).padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(Color.green.opacity(0.08), in: Capsule())
                                    }
                                    disclosureChevron
                                }
                                CloudSpaceUsageSummary(compact: true)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 84.67, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(PressStyle()).accessibilityElement(children: .combine)
                        Divider().overlay(GlamoStyle.line).padding(.horizontal, 12)
                        librarySummary
                    }
                    .padding(.vertical, 4).driveCard()
                    AccountSettingsSection(showActivity: showActivity, showShares: showShares, cacheMessage: $cacheMessage)
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 24 + bottomOverlayInset)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .driveScreenBackground()
        .modifier(ToastOverlay(message: $cacheMessage))
        .modifier(ToastOverlay(message: Binding(get: { copiedAccountID ? "Account ID copied" : nil },
                                                set: { copiedAccountID = $0 != nil })))
        .onDisappear { copiedAccountID = false }
        .onChange(of: api.session?.userId.value) { _, _ in copiedAccountID = false }
        .fullScreenCover(isPresented: $paywall) { MembershipView() }
        .driveDialog(isPresented: $cloudSpacePresented, bottom: true) { CloudSpaceNotice(insufficient: false) }
        .driveDialog(isPresented: $storagePresented, maxWidth: 455, bottom: true) { StorageManagementSheet() }
    }

    @ViewBuilder private var identity: some View {
        if let id = api.session?.userId.value, !id.isEmpty {
            Button {
                UIPasteboard.general.string = id
                copiedAccountID = true
            } label: {
                identityCard(accountID: id)
            }
            .buttonStyle(PressStyle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(LocalizedStringKey(copiedAccountID ? "Account ID copied" : "Copy account ID"))
            .accessibilityValue(Text(verbatim: id))
        } else {
            identityCard(accountID: nil)
        }
    }

    private func identityCard(accountID: String?) -> some View {
        let shape = RoundedRectangle(cornerRadius: DriveStyle.cardRadius)
        let name = Group {
            if let accountID { LocalizedText("User %@", accountID) }
            else { Text(verbatim: "Ecloud") }
        }
        .driveFont(16.32, relativeTo: .subheadline, weight: .bold)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        return HStack(spacing: 13) {
            DriveProfileAvatar(size: 54)
            VStack(alignment: .leading, spacing: 3) {
                name
                if let accountID {
                    HStack(spacing: 0) {
                        LocalizedText("ID · %@", accountID).fixedSize(horizontal: true, vertical: false)
                        if email.owner == api.session?.userId {
                            switch email.status {
                            case .linked(let address):
                                Text(verbatim: " · " + address).lineLimit(1).truncationMode(.middle).privacySensitive()
                            case .unlinked: LocalizedText(" · Guest")
                            default: EmptyView()
                            }
                        }
                    }.driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if accountID != nil { Glyph(symbol: .copy, size: 20, tint: DriveStyle.link).frame(width: 44, height: 44) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .foregroundStyle(DriveStyle.ink)
        .driveCard()
        .contentShape(shape)
    }

    private var librarySummary: some View {
        Button { storagePresented = true } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    LocalizedText("On this device").driveFont(16, relativeTo: .subheadline, weight: .semibold)
                    Spacer(minLength: 8)
                    disclosureChevron
                }
                DeviceUsageSummary()
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 83.33, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).accessibilityElement(children: .combine)
    }

    private var disclosureChevron: some View {
        Glyph(symbol: .back, size: 10, tint: DriveStyle.secondary)
            .rotationEffect(.degrees(180))
            .frame(width: 13, height: 20)
            .accessibilityHidden(true)
    }

    private var plusEntry: some View {
        let paid = commerce.hasPaidAccess
        let trial = commerce.premium && !paid
        let colors: [Color] = commerce.premium
            ? [Color(red: 13/255, green: 42/255, blue: 120/255), Color(red: 18/255, green: 70/255, blue: 184/255), Color(red: 28/255, green: 100/255, blue: 230/255)]
            : [Color(red: 0, green: 55/255, blue: 214/255), Color(red: 11/255, green: 92/255, blue: 1), Color(red: 47/255, green: 126/255, blue: 1)]
        let shape = RoundedRectangle(cornerRadius: 20, style: .circular)
        return Button { paywall = true } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Glyph(symbol: .crown, size: 14, tint: .white)
                            LocalizedText(trial ? "Plus Trial" : "Ecloud Plus")
                                .driveFont(13, relativeTo: .footnote, weight: .bold)
                        }
                        .padding(.vertical, 4).padding(.horizontal, 10)
                        .background(.white.opacity(0.14), in: Capsule())
                        if trial, let until = commerce.expiration {
                            TimelineView(.periodic(from: .now, by: 60)) { time in
                                let hours = max(1, Int(ceil(until.timeIntervalSince(time.date) / 3600)))
                                LocalizedText("1-day trial · %@h left", String(hours))
                                    .driveFont(18, relativeTo: .headline, weight: .bold)
                            }
                            LocalizedText("Subscribe anytime to keep uninterrupted access")
                                .driveFont(12, relativeTo: .caption)
                        } else {
                            LocalizedText(paid ? "Plus is active" : "10 TB vault, zero limits")
                                .driveFont(18, relativeTo: .headline, weight: .bold).tracking(-0.35)
                        }
                    }.frame(maxWidth: .infinity, minHeight: 51, alignment: .leading)
                    LocalizedText(paid ? "Manage" : trial ? "Keep Plus" : "Upgrade")
                        .driveFont(14, relativeTo: .subheadline, weight: .bold)
                        .foregroundStyle(Color(red: 0, green: 70/255, blue: 252/255))
                        .padding(.horizontal, 15).padding(.vertical, 7).frame(minHeight: 34)
                        .background(.white, in: Capsule()).multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.10), radius: 6, y: 3)
                }.multilineTextAlignment(.leading)
                HStack(spacing: 7) {
                    ForEach(["10 TB Cloud", "Faster transfers", "Ad-free"], id: \.self) { benefit in
                        LocalizedText(benefit).driveFont(12, relativeTo: .caption, weight: .semibold)
                            .lineLimit(1).minimumScaleFactor(0.72).padding(.horizontal, 5)
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
                            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.14), lineWidth: 0.6))
                    }
                }
            }
            .foregroundStyle(.white).padding(16).padding(.bottom, -1)
            .background {
                shape.fill(LinearGradient(colors: colors, startPoint: UnitPoint(x: 0.16, y: -0.43), endPoint: UnitPoint(x: 0.84, y: 1.43)))
                    .overlay(shape.fill(RadialGradient(colors: [.white.opacity(0.18), .clear], center: UnitPoint(x: 0.9, y: 0.21), startRadius: 0, endRadius: 68)))
                    .shadow(color: Color.blue.opacity(0.20), radius: 10, y: 7)
            }
            .contentShape(shape)
        }.buttonStyle(PressStyle()).accessibilityIdentifier("account.membership")
    }
}

struct DeviceUsageSummary: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var available: Int64?
    var body: some View {
        let files = library.movies.compactMap(\.byteCount)
        let copies = library.savedVideos.filter { $0.state == .ready }.compactMap(\.byteCount)
        let used = (files + copies).reduce(Int64.zero, +)
        VStack(alignment: .leading, spacing: 10) {
            if let available {
                LocalizedText("%@ used · %@ free", driveBytes(used), driveBytes(available))
                DriveMeter(value: Double(used) / max(1, Double(used) + Double(available)), thickness: 6)
            } else { Text(verbatim: driveBytes(used)) }
        }.driveFont(13, relativeTo: .footnote).monospacedDigit().foregroundStyle(DriveStyle.secondary)
        .task(id: used) {
            let root = library.storageRoot
            available = await Task.detached(priority: .utility) {
                try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            }.value
        }
    }
}

private struct StorageBreakdown: View {
    let used: Int64
    let total: Int64
    @EnvironmentObject private var capacity: CloudSpaceStore
    private let types: [FileScope] = [.videos, .photos]
    private let colors: [Color] = [DriveStyle.link, .teal, DriveStyle.secondary]
    private var parts: [Int64] {
        var result = Array(repeating: Int64(0), count: 3)
        var left = used
        for (file, bytes) in capacity.usageFiles {
            let n = types.firstIndex(of: file.scope) ?? 2
            guard bytes <= left else { return [0,0,used] }
            result[n] += bytes
            left -= bytes
        }
        result[2] += left
        return result
    }
    var body: some View {
        let sizes = parts
        VStack(alignment: .leading, spacing: 11) {
            GeometryReader { track in
                HStack(spacing: 0) {
                    ForEach(sizes.indices, id: \.self) { i in
                        colors[i].frame(width: track.size.width * CGFloat(sizes[i]) / CGFloat(max(total,used,1)))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveStyle.link.opacity(0.10)).clipShape(Capsule())
            }.frame(height: 7).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { legend(sizes) }.fixedSize()
                VStack(alignment: .leading, spacing: 6) { legend(sizes) }
            }
        }
    }

    private func legend(_ sizes: [Int64]) -> some View {
        ForEach(sizes.indices, id: \.self) { index in
            HStack(spacing: 4) {
                Circle().fill(colors[index]).frame(width: 7, height: 7)
                LocalizedText(index == 2 ? "Other" : types[index].rawValue)
                    .driveFont(12.16, relativeTo: .caption)
            }.frame(minHeight: 15.5)
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(verbatim: driveBytes(sizes[index])))
        }
    }
}

private struct CloudSpaceUsageSummary: View {
    var compact = false
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var api: APIClient
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 11) {
            if let usage = capacity.displayedUsage,
               capacity.capacityBytes == nil || (capacity.usedBytes == nil && capacity.refreshError != nil) {
                LocalizedText("Last confirmed usage: %@", driveBytes(usage))
                if let bytes = capacity.capacityBytes {
                    LocalizedText("Total cloud space: %@", bytes.formatted(.byteCount(style: .file).locale(locale)))
                }
            } else if let bytes = capacity.capacityBytes {
                let total = bytes.formatted(.byteCount(style: .file).locale(locale))
                if let used = capacity.displayedUsage {
                    let amount = used == 0 ? "0" : driveBytes(used)
                    if !compact, let remaining = capacity.remainingBytes {
                        HStack {
                            LocalizedText("%@ used", driveBytes(used)).driveFont(16, relativeTo: .body, weight: .bold).foregroundStyle(DriveStyle.ink)
                            Spacer(minLength: 4)
                            LocalizedText("%@ left of %@", driveBytes(remaining), total)
                                .driveFont(13, relativeTo: .footnote).multilineTextAlignment(.trailing)
                        }.frame(minHeight: 20.5)
                    } else { Text(verbatim: "\(amount) / \(total)") }
                    if bytes > 0 {
                        if compact {
                            DriveMeter(value: Double(used) / Double(bytes), thickness: 7)
                        } else {
                            StorageBreakdown(used: used, total: bytes)
                        }
                    }
                } else {
                    LocalizedText("Total cloud space: %@", total)
                    LocalizedText(capacity.isRefreshing ? "Calculating…" : capacity.refreshError ?? "Calculating…")
                }
            } else {
                LocalizedText(capacity.isRefreshing ? "Calculating…" : CloudSpaceError.missingPlan.localizedDescription)
            }
        }
        .driveFont(compact ? 13 : 14, relativeTo: .footnote).monospacedDigit().foregroundStyle(DriveStyle.secondary)
        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        .task(id: "\(capacity.owner?.value ?? "")-\(api.cloudDriveRevision)") {
            guard let owner = capacity.owner, api.session?.userId == owner else { return }
            try? await capacity.refresh(api: api, owner: owner)
        }
    }
}

struct CloudSpaceNotice: View {
    let insufficient: Bool
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var ads: RewardedAds
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var checkedPlanOwner: ServiceID?
    private var checkingPlan: Bool {
        !insufficient && checkedPlanOwner != api.session?.userId &&
            (!commerce.hasVerifiedRightsForCurrentAccount || capacity.capacityBytes == nil)
    }
    @State private var claimedGB: Int?
    private var awardedGB: Int? {
        guard let total = capacity.capacityBytes, let base = capacity.baseCapacityBytes, total > base else { return nil }
        return claimedGB
    }
    @State private var error: String?
    @State private var working = false
    @State private var pendingTask: Task<Void, Never>?
    @State private var paywall = false

    private var rewardKey: RewardedAds.AdPreloadKey? {
        guard capacity.canClaimReward else { return nil }
        return ads.rewardPreloadKey(for: .storage, commerce: commerce)
    }

    @State private var manage = false
    private var resetTime: String {
        capacity.nextReset.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }

    private var addedSpace: String? {
        guard let total = capacity.capacityBytes, let base = capacity.baseCapacityBytes, total > base else { return nil }
        return "+" + driveBytes(total - base)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: awardedGB != nil ? "Cloud space added" : insufficient ? "Not enough cloud space" : "Cloud storage", inset: false) {
                pendingTask?.cancel()
                dismiss()
            }.padding(.bottom, 5)
            if let awardedGB {
                Glyph(symbol: .check, size: 36, tint: .green).frame(maxWidth: .infinity)
                LocalizedText("+%@ GB of temporary space until %@.", awardedGB.formatted(.number.locale(locale)), resetTime)
                    .dialogMessageStyle()
                LocalizedText("Expiry won’t delete existing files.")
                    .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                    .frame(minHeight: 17.3)
                balance.padding(.vertical, 5.5)
                Button { dismiss() } label: { LocalizedText("OK") }.buttonStyle(DriveDialogButtonStyle(primary: true))
            } else {
                balance
                if !checkingPlan && !capacity.isRefreshing && (!commerce.hasVerifiedRightsForCurrentAccount
                    || capacity.capacityBytes == nil || capacity.refreshError != nil) {
                    Button { pendingTask = Task { await reload() } } label: { LocalizedText("Retry") }
                        .buttonStyle(DriveDialogButtonStyle()).disabled(working)
                }
                if let error { ErrorNote(message: error) }
                if commerce.hasVerifiedRightsForCurrentAccount && !commerce.hasVerifiedMembership {
                    if capacity.rewardGB > 0 || addedSpace != nil {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Group {
                                    if let addedSpace {
                                        Text(verbatim: L10n.text("Temporary space") + " · " + addedSpace)
                                            .foregroundStyle(Color(red: 0.01, green: 0.43, blue: 0.25))
                                    } else {
                                        LocalizedText("Temporary space · +%@ GB", capacity.rewardGB.formatted(.number.locale(locale)))
                                    }
                                }.driveFont(14.4, relativeTo: .subheadline, weight: .bold)
                                if capacity.rewardsExhausted {
                                    LocalizedText("Daily limit reached")
                                        .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                                        .accessibilityHint(Text(verbatim: String(format: L10n.text("Temporary space resets at %@."), resetTime)))
                                } else {
                                    LocalizedText("%@ left today · Existing files stay safe", capacity.remainingRewards.formatted(.number.locale(locale)))
                                        .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                                    LocalizedText("Temporary space resets at %@.", resetTime)
                                        .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                                }
                            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            if let rewardKey {
                                Button { pendingTask = Task { await watch() } } label: {
                                    Group {
                                        if working { ProgressView().tint(.white).accessibilityLabel("Loading…") }
                                        else { LocalizedText("Watch ad").driveFont(13, relativeTo: .caption, weight: .semibold) }
                                    }.padding(.horizontal, 11).frame(minHeight: 33)
                                        .foregroundStyle(.white).background(DriveStyle.link, in: Capsule()).frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }.buttonStyle(PressStyle()).disabled(working || ads.busy || ads.isPresenting)
                                    .accessibilityLabel(Text(verbatim: L10n.format("Watch an ad for %@ GB", [capacity.rewardGB.formatted(.number.locale(locale))])))
                                    .task(id: rewardKey) { await ads.prepareReward(for: rewardKey, commerce: commerce) }
                            } else if let addedSpace, !capacity.rewardsExhausted {
                                Text(verbatim: addedSpace).driveFont(13.76, relativeTo: .footnote, weight: .semibold)
                                    .foregroundStyle(DriveStyle.link).padding(.horizontal, 11)
                                    .frame(minHeight: 33).background(.white, in: Capsule())
                            }
                        }.padding(.horizontal, 12).padding(.vertical, 10)
                            .frame(minHeight: capacity.rewardsExhausted ? 58 : 93)
                            .background(DriveStyle.link.opacity(0.04), in: RoundedRectangle(cornerRadius: 13))
                            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(DriveStyle.link.opacity(0.12)))
                    }
                    if insufficient && rewardKey == nil && !capacity.rewardsExhausted {
                        LocalizedText("A storage reward is unavailable right now.")
                            .font(.glam(.footnote))
                    }
                    Button { paywall = true } label: { LocalizedText("Get Plus · Up to 10 TB") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(working)
                }
                if capacity.owner != nil {
                    Button { manage = true } label: { LocalizedText("Manage files") }
                        .buttonStyle(DriveDialogButtonStyle()).disabled(working)
                }
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .preference(key: DriveDialogBottom.self, value: awardedGB == nil ? nil : false)
        .task(id: api.session?.userId) {
            checkedPlanOwner = nil
            guard !insufficient, let owner = api.session?.userId else { return }
            if capacity.capacityBytes != nil, commerce.storageAccess != .unknown {
                await commerce.refreshCloudPolicy()
            }
            try? await capacity.ensurePlan(commerce: commerce, owner: owner)
            if !Task.isCancelled, owner == api.session?.userId { checkedPlanOwner = owner }
        }
        .onDisappear {
            if !ads.isPresenting { pendingTask?.cancel() }
        }
        .fullScreenCover(isPresented: $manage) {
            if let owner = capacity.owner { CloudFolderPage(node: nil, owner: owner) }
        }
        .fullScreenCover(isPresented: $paywall) {
            MembershipView(requiredBenefit: .storage)
        }
        .onChange(of: api.session?.userId) { previous, current in
            if previous != nil, previous != current { dismiss() }
        }
    }

    @ViewBuilder private var balance: some View {
        if checkingPlan {
            if let usage = capacity.displayedUsage {
                LocalizedText("Last confirmed usage: %@", driveBytes(usage))
                    .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            }
            LocalizedText("Calculating…").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
        } else {
            CloudSpaceUsageSummary(compact: awardedGB != nil)
        }
    }

    private func reload() async {
        guard !working else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            try await api.prepareVisitor()
            guard let owner = api.session?.userId else { throw GlamoError.unauthorized }
            try await capacity.refreshPlanAndUsage(commerce: commerce, owner: owner)
        } catch { self.error = error.localizedDescription }
    }

    private func watch() async {
        guard !working else { return }
        working = true
        error = nil
        defer { working = false }
        do { claimedGB = try await ads.watchForCloudSpace(commerce: commerce, capacity: capacity) }
        catch { self.error = error.localizedDescription }
    }
}

struct WatchLimitPrompt: View {
    @Binding var showingMembership: Bool
    @Environment(\.locale) private var locale
    var kind: AllowanceKind = .watch
    let finish: () -> Void
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var quota: QuotaStore
    @EnvironmentObject private var ads: RewardedAds
    @AccessibilityFocusState private var titleFocused: Bool
    @State private var rewardTask: Task<Void, Never>?
    @State private var requestedReward = false
    @State private var previousCompletion: UUID?

    private var eligibleForAd: Bool {
        quota.canRequestReward(for: kind, premium: commerce.premium)
    }
    private var rewardKey: RewardedAds.AdPreloadKey? {
        guard eligibleForAd else { return nil }
        return ads.rewardPreloadKey(for: .quota, commerce: commerce)
    }
    private var isLoadingAd: Bool { rewardTask != nil || ads.busy }
    private var actionsLocked: Bool { isLoadingAd || ads.isPresenting || ads.isPreparingAppOpen || showingMembership }
    private var bonus: LuckyRewardNotice? { requestedReward ? ads.luckyReward : nil }
    private var title: String {
        if bonus != nil { return "Bonus added" }
        if kind == .collect { return "Daily saving limit reached" }
        return quota.dailyAllowance(.watch) == nil ? "Playback unavailable" : "Daily preview limit reached"
    }

    var body: some View {
        DriveFloatingDialog { card }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
        .onAppear { titleFocused = true }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in quota.resetIfNeeded() }
        .onChange(of: ads.completedReward, initial: true) { _, completion in
            if requestedReward, let completion, completion != previousCompletion { close() }
        }
        .onChange(of: ads.busy) { _, busy in
            if requestedReward, !busy, !ads.isPresenting {
                rewardTask?.cancel()
                rewardTask = nil
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(title).font(.glam(.title2, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
            if let bonus {
                plusArtwork.frame(width: 114, height: 64)
                    .frame(maxWidth: .infinity).accessibilityHidden(true)
                caption("No ad is available right now. \(bonus.message)")
                ActionButton(title: "Done", action: close)
            } else {
                if let count = quota.dailyAllowance(kind) {
                    LocalizedText(kind == .watch ? "Daily previews: %@" : "Daily saves: %@", count.formatted(.number.locale(locale)))
                        .font(.glam(.subheadline))
                    LocalizedText("Resets %@ (local time)", QuotaStore.nextReset().formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)))
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                }
                choice("Get Plus", detail: "View plans", primary: true) { showingMembership = true }
                    .disabled(actionsLocked)
                    .accessibilityIdentifier("watchLimit.viewPlans")
                if eligibleForAd && (rewardKey != nil || isLoadingAd) {
                    choice(isLoadingAd ? "Loading ad…" : kind == .watch ? "Watch ad for views" : "Watch ad to save more",
                           detail: quota.rewardSummary(for: kind), primary: false, action: startAd)
                        .disabled(actionsLocked || commerce.busy || commerce.preparingPurchase)
                        .accessibilityIdentifier("watchLimit.watchAd")
                        .task(id: rewardKey) {
                            guard let rewardKey else { return }
                            await ads.prepareReward(for: rewardKey, commerce: commerce)
                        }
                }
                if requestedReward, !actionsLocked {
                    if let error = ads.error { ErrorNote(message: error) }
                    else if let message = ads.message { caption(message) }
                    else if eligibleForAd { caption("Rewards are unavailable.") }
                }
                Button(action: close) {
                    LocalizedText("Cancel").font(.glam(.subheadline, weight: .semibold))
                        .foregroundStyle(GlamoStyle.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(PressStyle()).disabled(ads.isPresenting || showingMembership)
            }
        }
        .padding(20).frame(maxWidth: 360)
        .foregroundStyle(GlamoStyle.ink)
    }

    private func choice(_ title: String, detail: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                LocalizedText(title).font(.glam(.subheadline, weight: .semibold))
                if !primary { LocalizedText(detail).font(.glam(.footnote)) }
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(GlamoActionStyle(primary: primary))
    }

    private func caption(_ key: String) -> some View {
        LocalizedText(key).font(.glam(.subheadline))
            .foregroundStyle(GlamoStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func startAd() {
        guard eligibleForAd, !actionsLocked, !commerce.busy, !commerce.preparingPurchase else { return }
        requestedReward = true
        previousCompletion = ads.completedReward
        ads.luckyReward = nil
        ads.error = nil
        ads.message = nil
        rewardTask = Task {
            if !commerce.hasVerifiedRightsForCurrentAccount || commerce.release == nil { await commerce.refresh() }
            guard !Task.isCancelled else { return }
            await ads.watch(commerce: commerce, quota: quota, kind: kind)
            if !Task.isCancelled { rewardTask = nil }
        }
    }

    private func close() {
        guard !ads.isPresenting, !showingMembership else { return }
        if let rewardTask {
            rewardTask.cancel()
            self.rewardTask = nil
            ads.cancelRewardLoading()
        }
        if requestedReward { ads.luckyReward = nil }
        finish()
    }
}

enum DailyOffer {
    static func claim(_ placement: String, owner: String) -> Bool {
        let defaults = UserDefaults.standard
        let key = "Ecloud.offer.\(placement).\(owner)"
        let today = Calendar.current.startOfDay(for: Date())
        if let date = defaults.object(forKey: key) as? Date, date >= today { return false }
        defaults.set(today, forKey: key)
        return true
    }
}

extension View {
    func interstitialGuide(isPresented: Binding<Bool>, ads: RewardedAds) -> some View {
        driveDialog(isPresented: isPresented, onDismiss: { ads.finishGuide() }) {
            PlusInvitation(title: "Enjoy Ecloud ad-free", message: "Remove ads and get up to 10 TB of cloud storage with Plus.", beforeAd: true)
        }
    }
}

struct PlusInvitation: View {
    let title: String
    let message: String
    var beforeAd = false
    var save: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var commerce: CommerceStore
    @State private var plans = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: title, inset: false) { dismiss() }.padding(.bottom, 5)
            LocalizedText(message).driveFont(16, relativeTo: .body).lineSpacing(3.5)
                .foregroundStyle(DriveStyle.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 45.8, alignment: .leading)
            Button { plans = true } label: { LocalizedText("Get Plus") }
                .buttonStyle(DriveDialogButtonStyle(primary: true))
            Button {
                save?()
                dismiss()
            } label: {
                LocalizedText(beforeAd ? "Continue with ad" : save == nil ? "Maybe Later" : "Save to Ecloud")
            }.buttonStyle(DriveDialogButtonStyle())
        }
        .padding(DriveStyle.dialogInset).foregroundStyle(DriveStyle.ink)
        .fullScreenCover(isPresented: $plans, onDismiss: { dismiss() }) {
            MembershipView(requiredBenefit: beforeAd ? .adFree : .preview)
        }
        .onChange(of: commerce.hasVerifiedMembership) { _, active in if active && !plans { dismiss() } }
    }
}

struct DriveIntroduction: View {
    let finish: () -> Void
    @State private var benefits = false
    @State private var plans = false
    @EnvironmentObject private var commerce: CommerceStore

    var body: some View {
        GeometryReader { geometry in
            let pane = drivePaneMargins(in: geometry, includesHorizontalFold: true)
            let height = max(0, geometry.size.height - pane.top - pane.bottom)
            let overlap = pane.bottom == 0 ? DriveStyle.bottomOverlap(geometry.safeAreaInsets.bottom, inset: 22) : 0
            ScrollView {
                VStack(spacing: 10) {
                    ZStack {
                        HStack(spacing: 6) {
                            ForEach([false, true], id: \.self) { value in
                                Capsule().fill(value == benefits ? DriveStyle.link : DriveStyle.link.opacity(0.2))
                                    .frame(width: value == benefits ? 22 : 6, height: 6)
                            }
                        }.driveAnimation(benefits, duration: 0.22).accessibilityLabel(benefits ? "2 / 2" : "1 / 2")
                        HStack {
                            if benefits { IconButton(symbol: .back, label: "Back", glass: true) { benefits = false } }
                            Spacer()
                            Button(action: finish) {
                                LocalizedText("Skip").font(.glam(.body, weight: .semibold)).foregroundStyle(DriveStyle.link)
                                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            }.buttonStyle(PressStyle())
                        }
                    }
                    Image(benefits ? "DriveVault" : "DriveIntro").resizable().scaledToFit()
                        .frame(height: min(182, height * 0.26))
                        .accessibilityHidden(true)
                    if benefits {
                        HStack(spacing: 6) {
                            Glyph(symbol: .crown, size: 15, tint: .white)
                            LocalizedText("Ecloud Plus").driveFont(13, relativeTo: .caption, weight: .bold)
                        }.foregroundStyle(.white).padding(.horizontal, 12).frame(minHeight: 28)
                            .background(Color.blue.gradient, in: Capsule())
                    }
                    VStack(spacing: 6) {
                        LocalizedText(benefits ? "More with Ecloud Plus" : "Your files, in one place")
                            .driveFont(26.88, relativeTo: .title, weight: .bold).accessibilityAddTraits(.isHeader)
                        LocalizedText(benefits ? "More storage, no ads, and instant previews." : "Save shared links, organize folders, and stream anywhere.")
                            .driveFont(14.88, relativeTo: .subheadline).lineSpacing(3.5).foregroundStyle(DriveStyle.secondary)
                    }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                    if benefits {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 230), spacing: 9)], spacing: 9) {
                            line(.driveFolder, "Up to 10 TB", "Room for every video and archive")
                            line(.adFree, "Ad-free", "No ads while watching")
                            line(.driveActivity, "Faster transfers", "Faster uploads and downloads")
                            line(.eye, "Instant preview", "Watch shared files before saving")
                        }
                    } else {
                        line(.link, "Save from links", "Paste a supported link to save files in seconds")
                        line(.driveFolder, "Organize effortlessly", "Create folders, move files in batches, and search")
                        line(.play, "Stream smoothly", "Watch videos, view photos, and listen offline")
                    }
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.top, DriveStyle.headerClearance(geometry) + 8)
                .padding(.bottom, 14).frame(maxWidth: 480).frame(maxWidth: .infinity)
            }.scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 8) {
                        if !commerce.hasVerifiedMembership {
                            Button {
                                if benefits { plans = true } else { benefits = true }
                            } label: { LocalizedText(benefits ? "Explore Plus" : "Continue") }
                            .buttonStyle(DrivePrimaryButtonStyle()).contentTransition(.identity)
                        }
                        if benefits || commerce.hasVerifiedMembership {
                            Button(action: finish) { LocalizedText(commerce.hasVerifiedMembership ? "Got it" : "Continue for free") }
                                .buttonStyle(DriveDialogButtonStyle())
                        }
                    }.fixedSize(horizontal: false, vertical: true).transaction { $0.animation = nil }
                    .padding(.horizontal, DriveStyle.pageInset)
                    .padding(.top, 10).padding(.bottom, max(0, 22 - geometry.safeAreaInsets.bottom))
                    .frame(maxWidth: 480).frame(maxWidth: .infinity).background(DriveStyle.background)
                }
                .padding(.bottom, -overlap).padding(pane)
        }
        .background(LinearGradient(colors: [DriveStyle.link.opacity(benefits ? 0.15 : 0.09), DriveStyle.background],
                                   startPoint: .top, endPoint: .center).ignoresSafeArea())
        .driveScreenBackground()
        .fullScreenCover(isPresented: $plans, onDismiss: {
            if commerce.hasVerifiedMembership { finish() }
        }) { MembershipView() }
    }

    private func line(_ icon: GlamoGlyph, _ key: String, _ detail: String) -> some View {
        let layout = benefits ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Glyph(symbol: icon, size: 17, tint: DriveStyle.link).frame(width: 36, height: 36)
                .background(DriveStyle.link.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 4) {
                LocalizedText(key).driveFont(benefits ? 15.04 : 15.2, relativeTo: .body, weight: .bold)
                LocalizedText(detail).driveFont(benefits ? 12.64 : 13.12, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
            }.fixedSize(horizontal: false, vertical: true)
        }.padding(benefits ? 12 : 14)
            .frame(maxWidth: .infinity, minHeight: benefits ? 123 : 80, alignment: .leading).driveCard(radius: 16)
    }
}
