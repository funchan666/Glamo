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
    private var canSubscribe: Bool { !commerce.hasPaidAccess && api.session != nil && selectedPlan != nil && !pricesPending && !interactionLocked }

    var body: some View {
        GeometryReader { container in
            let paneMargins = drivePaneMargins(in: container, includesHorizontalFold: true)
            let paneWidth = container.size.width - paneMargins.leading - paneMargins.trailing
            let paneHeight = container.size.height - paneMargins.top - paneMargins.bottom
            let wide = paneWidth >= 740 && !typeSize.isAccessibilitySize && !driveHasReservedRegion(container)
            let compact = verticalSizeClass == .compact || paneHeight < 680
            let pageWidth: CGFloat = wide ? 880 : 560
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: compact ? 12 : 24))
            let feedback = attemptedPurchaseAction ? (commerce.error ?? commerce.message) : nil
            VStack(spacing: 0) {
                closeButton
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DriveStyle.pageInset)
                    .padding(.top, compact ? 0 : 8)
                    .frame(maxWidth: pageWidth).frame(maxWidth: .infinity)
                    .background(DriveStyle.background, ignoresSafeAreaEdges: [.horizontal, .top])
                ScrollViewReader { scroll in
                    let footer = bottomBar(pageWidth: pageWidth, compact: paneHeight < 470 && paneWidth >= 300)
                    let scrollFooter = typeSize.isAccessibilitySize || paneHeight < 320
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: compact ? 12 : 24) {
                            membershipHeader
                            layout {
                                benefits.frame(maxWidth: wide ? 300 : .infinity, alignment: .leading)
                                offerContent(compact: compact)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                if !commerce.hasPaidAccess, !pricesPending, selectedPlan != nil { renewalDisclosure }
                                purchaseFeedback
                                    .id("membership.purchaseFeedback")
                                supportLinks
                            }
                            .padding(.horizontal, 2)
                        }
                        .padding(.horizontal, DriveStyle.pageInset)
                        .padding(.top, compact ? 2 : 24).padding(.bottom, 12)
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
        VStack(spacing: 6) {
            LocalizedText(focus.0).driveFont(28, relativeTo: .title, weight: .bold).accessibilityAddTraits(.isHeader)
            if !focus.1.isEmpty { LocalizedText(focus.1).font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary) }
        }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 0) {
            benefit("Up to 10 TB of cloud storage", symbol: .driveFolder)
            benefit("Ad-free", symbol: .adFree)
            benefit("Faster transfers with Plus", symbol: .driveActivity)
            benefit("Preview supported shared files before saving", symbol: .eye)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .driveCard()
    }

    private func benefit(_ title: String, symbol: GlamoGlyph) -> some View {
        HStack(spacing: 10) {
            Glyph(symbol: symbol, size: 17, tint: focus.2 == symbol ? DriveStyle.link : DriveStyle.ink)
                .frame(width: 22, height: 22)
            LocalizedText(title)
                .driveFont(14, relativeTo: .subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .frame(minHeight: 32)
        .padding(.horizontal,6)
        .background(focus.2 == symbol ? DriveStyle.link.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private func offerContent(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if commerce.premium {
                activeMembership
            }
            if !commerce.hasPaidAccess {
                if api.session == nil { ConnectionPanel() }
                if !pricesPending { planPicker(compact: compact) }
                if pricesPending {
                    VStack(spacing: 10) {
                        ForEach(0..<max(1, plans.count), id: \.self) { _ in
                            Color.secondary.opacity(0.08).frame(height: 68).clipShape(RoundedRectangle(cornerRadius: 18))
                        }
                    }.accessibilityHidden(true)
                    AccountLoadingIndicator(title: "Loading prices…")
                } else if plans.isEmpty || plans.contains(where: { appleProduct(for: $0) == nil }) {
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

    private var supportLinks: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                restoreLink
                PolicyLinks(compact: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                restoreLink
                PolicyLinks(compact: true)
            }
        }.frame(maxWidth: .infinity)
    }

    private var purchaseButtonTitle: String {
        if pricesPending { return "Loading prices…" }
        if commerce.preparingPurchase { return "Preparing subscription…" }
        if purchaseTask != nil { return "Waiting for Apple…" }
        if commerce.busy { return "Please wait…" }
        return commerce.premium && !commerce.hasPaidAccess ? "Subscribe" : "Upgrade Now"
    }

    private var activeMembership: some View {
        VStack(alignment: .leading, spacing: 8) {
            LocalizedText(commerce.hasPaidAccess ? "Plus is active" : "Email reward · Ecloud Plus")
                .font(.glam(.title3, weight: .semibold))
                .foregroundStyle(GlamoStyle.accent).accessibilityAddTraits(.isHeader)
            if let details = commerce.subscriptionDetails {
                LocalizedText(details.annual ? "Annual plan" : "Monthly plan").font(.glam(.headline))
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
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.paperMuted)
    }

    private func planPicker(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 24) {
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
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(price)/\(duration)")
                        .driveFont(18, relativeTo: .body, weight: .semibold)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    if plan.period == .year, let saving = annualSaving(product) {
                        LocalizedText("Save %@ vs. monthly", "\(saving)%").padding(.horizontal, 7).padding(.vertical, 4).background(DriveStyle.link.opacity(0.10), in: Capsule())
                            .font(.glam(.caption, weight: .semibold)).foregroundStyle(DriveStyle.link)
                    }
                    if plan.period == .year {
                        LocalizedText("About %@ per month", monthlyPrice(product))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    }
                    LocalizedText(billing)
                        .driveFont(12, relativeTo: .caption)
                        .foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Circle().strokeBorder(selected ? DriveStyle.accent : DriveStyle.secondary.opacity(0.55),
                                      lineWidth: selected ? 5 : 1)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .foregroundStyle(DriveStyle.ink)
            .glamoGlass(in: shape, tint: selected ? GlamoStyle.paperMuted : .white,
                        interactive: !interactionLocked)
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
        let layout = compact ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 16))
        return layout {
            if commerce.hasPaidAccess {
                Button { managingSubscriptions = true } label: {
                    LocalizedText("Manage subscription")
                }.buttonStyle(DrivePrimaryButtonStyle()).disabled(interactionLocked)
            } else {
                purchaseAction
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, compact ? 10 : 20).padding(.bottom, compact ? 6 : 10)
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
                .foregroundStyle(GlamoStyle.accent)
                .glamoGlass(in: Capsule(), tint: GlamoStyle.paper, interactive: !interactionLocked)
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
                .padding(.horizontal, DriveStyle.pageInset + 4)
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
                VStack(alignment: .leading, spacing: 14) {
                    identity
                    plusEntry
                    if email.owner == api.session?.userId, email.status == .unlinked {
                        Button { showEmail = true } label: {
                            HStack(spacing: 10) {
                                Glyph(symbol: .mail, size: 18, tint: DriveStyle.link)
                                LocalizedText("Guest account · Link email (optional)").font(.glam(.subheadline)).multilineTextAlignment(.leading)
                                Spacer()
                                disclosureChevron
                            }.padding(.horizontal, 14).frame(minHeight: 48)
                                .background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(PressStyle()).sheet(isPresented: $showEmail) { AccountEmailPage() }
                    }
                    VStack(spacing: 0) {
                        Button { cloudSpacePresented = true } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    LocalizedText("Cloud storage").driveFont(16, relativeTo: .subheadline, weight: .medium)
                                    Spacer(minLength: 8)
                                    disclosureChevron
                                }
                                CloudSpaceUsageSummary()
                            }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(PressStyle()).accessibilityElement(children: .combine)
                        Divider().overlay(GlamoStyle.line).padding(.horizontal, 16)
                        librarySummary
                    }
                    .driveCard()
                    AccountSettingsSection(showActivity: showActivity, showShares: showShares, cacheMessage: $cacheMessage)
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.top, 6).padding(.bottom, 24 + bottomOverlayInset)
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
        .driveDialog(isPresented: $cloudSpacePresented) { CloudSpaceNotice(insufficient: false) }
        .driveDialog(isPresented: $storagePresented, maxWidth: 460) { StorageManagementSheet() }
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
        .driveFont(16, relativeTo: .subheadline, weight: .medium)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        let badge = Text(verbatim: "Plus")
            .driveFont(10, relativeTo: .caption2, weight: .bold)
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(DriveStyle.accent, in: RoundedRectangle(cornerRadius: 3))
        return HStack(spacing: 16) {
            DriveProfileAvatar(size: 60)
            VStack(alignment: .leading, spacing: 3) {
                if commerce.premium {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            name
                            badge
                        }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) {
                            name
                            badge
                        }
                    }
                } else {
                    name
                }
                if let accountID {
                    LocalizedText("Account ID · %@", accountID)
                    .driveFont(12, relativeTo: .caption)
                    .foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if accountID != nil { Glyph(symbol: .copy, size: 22, tint: DriveStyle.link) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .foregroundStyle(DriveStyle.ink)
        .driveCard()
        .contentShape(shape)
    }

    private var librarySummary: some View {
        Button { storagePresented = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    LocalizedText("On this device").driveFont(16, relativeTo: .subheadline, weight: .medium)
                    Spacer(minLength: 8)
                    disclosureChevron
                }
                DeviceUsageSummary()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).accessibilityElement(children: .combine)
    }

    private var disclosureChevron: some View {
        Glyph(symbol: .back, size: 10, tint: DriveStyle.secondary)
            .rotationEffect(.degrees(180))
            .frame(width: 20, height: 24)
            .accessibilityHidden(true)
    }

    private var plusEntry: some View {
        let paid = commerce.hasPaidAccess
        return Button { paywall = true } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "Ecloud Plus").font(.glam(.title2, weight: .bold))
                    if !paid, commerce.premium, let until = commerce.expiration {
                        LocalizedText("Email reward · Ecloud Plus").font(.glam(.footnote))
                        Text(timerInterval: Date()...max(Date(), until), countsDown: true).monospacedDigit()
                    } else {
                        LocalizedText(paid ? "Plus is active" : "Up to 10 TB of cloud storage").font(.glam(.footnote))
                    }
                    LocalizedText(paid ? "View Plus details" : commerce.premium ? "Subscribe" : "Upgrade")
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(DriveStyle.link)
                        .padding(.horizontal, 16).padding(.vertical, 7).background(Color.white, in: Capsule())
                }.frame(maxWidth: .infinity, alignment: .leading)
                plusArtwork.frame(width: 84, height: 86)
            }.foregroundStyle(.white).multilineTextAlignment(.leading).padding(18)
                .background(LinearGradient(colors: paid ? [Color(red: 0.04, green: 0.12, blue: 0.34), DriveStyle.link] :
                    [Color(red: 0.02, green: 0.20, blue: 0.65), DriveStyle.link], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 22))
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
        VStack(alignment: .leading, spacing: 6) {
            if let available {
                LocalizedText("%@ used · %@ free", driveBytes(used), driveBytes(available))
                DriveMeter(value: Double(used) / max(1, Double(used) + Double(available)), thickness: 6)
            } else { Text(verbatim: driveBytes(used)) }
        }.driveFont(14, relativeTo: .footnote).monospacedDigit().foregroundStyle(DriveStyle.secondary)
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
    private let types: [FileScope] = [.videos, .photos, .audio, .docs]
    private let colors: [Color] = [DriveStyle.link, .teal, .orange, .indigo, DriveStyle.secondary]
    private var parts: [Int64] {
        var result = Array(repeating: Int64(0), count: 5)
        var left = used
        for (file, bytes) in capacity.usageFiles {
            let n = types.firstIndex(of: file.scope) ?? 4
            guard bytes <= left else { return [0,0,0,0,used] }
            result[n] += bytes
            left -= bytes
        }
        result[4] += left
        return result
    }
    var body: some View {
        let sizes = parts
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { track in
                HStack(spacing: 0) {
                    ForEach(sizes.indices, id: \.self) { i in
                        colors[i].frame(width: track.size.width * CGFloat(sizes[i]) / CGFloat(max(total,used,1)))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveStyle.link.opacity(0.10)).clipShape(Capsule())
            }.frame(height: 7).accessibilityHidden(true)
            if used > 0 {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 122), alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(sizes.indices, id: \.self) { index in
                        if sizes[index] > 0 {
                            HStack(spacing: 5) {
                                Circle().fill(colors[index]).frame(width: 7, height: 7)
                                LocalizedText(index == 4 ? "Other" : types[index].rawValue)
                                Text(verbatim: driveBytes(sizes[index]))
                            }.font(.glam(.caption))
                        }
                    }
                }
            }
        }
    }
}

private struct CloudSpaceUsageSummary: View {
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var api: APIClient
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                    Text(verbatim: "\(amount) / \(total)")
                    if bytes > 0 {
                        StorageBreakdown(used: used, total: bytes)
                    if let base = capacity.baseCapacityBytes, base < bytes {
                            Text(verbatim: driveBytes(base) + " + " + driveBytes(bytes - base))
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
        .driveFont(14, relativeTo: .footnote).monospacedDigit().foregroundStyle(DriveStyle.secondary)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                LocalizedText(awardedGB != nil ? "Cloud space added" : insufficient ? "Not enough cloud space" : "Cloud storage")
                    .driveFont(20, relativeTo: .headline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if awardedGB == nil {
                    ModalCloseButton {
                        pendingTask?.cancel()
                        dismiss()
                    }
                }
            }
            if let awardedGB {
                Glyph(symbol: .check, size: 32, tint: .green).frame(maxWidth: .infinity)
                LocalizedText("%@ GB added until %@.", awardedGB.formatted(.number.locale(locale)), resetTime)
                    .driveFont(16, relativeTo: .body)
                balance
                LocalizedText("When temporary space expires, existing files are not deleted. Free up space to add new files.")
                    .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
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
                    if let base = capacity.baseGB {
                        LocalizedText("Free plan · %@ GB", base.formatted(.number.locale(locale)))
                            .driveFont(14, relativeTo: .footnote, weight: .medium)
                    }
                    if capacity.rewardGB > 0 {
                        LocalizedText("Rewards left today: %@ · %@ GB each",
                                      capacity.remainingRewards.formatted(.number.locale(locale)),
                                      capacity.rewardGB.formatted(.number.locale(locale)))
                            .driveFont(14, relativeTo: .footnote, weight: .medium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let base = capacity.baseCapacityBytes, let total = capacity.capacityBytes, total > base {
                        LocalizedText("When temporary space expires, existing files are not deleted. Free up space to add new files.")
                            .font(.glam(.footnote)).padding(10).background(Color.teal.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                        LocalizedText("Temporary space resets at %@.", resetTime)
                            .driveFont(14, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                    }
                    if insufficient && rewardKey == nil {
                        LocalizedText(capacity.rewardsExhausted
                                      ? "No more space rewards today." : "A storage reward is unavailable right now.")
                            .font(.glam(.footnote))
                    }
                    Button { paywall = true } label: { LocalizedText("Get Plus · Up to 10 TB") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(working)
                    if let rewardKey {
                        Button { pendingTask = Task { await watch() } } label: {
                            if working { ProgressView().accessibilityLabel("Loading…") }
                            else { LocalizedText("Watch an ad for %@ GB", capacity.rewardGB.formatted(.number.locale(locale))) }
                        }
                        .buttonStyle(DriveDialogButtonStyle()).disabled(working || ads.busy || ads.isPresenting)
                        .task(id: rewardKey) {
                            await ads.prepareReward(for: rewardKey, commerce: commerce)
                        }
                    }
                }
                if capacity.owner != nil {
                    Button { manage = true } label: { LocalizedText("Manage files") }
                        .buttonStyle(DriveDialogButtonStyle()).disabled(working)
                }
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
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
            CloudSpaceUsageSummary()
        }
        if let total = capacity.capacityBytes, let available = capacity.remainingBytes {
            LocalizedText("%@ available of %@", driveBytes(available),
                          total.formatted(.byteCount(style: .file).locale(locale)))
                .driveFont(14, relativeTo: .footnote).monospacedDigit().foregroundStyle(DriveStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var commerce: CommerceStore
    @State private var plans = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(title).font(.glam(.title2, weight: .semibold)).accessibilityAddTraits(.isHeader)
            LocalizedText(message).font(.glam(.body)).foregroundStyle(DriveStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button { plans = true } label: { LocalizedText("Get Plus") }.buttonStyle(DriveDialogButtonStyle(primary: true))
            Button { dismiss() } label: { LocalizedText(beforeAd ? "Continue with ad" : "Maybe Later") }.buttonStyle(DriveDialogButtonStyle())
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .fullScreenCover(isPresented: $plans, onDismiss: { dismiss() }) {
            MembershipView(requiredBenefit: .adFree)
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
            ScrollView {
                VStack(spacing: 16) {
                    HStack {
                        if benefits { IconButton(symbol: .back, label: "Back", glass: true) { benefits = false } }
                        Spacer()
                        HStack(spacing: 5) {
                            ForEach([false, true], id: \.self) { value in
                                Capsule().fill(value == benefits ? DriveStyle.link : DriveStyle.link.opacity(0.16))
                                    .frame(width: value == benefits ? 22 : 7, height: 7)
                            }
                        }
                        .driveAnimation(benefits, duration: 0.22)
                        .accessibilityLabel(benefits ? "2 / 2" : "1 / 2")
                    }
                    Spacer(minLength: 0)
                    ZStack {
                        Image(benefits ? "DrivePlusArtwork" : "DriveCloudArtwork").resizable().scaledToFit()
                            .id(benefits)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                    .frame(height: min(184, height * (benefits ? 0.19 : 0.23)))
                    .driveAnimation(benefits, duration: 0.24)
                    .accessibilityHidden(true)
                    LocalizedText(benefits ? "Ecloud Plus" : "Ecloud")
                        .driveFont(32, relativeTo: .largeTitle, weight: .bold).accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 10) {
                        if benefits {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 122))], alignment: .leading, spacing: 16) {
                        line(.driveFolder, "Up to 10 TB")
                            line(.driveActivity, "Faster transfers")
                            line(.eye, "Shared previews")
                            line(.adFree, "Ad-free")
                            }
                    } else {
                            line(.link, "Save files here from a shared link.")
                            line(.search, "Search your files")
                            line(.driveRecent, "Continue from where you stopped.")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 0)
                    VStack(spacing: 10) {
                        if !commerce.hasVerifiedMembership {
                            ActionButton(title: benefits ? "Get Plus" : "Next") {
                                if benefits { plans = true } else { benefits = true }
                            }
                            .contentTransition(.identity)
                        }
                        Button(action: finish) {
                            LocalizedText(commerce.hasVerifiedMembership ? "Got it" : benefits ? "Use for free" : "Skip")
                                .foregroundStyle(DriveStyle.secondary).frame(minHeight: 44)
                        }.buttonStyle(PressStyle())
                    }
                }.padding(22).frame(maxWidth: 480, minHeight: height).frame(maxWidth: .infinity)
            }.scrollBounceBehavior(.basedOnSize).padding(pane)
        }
        .driveScreenBackground()
        .fullScreenCover(isPresented: $plans, onDismiss: {
            if commerce.hasVerifiedMembership { finish() }
        }) { MembershipView() }
    }

    private func line(_ icon: GlamoGlyph, _ key: String) -> some View {
        let layout = benefits ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Glyph(symbol: icon, size: 20, tint: DriveStyle.link).frame(width: 26)
            LocalizedText(key).font(.glam(.subheadline, weight: .medium)).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: benefits ? 82 : 58, alignment: .leading)
            .driveCard(radius: 16)
    }
}
