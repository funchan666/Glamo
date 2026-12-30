import SwiftUI
import WebKit
import StoreKit

@MainActor
final class AccountAccessFlow: ObservableObject {
    @Published private(set) var busyMessage: String?
    var isBusy: Bool { busyMessage != nil }

    func perform(_ message: String, operation: () async throws -> Void) async throws {
        guard !isBusy else { throw CancellationError() }
        busyMessage = message
        defer { busyMessage = nil }
        await Task.yield()
        try await operation()
    }
}

struct AccountLoadingIndicator: View {
    let title: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        VStack(spacing: 20) {
            Image("GlamoLoadingMark").resizable().scaledToFill()
                .frame(width: 48, height: 6).clipped()
                .phaseAnimator([false, true]) { content, dimmed in
                    content.opacity(reduceMotion || scenePhase != .active ? 1 : (dimmed ? 0.3 : 1))
                } animation: { _ in
                    reduceMotion || scenePhase != .active ? nil : .easeInOut(duration: 0.6)
                }
                .accessibilityHidden(true)
            LocalizedText(title).font(.glam(.subheadline, weight: .semibold)).multilineTextAlignment(.center)
        }.padding(22).frame(maxWidth: 250)
            .foregroundStyle(GlamoStyle.ink)
            .glamoCard(radius: 22, fill: GlamoStyle.paper)
            .accessibilityElement(children: .combine)
    }
}

struct AccountBusyModifier: ViewModifier {
    @EnvironmentObject private var accountAccess: AccountAccessFlow
    func body(content: Content) -> some View {
        content.allowsHitTesting(!accountAccess.isBusy)
            .accessibilityHidden(accountAccess.isBusy)
            .overlay {
                if let message = accountAccess.busyMessage {
                    ZStack {
                        Color.black.opacity(0.42).ignoresSafeArea(.container, edges: .all)
                        AccountLoadingIndicator(title: message).padding(24)
                    }.accessibilityAddTraits(.isModal)
                }
            }
    }
}

struct AccountDecisionDialog: View {
    let title: String
    let message: String
    let confirmTitle: String
    var showsPolicies = false
    var destructive = false
    var cancel: (() -> Void)? = nil
    let confirm: () -> Void
    @AccessibilityFocusState private var titleFocused: Bool
    var body: some View {
        DriveFloatingDialog {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    LocalizedText(title).driveFont(20, relativeTo: .headline, weight: .semibold)
                        .foregroundStyle(DriveStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
                    LocalizedText(message).driveFont(14, relativeTo: .subheadline)
                        .foregroundStyle(DriveStyle.secondary).fixedSize(horizontal: false, vertical: true)
                    if showsPolicies { PolicyLinks() }
                }
                .padding(.horizontal, 16)
                DriveDialogActions {
                    if let cancel {
                        Button(action: cancel) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    }
                    Button(action: confirm) { LocalizedText(confirmTitle) }
                        .buttonStyle(DriveDialogButtonStyle(primary: !destructive, destructive: destructive))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 18)
        }
        .interactiveDismissDisabled()
        .onAppear { titleFocused = true }
    }

}

struct PolicyDocument: Identifiable {
    let title: String
    let url: URL
    var id: String { url.absoluteString }
}

struct PolicyLinks: View {
    var compact = false
    @EnvironmentObject private var api: APIClient
    @State private var document: PolicyDocument?
    var body: some View {
        Group {
            if compact { linkLayout.buttonStyle(PressStyle()) }
            else { linkLayout.buttonStyle(CompactActionStyle()) }
        }.fullScreenCover(item: $document) { PolicyBrowser(document: $0) }
    }
    private var linkLayout: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: compact ? 16 : 10) { links }
            VStack(alignment: .leading, spacing: compact ? 0 : 10) { links }
        }.font(.glam(.footnote, weight: .medium)).foregroundStyle(GlamoStyle.accent)
    }
    @ViewBuilder private var links: some View {
        if let url = api.configuration.termsURL {
            Button("Terms of Use") { document = PolicyDocument(title: "Terms of Use", url: url) }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44)
        }
        if let url = api.configuration.privacyURL {
            Button("Privacy Policy") { document = PolicyDocument(title: "Privacy Policy", url: url) }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44)
        }
    }
}

@MainActor
final class PolicyBrowserState: ObservableObject {
    @Published var loading = true
    @Published var error: String?
    @Published var requestID = 0
    @Published var canGoBack = false
    @Published var currentURL: URL?
    var retryURL: URL?
    weak var webView: WKWebView?
    func retry() { error = nil; loading = true; requestID += 1 }
    func goBack() { webView?.goBack() }
}

struct AppNavigationHeader: View {
    let title: String
    var subtitle: String? = nil
    let back: () -> Void

    var body: some View {
        HStack {
            IconButton(symbol: .back, label: "Back", glass: true, glyphSize: 15, action: back)
            VStack(spacing: 2) {
                LocalizedText(title).driveFont(18, relativeTo: .headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle { Text(verbatim: subtitle).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary) }
            }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
    }
}

private struct AccountSettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                AppNavigationHeader(title: title) { dismiss() }
                ScrollView {
                    content().padding(20).frame(maxWidth: 560).frame(maxWidth: .infinity).padding(.bottom, 28)
                }.scrollBounceBehavior(.basedOnSize)
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.driveScreenBackground().presentationDragIndicator(.visible)
    }
}

struct AccountEmailPage: View {
    var invitation: EmailInvite? = nil
    var body: some View {
        FittedSheet { EmailAccountSheet(invitation: invitation) }
    }
}

struct PolicyBrowser: View {
    let document: PolicyDocument
    var webSearch = false
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = PolicyBrowserState()
    @EnvironmentObject private var api: APIClient

    private var pageURL: URL {
        let url = document.url
        guard !webSearch, url == api.configuration.termsURL || url == api.configuration.privacyURL,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var query = components.queryItems ?? []
        if !query.contains(where: { $0.name == "embed" }) {
            query.append(URLQueryItem(name: "embed", value: "1"))
            components.queryItems = query
        }
        return components.url ?? url
    }

    var body: some View {
        VStack(spacing: 0) {
            if webSearch {
                SheetHeading { dismiss() }
            } else {
                AppNavigationHeader(title: document.title) {
                    if state.canGoBack { state.goBack() } else { dismiss() }
                }
            }
            if webSearch {
                HStack(spacing: 12) {
                    IconButton(symbol: .back, label: "Back") { state.goBack() }
                        .disabled(!state.canGoBack)
                    DriveInlineTitle(text: state.currentURL?.host ?? document.url.host ?? "")
                        .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.trailing, 14)
                .glamoGlass(in: Capsule(), tint: GlamoStyle.surface)
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            ZStack {
                PolicyWebView(url: pageURL, state: state, webSearch: webSearch)
                    .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                    .accessibilityHidden(state.loading || state.error != nil)
                if let error = state.error {
                    GlamoStyle.background.ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                    ScrollView {
                        MessagePanel(title: "Couldn’t open this page", message: error,
                                     actionTitle: "Try again", action: { state.retry() }).padding(24)
                    }
                } else if state.loading {
                    GlamoStyle.background.ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                    AccountLoadingIndicator(title: webSearch ? "Opening page…" : "Opening document…").padding(24)
                }
            }
        }.glamoScreenBackground()
    }
}

struct PolicyWebView: UIViewRepresentable {
    let url: URL
    @ObservedObject var state: PolicyBrowserState
    var webSearch = false
    func makeCoordinator() -> Coordinator { Coordinator(state: state, webSearch: webSearch) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if !webSearch, URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "embed", value: "1")) == true {
            let style = """
            if (location.hostname === "www.ecloud.website" && ["/terms.html", "/privacy.html"].includes(location.pathname)
                && new URLSearchParams(location.search).get("embed") === "1") {
                const css = document.createElement("style")
                css.textContent = `
                    h1, h2 { letter-spacing: normal !important; overflow-wrap: anywhere; }
                    h1 { font-size: 1.85rem !important; line-height: 1.2 !important; }
                    body { background: white !important; }
                `
                document.head.appendChild(css)
                const links = [...document.querySelectorAll("a[href]")]
                const home = links.find(link => link.textContent.includes("Back to Ecloud"))
                const bar = home?.parentElement
                if (bar && bar.querySelectorAll("a").length === 2 && !bar.querySelector("main, h1, p, article")) {
                    bar.hidden = true
                    bar.style.display = "none"
                }
            }
            """
            configuration.userContentController.addUserScript(WKUserScript(source: style, injectionTime: .atDocumentEnd,
                                                                            forMainFrameOnly: true, in: .defaultClient))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.allowsLinkPreview = !webSearch
        view.isOpaque = false
        view.scrollView.contentInsetAdjustmentBehavior = .automatic
        view.scrollView.automaticallyAdjustsScrollIndicatorInsets = true
        state.webView = view
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.requestID != state.requestID else { return }
        context.coordinator.requestID = state.requestID
        context.coordinator.load(URLRequest(url: state.retryURL ?? url, timeoutInterval: 30), in: view)
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        coordinator.state.webView = nil
    }
    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let state: PolicyBrowserState
        let webSearch: Bool
        var requestID: Int?
        private var appNavigationURL: URL?
        init(state: PolicyBrowserState, webSearch: Bool) { self.state = state; self.webSearch = webSearch }
        func load(_ request: URLRequest, in webView: WKWebView) {
            appNavigationURL = request.url
            state.retryURL = request.url
            webView.load(request)
        }
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            state.loading = true
            state.error = nil
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            state.currentURL = webView.url
            state.canGoBack = webView.canGoBack
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            state.loading = false
            state.currentURL = webView.url
            state.canGoBack = webView.canGoBack
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            state.loading = false
            state.error = "The document was interrupted. Please try again."
        }
        private func fail(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            state.loading = false
            state.error = "Check your connection and try again."
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
            if !webSearch, url.scheme == "mailto", navigationAction.navigationType == .linkActivated {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            } else if url.scheme == "https" || (webSearch && url.scheme == "http") || url.absoluteString == "about:blank" {
                if navigationAction.targetFrame?.isMainFrame != false { state.retryURL = url }
                if webSearch, navigationAction.targetFrame?.isMainFrame != false {
                    if navigationAction.navigationType == .backForward ||
                        (navigationAction.targetFrame != nil && appNavigationURL == url) {
                        appNavigationURL = nil
                        decisionHandler(.allow)
                    } else {
                        decisionHandler(.cancel)
                        load(navigationAction.request, in: webView)
                    }
                    return
                }
                if navigationAction.targetFrame == nil {
                    webView.load(navigationAction.request)
                    decisionHandler(.cancel)
                } else { decisionHandler(.allow) }
            } else { decisionHandler(.cancel) }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame,
               let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
                state.loading = false
                state.error = "This document is temporarily unavailable. Please try again."
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }
    }
}

struct AccountSettingsSection: View {
    let showActivity: () -> Void
    let showShares: () -> Void
    @Environment(\.locale) private var locale
    @State private var helpPresented = false
    @State private var agreementsPresented = false
    @State private var deletingOwner: String?
    @State private var cacheBytes: Int64 = 0
    @State private var confirmCache = false
    @State private var clearingCache = false
    @Binding var cacheMessage: String?
    @AppStorage(AppLanguage.preferenceKey) private var languageCode = AppLanguage.systemSelection
    @State private var languagePicker = false
    @State private var playbackSettings = false
    @State private var cacheError: String?
    @State private var cacheRequestID = UUID()
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var accountAccess: AccountAccessFlow
    private var unavailable: Bool { accountAccess.isBusy || commerce.busy || commerce.preparingPurchase || ads.busy || ads.isPreparingAppOpen || ads.isPresenting }
    private var hasAgreements: Bool {
        api.configuration.privacyURL != nil || api.configuration.termsURL != nil || ads.privacyOptionsRequired
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                Button(action: showActivity) {
                    AccountMenuRow(title: "Transfers", detail: library.importingVideo ? "Importing videos…" : nil,
                                   symbol: .driveActivity,
                                   tint: Color(red: 0.08, green: 0.79, blue: 0.91))
                }.accessibilityIdentifier("account.transfers")
                rowDivider
                Button(action: showShares) { AccountMenuRow(title: "My shares", symbol: .driveShare) }
                rowDivider
                AccountEmailEntry().disabled(unavailable || clearingCache)
            }.padding(.vertical, 4).driveCard(radius: 18)
            VStack(spacing: 0) {
                Button { confirmCache = true } label: {
                    AccountMenuRow(title: clearingCache ? "Clearing cache…" : "Clear cache",
                                   detail: driveBytes(cacheBytes), symbol: .clean)
                }
                .disabled(clearingCache || unavailable || library.importingVideo)
                .accessibilityIdentifier("account.clearCache")
                rowDivider
                Button { languagePicker = true } label: {
                    AccountMenuRow(title: "App language", detail: AppLanguage(rawValue: languageCode)?.nativeName ?? "Follow system",
                                   symbol: .globe)
                }.accessibilityIdentifier("account.language")
                Divider().overlay(DriveStyle.separator).padding(.leading, 60).padding(.trailing, 16)
                Button { playbackSettings = true } label: {
                    AccountMenuRow(title: "Playback settings", symbol: .speed)
                }
            }.padding(.vertical, 4).driveCard(radius: 18)
            VStack(spacing: 0) {
                Button { helpPresented = true } label: {
                    AccountMenuRow(title: "Help & feedback", symbol: .help,
                                   tint: Color(red: 0.17, green: 0.78, blue: 0.34))
                }.accessibilityIdentifier("account.help")
                rowDivider
                Button { agreementsPresented = true } label: {
                    AccountMenuRow(title: "User Agreement", symbol: .legal,
                                   tint: Color(red: 0.96, green: 0.31, blue: 0.33))
                }
                .disabled(!hasAgreements)
                .accessibilityIdentifier("account.agreements")
            }.padding(.vertical, 4).driveCard(radius: 18)
            if let owner = api.session?.userId.value {
                    Button { deletingOwner = owner } label: {
                        AccountMenuRow(title: "Delete account", symbol: .trash, tint: GlamoStyle.danger)
                    }
                    .disabled(unavailable || clearingCache)
                    .accessibilityIdentifier("account.delete").padding(.vertical, 4).driveCard(radius: 18)
            }
            if let cacheError { ErrorNote(message: cacheError) }
        }
        .buttonStyle(PressStyle())
        .task { await refreshCache() }
        .driveDialog(isPresented: $confirmCache) {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeading(title: "Clear cache", inset: false) { confirmCache = false }
                LocalizedText("Only temporary data will be cleared. Your cloud and device files will stay in place.")
                DriveDialogActions {
                    Button { confirmCache = false } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button { confirmCache = false; Task { await clearCache() } } label: { LocalizedText("Clear cache") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }.padding(20)
        }
        .driveDialog(isPresented: Binding(get: { deletingOwner != nil }, set: { if !$0 { deletingOwner = nil } })) {
            if let deletingOwner { DeleteAccountDialog(owner: ServiceID(deletingOwner)) }
        }
        .sheet(isPresented: $languagePicker) { AccountSettingsPage(title: "Choose your language") { LanguagePicker() } }
        .sheet(isPresented: $playbackSettings) { AccountSettingsPage(title: "Playback settings") { PlaybackSettingsSheet() } }
        .sheet(isPresented: $helpPresented) { AccountSettingsPage(title: "Help & feedback") { AccountHelpView() } }
        .sheet(isPresented: $agreementsPresented) { AccountSettingsPage(title: "User Agreement") { AccountAgreementView() } }
    }

    private func refreshCache() async {
        let request = UUID()
        cacheRequestID = request
        do {
            let scan = try await Task.detached(priority: .utility) { try ProfileCache.scan() }.value
            guard !Task.isCancelled, cacheRequestID == request else { return }
            cacheBytes = scan.bytes
        } catch {
            if cacheRequestID == request { cacheError = error.localizedDescription }
        }
    }

    private func clearCache() async {
        guard !clearingCache, !unavailable, !library.importingVideo else { return }
        clearingCache = true
        cacheMessage = nil
        cacheError = nil
        defer { clearingCache = false }
        cacheRequestID = UUID()
        URLCache.shared.removeAllCachedResponses()
        do {
            try await Task.detached(priority: .utility) { try ProfileCache.clearExpiredCopies() }.value
            await refreshCache()
            if cacheError == nil { cacheMessage = "Cache cleared" }
        } catch {
            await refreshCache()
            cacheError = error.localizedDescription
        }
    }

    private var rowDivider: some View {
        Divider().overlay(GlamoStyle.line).padding(.leading, 64).padding(.trailing, 16)
    }
}

struct NewVisitorButton: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 10) {
            Image("DriveAllClearArtwork").resizable().scaledToFit()
                .frame(width: 132, height: 108).accessibilityHidden(true)
            LocalizedText("Account deleted").font(.glam(.title2, weight: .semibold)).padding(.bottom, 12)
            if let error { ErrorNote(message: error) }
            ActionButton(title: "Create a new guest account", busy: working) {
                guard !working, api.needsNewVisitor, api.session == nil else { return }
                working = true
                error = nil
                Task {
                    defer { working = false }
                    do {
                        try commerce.finishDeletionCleanup(library: library)
                        try await api.signIn(createNew: true)
                    } catch { self.error = UserFacingErrorMapper.message(error) }
                }
            }
        }
    }
}

private struct DeleteAccountDialog: View {
    @State private var understood = false
    let owner: ServiceID
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var access: AccountAccessFlow
    @State private var managing = false
    @State private var working = false
    @State private var error: String?
    @State private var pendingOrders: Set<PendingPurchase> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText("Delete account?").font(.glam(.title2, weight: .semibold)).accessibilityAddTraits(.isHeader)
            LocalizedText("Account ID · %@", owner.value).font(.glam(.footnote)).privacySensitive()
            if pendingOrders.isEmpty {
                LocalizedText("You’ll lose access to this account. If you want to delete cloud files or stop sharing, do so first.")
            } else {
                LocalizedText("A purchase is pending. If you delete now, use Restore purchases with the same Apple Account once the purchase is complete.")
            }
            LocalizedText("Apple subscriptions continue until you cancel them.")
            Button { managing = true } label: { LocalizedText("Manage subscription") }
                .buttonStyle(DriveDialogButtonStyle())
            if let error { ErrorNote(message: error) }
            if api.needsNewVisitor {
                Button { dismiss() } label: { LocalizedText("OK") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
            } else {
                VStack(spacing: 8) {
                    Button { understood.toggle() } label: {
                        HStack(spacing: 10) {
                            PickMark(checked: understood)
                            LocalizedText("I understand that account deletion is permanent.").multilineTextAlignment(.leading)
                        }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityAddTraits(understood ? .isSelected : [])
                    Button(action: delete) {
                        if working { ProgressView() } else { LocalizedText("Delete account") }
                    }.buttonStyle(DriveDialogButtonStyle(destructive: true)).disabled(!understood)
                    Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                }
            }
        }
        .font(.glam(.subheadline)).foregroundStyle(DriveStyle.ink)
        .fixedSize(horizontal: false, vertical: true).padding(20)
        .disabled(working).interactiveDismissDisabled(working)
        .manageSubscriptionsSheet(isPresented: $managing)
        .onChange(of: api.session?.userId) { _, id in if !working && id != owner { dismiss() } }
    }

    private func delete() {
        guard understood, !working, api.session?.userId == owner else { return }
        guard !commerce.busy, !commerce.preparingPurchase else {
            error = "A previous purchase is still pending. Wait for it to finish."
            return
        }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await access.perform("Delete account") {
                    try await commerce.deleteAccount(owner: owner, library: library, acknowledged: pendingOrders)
                }
                dismiss()
            } catch DeletionPurchaseIssue.pending(let orders) {
                pendingOrders = orders
            } catch DeletionPurchaseIssue.processing {
                self.error = "A previous purchase is still pending. Wait for it to finish."
            } catch DeletionPurchaseIssue.unavailable {
                self.error = "Purchase recovery storage is unavailable. Purchases are paused to protect existing orders."
            } catch {
                self.error = api.needsNewVisitor
                    ? "Account deleted. Local cleanup will resume before you create a new account."
                    : "Account deletion could not be confirmed. Please try again."
            }
        }
    }
}

private struct AccountAgreementView: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var accountAccess: AccountAccessFlow
    @State private var document: PolicyDocument?
    private var unavailable: Bool { accountAccess.isBusy || commerce.busy || commerce.preparingPurchase || ads.busy || ads.isPreparingAppOpen || ads.isPresenting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) { policyRows }
                .disabled(unavailable)
            if let error = ads.error { ErrorNote(message: error) }
        }
        .buttonStyle(PressStyle())
        .foregroundStyle(DriveStyle.ink)
        .fullScreenCover(item: $document) { PolicyBrowser(document: $0) }
    }

    @ViewBuilder private var policyRows: some View {
        if let url = api.configuration.privacyURL {
            Button { document = PolicyDocument(title: "Privacy Policy", url: url) } label: {
                AccountMenuRow(title: "Privacy Policy", symbol: .lock,
                               tint: Color(red: 0.18, green: 0.67, blue: 0.40))
            }
        }
        if let url = api.configuration.termsURL {
            if api.configuration.privacyURL != nil { rowDivider }
            Button { document = PolicyDocument(title: "Terms of Use", url: url) } label: {
                AccountMenuRow(title: "Terms of Use", symbol: .document,
                               tint: Color(red: 0.90, green: 0.24, blue: 0.29))
            }
        }
        if ads.privacyOptionsRequired {
            if api.configuration.privacyURL != nil || api.configuration.termsURL != nil { rowDivider }
            Button { Task { await ads.privacyOptions() } } label: {
                AccountMenuRow(title: "Ad privacy choices", symbol: .driveSettings)
            }.disabled(!ads.canOpenPrivacyOptions)
                .accessibilityIdentifier("account.adPrivacyChoices")
        }
    }

    private var rowDivider: some View {
        Divider().overlay(DriveStyle.separator).padding(.leading, 60).padding(.trailing, 16)
    }
}

private enum ProfileCache {
    struct Scan: Sendable {
        let bytes: Int64
        let expiredCopies: [URL]
    }

    static func scan() throws -> Scan {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("GlamoSharedVideos", isDirectory: true)
        guard files.fileExists(atPath: root.path) else { return Scan(bytes: 0, expiredCopies: []) }
        let rootMetadata = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootMetadata.isDirectory == true, rootMetadata.isSymbolicLink != true else {
            return Scan(bytes: 0, expiredCopies: [])
        }
        let entries = try files.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey])
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        var expired: [URL] = []
        var bytes: Int64 = 0
        for entry in entries {
            let values = try entry.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard UUID(uuidString: entry.lastPathComponent) != nil,
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let created = values.creationDate, created < cutoff else { continue }
            expired.append(entry)
            if let children = files.enumerator(at: entry,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey]) {
                for case let file as URL in children {
                    let metadata = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey])
                    if metadata.isSymbolicLink == true { children.skipDescendants(); continue }
                    if metadata.isRegularFile == true { bytes += Int64(metadata.fileAllocatedSize ?? 0) }
                }
            }
        }
        return Scan(bytes: bytes, expiredCopies: expired)
    }

    static func clearExpiredCopies() throws {
        for copy in try scan().expiredCopies {
            if FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.removeItem(at: copy) }
        }
    }
}

private struct AccountHelpView: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var safety: ShareSafety
    @EnvironmentObject private var ads: RewardedAds
    @State private var adReport: AdReportDraft?
    @State private var confirmReset = false
    @Environment(\.openURL) private var openURL
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded: String? = "Add files"
    @State private var websiteError: String?
    private let topics: [(String, String)] = [
        ("Add files", "In Files, choose Cloud drive to upload or On this device to import. Tap + and choose Files or Photos."),
        ("Temporary space", "When temporary space expires, existing files are not deleted. Free up space to add new files."),
        ("Clear cache", "Clearing the cache removes temporary data and expired copies. Your files and folders stay where they are."),
        ("Ecloud Plus", "Plus includes up to 10 TB of cloud storage, faster transfers, larger uploads and no daily save limit. Enjoy ad-free playback, shared file previews and MP4 or M4A export.")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LocalizedText("FAQ").font(.glam(.headline))
            VStack(spacing: 0) {
            ForEach(topics, id: \.0) { title, answer in
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        expanded = expanded == title ? nil : title
                    } label: {
                        HStack(spacing: 12) {
                            LocalizedText(title).driveFont(16, relativeTo: .subheadline, weight: .semibold)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary)
                                .rotationEffect(.degrees(expanded == title ? (layoutDirection == .rightToLeft ? 90 : 270) : 180))
                        }
                        .padding(14).frame(minHeight: 48).contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                    if expanded == title {
                        LocalizedText(answer).driveFont(14, relativeTo: .subheadline)
                            .foregroundStyle(GlamoStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14).padding(.bottom, 14)
                            .transition(reduceMotion ? .identity : .asymmetric(
                                insertion: .opacity.animation(.easeOut(duration: 0.12).delay(0.16)),
                                removal: .identity
                            ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) { Divider() }
            }
            }.driveCard(radius: 18)
            LocalizedText("Support & safety").driveFont(17, relativeTo: .headline, weight: .semibold)
                .padding(.top, 10).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
            ActionButton(title: "Report an ad", primary: false) {
                adReport = ads.beginAdReport()
            }
            .accessibilityIdentifier("account.reportAd")
            if let website = api.configuration.websiteURL {
                ActionButton(title: "Support website", primary: false) {
                    websiteError = nil
                    openURL(website) { accepted in
                        if !accepted { websiteError = "Couldn’t open the Ecloud website. Try again." }
                    }
                }.accessibilityIdentifier("account.officialWebsite")
            }
            if let websiteError { ErrorNote(message: websiteError) }
            LocalizedText("Report or block").font(.glam(.headline))
            LocalizedText("Use the menu on a shared file to report it or hide it on this device.")
                .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            ActionButton(title: "Contact Ecloud support", primary: false) {
                guard let address = URL(string: "mailto:" + ShareSafety.contact) else { return }
                openURL(address) { opened in
                    if !opened { websiteError = "No email app is available. Use the support website." }
                }
            }
            if !safety.blocked.isEmpty {
                if safety.blockCount > 0 {
                    LocalizedText("Blocked: %@", safety.blockCount.formatted(.number.locale(AppLanguage.current.locale)))
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                }
                ActionButton(title: "Unblock all shares", primary: false) { confirmReset = true }
                    .fullScreenCover(isPresented: $confirmReset) {
                        AccountDecisionDialog(title: "Unblock all shares?", message: "Hidden shares and sources will be visible again.",
                                              confirmTitle: "Unblock all", cancel: { confirmReset = false }) {
                            confirmReset = false
                            safety.reset()
                        }
                    }
            }
            }.padding(14).driveCard(radius: 18)
        }
        .foregroundStyle(DriveStyle.ink)
        .driveAnimation(expanded, duration: 0.16)
        .sheet(item: $adReport) { draft in
            AdReportDialog(draft: draft)
        }
        .onChange(of: api.session?.userId) { _, _ in adReport = nil }
    }
}

private struct AdReportDialog: View {
    let draft: AdReportDraft
    @Environment(\.dismiss) private var dismiss
    @State private var reason = "Not appropriate for my age"
    @State private var includeDetails = false
    @State private var sent = false

    private let reasons = ["Not appropriate for my age", "Harmful or explicit content",
                           "Spam or fraud", "Can’t close the ad", "Other"]

    private var report: String {
        var lines = [L10n.text("Report an ad"), L10n.text(reason)]
        if includeDetails, let ad = draft.lastAd {
            lines.append(L10n.text(ad.format.rawValue))
            lines.append(ad.shownAt.ISO8601Format())
            if let responseID = ad.responseID?.nilIfBlank {
                lines.append(L10n.format("Ad response ID · %@", [responseID]))
            }
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        FittedSheet {
            VStack(alignment: .leading, spacing: 12) {
                SheetHeading(title: "Report an ad", inset: false) { dismiss() }
                if sent {
                    LocalizedText("Report sent to Ecloud").font(.glam(.headline))
                        .accessibilityAddTraits(.isHeader)
                    Button { dismiss() } label: { LocalizedText("Done") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                } else {
                    ReportReasonPicker(reasons: reasons, reason: $reason)
                    if let ad = draft.lastAd { details(ad) }
                    LocalizedText("Describe the ad in your email and review the report before sending.")
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ReportEmailActions(subject: "Ecloud · " + L10n.text("Report an ad"),
                                       report: report, onSent: { sent = true })
                }
            }.padding(20).foregroundStyle(DriveStyle.ink)
        }
    }

    private func details(_ ad: DisplayedAd) -> some View {
        Button { includeDetails.toggle() } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    LocalizedText(includeDetails ? "Remove last ad details" : "Include last ad details")
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(DriveStyle.link)
                    Spacer(minLength: 0)
                    if includeDetails {
                        Glyph(symbol: .check, size: 18, tint: DriveStyle.link).accessibilityHidden(true)
                    }
                }
                let time = ad.shownAt.formatted(.dateTime.month().day().hour().minute().locale(AppLanguage.current.locale))
                Text(verbatim: L10n.text(ad.format.rawValue) + " · " + time)
                if includeDetails, let responseID = ad.responseID?.nilIfBlank {
                    LocalizedText("Ad response ID · %@", responseID).privacySensitive()
                }
            }
            .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .padding(14).contentShape(Rectangle())
            .background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(includeDetails ? .isSelected : [])
    }
}

private struct AccountEmailEntry: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var account: EmailAccount
    @EnvironmentObject private var commerce: CommerceStore
    @State private var presented = false

    private var maskedEmail: String? {
        guard let owner = api.session?.userId, owner == account.owner,
              case .linked(let address) = account.status else { return nil }
        return address
    }

    var body: some View {
        Button { presented = true } label: {
            AccountMenuRow(title: "Account email", detail: maskedEmail ?? (account.status == .unlinked && commerce.canOfferEmailBonus ? "1 free day of Plus" : nil), symbol: .mail, tint: DriveStyle.link)
                .privacySensitive(maskedEmail != nil)
        }
        .accessibilityIdentifier("account.email")
        .sheet(isPresented: $presented) { AccountEmailPage() }
    }
}

private struct AccountMenuRow: View {
    let title: String
    var detail: String? = nil
    let symbol: GlamoGlyph
    var tint = DriveStyle.accent
    var body: some View {
        let rowTitle = LocalizedText(title).driveFont(14, relativeTo: .subheadline)
            .foregroundStyle(DriveStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
        return HStack(spacing: 14) {
            Glyph(symbol: symbol, size: 24, tint: tint).frame(width: 30, height: 32)
            if let detail {
                let reward = detail == "1 free day of Plus"
                let value = LocalizedText(detail).driveFont(14, relativeTo: .footnote, weight: reward ? .semibold : .regular)
                    .foregroundStyle(reward ? DriveStyle.link : DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, reward ? 8 : 0).padding(.vertical, reward ? 5 : 0)
                    .background(DriveStyle.link.opacity(reward ? 0.09 : 0), in: Capsule())
                DriveSettingLabel(label: rowTitle, value: value)
            } else {
                rowTitle.frame(maxWidth: .infinity, alignment: .leading)
            }
            Glyph(symbol: .back, size: 10, tint: DriveStyle.secondary)
                .rotationEffect(.degrees(180))
                .frame(width: 20, height: 24)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
            .padding(.horizontal, 2).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(.interaction, Rectangle())
    }
}
