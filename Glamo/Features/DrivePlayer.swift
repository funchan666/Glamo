import SwiftUI
import AVFoundation
import Combine
import StoreKit

@MainActor
final class DrivePlaybackSession: ObservableObject {
    let playback = PlaybackController()
    @Published private(set) var currentID: UUID?
    @Published var expanded = false
    @Published private(set) var hasFinished = false
    private(set) var queue: [UUID] = []
    private weak var library: LibraryStore?
    private var started = false
    private var savedSeconds: Double?
    private var elapsedObservation: AnyCancellable?

    init() {
        playback.onEnd = { [weak self] in self?.finishFile() }
        elapsedObservation = playback.timeline.$elapsed
            .filter { $0 > 0 }
            .sink { [weak self] _ in self?.clearCompletion() }
    }

    func open(_ file: PracticeRecording, among files: [PracticeRecording], library: LibraryStore, expanded: Bool = true) {
        self.library = library
        queue = files.map(\.id)
        if !queue.contains(file.id) { queue.insert(file.id, at: 0) }
        if currentID != file.id || playback.error != nil { load(file) }
        else { playback.play() }
        self.expanded = expanded
    }

    func files(in library: LibraryStore) -> [PracticeRecording] {
        let indexed = Dictionary(library.movies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return queue.compactMap { indexed[$0] }
    }

    func neighbor(_ offset: Int, in files: [PracticeRecording]) -> PracticeRecording? {
        guard let index = files.firstIndex(where: { $0.id == currentID }),
              files.indices.contains(index + offset) else { return nil }
        return files[index + offset]
    }

    func select(_ file: PracticeRecording) {
        if currentID == file.id, playback.error == nil { return }
        load(file)
    }

    func retry(_ file: PracticeRecording) { load(file) }

    func markStarted() {
        guard !started else { return }
        clearCompletion()
        started = true
        checkpoint()
    }

    func checkpoint() {
        persist(seconds: playback.timeline.elapsed)
    }

    func pause() {
        checkpoint()
        playback.pause()
    }

    func stop() {
        checkpoint()
        clearCompletion()
        expanded = false
        currentID = nil
        queue = []
        playback.release()
        started = false
        savedSeconds = nil
    }

    private func load(_ file: PracticeRecording) {
        guard let library else { return }
        checkpoint()
        clearCompletion()
        started = false
        savedSeconds = nil
        currentID = file.id
        playback.setSpeed(PlaybackPreferences.shared.speed)
        playback.load(library.url(for: file), autoplay: false)
        if PlaybackPreferences.shared.resume, let position = file.viewing,
           position.seconds > 0, position.seconds < position.duration - 1 {
            playback.seek(position.seconds)
        }
        playback.play()
    }

    private func finishFile() {
        if !expanded { playback.discardReviewOpportunity() }
        persist(seconds: 0, completed: true)
        if PlaybackPreferences.shared.autoAdvance, let library, let next = neighbor(1, in: files(in: library)) {
            select(next)
            return
        }
        started = false
        hasFinished = true
    }

    private func clearCompletion() {
        if hasFinished { hasFinished = false }
    }

    private func persist(seconds: Double, completed: Bool = false) {
        guard started, let currentID, let library, playback.error == nil else { return }
        let duration = playback.timeline.duration
        guard duration.isFinite, duration > 0.1, seconds.isFinite else { return }
        if !completed, let savedSeconds, abs(savedSeconds - seconds) < 0.75 { return }
        savedSeconds = seconds
        library.saveViewingPosition(for: currentID, seconds: seconds, duration: duration)
    }
}

struct DrivePlayerView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var videoOptionsFocused: Bool
    @ObservedObject var session: DrivePlaybackSession
    @State private var fileOptions: PracticeRecording?
    @State private var showingQueue = true
    @State private var cinema = true
    @State private var showingVideoRates = false
    @State private var queuePresented = false
    @Environment(\.scenePhase) private var phase
    @State private var showingVideoOptions = false
    @State private var scrubbing = false
    @State private var headerHeight: CGFloat = 48
    @State private var videoTransportHeight: CGFloat = 82

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let width = container.size.width - pane.leading - pane.trailing
            let height = container.size.height - pane.top - pane.bottom
            let hasReservedRegion = driveHasReservedRegion(container)
            if let movie = library.movies.first(where: { $0.id == session.currentID }) {
                let files = session.files(in: library)
                Group {
                    if queuePresented {
                        queuePage(movie, files: files, width: width, height: height)
                            .padding(.top, DriveStyle.headerClearance(container))
                    } else if cinema {
                        immersivePlayer(movie, files: files, width: width, height: height,
                                        extendsVideo: !hasReservedRegion)
                    } else {
                        playerWithQueue(movie, files: files, width: width, height: height,
                                        allowsColumns: typeSize < .xxLarge && !hasReservedRegion)
                    }
                }
                .padding(pane)
            }
        }
        .glamoScreenBackground(cinema && !queuePresented ? .black : GlamoStyle.background)
        .foregroundStyle(GlamoStyle.ink)
        .preferredColorScheme(cinema && !queuePresented ? .dark : .light)
        .statusBarHidden(cinema && !queuePresented)
        .presentationBackground(cinema && !queuePresented ? .black : GlamoStyle.background)
        .overlay(alignment: .bottom) { DriveFeedbackBar().padding(.bottom, 86) }
        .driveDialog(item: $fileOptions, bottom: true) { movie in
            DriveItemSheet(item: .file(movie), pausePlayback: session.pause, fromPlayer: cinema)
        }
    }

    private func queuePage(_ movie: PracticeRecording, files: [PracticeRecording], width: CGFloat, height: CGFloat) -> some View {
        let stageWidth = min(680, max(0, width - 2 * DriveStyle.pageInset))
        let stageHeight = min(stageWidth * 9 / 16, max(120, height * 0.55))
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                IconButton(symbol: .back, label: "Back", glyphSize: 16) { queuePresented = false }
                    .driveToolSurface(in: Circle())
                LocalizedText("Now playing").driveFont(18, relativeTo: .headline, weight: .bold)
                    .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
                IconButton(symbol: .driveExpand, label: "Full screen", glyphSize: 20) { queuePresented = false }
                    .driveToolSurface(in: Circle())
            }.frame(minHeight: 60)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ZStack {
                        DrivePlayerPicture(playback: session.playback, isAudio: movie.isAudio)
                        playbackFeedback(movie, next: session.neighbor(1, in: files)).padding(12)
                    }.frame(maxWidth: .infinity).frame(height: stageHeight)
                        .background(.black).clipShape(RoundedRectangle(cornerRadius: 16))
                    PlayerProgressControl(playback: session.playback, timeline: session.playback.timeline,
                                          enabled: !session.playback.isLoading, canResume: phase == .active,
                                          scrubbing: $scrubbing, tint: DriveStyle.link, compactTimeline: true)
                        .id(movie.id).padding(.vertical, typeSize.isAccessibilitySize ? 0 : -13.5)
                    DrivePlaybackControls(playback: session.playback, queue: true)
                        .frame(maxWidth: .infinity, minHeight: 66)
                    LocalizedText("Up next").driveFont(19.2, relativeTo: .headline, weight: .bold)
                        .frame(minHeight: 25).padding(.top, 20).padding(.bottom, 12)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(files) { entry in
                        let active = entry.id == movie.id
                        Button { session.select(entry) } label: {
                            PlaybackQueueLine(title: entry.displayName, current: active) {
                                DriveThumbnail(movie: entry)
                            }
                        }.buttonStyle(PressStyle()).accessibilityAddTraits(active ? .isSelected : [])
                    }
                }.padding(.bottom, 22)
            }.scrollBounceBehavior(.basedOnSize)
        }.frame(maxWidth: stageWidth).frame(maxWidth: .infinity)
            .accessibilityAction(.escape) { queuePresented = false }
    }

    private func playerWithQueue(_ movie: PracticeRecording, files: [PracticeRecording],
                                 width: CGFloat, height: CGFloat, allowsColumns: Bool) -> some View {
        let controlsBesideVideo = allowsColumns && width >= 640 && height < 420
        let queueBesideVideo = allowsColumns && width >= 780 && !controlsBesideVideo && files.count > 1
        let titleInHeader = width >= 560 && typeSize < .xxLarge
        let railWidth: CGFloat? = controlsBesideVideo ? min(340, width * 0.43) : nil
        let availableHeight = max(0, height - headerHeight - 28)
        let stackedQueue = showingQueue && !queueBesideVideo && files.count > 1
        let stageHeight = controlsBesideVideo ? max(128, availableHeight)
            : max(128, min(availableHeight * (stackedQueue ? 0.235 : 0.58), width * (queueBesideVideo ? 0.42 : 0.68)))
        let layout = queueBesideVideo ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                                      : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))

        return ScrollViewReader { scroll in
            let locateCurrent = { scroll.scrollTo(movie.id, anchor: .center) }
            let locateInHeader = files.count > 1 && showingQueue && width >= 260

            VStack(spacing: 0) {
                playerHeader(movie, showsFileTitle: titleInHeader, locateCurrent: locateInHeader ? locateCurrent : nil)
                    .pageHorizontalMargins().padding(.vertical, 6)
                    .frame(maxWidth: 1100).frame(maxWidth: .infinity)
                    .background(GlamoStyle.background, ignoresSafeAreaEdges: [.horizontal, .top])
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !titleInHeader { fileTitle(movie) }
                        layout {
                            playbackPanel(movie, files: files, height: stageHeight, railWidth: railWidth)
                            if files.count > 1 {
                                DrivePlayerQueue(playback: session.playback, isExpanded: $showingQueue,
                                                 files: files, current: movie, hasFinished: session.hasFinished,
                                                 select: session.select,
                                                 locateCurrent: locateCurrent)
                                    .frame(maxWidth: queueBesideVideo ? 300 : .infinity, alignment: .leading)
                            }
                        }
                    }
                    .pageHorizontalMargins()
                    .padding(.top, 8).padding(.bottom, 24)
                    .frame(maxWidth: 1100).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func playbackPanel(_ movie: PracticeRecording, files: [PracticeRecording], height: CGFloat,
                               railWidth: CGFloat?) -> some View {
        let next = session.neighbor(1, in: files)
        let layout = railWidth != nil ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                                      : AnyLayout(VStackLayout(spacing: 12))
        return layout {
            ZStack {
                DrivePlayerPicture(playback: session.playback, isAudio: movie.isAudio)
                    .frame(height: height)
                playbackFeedback(movie, next: next)
                    .padding(12)
            }
            .background(.black)
            .clipShape(RoundedRectangle(cornerRadius: 20))

            DriveTransport(playback: session.playback, scrubbing: $scrubbing,
                           previous: session.neighbor(-1, in: files), next: next,
                           open: session.select, cinema: false, toggleCinema: { cinema.toggle() },
                           compactRail: railWidth != nil)
                .frame(maxWidth: railWidth ?? .infinity)
                .glamoGlass(in: RoundedRectangle(cornerRadius: 18), tint: GlamoStyle.paper, mediaBackdrop: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func immersivePlayer(_ movie: PracticeRecording, files: [PracticeRecording],
                                 width: CGFloat, height: CGFloat, extendsVideo: Bool) -> some View {
        let next = session.neighbor(1, in: files)
        let short = height < 400
        let compactControls = short || width < 280 || typeSize.isAccessibilitySize
        let showingOverlay = showingVideoOptions || showingVideoRates
        let scrollTransport = height < 228 || (typeSize.isAccessibilitySize && height < 370)
        let transport = DriveTransport(playback: session.playback, scrubbing: $scrubbing,
                                       previous: session.neighbor(-1, in: files), next: next,
                                       open: session.select, cinema: true, toggleCinema: { cinema.toggle() },
                                       compactRail: false,
                                       stacksVideoActions: width < 350 && typeSize.isAccessibilitySize,
                                       showingVideoRates: $showingVideoRates, queueAction: { queuePresented = true })
            .frame(maxWidth: 1000)
            .pageHorizontalMargins()
            .padding(.bottom, short ? 4 : 0)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                videoTransportHeight = $0
            }

        return VStack(spacing: 4) {
            immersiveHeader(movie)
                .pageHorizontalMargins()
                .padding(.top, short ? 4 : 10)

            if scrollTransport {
                ScrollView {
                    VStack(spacing: 8) {
                        playbackFeedback(movie, next: next, overVideo: true, compact: true)
                            .pageHorizontalMargins()
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity)
                        transport
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                let feedback = playbackFeedback(movie, next: next, overVideo: true, compact: compactControls)
                    .pageHorizontalMargins()
                    .padding(.vertical, 6)
                ViewThatFits(in: .vertical) {
                    feedback.fixedSize(horizontal: false, vertical: true)
                    ScrollView { feedback.frame(maxWidth: .infinity) }
                        .scrollBounceBehavior(.basedOnSize)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                transport
            }
        }
        .background {
            DrivePlayerPicture(playback: session.playback, isAudio: movie.isAudio, immersive: true)
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.65), location: 0),
                        .init(color: .clear, location: 0.13),
                        .init(color: .clear, location: 0.27),
                        .init(color: .clear, location: 0.73),
                        .init(color: .black.opacity(0.30), location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .ignoresSafeArea(.container, edges: extendsVideo ? .all : [])
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .modifier(PlayerGestureNotice(playback: session.playback, enabled: !showingOverlay && !scrubbing && !queuePresented))
        .allowsHitTesting(!showingOverlay)
        .accessibilityHidden(showingOverlay)
        .overlay {
            if showingVideoOptions {
                DriveItemSheet(item: .file(movie), pausePlayback: session.pause,
                               closeVideoOptions: { showingVideoOptions = false })
                    .transition(.opacity)
            } else if showingVideoRates {
                DriveVideoSpeedOverlay(playback: session.playback, landscape: width > height,
                                       bottomClearance: scrollTransport ? 0 : videoTransportHeight) {
                    showingVideoRates = false
                }
                .background(Color.black.opacity(0.45).ignoresSafeArea())
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showingOverlay)
    }

    private func playbackFeedback(_ movie: PracticeRecording, next: PracticeRecording?,
                                  overVideo: Bool = false, compact: Bool = false) -> some View {
        DrivePlaybackFeedback(playback: session.playback, movie: movie,
                              hasFinished: session.hasFinished,
                              allowsReview: session.expanded && !movie.isAudio && !scrubbing &&
                                  fileOptions == nil && !showingVideoRates && !showingVideoOptions,
                              playNext: next.map { file in { session.select(file) } },
                              retry: { session.retry(movie) },
                              overVideo: overVideo, compact: compact)
    }

    private func immersiveHeader(_ movie: PracticeRecording) -> some View {
        HStack(spacing: 10) {
            minimizeButton(overVideo: true)

            DriveInlineTitle(text: movie.displayName.driveTitle)
                .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.68), radius: 3, y: 1)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)

            Button { cinema = false } label: { PlayerFitIcon(inward: true) }
                .buttonStyle(DriveVideoButtonStyle()).accessibilityLabel("Exit full screen")
            Button { showingVideoOptions = true } label: {
                Glyph(symbol: .driveMore, size: 17, tint: .white)
            }
            .buttonStyle(DriveVideoButtonStyle())
            .accessibilityLabel("File options")
            .accessibilityFocused($videoOptionsFocused)
            .onChange(of: showingVideoOptions) { wasShowing, isShowing in
                if wasShowing && !isShowing { videoOptionsFocused = true }
            }
        }
    }

    private func playerHeader(_ movie: PracticeRecording, showsFileTitle: Bool,
                              locateCurrent: (() -> Void)?) -> some View {
        HStack(spacing: 10) {
            minimizeButton().layoutPriority(1)
            if showsFileTitle {
                fileTitle(movie, pinned: true)
            } else {
                Spacer(minLength: 0)
            }
            if let locateCurrent {
                IconButton(symbol: .driveList, label: "Locate current file", glass: true, action: locateCurrent)
                    .fixedSize()
            }
            IconButton(symbol: .driveMore, label: "File options", glass: true) { fileOptions = movie }
                .fixedSize()
        }
    }

    @ViewBuilder
    private func minimizeButton(overVideo: Bool = false) -> some View {
        if overVideo {
            Button(action: minimizePlayer) {
                Glyph(symbol: .back, size: 16, tint: .white)
            }
            .buttonStyle(DriveVideoButtonStyle())
            .accessibilityLabel("Back to mini player")
        } else {
            labeledMinimizeButton
        }
    }

    private func minimizePlayer() {
        session.playback.discardReviewOpportunity()
        session.checkpoint()
        session.expanded = false
    }

    private var labeledMinimizeButton: some View {
        let arrow = Glyph(symbol: .back, size: 16, tint: GlamoStyle.accent)
            .accessibilityHidden(true)
        return Button(action: minimizePlayer) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    arrow
                    LocalizedText("Back to mini player")
                        .font(.glam(.footnote, weight: .semibold))
                        .fixedSize()
                }
                .padding(.horizontal, 12)
                arrow
            }
            .foregroundStyle(GlamoStyle.accent)
            .padding(.vertical, 4)
            .frame(minWidth: 44, minHeight: 44)
            .glamoGlass(in: Capsule(), tint: GlamoStyle.paperMuted, interactive: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Back to mini player")
    }

    private func fileTitle(_ movie: PracticeRecording, pinned: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Group {
                if pinned { DriveInlineTitle(text: movie.displayName.driveTitle) }
                else { Text(verbatim: movie.displayName.driveTitle) }
            }
            .font(.glam(.headline)).foregroundStyle(GlamoStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            if let folder = library.folders.first(where: { $0.id == movie.folderID }) {
                if pinned { DriveInlineTitle(text: folder.name) }
                else { Text(verbatim: folder.name) }
            } else {
                LocalizedText("On this device")
            }
        }
        .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DrivePlayerQueue: View {
    @ObservedObject var playback: PlaybackController
    @Binding var isExpanded: Bool
    @Environment(\.locale) private var locale
    let files: [PracticeRecording]
    let current: PracticeRecording
    let hasFinished: Bool
    let select: (PracticeRecording) -> Void
    let locateCurrent: () -> Void

    private var currentStatus: String {
        if playback.error != nil { return "Playback failed" }
        if playback.isLoading {
            return playback.player.currentItem?.status == .readyToPlay ? "Buffering…" : "Loading…"
        }
        if hasFinished && !playback.intendsPlayback { return "Playback finished" }
        return playback.isPlaying ? "Now playing" : "Current file"
    }

    var body: some View {
        let status = currentStatus
        let summary = VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: current.displayName)
                .font(.glam(.subheadline, weight: .medium)).foregroundStyle(GlamoStyle.ink)
            LocalizedText(status)
                .font(.glam(.footnote, weight: .semibold))
                .foregroundStyle(playback.error == nil ? DriveStyle.link : GlamoStyle.danger)
            if let index = files.firstIndex(where: { $0.id == current.id }) {
                LocalizedText("File %@ of %@", (index + 1).formatted(.number.locale(locale)),
                              files.count.formatted(.number.locale(locale)))
                    .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        let locateButton = Button(action: locateCurrent) {
            LocalizedText("Locate current file")
        }
        .buttonStyle(CompactActionStyle(embedded: true))

        return VStack(alignment: .leading, spacing: 8) {
            Button { isExpanded.toggle() } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        LocalizedText("Play queue").font(.glam(.headline))
                        if !isExpanded {
                            summary
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Glyph(symbol: .back, size: 13, tint: GlamoStyle.accent)
                        .rotationEffect(.degrees(isExpanded ? 90 : -90))
                        .accessibilityHidden(true)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityValue(Text(LocalizedStringKey(isExpanded ? "Expanded" : "Collapsed")))
            if isExpanded {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        summary
                        locateButton
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        summary
                        locateButton
                    }
                }
                Divider().overlay(GlamoStyle.line).allowsHitTesting(false)
                LazyVStack(spacing: 4) {
                    ForEach(files) { file in
                        let active = file.id == current.id
                        Button { select(file) } label: {
                            DriveQueueRow(file: file, currentStatus: active ? status : nil)
                        }
                        .buttonStyle(PressStyle()).accessibilityAddTraits(active ? .isSelected : [])
                        .id(file.id)
                    }
                }
            }
        }
        .padding(12)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 18), tint: GlamoStyle.surface)
    }
}

private struct DriveQueueRow: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var measuredDuration: Double?
    let file: PracticeRecording
    let currentStatus: String?

    private var storedDuration: Double? {
        [file.duration, file.viewing?.duration].compactMap { $0 }.first { $0.isFinite && $0 > 0 }
    }

    var body: some View {
        let active = currentStatus != nil
        let duration = (storedDuration ?? measuredDuration).map(durationLabel)
            ?? L10n.text("Unavailable", language: AppLanguage.from(locale))
        HStack(alignment: .top, spacing: 10) {
            if !typeSize.isAccessibilitySize {
                DriveThumbnail(movie: file).frame(width: 56, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 4) {
                if let currentStatus {
                    LocalizedText(currentStatus)
                        .font(.glam(.footnote, weight: .semibold))
                        .foregroundStyle(currentStatus == "Playback failed" ? GlamoStyle.danger : DriveStyle.link)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: file.displayName.driveTitle)
                    .font(.glam(.subheadline, weight: active ? .semibold : .regular))
                    .foregroundStyle(GlamoStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                LocalizedText("Duration · %@", duration)
                    .font(.glam(.footnote)).monospacedDigit().foregroundStyle(GlamoStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .frame(minHeight: 48, alignment: .leading)
        .background(active ? GlamoStyle.paperMuted : .clear, in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .task(id: file.id) {
            measuredDuration = nil
            guard storedDuration == nil else { return }
            let asset = AVURLAsset(url: library.url(for: file))
            guard let seconds = try? await asset.load(.duration).seconds,
                  !Task.isCancelled, seconds.isFinite, seconds > 0 else { return }
            measuredDuration = seconds
        }
    }
}

private struct DrivePlayerPicture: View {
    @ObservedObject var playback: PlaybackController
    let isAudio: Bool
    var immersive = false

    var body: some View {
        (immersive || isAudio ? Color.black : GlamoStyle.paperMuted).overlay {
            if isAudio {
                Glyph(symbol: .sound, size: 50, tint: GlamoStyle.paperMuted)
            } else {
                VideoSurface(player: playback.player, fill: immersive)
            }
        }
        .clipped()
    }


}

struct PlayerFitIcon: View {
    let inward: Bool

    var body: some View {
        if inward {
            ZStack {
                ForEach([false, true], id: \.self) { flipped in
                    AssetMask(name: "GlyphDriveExpand", tint: .white)
                        .frame(width: 19, height: 19)
                        .frame(width: 10, height: 10, alignment: .topTrailing)
                        .clipped()
                        .offset(x: -5, y: 5)
                        .rotationEffect(.degrees(flipped ? 180 : 0))
                }
            }
            .frame(width: 20, height: 20)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
        } else {
            Glyph(symbol: .driveExpand, size: 17, tint: .white)
        }
    }
}

struct FullScreenPlayerControlsView: View {
    @ObservedObject var playback: PlaybackController
    let title: String
    let buffering: Bool
    let compact: Bool
    var firstFrameReady = true

    var body: some View {
        if playback.isLoading || !firstFrameReady {
            DrivePlaybackActivityNotice(title: title, buffering: buffering, playback: playback, inlineBuffer: firstFrameReady)
        } else {
            DrivePlaybackControls(playback: playback, overVideo: true, compact: compact)
        }
    }
}

private struct DrivePlaybackFeedback: View {
    @ObservedObject var playback: PlaybackController
    let movie: PracticeRecording
    let hasFinished: Bool
    let allowsReview: Bool
    let playNext: (() -> Void)?
    let retry: () -> Void
    let overVideo: Bool
    let compact: Bool

    var body: some View {
        if let error = playback.error {
            errorNotice(error)
        } else if !playback.isLoading && hasFinished && !playback.intendsPlayback {
            DrivePlaybackEndNotice(playback: playback, allowsReview: allowsReview, playNext: playNext) {
                playback.seek(0)
                playback.play()
            }
        } else if overVideo {
            FullScreenPlayerControlsView(playback: playback, title: movie.displayName,
                                         buffering: playback.player.currentItem?.status == .readyToPlay, compact: compact)
        } else if playback.isLoading {
            DrivePlaybackActivityNotice(title: movie.displayName,
                                        buffering: playback.player.currentItem?.status == .readyToPlay, playback: playback)
        }
    }

    private func errorNotice(_ error: String) -> some View {
        let details = VStack(alignment: .leading, spacing: 5) {
            LocalizedText("Playback failed")
                .font(.glam(.headline)).foregroundStyle(GlamoStyle.danger)
                .accessibilityAddTraits(.isHeader)
            LocalizedText(error)
                .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)

        let retryButton = Button(action: retry) {
            LocalizedText("Retry")
        }
        .buttonStyle(GlamoActionStyle(fillsWidth: false))

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                details
                Spacer(minLength: 0)
                retryButton
            }
            VStack(alignment: .leading, spacing: 12) {
                details
                retryButton
            }
        }
        .frame(maxWidth: 400, alignment: .leading)
        .padding(14)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 16), tint: GlamoStyle.surface, mediaBackdrop: true)
    }
}

struct DrivePlaybackEndNotice: View {
    @Environment(\.requestReview) private var requestReview
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var accountAccess: AccountAccessFlow
    @EnvironmentObject private var capacity: CloudSpaceStore
    @ObservedObject var playback: PlaybackController
    let allowsReview: Bool
    let playNext: (() -> Void)?
    let replay: () -> Void

    @EnvironmentObject private var modalHost: AppModalHost
    @State private var requestingReview = false

    private var canRequestReview: Bool {
        allowsReview && modalHost.activeModal == nil && phase == .active && ads.canPresentGuide && !commerce.busy &&
            !commerce.preparingPurchase && !accountAccess.isBusy && !capacity.isSaving
    }

    var body: some View {
        Group {
            if playback.requestedReviewAtEnd {
                Button(action: replay) {
                    Glyph(symbol: .retry, size: 23, tint: .white)
                }
                .buttonStyle(DriveVideoButtonStyle(diameter: 60))
                .accessibilityLabel("Play again")
            } else {
                endCard
            }
        }
    }

    private var endCard: some View {
        let replayButton = Button(action: replay) {
            actionLabel("Play again", primary: playNext == nil)
        }

        return VStack(spacing: 16) {
            VStack(spacing: 5) {
                LocalizedText("Playback finished")
                    .font(.glam(.title3, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if playback.timeline.duration > 0 {
                    HStack(spacing: 6) {
                        Glyph(symbol: .clock, size: 14, tint: .white)
                        LocalizedText("Duration · %@", durationLabel(playback.timeline.duration))
                            .font(.glam(.subheadline, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(.white.opacity(0.82))
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if let playNext {
                let nextButton = Button {
                    playback.discardReviewOpportunity()
                    playNext()
                } label: {
                    actionLabel("Next", primary: true)
                }
                .accessibilityLabel(Text(verbatim: L10n.text("Next file", language: AppLanguage.from(locale))))

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        nextButton
                        replayButton
                    }
                    VStack(spacing: 8) {
                        nextButton
                        replayButton
                    }
                }
            } else {
                replayButton
            }
        }
        .buttonStyle(PressStyle())
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: 368)
        .modifier(DriveVideoGlass(shape: RoundedRectangle(cornerRadius: 24, style: .continuous),
                                  shade: 0.56, regular: true))
        .opacity(requestingReview ? 0 : 1)
        .allowsHitTesting(!requestingReview)
        .accessibilityHidden(requestingReview)
        .onChange(of: canRequestReview, initial: true) { _, allowed in
            if !allowed { playback.discardReviewOpportunity() }
        }
        .onDisappear { playback.discardReviewOpportunity() }
        .task { @MainActor in
            guard let id = playback.reviewOpportunity, canRequestReview else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled, canRequestReview, playback.reviewOpportunity == id, !playback.hasRequestedReview else { return }
            requestingReview = true
            defer { requestingReview = false }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard canRequestReview, playback.claimReviewOpportunity(id) else { return }
            requestReview()
        }
    }

    private func actionLabel(_ title: String, primary: Bool) -> some View {
        HStack(spacing: 7) {
            if title == "Next" {
                AssetMask(name: "PlayerRewind", tint: .white).frame(width: 16, height: 16).rotationEffect(.degrees(180))
            } else {
                Glyph(symbol: .retry, size: 15, tint: .white)
            }
            LocalizedText(title)
                .font(.glam(.subheadline, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
        .background(primary ? DriveStyle.link : (reduceTransparency ? Color(white: 0.30) : Color.white.opacity(0.15)),
                    in: Capsule())
        .contentShape(Capsule())
    }
}

struct DrivePlaybackActivityNotice: View {
    let title: String
    let buffering: Bool
    @ObservedObject var playback: PlaybackController
    var inlineBuffer = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var revealed = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.12)) { tick in
            let phase = reduced ? 0.5 : tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            VStack(spacing: 9) {
                Image("GlamoLaunchMark").resizable().frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(width: 56, height: 56).background(Color.black.opacity(0.54), in: Circle())
                    .overlay { Circle().strokeBorder(AngularGradient(colors: [.white,DriveStyle.link,.white], center: .center), lineWidth: 2).rotationEffect(.degrees(phase*360)) }
                    .background { Circle().fill(DriveStyle.link.opacity(0.4*(1-phase))).scaleEffect(1+phase*0.8) }
                LocalizedText(buffering ? "Buffering…" : "Loading…").font(.glam(.caption, weight: .medium)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                if inlineBuffer {
                    PlaybackBufferBar(playback: playback).frame(width: 88)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
        .opacity(revealed ? 1 : 0).accessibilityHidden(!revealed)
        .task {
            do { try await Task.sleep(for: .milliseconds(250)); try Task.checkCancellation(); revealed = true }
            catch { }
        }
        .onDisappear { revealed = false }
    }
}

private struct DriveTransport: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var scrubbing: Bool
    let previous: PracticeRecording?
    let next: PracticeRecording?
    let open: (PracticeRecording) -> Void
    let cinema: Bool
    let toggleCinema: () -> Void
    let compactRail: Bool
    var stacksVideoActions = false
    var showingVideoRates: Binding<Bool>?
    var queueAction: (() -> Void)? = nil

    var body: some View {
        if cinema {
            VStack(spacing: 0) {
                videoActions.layoutPriority(1)
                progressPanel
            }
        } else {
            VStack(spacing: compactRail ? 8 : 12) {
                progressPanel
                DrivePlaybackControls(playback: playback)
                fileNavigation
                displayControls
            }
            .padding(.horizontal, compactRail ? 10 : 14).padding(.vertical, compactRail ? 8 : 12)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var progressPanel: some View {
        let control = PlayerProgressControl(playback: playback, timeline: playback.timeline, enabled: !playback.isLoading,
                                            canResume: phase == .active, scrubbing: $scrubbing,
                                            tint: cinema ? Color(red: 0.15, green: 0.55, blue: 1) : GlamoStyle.playbackProgress,
                                            showsInlineTimes: true, overVideo: cinema)
        if cinema {
            control.padding(.horizontal, 14)
                .modifier(DriveVideoGlass(shape: Capsule().inset(by: 5), shade: 0.32, regular: true))
        } else {
            control.padding(.horizontal, 10).padding(.top, 8)
        }
    }

    private var videoActions: some View {
        DriveVideoControlGroup {
            HStack(spacing: 6) {
                if let queueAction, previous != nil || next != nil {
                    Button(action: queueAction) {
                        Glyph(symbol: .driveList, size: 18, tint: .white)
                    }.buttonStyle(DriveVideoButtonStyle()).accessibilityLabel("Play queue")
                }
                DriveSpeedButton(playback: playback, compact: true, showingVideoRates: showingVideoRates).fixedSize()
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var fileNavigation: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                fileButton(previous, forward: false)
                fileButton(next, forward: true)
            }
            VStack(spacing: 8) {
                fileButton(previous, forward: false)
                fileButton(next, forward: true)
            }
        }
    }

    private func fileButton(_ file: PracticeRecording?, forward: Bool) -> some View {
        let tint = cinema ? Color.white : (file == nil ? GlamoStyle.secondary : GlamoStyle.accent)
        let arrow = AssetMask(name: "PlayerRewind", tint: tint).frame(width: 17, height: 17)
            .rotationEffect(.degrees(forward ? 180 : 0))
        let button = Button {
            if let file { open(file) }
        } label: {
            if cinema {
                arrow
            } else {
                HStack(spacing: 6) {
                    if !forward { arrow }
                    LocalizedText(forward ? "Next" : "Previous")
                        .font(.glam(.footnote, weight: .semibold))
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    if forward { arrow }
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .background(file == nil ? GlamoStyle.surface.opacity(0.36) : GlamoStyle.paperMuted.opacity(0.66),
                            in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
        }
        return Group {
            if cinema { button.buttonStyle(DriveVideoButtonStyle()) }
            else { button.buttonStyle(PressStyle()) }
        }
        .disabled(file == nil)
        .accessibilityLabel(Text(LocalizedStringKey(forward ? "Next file" : "Previous file")))
    }

    private var displayControls: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                          : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            DriveSpeedButton(playback: playback, compact: compactRail)
            fullScreenButton
        }
    }

    private var fullScreenButton: some View {
        Button(action: toggleCinema) {
            HStack(spacing: 6) {
                Glyph(symbol: .driveExpand, size: 15, tint: GlamoStyle.accent)
                LocalizedText("Full screen").font(.glam(.footnote, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(GlamoStyle.accent)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .frame(minWidth: 44, minHeight: 44)
            .background(GlamoStyle.paperMuted.opacity(0.66), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

struct DrivePlaybackControls: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.layoutDirection) private var layoutDirection
    var overVideo = false
    var compact = false

    private let queue: Bool

    init(playback: PlaybackController, overVideo: Bool = false, compact: Bool = false, queue: Bool = false) {
        self.queue = queue
        _playback = ObservedObject(wrappedValue: playback)
        self.overVideo = overVideo
        self.compact = compact
    }

    var body: some View {
        Group {
            if overVideo {
                DriveVideoControlGroup { controls }
            } else {
                controls
            }
        }
        .environment(\.layoutDirection, overVideo ? .leftToRight : layoutDirection)
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            row(skipSize: overVideo ? (compact ? 44 : 52) : nil,
                playSize: overVideo ? (compact ? 56 : 66) : nil,
                spacing: queue ? 20 : overVideo && !compact ? 14 : 10)
            VStack(spacing: 6) {
                DrivePlayButton(playback: playback, videoDiameter: overVideo ? 56 : nil).fixedSize()
                HStack(spacing: 8) {
                    skip(-10, diameter: overVideo ? 44 : nil)
                    skip(10, diameter: overVideo ? 44 : nil)
                }
            }
        }
    }

    private func row(skipSize: CGFloat?, playSize: CGFloat?, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            skip(-10, diameter: skipSize)
            DrivePlayButton(playback: playback, videoDiameter: playSize, queue: queue).fixedSize()
            skip(10, diameter: skipSize)
        }
    }

    private func skip(_ seconds: Double, diameter: CGFloat?) -> some View {
        let button = Button { playback.seek(playback.timeline.displayedElapsed + seconds) } label: {
            Group {
                if overVideo {
                    VStack(spacing: 1) {
                        AssetMask(name: "PlayerRewind", tint: .white)
                            .frame(width: 18, height: 18)
                            .rotationEffect(.degrees(seconds > 0 ? 180 : 0))
                        Text(verbatim: seconds < 0 ? "−10" : "+10")
                            .font(.glam(.caption2, weight: .semibold)).monospacedDigit()
                            .environment(\.layoutDirection, .leftToRight)
                    }
                } else if queue {
                    AssetMask(name: "PlayerRewind", tint: DriveStyle.ink)
                        .frame(width: 20, height: 20).rotationEffect(.degrees(seconds > 0 ? 180 : 0))
                } else {
                    Text(verbatim: seconds < 0 ? "−10" : "+10")
                        .font(.glam(.caption, weight: .semibold)).monospacedDigit().fixedSize()
                }
            }
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            .foregroundStyle(overVideo ? .white : DriveStyle.link)
            .background(overVideo ? Color.clear : queue ? .white : DriveStyle.link.opacity(0.09), in: Circle())
        }
        return Group {
            if let diameter { button.buttonStyle(DriveVideoButtonStyle(diameter: diameter)) }
            else { button.buttonStyle(PressStyle()) }
        }
        .disabled(playback.isLoading || playback.error != nil)
        .accessibilityLabel(Text(LocalizedStringKey(seconds < 0 ? "Back 10 seconds" : "Forward 10 seconds")))
    }

}

private struct DrivePlayButton: View {
    @ObservedObject var playback: PlaybackController
    var videoDiameter: CGFloat? = nil
    var queue = false

    var body: some View {
        let symbol: GlamoGlyph = playback.intendsPlayback ? .pause : .play
        let label = playback.intendsPlayback ? "Pause" : "Play"
        Group {
            if playback.isLoading {
                ProgressView().frame(width: videoDiameter ?? 44, height: videoDiameter ?? 44)
                    .accessibilityLabel("Loading…")
            } else if queue {
                Button { playback.toggle() } label: {
                    Glyph(symbol: symbol, size: 24, tint: DriveStyle.ink)
                        .frame(width: 66, height: 66).driveToolSurface(in: Circle())
                }.buttonStyle(PressStyle()).accessibilityLabel(LocalizedStringKey(label))
            } else if let videoDiameter {
                Button { playback.toggle() } label: {
                    Glyph(symbol: symbol, size: 26, tint: .white)
                }
                .buttonStyle(DriveVideoButtonStyle(diameter: videoDiameter, prominent: true))
                .accessibilityLabel(LocalizedStringKey(label))
            } else {
                IconButton(symbol: symbol, label: label, tint: GlamoStyle.onAccent) { playback.toggle() }
                    .glamoGlass(in: Circle(), tint: playback.error == nil ? DriveStyle.link : GlamoStyle.controlLine,
                                interactive: playback.error == nil, prominent: true)
            }
        }
        .disabled(playback.error != nil)
    }
}

struct DriveVideoButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var diameter: CGFloat = 40
    var prominent = false

    init(diameter: CGFloat = 40, prominent: Bool = false) {
        self.diameter = diameter
        self.prominent = prominent
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: diameter, minHeight: diameter)
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            .modifier(DriveVideoGlass(shape: Capsule(), prominent: prominent, interactive: isEnabled))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.76 : 1))
    }
}

struct DriveVideoControlGroup<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: 2) { content() }
        } else {
            content()
        }
    }
}

struct DriveVideoGlass<Surface: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let shape: Surface
    var prominent = false
    var shade = 0.35
    var regular = false
    var interactive = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(white: prominent ? 0.27 : 0.16), in: shape)
                .overlay { shape.strokeBorder(.white.opacity(0.24)).allowsHitTesting(false) }
        } else if #available(iOS 26.0, *) {
            let glass: Glass = regular ? .regular : .clear
            content.glassEffect(glass.tint(prominent ? .white.opacity(0.16) : nil)
                .interactive(interactive && !reduceMotion), in: shape)
                .background(.black.opacity(shade), in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            content.background {
                shape.fill(.ultraThinMaterial)
                    .overlay { shape.fill(.black.opacity(shade)) }
                    .overlay { shape.strokeBorder(.white.opacity(0.24)) }
                    .environment(\.colorScheme, .dark)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct DriveSpeedButton: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.locale) private var locale
    @AccessibilityFocusState private var speedFocused: Bool
    @State private var showingRates = false
    let compact: Bool
    var showingVideoRates: Binding<Bool>?
    private var overVideo: Bool { showingVideoRates != nil }

    init(playback: PlaybackController, compact: Bool, showingVideoRates: Binding<Bool>? = nil) {
        _playback = ObservedObject(wrappedValue: playback)
        self.compact = compact
        self.showingVideoRates = showingVideoRates
    }

    var body: some View {
        let button = Button {
            if let showingVideoRates {
                showingVideoRates.wrappedValue = true
            } else {
                showingRates.toggle()
            }
        } label: {
            if overVideo {
                rateLabel.padding(.horizontal, 10).padding(.vertical, 4)
            } else {
                HStack(spacing: 6) {
                    if !compact {
                        LocalizedText("Playback speed")
                            .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    rateLabel
                }
                .padding(.horizontal, compact ? 6 : 11).padding(.vertical, 6)
                .frame(minWidth: 44, minHeight: 44)
                .background(GlamoStyle.surface.opacity(0.44), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
        }
        return Group {
            if overVideo {
                button.buttonStyle(DriveVideoButtonStyle())
            } else {
                button.buttonStyle(PressStyle())
                    .driveDialog(isPresented: $showingRates, title: "Playback speed", bottom: true) { speedPicker }
            }
        }
        .accessibilityLabel("Playback speed")
        .accessibilityValue(Text(verbatim: driveRateText(playback.speed, locale: locale)))
        .accessibilityFocused($speedFocused)
        .onChange(of: showingVideoRates?.wrappedValue) { wasShowing, isShowing in
            if wasShowing == true && isShowing == false { speedFocused = true }
        }
    }

    private var rateLabel: some View {
        Text(verbatim: driveRateText(playback.speed, locale: locale))
            .font(.glam(overVideo ? .caption : .footnote, weight: .semibold)).monospacedDigit()
            .foregroundStyle(overVideo ? .white : GlamoStyle.accent)
            .environment(\.layoutDirection, .leftToRight)
            .fixedSize()
    }

    private var speedPicker: some View {
        DriveSpeedChoices(playback: playback) { showingRates = false }
    }
}

struct DriveVideoSpeedOverlay: View {
    @ObservedObject var playback: PlaybackController
    let landscape: Bool
    let bottomClearance: CGFloat
    var back: (() -> Void)? = nil
    let close: () -> Void

    var body: some View {
        ScrollViewReader { scroll in
            DriveVideoBottomOverlay(title: "Playback speed", landscape: landscape,
                                    bottomClearance: bottomClearance, back: back, close: close) {
                DriveSpeedChoices(playback: playback, overVideo: true, close: close)
                    .onAppear { scroll.scrollTo(playback.speed, anchor: .center) }
            }
        }
    }
}

struct DriveVideoBottomOverlay<Content: View>: View {
    @AccessibilityFocusState private var headingFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var bodyHeight: CGFloat = 160
    @State private var headerHeight: CGFloat = 52
    let title: String
    let landscape: Bool
    var bottomClearance: CGFloat = 0
    var centered = false
    var back: (() -> Void)? = nil
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { canvas in
            let width: CGFloat = landscape && !typeSize.isAccessibilitySize && !centered ? 248 : 410
            let bottom = centered || !landscape ? 0 : min(bottomClearance, max(0, canvas.size.height - headerHeight - 86))
            let lowerInset = centered || landscape || driveHasReservedRegion(canvas)
                ? bottom + 8
                : max(-16, 18 - min(34, canvas.safeAreaInsets.bottom))
            let capacity = max(0, canvas.size.height - lowerInset - 16)
            let scrollHeader = headerHeight > capacity / 2
            let availableHeight = max(0, capacity - (scrollHeader ? 0 : headerHeight))
            let heading = header.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            let alignment: Alignment = centered ? .center : landscape ? .bottomTrailing : .bottom

            ZStack {
                Color.clear
                    .contentShape(Rectangle()).onTapGesture(perform: close)
                    .accessibilityHidden(true)
                VStack(spacing: 0) {
                    if !scrollHeader { heading }
                    ScrollView {
                        VStack(spacing: 0) {
                            if scrollHeader { heading }
                            content()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 20).padding(.bottom, 20)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(bodyHeight, availableHeight))
                }
                .frame(width: min(width, max(0, canvas.size.width - 36)))
                .foregroundStyle(.white)
                .background(DriveStyle.mediaBackground)
                .clipShape(RoundedRectangle(cornerRadius: 27))
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, lowerInset)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
        .onAppear { headingFocused = true }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let back {
                Button(action: back) {
                    Glyph(symbol: .back, size: 16, tint: .white)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel("Back")
            }
            LocalizedText(title).driveFont(18, relativeTo: .headline, weight: .bold)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader).accessibilityFocused($headingFocused)
            Button(action: close) {
                Glyph(symbol: .close, size: 15, tint: .white).frame(width: 34, height: 34)
                    .background(.white.opacity(0.15), in: Circle()).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
        }
        .padding(.leading, 20).padding(.trailing, 15).padding(.top, 15).padding(.bottom, 10)
    }
}

private struct DriveSpeedChoices: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.locale) private var locale
    var overVideo = false
    let close: () -> Void
    private let rates = PlaybackPreferences.rates

    var body: some View {
        VStack(spacing: overVideo ? 0 : 2) {
            ForEach(rates, id: \.self) { speed in
                let selected = speed == playback.speed
                Button {
                    playback.setSpeed(speed)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        Text(verbatim: driveRateText(speed, locale: locale))
                            .driveFont(overVideo ? 15.36 : 16, relativeTo: .subheadline, weight: selected ? .semibold : .regular)
                            .monospacedDigit().environment(\.layoutDirection, .leftToRight)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if selected {
                            Glyph(symbol: .check, size: overVideo ? 20 : 17, tint: DriveStyle.link)
                        }
                    }
                    .foregroundStyle(overVideo ? Color.white
                                               : (selected ? DriveStyle.link : GlamoStyle.ink))
                    .padding(.horizontal, overVideo ? 5 : 6).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, minHeight: overVideo ? 52 : 44)
                    .overlay(alignment: .bottom) {
                        if overVideo && speed != rates.last { Color.white.opacity(0.12).frame(height: 0.5) }
                    }
                    .background(!overVideo && selected ? DriveStyle.link.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }.buttonStyle(PressStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(speed)
            }
        }
    }
}

struct DriveVideoSelectionIndicator: View {
    let selected: Bool

    var body: some View {
        Circle().strokeBorder(.white.opacity(selected ? 0.95 : 0.5))
            .background(selected ? DriveStyle.accent : .clear, in: Circle())
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }
}

func driveRateText(_ speed: Float, locale: Locale) -> String {
    speed.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + "×"
}

struct DrivePlayerTimes: View {
    @ObservedObject var timeline: PlaybackTimeline
    var compact = false
    var fallbackDuration: Double = 0

    var body: some View {
        let elapsed = durationLabel(timeline.displayedElapsed)
        let duration = timeline.duration > 0 ? timeline.duration : fallbackDuration
        let total = duration > 0 ? durationLabel(duration) : "–:––"
        Group {
            if compact {
                Text(verbatim: "\(elapsed) / \(total)")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.glam(.caption2, weight: .medium))
            } else {
                HStack(spacing: 8) {
                    Text(verbatim: elapsed).foregroundStyle(GlamoStyle.ink)
                    Spacer(minLength: 0)
                    Text(verbatim: total)
                }
                .font(.glam(.footnote, weight: .medium))
            }
        }
        .monospacedDigit().foregroundStyle(GlamoStyle.secondary)
        .environment(\.layoutDirection, .leftToRight)
    }
}

struct PlaybackQueueLine<Thumbnail: View>: View {
    let title: String
    let current: Bool
    var popup = false
    var dark = false
    @ViewBuilder let thumbnail: () -> Thumbnail

    var body: some View {
        let size: CGFloat = popup ? 50 : 52
        HStack(spacing: popup ? 8 : 12) {
            thumbnail().frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: popup ? 10 : 12))
            Text(verbatim: title.driveTitle)
                .driveFont(16, relativeTo: .body, weight: popup && current && !dark ? .semibold : .regular)
                .multilineTextAlignment(.leading)
                .foregroundStyle(dark ? Color.white : popup && current ? DriveStyle.link : DriveStyle.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            if current { Glyph(symbol: .check, size: popup ? 20 : 18, tint: DriveStyle.link) }
        }
        .padding(.horizontal, popup ? 1 : 0)
        .frame(minHeight: 68).contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            (dark ? Color.white.opacity(0.1) : DriveStyle.separator).frame(height: 0.5)
        }
    }
}

struct DriveMiniPlayer: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingQueue = false
    let movie: PracticeRecording
    let files: [PracticeRecording]
    let select: (PracticeRecording) -> Void
    let expand: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: expand) {
                HStack(spacing: 8) {
                    if !typeSize.isAccessibilitySize { preview }
                    Text(verbatim: movie.displayName.driveTitle)
                        .font(.glam(.subheadline, weight: .medium))
                        .lineLimit(2).multilineTextAlignment(.leading)
                        .foregroundStyle(DriveStyle.ink)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(PressStyle()).accessibilityHint("Open player")
            if playback.error != nil {
                IconButton(symbol: .retry, label: "Retry", tint: DriveStyle.link) { select(movie) }
            } else {
                IconButton(symbol: playback.intendsPlayback ? .pause : .play, label: playback.intendsPlayback ? "Pause" : "Play",
                           tint: DriveStyle.link) { playback.toggle() }
            }
            IconButton(symbol: .driveList, label: "Play queue", tint: DriveStyle.link, glyphSize: 17) {
                showingQueue = true
            }.disabled(files.isEmpty)
            IconButton(symbol: .close, label: "Close player", tint: DriveStyle.secondary, glyphSize: 16, action: close)
        }
        .padding(8).frame(maxWidth: 560)
        .background(.regularMaterial, in: Capsule())
        .fullScreenCover(isPresented: $showingQueue) { queuePicker.environment(\.colorScheme, .light) }
    }

    private var preview: some View {
        Group {
            if movie.isAudio {
                Glyph(symbol: .sound, size: 18, tint: GlamoStyle.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(GlamoStyle.paperMuted)
            } else {
                VideoSurface(player: playback.player, fill: true, preferredGravity: .resizeAspectFill).background(.black)
            }
        }
        .frame(width: 52, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var queuePicker: some View {
        ScrollViewReader { proxy in
            DriveFloatingDialog(title: "Up next", bottom: true) {
                LazyVStack(spacing: 0) {
                    ForEach(files) { file in
                        let active = file.id == movie.id
                        Button {
                            showingQueue = false
                            select(file)
                        } label: {
                            PlaybackQueueLine(title: file.displayName, current: active, popup: true) {
                                DriveThumbnail(movie: file)
                            }
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .id(file.id)
                    }
                }
            }
            .task(id: movie.id) {
                await Task.yield()
                proxy.scrollTo(movie.id, anchor: .center)
            }
        }
        .foregroundStyle(GlamoStyle.ink)
    }
}

func driveHasReservedRegion(_ container: GeometryProxy) -> Bool {
    guard #available(iOS 27.1, *) else { return false }
    let bounds = CGRect(origin: .zero, size: container.size)
    let regions = container.reservedRegions(kind: .division) + container.reservedRegions(kind: .occlusion)
    return regions.contains { $0.isActive && $0.frame.intersects(bounds) }
}

func drivePaneMargins(in container: GeometryProxy, includesHorizontalFold: Bool = false) -> EdgeInsets {
    guard #available(iOS 27.1, *) else { return EdgeInsets() }
    let bounds = CGRect(origin: .zero, size: container.size)
    let divisions = container.reservedRegions(kind: .division).lazy.filter(\.isActive)
        .map { $0.frame.intersection(bounds) }.filter { !$0.isNull }
    var margins = EdgeInsets()
    if let fold = divisions.first(where: { $0.height > $0.width && $0.minX > 0 && $0.maxX < bounds.maxX }) {
        let leadingWidth = fold.minX
        let trailingWidth = bounds.maxX - fold.maxX
        if leadingWidth >= trailingWidth { margins.trailing = bounds.maxX - fold.minX }
        else { margins.leading = fold.maxX }
    }
    if includesHorizontalFold,
       let fold = divisions.first(where: { $0.width > $0.height && $0.minY > 0 && $0.maxY < bounds.maxY }) {
        let upperHeight = fold.minY
        let lowerHeight = bounds.maxY - fold.maxY
        if upperHeight >= lowerHeight { margins.bottom = bounds.maxY - fold.minY }
        else { margins.top = fold.maxY }
    }
    return margins
}

struct PlaybackBufferBar: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.12)) { tick in
            let item = playback.player.currentItem
            let length = item?.duration.seconds ?? 0
            let end = item?.loadedTimeRanges.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds }.filter(\.isFinite).max() ?? 0
            if length.isFinite && length > 0 && end > 0 {
                DriveMeter(value: min(1, end / length), thickness: 4)
            } else {
                let phase = reduced ? 0.5 : tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                GeometryReader { geometry in
                    LinearGradient(colors: [.clear, DriveStyle.link, .white, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geometry.size.width * 0.45)
                        .offset(x: geometry.size.width * (1.45 * phase - 0.45))
                }.background(Color.white.opacity(0.24)).clipShape(Capsule())
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
}
