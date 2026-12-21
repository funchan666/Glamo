import SwiftUI
import Combine
import OSLog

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
                .environmentObject(quota).environmentObject(commerce).environmentObject(ads)
                .environmentObject(accountAccess).environmentObject(capacity).environmentObject(api.emailAccount)
                .environment(\.locale, language.locale)
                .environment(\.layoutDirection, language.direction)
                .font(.glam(.body))
                .preferredColorScheme(.light).tint(GlamoStyle.accent)
                .task {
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
        capacity.configure(owner: api.session?.userId, isPlus: commerce.hasVerifiedMembership,
                           policy: commerce.release?.cloudStoragePolicy)
    }

    func body(content: Content) -> some View {
        let policy = commerce.release?.cloudStoragePolicy
        let owner = api.session?.userId
        let expiry = commerce.nextAccessChange
        let deadline = min(expiry ?? capacity.nextReset, capacity.nextReset)
        content
            .onChange(of: owner, initial: true) { _, _ in configure() }
            .onChange(of: commerce.hasVerifiedMembership) { _, _ in configure() }
            .onChange(of: policy) { _, _ in configure() }
            .onChange(of: phase) { _, newPhase in
                if newPhase == .active {
                    commerce.reloadEmailBonus()
                    configure()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                commerce.objectWillChange.send()
                configure()
            }
            .task(id: phase == .active ? deadline : nil) {
                guard phase == .active else { return }
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                commerce.objectWillChange.send()
                configure()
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
        // Keep short codes and web links, but don't treat another app's URL as a short code.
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

// Keeps the original splash visible during the bounded cold-start ad opportunity.
// Guest authentication prepares configuration and opens the app directly.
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
    @State private var startupBegan = ContinuousClock.now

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
        // Don't interrupt an existing player, consent sheet or purchase on resume.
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
            // Mount once so local content and authentication prepare while the
            // bounded app-open opportunity runs, without rebuilding navigation.
            GlamoRootView(incoming: incoming)
                .environment(\.incomingShareID, incoming?.id)
                .allowsHitTesting(finished)
                .accessibilityHidden(!finished)
            if !finished {
                GlamoStartupView().transition(.opacity)
            }
        }
        .glamoScreenBackground(DriveStyle.background)
        .task(id: scenePhase) {
            guard scenePhase == .active, !finished else { return }
            ads.beginStartup(commerce: commerce, accountAccess: accountAccess)
        }
        .task(id: scenePhase == .active ? ads.interstitialPreloadKey(commerce: commerce) : nil) {
            if scenePhase == .active, !Task.isCancelled {
                ads.preloadInterstitial(commerce: commerce)
            }
        }
        .task(id: scenePhase == .active ? ads.appOpenPreloadKey(commerce: commerce) : nil) {
            guard scenePhase == .active, !Task.isCancelled else { return }
            await ads.prepareNextAppOpen(commerce: commerce)
        }
        .onReceive(ads.$startupFinished) { complete in
            if complete, !finished {
                Logger(subsystem: GlamoConfiguration.appNamespace, category: "Startup")
                    .info("Home became interactive after \(startupBegan.duration(to: .now).description, privacy: .public)")
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { finished = true }
            }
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
        .driveDialog(item: $emailInvite, maxWidth: 420) { EmailAccountSheet(invitation: $0) }
        .fullScreenCover(isPresented: $intro) {
            DriveIntroduction { introComplete = true; intro = false }
        }
        .fullScreenCover(isPresented: $returningOffer) { MembershipView() }
        .onChange(of: consentPresentationBlocked) { _, blocked in
            guard !blocked, scenePhase == .active else { return }
            ads.resumeConsent(commerce: commerce, accountAccess: accountAccess)
        }
    }
}

struct GlamoStartupView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let width = max(0, container.size.width - pane.leading - pane.trailing)
            let height = max(0, container.size.height - pane.top - pane.bottom)
            let loadingSize: CGFloat = 32
            let spacing: CGFloat = 18
            let margin: CGFloat = 8
            // Match LaunchScreen's preferred icon size, center and minimum margins.
            let iconSize = max(0, min(108, width - 2 * margin, height - 2 * margin - spacing - loadingSize))
            let stackHeight = iconSize + spacing + loadingSize
            let centerY = min(height / 2 + (spacing + loadingSize) / 2, height - margin - stackHeight / 2)

            VStack(spacing: spacing) {
                Image("GlamoLaunchMark")
                    .resizable().scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .clipShape(RoundedRectangle(cornerRadius: 24))
                loadingMark
                    .frame(width: loadingSize, height: loadingSize)
            }
            .position(x: width / 2, y: centerY)
            .frame(width: width, height: height)
            .padding(pane)
        }
        .glamoScreenBackground(Color("LaunchBackground"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Opening Ecloud…")
    }

    private var loadingMark: some View {
        let artwork = Image("GlamoLaunchLoading").renderingMode(.template).resizable().scaledToFit()

        return artwork.foregroundStyle(Color("LaunchLoadingTint"))
            .overlay {
                if !reduceMotion && scenePhase == .active {
                    Color.clear.phaseAnimator([false, true]) { content, passed in
                        content.overlay {
                            LinearGradient(colors: [.clear, GlamoStyle.accent, .clear],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                                .offset(y: passed ? 24 : -24)
                        }
                    } animation: { _ in .easeInOut(duration: 0.72) }
                    .mask { artwork }
                }
            }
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
    private enum Destination: Hashable {
        case activity
        case sharedFiles
        case incomingLink(UUID, String)
    }

    let incoming: IncomingShareRequest?
    @State private var focusRequest = false

    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var quota: QuotaStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @SceneStorage("drive.mainTab") private var tab: GlamoTab = .home
    @StateObject private var player = DrivePlaybackSession()
    @State private var adGuide = false
    @State private var destinations: [Destination] = []
    @State private var checkedFirstShare = false

    @State private var searching = false
    @State private var folderOpen = false
    @State private var activityFilter = DriveActivityFilter.all
    @State private var dockOverlayHeight: CGFloat = 0
    @State private var usesFilesVideoWindow = false

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let paneWidth = container.size.width - pane.leading - pane.trailing
            let paneHeight = container.size.height - pane.top - pane.bottom
            let dockedMovie = player.expanded ? nil : library.movies.first { $0.id == player.currentID }
            let isMainPage = destinations.isEmpty && (tab != .files || !folderOpen)
            let editingSearch = isMainPage && tab == .home && searching
            let showsDock = isMainPage && !editingSearch
            let showsVideoWindow = usesFilesVideoWindow && tab == .files && destinations.isEmpty
                && paneWidth >= 320 && paneHeight >= 500 && !typeSize.isAccessibilitySize
                && !driveHasReservedRegion(container)
            let footer = VStack(spacing: 5) {
                if let movie = dockedMovie, !editingSearch {
                    playbackFooter(movie, showsVideoWindow: showsVideoWindow)
                        .pageHorizontalMargins()
                }
                if showsDock {
                    GlamoTabDock(selection: $tab, compact: paneHeight < 420)
                        .padding(.horizontal, DriveStyle.pageInset)
                }
            }
            .padding(.vertical, 5)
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
                .environment(\.driveBottomOverlayInset, showsDock ? dockOverlayHeight : 0)
                if !isMainPage, dockedMovie != nil {
                    footer
                }
            }
            .overlay(alignment: .bottom) {
                if showsDock {
                    // Content can pass behind the floating dock; only its end padding
                    // clears the measured footer, including the optional mini player.
                    footer.onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        dockOverlayHeight = $0
                    }
                }
            }
            .padding(pane)
        }
        .driveScreenBackground()
        .environment(\.pauseLocalPlayback, player.pause)
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .onChange(of: incoming?.id) { _, _ in adGuide = false }
        .fullScreenCover(isPresented: $player.expanded) { DrivePlayerView(session: player) }
        .onChange(of: tab) { _, _ in ads.cancelForegroundOpportunity() }
        .onChange(of: destinations) { _, _ in ads.cancelForegroundOpportunity() }
        .onChange(of: ads.isPresenting) { _, presenting in
            if presenting { player.pause() }
        }
        .onReceive(player.playback.$isPlaying.removeDuplicates()) { playing in
            if playing { player.markStarted() }
        }
        .onReceive(Timer.publish(every: 8, on: .main, in: .common).autoconnect()) { _ in
            player.checkpoint()
        }
        .task(id: api.session?.userId.value) {
            guard api.session != nil else { return }
            if !commerce.hasVerifiedRightsForCurrentAccount || commerce.release == nil { await commerce.refresh() }
        }
        .task(id: packageConfigurationID) {
            guard let release = commerce.release, api.session != nil else { return }
            await library.refreshPackageCollections(release.lcList?.us ?? [], api: api)
        }
        .onChange(of: phase) { _, value in
            if value == .active { quota.resetIfNeeded() }
            else { player.pause() }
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
            DriveBrowser(surface: .search(focusRequest: $focusRequest, browse: openFiles),
                         isSearching: $searching, play: open, pausePlayback: player.pause,
                         showActivity: { openActivity(.imports) }, isActive: tab == .home && destinations.isEmpty)
                .toolbar(.hidden, for: .tabBar)
                .tabItem { tabLabel(.home) }.tag(GlamoTab.home)
            DriveBrowser(surface: .files(search: openFileSearch, profile: { tab = .profile }),
                         isSearching: .constant(false), play: openFile, pausePlayback: player.pause,
                         showActivity: { openActivity(.imports) }, isActive: tab == .files && destinations.isEmpty,
                         folderVisibility: { folderOpen = $0 },
                         usesVideoWindow: usesFilesVideoWindow, playVideos: playFilesVideos)
                .toolbar(.hidden, for: .tabBar)
                .tabItem { tabLabel(.files) }.tag(GlamoTab.files)
            AccountView(showActivity: { openActivity(.all) })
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
                              search: openFileSearch, back: closeDestination)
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
            player.open(file, among: files, library: library, expanded: !inWindow)
        }
        guard !file.isAudio else { start(); return }
        player.pause()
        ads.atContentBreak(.playTap, commerce: commerce, owner: api.session?.userId.value, showGuide: { adGuide = true }, then: start)
    }

    @ViewBuilder
    private func playbackFooter(_ movie: PracticeRecording, showsVideoWindow: Bool) -> some View {
        if showsVideoWindow {
            DriveVideoWindow(playback: player.playback, movie: movie, files: player.files(in: library),
                             select: player.select, expand: { player.expanded = true }, close: stopPlayback)
        } else {
            DriveMiniPlayer(playback: player.playback, movie: movie,
                            expand: { player.expanded = true }, close: stopPlayback)
        }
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
    private let itemSpacing: CGFloat = 3
    private let slideDuration: TimeInterval = 0.34

    var body: some View {
        buttons
            .background {
                GeometryReader { container in
                    let count = CGFloat(GlamoTab.allCases.count)
                    let width = max(0, (container.size.width - itemSpacing * (count - 1)) / count)
                    let index = CGFloat(selection.rawValue)
                    let visualIndex = layoutDirection == .rightToLeft ? count - 1 - index : index

                    // The lens moves independently of the labels and samples the page behind the dock.
                    movingSelectionLens(width: width, height: container.size.height)
                        .position(x: width / 2 + visualIndex * (width + itemSpacing),
                                  y: container.size.height / 2)
                        .animation(reduceMotion ? nil : .smooth(duration: slideDuration), value: selection)
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            .padding(4)
            .frame(maxWidth: DriveStyle.tabWidth)
            .background {
                dockOutline.allowsHitTesting(false).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
    }

    private var buttons: some View {
        let labelLayout = compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 2))
        return HStack(spacing: itemSpacing) {
            ForEach(GlamoTab.allCases, id: \.self) { item in
                let selected = selection == item
                Button { selection = item } label: {
                    labelLayout {
                        Image(item.symbol.assetName).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 20, height: 20)
                            .accessibilityHidden(true)
                        LocalizedText(item.name).driveFont(10, relativeTo: .caption2, weight: .medium)
                            .multilineTextAlignment(.center)
                            .lineLimit(2).minimumScaleFactor(0.8)
                            .fixedSize(horizontal: false, vertical: true)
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
        let shape = Capsule()
        let surface = Color.clear.frame(width: width, height: height)
        if reduceTransparency {
            surface.background(GlamoStyle.paperMuted, in: shape)
                .overlay { shape.strokeBorder(DriveStyle.link.opacity(0.28)) }
        } else if #available(iOS 26.0, *) {
            surface.glassEffect(.regular.tint(DriveStyle.accent.opacity(0.16 - 0.07 * emphasis)), in: shape)
                .overlay {
                    shape.strokeBorder(LinearGradient(
                        colors: [.white.opacity(0.88 + 0.12 * emphasis), DriveStyle.link.opacity(0.26 + 0.13 * emphasis)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                    .shadow(color: DriveStyle.link.opacity(0.16), radius: 3, y: 2)
                }
        } else {
            surface.background(.ultraThinMaterial, in: shape)
                .overlay { shape.fill(DriveStyle.accent.opacity(0.12)) }
                .overlay { shape.strokeBorder(.white.opacity(0.72)) }
                .shadow(color: DriveStyle.ink.opacity(0.12), radius: 7, y: 3)
        }
    }

    private var dockOutline: some View {
        Capsule().strokeBorder(LinearGradient(
            colors: [.white.opacity(0.9), DriveStyle.secondary.opacity(reduceTransparency ? 0.42 : 0.18)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        ))
    }
}

// A network recovery surface, not a second login or consent gate.
struct ConnectionPanel: View {
    var forCloudDrive = false
    var browseDevice: (() -> Void)? = nil
    @EnvironmentObject private var api: APIClient
    @State private var error: String?
    @State private var connecting = false
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 16) {
            if let error {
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
            guard api.session == nil else { return }
            connecting = true
            error = nil
            defer { connecting = false }
            do { try await api.prepareVisitor() }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
