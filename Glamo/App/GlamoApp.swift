import SwiftUI
import Combine

@main
struct GlamoApp: App {
    @UIApplicationDelegateAdaptor(EcloudApplicationDelegate.self) private var applicationDelegate
    @AppStorage(AppLanguage.preferenceKey) private var languageCode = AppLanguage.systemSelection
    @Environment(\.scenePhase) private var appPhase
    @State private var systemLanguage = AppLanguage.systemLanguage()
    private var language: AppLanguage { AppLanguage(rawValue: languageCode) ?? systemLanguage }
    @StateObject private var api: APIClient
    @StateObject private var library: LibraryStore
    @StateObject private var quota: QuotaStore
    @StateObject private var commerce: CommerceStore
    @StateObject private var ads: RewardedAds
    @StateObject private var accountAccess = AccountAccessFlow()
    @StateObject private var mini = CloudMiniSession()
    @StateObject private var transfers = DriveTransfers()
    @StateObject private var feedback = DriveFeedback()
    @StateObject private var capacity = CloudSpaceStore()
    init() {
        let api = APIClient()
        let quota = QuotaStore()
        _api = StateObject(wrappedValue: api)
        _library = StateObject(wrappedValue: LibraryStore())
        _quota = StateObject(wrappedValue: quota)
        let commerce = CommerceStore(api: api, quota: quota)
        _commerce = StateObject(wrappedValue: commerce)
        _ads = StateObject(wrappedValue: RewardedAds())
    }
    var body: some Scene {
        WindowGroup {
            GlamoStartupHost().environmentObject(api).environmentObject(library)
                .modifier(CloudSpaceLifecycle(api: api, commerce: commerce, capacity: capacity))
                .modifier(WindowModalHost())
                .environmentObject(quota).environmentObject(commerce).environmentObject(ads)
                .environmentObject(accountAccess).environmentObject(capacity).environmentObject(api.emailAccount)
                .environmentObject(api.shareSafety).environmentObject(feedback).environmentObject(transfers).environmentObject(mini)
                .onChange(of: api.session?.userId, initial: true) { _, owner in transfers.reset(owner: owner) }
                .environment(\.locale, language.locale)
                .environment(\.layoutDirection, language.direction)
                .font(.glam(.body))
                .environment(\.colorScheme, .light).tint(GlamoStyle.accent)
                .task { [library, commerce, api] in
                    library.offline.accelerated = { [weak commerce] in commerce?.hasVerifiedMembership == true }
                    library.offline.resolveClip = { try await api.resolveSavedVideo($0) }
                    await library.offline.prepare()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    systemLanguage = AppLanguage.systemLanguage()
                }
                .onChange(of: appPhase) { _, phase in
                    if phase == .active { systemLanguage = AppLanguage.systemLanguage() }
                }
        }
    }
}

private struct CloudSpaceLifecycle: ViewModifier {
    @ObservedObject var api: APIClient
    @ObservedObject var commerce: CommerceStore
    @ObservedObject var capacity: CloudSpaceStore
    @Environment(\.scenePhase) private var phase

    private func configure() {
        capacity.configure(owner: api.session?.userId, access: commerce.storageAccess,
                           policy: commerce.release?.cloudStoragePolicy)
    }

    private func syncAccessOnReturn() {
        let ended = commerce.reloadEmailBonus()
        commerce.objectWillChange.send()
        configure()
        Task { await commerce.refreshAccessOnReturn(bonusEnded: ended) }
    }

    func body(content: Content) -> some View {
        let policy = commerce.release?.cloudStoragePolicy
        let owner = api.session?.userId
        let expiry = commerce.nextAccessChange
        let deadline = min(expiry ?? capacity.nextReset, capacity.nextReset)
        content
            .onChange(of: owner, initial: true) { _, _ in configure() }
            .onChange(of: commerce.storageAccess) { _, _ in configure() }
            .onChange(of: policy) { _, _ in configure() }
            .task(id: api.cloudDriveRevision) {
                guard api.cloudDriveRevision != 0, let owner = api.session?.userId else { return }
                configure()
                try? await capacity.refresh(api: api, owner: owner)
            }
            .onChange(of: phase) { _, newPhase in
                if newPhase == .active { syncAccessOnReturn() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                syncAccessOnReturn()
            }
            .task(id: phase == .active ? deadline : nil) {
                guard phase == .active else { return }
                while deadline > Date() {
                    do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                let ended = commerce.reloadEmailBonus()
                commerce.objectWillChange.send()
                configure()
                if ended || deadline == expiry { await commerce.refresh() }
            }
    }
}

struct IncomingShareRequest: Equatable {
    static let scheme = "ecloud"
    let id = UUID()
    let links: [String]
}

private extension VisitorSession {
    var initialShareLink: String? {
        guard let raw = shortLink?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else { return nil }
        if let scheme = URLComponents(string: raw)?.scheme?.lowercased(),
           ![IncomingShareRequest.scheme, "http", "https"].contains(scheme) { return nil }
        return raw
    }
}

private struct IncomingShareKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var incomingShareID: UUID? {
        get { self[IncomingShareKey.self] }
        set { self[IncomingShareKey.self] = newValue }
    }
}

struct GlamoStartupHost: View {
    @EnvironmentObject private var emailAccount: EmailAccount
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var accountAccess: AccountAccessFlow
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("Ecloud.introComplete") private var introComplete = false
    @State private var intro = false
    @State private var returningOffer = false
    @State private var emailInvite: EmailInvite?
    @State private var handledLaunch = false
    @State private var incoming: IncomingShareRequest?
    @State private var finished = false

    private var readyForLaunchPrompt: Bool {
        finished && scenePhase == .active && ads.canPresentGuide && !consentPresentationBlocked
            && (!handledLaunch || ads.appOpenMissed)
            && (!introComplete || (commerce.hasVerifiedRightsForCurrentAccount
                && emailAccount.owner == api.session?.userId && emailAccount.status != .checking))
    }

    private func presentLaunchPrompt() {
        let coldStart = !handledLaunch
        handledLaunch = true
        let missed = ads.appOpenMissed
        ads.consumeAppOpenMiss()
        guard incoming == nil, api.session?.initialShareLink == nil,
              !intro, emailInvite == nil, !returningOffer else { return }
        if !introComplete {
            intro = true
            return
        }
        guard let owner = api.session?.userId.value else { return }
        if coldStart, emailAccount.canInvite(.launch, ownerID: owner) {
            emailInvite = EmailInvite(ownerID: owner)
            return
        }
        guard missed, commerce.hasVerifiedRightsForCurrentAccount, !commerce.premium else { return }
        let presenter = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow?.rootViewController
        guard presenter?.presentedViewController == nil else { return }
        let firstToday = DailyOffer.claim("launch", owner: owner)
        if coldStart || firstToday { returningOffer = true }
    }

    private var consentPresentationBlocked: Bool {
        commerce.busy || commerce.preparingPurchase || accountAccess.isBusy || ads.busy || ads.isPresenting
    }

    var body: some View {
        ZStack {
            GlamoRootView(incoming: incoming)
                .environment(\.incomingShareID, incoming?.id)
                .allowsHitTesting(finished && !intro)
                .accessibilityHidden(!finished || intro)
            if intro {
                DriveIntroduction {
                    introComplete = true
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { intro = false }
                }
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
                .zIndex(1)
            }
            if !finished {
                GlamoStartupView().transition(.opacity).zIndex(2)
            }
        }
        .glamoScreenBackground(DriveStyle.background)
        .task(id: scenePhase) {
            guard scenePhase == .active, !finished else { return }
            ads.beginStartup(commerce: commerce, accountAccess: accountAccess)
        }
        .task(id: scenePhase == .active ? ads.interstitialPreloadKey(commerce: commerce) : nil) {
            guard scenePhase == .active, !Task.isCancelled else { return }
            await ads.prepareNextInterstitial(commerce: commerce)
        }
        .task(id: scenePhase == .active ? ads.appOpenPreloadKey(commerce: commerce) : nil) {
            guard scenePhase == .active, !Task.isCancelled else { return }
            await ads.prepareNextAppOpen(commerce: commerce)
        }
        .onReceive(ads.$startupFinished) { complete in
            if complete, !finished {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { finished = true }
            }
        }
        .onChange(of: api.session?.userId) { previous, _ in
            if previous != nil { ads.accountDidChange() }
        }
        .onChange(of: commerce.hasVerifiedMembership) { _, premium in
            if premium { ads.discardPreloads() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                ads.didEnterBackground(allowAppOpen: !intro && !returningOffer && emailInvite == nil)
            }
            if phase == .active, finished {
                ads.didBecomeActive(commerce: commerce, accountAccess: accountAccess)
            }
        }
        .onOpenURL { url in
            guard url.scheme?.lowercased() == IncomingShareRequest.scheme else { return }
            let links = DriveCollection.incomingLinks(url)
            guard !links.isEmpty else { return }
            ads.cancelPendingNavigation()
            incoming = IncomingShareRequest(links: links)
            intro = false
            returningOffer = false
            emailInvite = nil
        }
        .onChange(of: api.session?.initialShareLink) { _, link in
            if link != nil { intro = false; returningOffer = false; emailInvite = nil }
        }
        .onChange(of: readyForLaunchPrompt, initial: true) { _, ready in
            if ready { presentLaunchPrompt() }
        }
        .fullScreenCover(item: $emailInvite) { AccountEmailPage(invitation: $0) }
        .fullScreenCover(isPresented: $returningOffer) { MembershipView() }
        .onChange(of: consentPresentationBlocked) { _, blocked in
            guard !blocked, scenePhase == .active else { return }
            ads.resumeConsent(commerce: commerce, accountAccess: accountAccess)
        }
    }
}

struct GlamoStartupView: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var replay = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let width = max(0, container.size.width - pane.leading - pane.trailing)
            let height = max(0, container.size.height - pane.top - pane.bottom)
            let size = max(0, min(104, width - 24, height - 126))
            let hasRoom = height > 420 && width > 240 && !typeSize.isAccessibilitySize
            KeyframeAnimator(initialValue: CGFloat.zero, trigger: replay) { time in
                LaunchBrand(size: size, time: reduced ? 0.9 : time)
            } keyframes: { _ in
                MoveKeyframe(0)
                LinearKeyframe(0.9, duration: 0.9)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Opening Ecloud…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, hasRoom ? max(0, container.safeAreaInsets.top - container.safeAreaInsets.bottom + 10) : 0)
            .overlay(alignment: .bottom) {
                if hasRoom {
                    VStack(spacing: 7) {
                        HStack(spacing: 7) {
                            ForEach(0..<3, id: \.self) { index in
                                Color(red: 0, green: 0.28, blue: 1).opacity(0.3 + 0.35 * Double(index))
                                    .frame(width: 6, height: 6).clipShape(Circle())
                            }
                        }.accessibilityHidden(true)
                        if !reduced {
                            Button { replay &+= 1 } label: {
                                HStack(spacing: 7) {
                                    Glyph(symbol: .retry, size: 13, tint: DriveStyle.ink).accessibilityHidden(true)
                                    LocalizedText("Replay").driveFont(13, relativeTo: .caption)
                                }
                                .foregroundStyle(DriveStyle.ink).padding(.horizontal, 13).frame(minHeight: 30)
                                .background(.white.opacity(0.76), in: Capsule())
                                .frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(PressStyle())
                        }
                    }
                }
            }
            .padding(pane)
        }
        .onAppear { replay &+= 1 }
        .background {
            LinearGradient(colors: [DriveStyle.background, Color(red: 0.89, green: 0.93, blue: 1), DriveStyle.background],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(.container).allowsHitTesting(false)
        }
    }
}

private struct LaunchBrand: View {
    let size: CGFloat
    let time: CGFloat

    private func phase(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
        min(1, max(0, (time - start) / (end - start)))
    }

    private var revealMask: Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * size / 324, y: y * size / 324)
        }
        var trail = Path()
        trail.move(to: point(134, 206))
        trail.addLine(to: point(181, 158))
        trail.addCurve(to: point(157, 134), control1: point(197, 142), control2: point(173, 118))
        trail.addLine(to: point(110, 185))
        trail.addCurve(to: point(155, 229), control1: point(82, 218), control2: point(122, 257))
        trail.addLine(to: point(183, 202))
        trail.addLine(to: point(215, 202))
        trail.addCurve(to: point(211, 125), control1: point(268, 202), control2: point(266, 120))
        trail.addCurve(to: point(114, 127), control1: point(202, 70), control2: point(125, 71))
        trail.addCurve(to: point(98, 201), control1: point(65, 129), control2: point(55, 185))
        return trail
    }

    var body: some View {
        let lift = 1 - pow(1 - phase(0, 0.23), 3)
        let trace = phase(0.16, 0.72)
        let shine = phase(0.64, 0.9)
        let title = 1 - pow(1 - phase(0.64, 0.9), 3)
        let logo = Image("GlamoLaunchMark")
        VStack(spacing: 29) {
            ZStack {
                if trace < 1 {
                    logo.renderingMode(.template).resizable()
                        .foregroundStyle(Color(red: 0, green: 0.278, blue: 0.99))
                }
                if trace > 0 && trace < 1 {
                    logo.resizable()
                        .mask {
                            revealMask.trim(from: 0, to: trace)
                                .stroke(style: StrokeStyle(lineWidth: size * 0.068, lineCap: .round, lineJoin: .round))
                        }
                } else if trace >= 1 {
                    logo.resizable()
                }
                if shine > 0 && shine < 1 {
                    LinearGradient(colors: [.white.opacity(0), .white.opacity(0.22), .white.opacity(0)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: size * 0.7, height: size * 1.5)
                        .rotationEffect(.degrees(16))
                        .offset(x: size * (2 * shine - 1))
                        .frame(width: size, height: size)
                        .mask(logo.resizable())
                }
            }
            .frame(width: size, height: size)
            .environment(\.layoutDirection, .leftToRight)
            .scaleEffect(0.86 + 0.16 * lift - 0.02 * phase(0.23, 0.32))
            .shadow(color: Color.blue.opacity(0.27 * lift), radius: 20, y: 10)
            .opacity(phase(0, 0.1))
            VStack(spacing: 6) {
                Text(verbatim: "Ecloud").driveFont(32.8, relativeTo: .title, weight: .bold)
                    .foregroundStyle(GlamoStyle.ink).lineLimit(1).minimumScaleFactor(0.65)
                LocalizedText("Your files, linked.").driveFont(14.7, relativeTo: .subheadline)
                    .foregroundStyle(DriveStyle.secondary).frame(minHeight: 21)
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
                .opacity(title)
                .offset(y: 7 * (1 - title))
        }
        .contentShape(Rectangle())
    }
}

enum GlamoTab: Int, CaseIterable, Hashable {
    case home, files, profile

    var name: String {
        switch self {
        case .files: "Files"
        case .home: "Home"
        case .profile: "Profile"
        }
    }

    var symbol: GlamoGlyph {
        switch self {
        case .files: .tabFiles
        case .home: .tabHome
        case .profile: .tabProfile
        }
    }

}

struct GlamoRootView: View {
    @EnvironmentObject private var mini: CloudMiniSession
    private enum Destination: Hashable {
        case activity
        case sharedFiles
        case incomingLink(UUID, String)
    }

    let incoming: IncomingShareRequest?
    @State private var focusRequest = false
    @State private var cloudRequest = false

    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var quota: QuotaStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.scenePhase) private var phase
    @SceneStorage("drive.mainTab") private var tab: GlamoTab = .home
    @StateObject private var player = DrivePlaybackSession()
    @State private var adGuide = false
    @State private var destinations: [Destination] = []
    @State private var checkedFirstShare = false

    @State private var searching = false
    @State private var folderOpen = false
    @State private var activityFilter = DriveActivityFilter.all
    @State private var dockOverlayHeight: CGFloat = 0
    @State private var batchSelecting = false
    @State private var usesFilesVideoWindow = false

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let paneHeight = container.size.height - pane.top - pane.bottom
            let portrait = paneHeight > container.size.width && paneHeight > 580
            let topGap = pane.top == 0 ? DriveStyle.headerClearance(container) : 0
            let barOverlap = portrait && pane.bottom == 0 ? DriveStyle.bottomOverlap(container.safeAreaInsets.bottom) : 0
            let dockedMovie = player.expanded ? nil : library.movies.first { $0.id == player.currentID }
            let isMainPage = destinations.isEmpty && (tab != .files || !folderOpen)
            let editingSearch = isMainPage && tab == .home && searching
            let showsDock = isMainPage && !editingSearch && !(tab == .files && batchSelecting)
            let footer = VStack(spacing: 5) {
                if let current = mini.current, !editingSearch {
                    CloudMiniBar(item: current, player: current.player).pageHorizontalMargins()
                } else if let movie = dockedMovie, !editingSearch {
                    DriveMiniPlayer(playback: player.playback, movie: movie, files: player.files(in: library),
                                    select: player.select, expand: { player.expanded = true }, close: stopPlayback)
                        .pageHorizontalMargins()
                }
                if showsDock {
                    GlamoTabDock(selection: $tab, compact: paneHeight < 420)
                        .padding(.horizontal, DriveStyle.pageInset + 10)
                }
            }
            .padding(.top, 5)
            .padding(.bottom, showsDock ? -barOverlap : 5)
            .padding(.bottom, dockClearance(in: container, pane: pane, includesPlayer: dockedMovie != nil))

            VStack(spacing: 0) {
                NavigationStack(path: $destinations) {
                    tabs
                        .navigationDestination(for: Destination.self) { destination in
                            destinationView(destination)
                                .toolbar(.hidden, for: .navigationBar)
                        }
                        .toolbar(.hidden, for: .navigationBar)
                }
                .onPreferenceChange(FileSelectionActive.self) { batchSelecting = $0 }
                .environment(\.selectionBottomPadding, portrait && pane.bottom == 0 && dockedMovie == nil && mini.current == nil
                             ? 20 - min(34, container.safeAreaInsets.bottom) : 10)
                .environment(\.driveBottomOverlayInset, showsDock ? dockOverlayHeight + 24 + barOverlap : 0)
                if !isMainPage, dockedMovie != nil || mini.current != nil {
                    footer
                }
            }
            .overlay(alignment: .bottom) {
                if showsDock {
                    footer
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            dockOverlayHeight = $0
                        }
                }
            }
            .overlay(alignment: .bottom) { DriveFeedbackBar().padding(.bottom, showsDock ? dockOverlayHeight + 8 : 14) }
            .padding(.top, topGap)
            .padding(pane)
        }
        .driveScreenBackground()
        .environment(\.pauseLocalPlayback, { player.pause(); mini.close() })
        .onChange(of: mini.current?.id) { _, id in
            if id != nil { player.stop() }
        }
        .onChange(of: api.session?.userId) { _, _ in mini.close(); mini.expanded = nil }
        .fullScreenCover(item: $mini.expanded) { item in
            LinkedVideoView(search: "", initialClips: item.clips, selectedClipID: item.clip.id, authorizeCloudClip: item.authorize)
                .environment(\.ownedCloudPlayback, true).environment(\.sharedPreviewOwner, item.owner.value)
        }
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .onChange(of: incoming?.id) { _, _ in adGuide = false }
        .fullScreenCover(isPresented: $player.expanded) { DrivePlayerView(session: player) }
        .onChange(of: tab) { _, _ in ads.cancelForegroundOpportunity() }
        .onChange(of: destinations) { _, _ in ads.cancelForegroundOpportunity() }
        .onChange(of: ads.isPresenting) { _, presenting in
            if presenting { player.pause(); mini.current?.player.pause() }
        }
        .onReceive(player.playback.$isPlaying.removeDuplicates()) { playing in
            if playing { player.markStarted() }
        }
        .onReceive(Timer.publish(every: 8, on: .main, in: .common).autoconnect()) { _ in
            player.checkpoint()
            mini.checkpoint()
        }
        .task(id: api.session?.userId.value) {
            if api.needsNewVisitor {
                do { try commerce.finishDeletionCleanup(library: library) }
                catch { library.error = "Account deleted. Local cleanup will resume before you create a new account." }
                return
            }
            guard api.session != nil else { return }
            if !commerce.hasVerifiedRightsForCurrentAccount || commerce.release == nil { await commerce.refresh() }
        }
        .task(id: packageConfigurationID) {
            guard let release = commerce.release, api.session != nil else { return }
            await library.refreshPackageCollections(release.lcList?.us ?? [], api: api)
        }
        .onChange(of: phase) { _, value in
            if value == .active { quota.resetIfNeeded() }
            else { player.pause(); mini.current?.player.pause() }
        }
        .onChange(of: library.movies.map(\.id)) { _, ids in
            if let current = player.currentID, !ids.contains(current) { stopPlayback() }
        }
        .overlay(alignment: .top) {
            if let message = library.error {
                HStack(spacing: 8) {
                    ErrorNote(message: message)
                    IconButton(symbol: .close, label: "Dismiss message") { library.error = nil }
                }.padding(.horizontal, 12).glamoCard(radius: 14)
                    .pageHorizontalMargins().padding(.top, 8)
            }
        }
        .modifier(AccountBusyModifier())
        .onChange(of: incoming, initial: true) { _, request in
            guard let request else { return }
            checkedFirstShare = true
            player.expanded = false
            for link in request.links { openIncomingLink(link) }
        }
        .onChange(of: api.session?.userId, initial: true) { _, owner in
            if owner == nil && api.needsNewVisitor {
                destinations.removeAll()
                checkedFirstShare = true
            }
            guard owner != nil, !checkedFirstShare, incoming == nil else { return }
            checkedFirstShare = true
            guard let raw = api.session?.initialShareLink else { return }
            if let url = URL(string: raw), url.query != nil || url.scheme?.lowercased() == IncomingShareRequest.scheme {
                let links = DriveCollection.incomingLinks(url)
                if !links.isEmpty {
                    for link in links { openIncomingLink(link) }
                    return
                }
            }
            if let link = DriveCollection.linkID(raw).nilIfBlank { openIncomingLink(link) }
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            DriveBrowser(surface: .search(focusRequest: $focusRequest, browse: openFiles, profile: { tab = .profile }),
                         isSearching: $searching, play: open, pausePlayback: player.pause,
                         showActivity: { openActivity(.all) }, isActive: tab == .home && destinations.isEmpty)
                .toolbar(.hidden, for: .tabBar)
                .tabItem { tabLabel(.home) }.tag(GlamoTab.home)
            DriveBrowser(surface: .files(search: openFileSearch, profile: { tab = .profile }),
                         isSearching: .constant(false), play: openFile, pausePlayback: player.pause,
                         showActivity: { openActivity(.imports) }, isActive: tab == .files && destinations.isEmpty,
                         folderVisibility: { folderOpen = $0 },
                         usesVideoWindow: usesFilesVideoWindow, playVideos: playFilesVideos, cloudRequest: $cloudRequest)
                .toolbar(.hidden, for: .tabBar)
                .tabItem { tabLabel(.files) }.tag(GlamoTab.files)
            AccountView(showActivity: { openActivity(.all) }, showShares: { destinations.append(.sharedFiles) })
                .toolbar(.hidden, for: .tabBar)
                .tabItem { tabLabel(.profile) }.tag(GlamoTab.profile)
        }
        .toolbar(.hidden, for: .tabBar)
    }
    private var packageConfigurationID: [String] {
        [api.session?.userId.value ?? "", commerce.release == nil ? "pending" : "loaded"]
            + (commerce.release?.lcList?.us ?? [])
    }

    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .activity:
            DriveActivityView(filter: $activityFilter, play: open, browse: openFiles,
                              browseCloud: { cloudRequest = true; openFiles() }, back: closeDestination)
        case .sharedFiles:
            DriveSharedFilesView(play: open, pausePlayback: player.pause, browse: openFiles, back: closeDestination)
        case .incomingLink(_, let link):
            IncomingSharedResourceView(link: link, back: closeDestination)
        }
    }

    private func dockClearance(in container: GeometryProxy, pane: EdgeInsets, includesPlayer: Bool) -> CGFloat {
        guard #available(iOS 27.1, *) else { return 0 }
        let width = max(0, container.size.width - pane.leading - pane.trailing)
        let bottom = container.size.height - pane.bottom
        let dockWidth = min(width, includesPlayer ? 560 : DriveStyle.tabWidth)
        let dockHeight = min(max(0, bottom - pane.top), includesPlayer ? 144 : 84)
        let band = CGRect(x: pane.leading + (width - dockWidth) / 2, y: bottom - dockHeight,
                          width: dockWidth, height: dockHeight)
        return container.reservedRegions(kind: .occlusion)
            .filter { $0.isActive && $0.frame.intersects(band) }
            .map { bottom - $0.frame.minY + 6 }
            .max() ?? 0
    }

    private func open(_ file: PracticeRecording, _ files: [PracticeRecording]) {
        startLocalPlayback(file, among: files, inWindow: false)
    }

    private func openFile(_ file: PracticeRecording, _ files: [PracticeRecording]) {
        if usesFilesVideoWindow && !file.isAudio {
            startLocalPlayback(file, among: files.filter { !$0.isAudio }, inWindow: true)
        } else {
            open(file, files)
        }
    }

    private func playFilesVideos(_ videos: [PracticeRecording]) {
        guard let first = videos.first(where: { $0.id == player.currentID }) ?? videos.first else { return }
        startLocalPlayback(first, among: videos, inWindow: true)
    }

    private func startLocalPlayback(_ file: PracticeRecording, among files: [PracticeRecording], inWindow: Bool) {
        let start = {
            guard library.movies.contains(where: { $0.id == file.id }) else { return }
            usesFilesVideoWindow = inWindow
            mini.close()
            player.open(file, among: files, library: library, expanded: !inWindow)
        }
        guard !file.isAudio else { start(); return }
        player.pause()
        ads.atContentBreak(.playTap, commerce: commerce, owner: api.session?.userId.value, showGuide: { adGuide = true }, then: start)
    }

    private func stopPlayback() {
        usesFilesVideoWindow = false
        player.stop()
    }

    private func openFileSearch() {
        destinations.removeAll()
        tab = .home
        focusRequest = true
    }

    private func openIncomingLink(_ link: String) {
        focusRequest = false
        player.pause()
        destinations.append(.incomingLink(UUID(), link))
    }

    private func openActivity(_ filter: DriveActivityFilter) {
        activityFilter = filter
        if destinations.last != .activity { destinations.append(.activity) }
    }

    private func closeDestination() {
        if !destinations.isEmpty { destinations.removeLast() }
    }

    private func openFiles() {
        tab = .files
        destinations.removeAll()
    }

    private func tabLabel(_ item: GlamoTab) -> some View {
        Label { LocalizedText(item.name) } icon: { Image(item.symbol.assetName).renderingMode(.template) }
            .accessibilityIdentifier("tab.\(item.name.lowercased())")
    }
}

private struct GlamoTabDock: View {
    @Binding var selection: GlamoTab
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    private let itemSpacing: CGFloat = 0
    private let slideDuration: TimeInterval = 0.34

    var body: some View {
        buttons
            .background {
                GeometryReader { container in
                    let count = CGFloat(GlamoTab.allCases.count)
                    let width = max(0, (container.size.width - itemSpacing * (count - 1)) / count)
                    let index = CGFloat(selection.rawValue)
                    let visualIndex = layoutDirection == .rightToLeft ? count - 1 - index : index

                    movingSelectionLens(width: width, height: container.size.height)
                        .position(x: width / 2 + visualIndex * (width + itemSpacing),
                                  y: container.size.height / 2)
                        .animation(reduceMotion ? nil : .smooth(duration: slideDuration), value: selection)
                }
                .environment(\.layoutDirection, .leftToRight)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            .padding(3)
            .frame(maxWidth: DriveStyle.tabWidth)
            .background {
                Capsule().fill(Color(red: 250/255, green: 250/255, blue: 252/255).opacity(reduceTransparency ? 1 : 0.99))
                    .shadow(color: Color(red: 15/255, green: 36/255, blue: 77/255).opacity(0.12), radius: 13, y: 8)
                dockOutline.allowsHitTesting(false).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
    }

    private var buttons: some View {
        HStack(spacing: itemSpacing) {
            ForEach(GlamoTab.allCases, id: \.self) { item in
                let selected = selection == item
                Button { selection = item } label: {
                    let icon = Image(item.symbol.assetName).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                    let title = LocalizedText(item.name).driveFont(11, relativeTo: .caption2, weight: selected ? .semibold : .regular)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        if compact {
                            HStack(spacing: 6) { icon; title.fixedSize() }
                        }
                        VStack(spacing: 3) { icon; title }
                    }
                    .foregroundStyle(selected ? DriveStyle.link : DriveStyle.ink)
                    .shadow(color: selected ? .clear : .white.opacity(0.7), radius: 1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 5)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: compact ? 44 : 56)
                    .contentShape(.interaction, Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel(LocalizedStringKey(item.name))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("tab.\(item.name.lowercased())")
            }
        }
    }

    @ViewBuilder
    private func movingSelectionLens(width: CGFloat, height: CGFloat) -> some View {
        if #available(iOS 26.0, *), !reduceMotion, !reduceTransparency {
            let stretchDuration: TimeInterval = 0.12
            KeyframeAnimator(initialValue: CGFloat.zero, trigger: selection) { value in
                let stretch = min(max(value, 0), 1)
                selectionLens(width: width + min(width * 0.08, 8) * stretch,
                              height: height - min(height * 0.05, 3) * stretch,
                              emphasis: Double(stretch))
            } keyframes: { _ in
                KeyframeTrack {
                    CubicKeyframe(CGFloat(1), duration: stretchDuration)
                    CubicKeyframe(CGFloat.zero, duration: slideDuration - stretchDuration)
                }
            }
        } else {
            selectionLens(width: width, height: height)
        }
    }

    @ViewBuilder
    private func selectionLens(width: CGFloat, height: CGFloat, emphasis: Double = 0) -> some View {
        Capsule()
            .fill(Color(red: 211/255, green: 231/255, blue: 251/255).opacity(1 - emphasis * 0.08))
            .frame(width: width, height: height)
    }

    private var dockOutline: some View {
        Capsule().strokeBorder(LinearGradient(
            colors: [.white.opacity(0.9), DriveStyle.secondary.opacity(reduceTransparency ? 0.42 : 0.18)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        ))
    }
}

struct ConnectionPanel: View {
    var forCloudDrive = false
    var browseDevice: (() -> Void)? = nil
    @EnvironmentObject private var api: APIClient
    @State private var error: String?
    @State private var connecting = false
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 16) {
            if api.needsNewVisitor {
                NewVisitorButton()
            } else if let error {
                if forCloudDrive {
                    CloudFilesUnavailable(showsDeviceFiles: true, browseDevice: browseDevice) {
                        guard !connecting else { return }
                        attempt += 1
                    }
                } else {
                    MessagePanel(title: "Couldn’t connect to Ecloud", message: error)
                    ActionButton(title: "Try again", busy: connecting) { attempt += 1 }
                }
            } else {
                AccountLoadingIndicator(title: "Connecting to Ecloud…")
            }
            if !forCloudDrive { PolicyLinks() }
        }
        .frame(maxWidth: 440).frame(maxWidth: .infinity)
        .task(id: attempt) {
            guard api.session == nil, !api.needsNewVisitor else { return }
            connecting = true
            error = nil
            defer { connecting = false }
            do { try await api.prepareVisitor() }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
