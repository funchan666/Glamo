import AVFoundation
import SwiftUI

// Progress ticks belong to the scrubber, not the entire video/control hierarchy.
@MainActor
final class PlaybackTimeline: ObservableObject {
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    // AVPlayer rewinds for replay. Keep the scrubber at the end without changing resume checkpoints.
    @Published fileprivate(set) var showsEndPosition = false
    var displayedElapsed: Double { showsEndPosition ? duration : elapsed }
}

@MainActor
final class PlaybackController: ObservableObject {
    let player = AVPlayer()
    @Published var isPlaying = false
    @Published var isLoading = true
    @Published var error: String?
    let timeline = PlaybackTimeline()
    @Published var muted = false
    @Published var speed: Float = 1
    private(set) var loadedURL: URL?
    var intendsPlayback: Bool { wantsPlayback }
    var onEnd: (() -> Void)?
    @Published private(set) var reviewOpportunity: UUID?
    private static let reviewRequestedKey = "Ecloud.review.requestedAfterVideo"
    private var watchedMilliseconds = IndexSet()
    private var segmentStart: Double?
    private var status: NSKeyValueObservation?
    private var timeStatus: NSKeyValueObservation?
    private var playerStatus: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var timer: Any?
    @Published private var wantsPlayback = false
    private var warming = false
    private var generation = UUID()
    private var pendingSeek: Double?
    private var seeking = false
    private var loadingDeadline: Task<Void, Never>?
    private let usesPlaybackPreferences: Bool

    init(usePlaybackPreferences: Bool = true) {
        usesPlaybackPreferences = usePlaybackPreferences
        speed = usePlaybackPreferences ? PlaybackPreferences.shared.speed : 1
        player.automaticallyWaitsToMinimizeStalling = true
        timer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let item = self.player.currentItem else { return }
                // Read current state, rather than a time captured before an item switch.
                let seconds = self.player.currentTime().seconds
                let length = item.duration.seconds
                let elapsed = seconds.isFinite ? max(0, seconds) : 0
                let duration = length.isFinite ? max(0, length) : 0
                if !self.seeking, self.timeline.elapsed != elapsed { self.timeline.elapsed = elapsed }
                if self.timeline.duration != duration { self.timeline.duration = duration }
            }
        }
        timeStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updatePlaybackState() }
        }
        playerStatus = player.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.prerollIfReady() }
        }
    }
    func load(_ url: URL, autoplay: Bool) {
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        load(item, autoplay: autoplay)
        loadedURL = url
    }
    func load(_ item: AVPlayerItem, autoplay: Bool) {
        release()
        error = nil
        isLoading = true
        if wantsPlayback != autoplay { wantsPlayback = autoplay }
        // Zero leaves buffering/variant selection to AVFoundation for the active video.
        item.preferredForwardBufferDuration = 0
        player.replaceCurrentItem(with: item)
        let token = generation
        status = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.player.currentItem === observed else { return }
                if observed.status == .failed {
                    self.fail(observed.error?.localizedDescription ?? "This clip could not be played.")
                } else if observed.status == .readyToPlay {
                    if self.pendingSeek != nil { self.performPendingSeek() }
                    else if self.wantsPlayback { self.play() }
                    else { self.prerollIfReady() }
                }
                self.updatePlaybackState()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.finishWatchedSegment()
                let completedVideo = self.hasWatchedVideo
                self.watchedMilliseconds.removeAll()
                if !self.usesPlaybackPreferences || PlaybackPreferences.shared.loop {
                    self.seek(0)
                    self.play()
                } else {
                    self.pause()
                    self.seek(0)
                    if self.onEnd != nil {
                        if let duration = self.player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
                            self.timeline.duration = duration
                        }
                        self.timeline.showsEndPosition = true
                    }
                    if completedVideo { self.reviewOpportunity = UUID() }
                    self.onEnd?()
                }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.fail(self.loadedURL?.isFileURL == true
                          ? "This clip could not be played."
                          : "Playback was interrupted. Check your connection and try again.")
            }
        }
    }
    func prepare(_ url: URL) {
        guard loadedURL != url else { return }
        load(url, autoplay: false)
        warming = true
        player.currentItem?.preferredForwardBufferDuration = 3
        prerollIfReady()
    }
    private func prerollIfReady() {
        guard warming, !wantsPlayback, player.rate == 0,
              player.status == .readyToPlay, player.currentItem?.status == .readyToPlay else { return }
        warming = false
        // Silent, bounded next-video warmup; never calls play or consumes an allowance.
        player.preroll(atRate: 1) { _ in }
    }
    func play() {
        guard error == nil, player.currentItem != nil else { return }
        leaveEndState()
        if !wantsPlayback { wantsPlayback = true }
        warming = false
        player.cancelPendingPrerolls()
        player.currentItem?.preferredForwardBufferDuration = 0
        guard player.currentItem?.status == .readyToPlay, !seeking else {
            updatePlaybackState()
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            if audio.category != .playback || audio.mode != .moviePlayback {
                try audio.setCategory(.playback, mode: .moviePlayback)
            }
            try audio.setActive(true)
        } catch { fail("Audio playback is unavailable."); return }
        if segmentStart == nil, usesPlaybackPreferences,
           !UserDefaults.standard.bool(forKey: Self.reviewRequestedKey) {
            segmentStart = player.currentTime().seconds
        }
        // Unlike playImmediately, this respects automaticallyWaitsToMinimizeStalling.
        player.rate = speed
        updatePlaybackState()
    }
    func pause() {
        finishWatchedSegment()
        if wantsPlayback { wantsPlayback = false }
        warming = false
        player.cancelPendingPrerolls()
        player.pause()
        player.currentItem?.preferredForwardBufferDuration = 3
        updatePlaybackState()
    }
    func toggle() { wantsPlayback ? pause() : play() }
    func setMuted(_ value: Bool) { muted = value; player.isMuted = value }
    func setSpeed(_ value: Float) {
        guard value.isFinite, value > 0 else { return }
        speed = value
        if usesPlaybackPreferences { PlaybackPreferences.shared.speed = value }
        if wantsPlayback { play() }
    }
    func seek(_ seconds: Double) {
        guard seconds.isFinite, player.currentItem != nil else { return }
        finishWatchedSegment()
        leaveEndState()
        let length = player.currentItem?.duration.seconds ?? 0
        pendingSeek = max(0, length.isFinite && length > 0 ? min(seconds, length) : seconds)
        player.pause()
        player.cancelPendingPrerolls()
        performPendingSeek()
    }

    // Merge played ranges so seeking past a section or replaying a section cannot inflate coverage.
    private func finishWatchedSegment() {
        guard let start = segmentStart else { return }
        segmentStart = nil
        let end = player.currentTime().seconds
        guard start >= 0, end > start, end < Double(Int.max / 1000) else { return }
        watchedMilliseconds.insert(integersIn: Int(start * 1000)..<Int(end * 1000))
    }

    private var hasWatchedVideo: Bool {
        guard wantsPlayback, !seeking, pendingSeek == nil, error == nil, onEnd != nil,
              let item = player.currentItem, item.presentationSize.width > 0, item.presentationSize.height > 0
        else { return false }
        let duration = item.duration.seconds
        return duration.isFinite && duration > 0 && Double(watchedMilliseconds.count) / 1000 >= duration * 0.9
    }

    private func leaveEndState() {
        if timeline.showsEndPosition { timeline.showsEndPosition = false }
        discardReviewOpportunity()
    }

    func discardReviewOpportunity() {
        if reviewOpportunity != nil { reviewOpportunity = nil }
    }

    // Claim on the main actor immediately before StoreKit, across all players and windows.
    func claimReviewOpportunity(_ id: UUID) -> Bool {
        guard reviewOpportunity == id, !wantsPlayback, !isLoading, error == nil else { return false }
        discardReviewOpportunity()
        guard !UserDefaults.standard.bool(forKey: Self.reviewRequestedKey) else { return false }
        UserDefaults.standard.set(true, forKey: Self.reviewRequestedKey)
        return true
    }

    private func performPendingSeek() {
        guard !seeking, player.currentItem?.status == .readyToPlay, let target = pendingSeek else { return }
        pendingSeek = nil
        seeking = true
        let token = generation
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.seeking = false
                if self.pendingSeek != nil { self.performPendingSeek() }
                else {
                    if finished { self.timeline.elapsed = target }
                    if self.wantsPlayback { self.play() }
                }
            }
        }
    }
    private func updatePlaybackState() {
        let playing = error == nil && wantsPlayback && player.timeControlStatus == .playing
        let loading = error == nil && player.currentItem != nil &&
            (player.currentItem?.status == .unknown || (wantsPlayback && player.timeControlStatus == .waitingToPlayAtSpecifiedRate))
        if isPlaying != playing { isPlaying = playing }
        if isLoading != loading { isLoading = loading }
        if loading, wantsPlayback, loadingDeadline == nil {
            let token = generation
            loadingDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, self.generation == token, self.wantsPlayback, self.isLoading else { return }
                self.fail("This video is taking too long to load. Check your connection and retry.")
            }
        } else if !loading || !wantsPlayback {
            loadingDeadline?.cancel()
            loadingDeadline = nil
        }
    }
    private func fail(_ message: String) {
        pause()
        error = message
        isLoading = false
    }
    func release() {
        generation = UUID()
        pause()
        watchedMilliseconds.removeAll()
        leaveEndState()
        status = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
        pendingSeek = nil
        seeking = false
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        loadedURL = nil
        timeline.elapsed = 0
        timeline.duration = 0
        isLoading = false
    }
    deinit {
        loadingDeadline?.cancel()
        if let timer { player.removeTimeObserver(timer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
    }
}

// Screen-owned: current, previous and next only. No disk download/cache or quota writes.
@MainActor
final class PlaybackPool: ObservableObject {
    @Published private(set) var controllers: [String: PlaybackController] = [:]
    var resolveURL: (LessonClip) -> URL = { $0.playbackURL }
    var checkpoint: ((LessonClip, PlaybackController) -> Void)?
    private var clipsByOccurrence: [String: LessonClip] = [:]
    private var selectedID: String?
    private var nextEntry: PlaybackQueueEntry?
    private var warmupTask: Task<Void, Never>?
    private var warmupID: String?

    func update(clips: [LessonClip], selectedID: String?) {
        update(entries: clips.map { PlaybackQueueEntry(id: $0.id, clip: $0) }, selectedID: selectedID)
    }
    func update(entries: [PlaybackQueueEntry], selectedID: String?) {
        guard let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }) else {
            releaseAll()
            return
        }
        if self.selectedID != selectedID { cancelWarmup() }
        self.selectedID = selectedID
        nextEntry = entries.indices.contains(index + 1) ? entries[index + 1] : nil
        let nearby = entries[max(0, index - 1)...min(entries.count - 1, index + 1)]
        let ids = Set(nearby.map(\.id))
        for (id, controller) in controllers {
            if id != selectedID, controller.error == nil, controller.intendsPlayback,
               let clip = clipsByOccurrence[id] { checkpoint?(clip, controller) }
            if !ids.contains(id) { controller.release() }
            else if id != selectedID, controller.intendsPlayback { controller.pause() }
        }
        var retained: [String: PlaybackController] = [:]
        for entry in nearby {
            let controller = controllers[entry.id] ?? PlaybackController()
            if let url = controller.loadedURL, url != resolveURL(entry.clip) { controller.release() }
            retained[entry.id] = controller
        }
        guard let current = retained[selectedID] else { return }
        if current.loadedURL == nil { current.load(resolveURL(entries[index].clip), autoplay: false) }
        clipsByOccurrence = Dictionary(nearby.map { ($0.id, $0.clip) }, uniquingKeysWith: { first, _ in first })
        // Appending a feed batch should not invalidate every visible video page.
        if controllers.count != retained.count || retained.contains(where: { controllers[$0.key] !== $0.value }) {
            controllers = retained
        }
        if current.isPlaying { prepareNext(after: selectedID) }
    }
    func prepareNext(after id: String) {
        guard id == selectedID, controllers[id]?.isPlaying == true,
              let nextEntry, let upcoming = controllers[nextEntry.id],
              upcoming.loadedURL != resolveURL(nextEntry.clip) else { return }
        guard warmupID != nextEntry.id else { return }
        cancelWarmup()
        warmupID = nextEntry.id
        warmupTask = Task { [weak self] in
            // Let the current stream establish its buffer before competing for bandwidth.
            // These thresholds are app policy, not guarantees from AVFoundation.
            for _ in 0..<24 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.selectedID == id, self.nextEntry?.id == nextEntry.id,
                      let current = self.controllers[id], current.isPlaying else { return }
                guard let item = current.player.currentItem else { return }
                let position = current.player.currentTime().seconds
                let duration = item.duration.seconds
                let ahead = item.loadedTimeRanges.reduce(0.0) { longest, value in
                    let range = value.timeRangeValue
                    let start = range.start.seconds
                    let end = CMTimeRangeGetEnd(range).seconds
                    guard start.isFinite, end.isFinite, position >= start, position <= end else { return longest }
                    return max(longest, end - position)
                }
                let remaining = duration.isFinite ? max(0, duration - position) : 4
                guard position.isFinite, item.isPlaybackLikelyToKeepUp,
                      ahead >= min(4, remaining) else { continue }
                self.controllers[nextEntry.id]?.prepare(self.resolveURL(nextEntry.clip))
                return
            }
        }
    }
    private func cancelWarmup() {
        warmupTask?.cancel()
        warmupTask = nil
        warmupID = nil
    }
    func suspend() {
        cancelWarmup()
        // The active page records its resume intent before pausing itself.
        for (id, controller) in controllers where id != selectedID { controller.pause() }
    }
    func trimMemory() {
        cancelWarmup()
        for (id, controller) in controllers where id != selectedID { controller.release() }
        controllers = controllers.filter { $0.key == selectedID }
    }
    func releaseAll() {
        cancelWarmup()
        for (id, controller) in controllers where controller.error == nil && controller.intendsPlayback {
            if let clip = clipsByOccurrence[id] { checkpoint?(clip, controller) }
        }
        controllers.values.forEach { $0.release() }
        clipsByOccurrence = [:]
        controllers = [:]
        selectedID = nil
        nextEntry = nil
    }
    deinit { warmupTask?.cancel() }
}

struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer
    var fill = true
    var onReadyForDisplay: ((Bool) -> Void)?
    var preferredGravity: AVLayerVideoGravity?
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        let coordinator = context.coordinator
        coordinator.onReadyForDisplay = onReadyForDisplay
        coordinator.observation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak coordinator] layer, _ in
            Task { @MainActor [weak coordinator, weak layer] in
                guard let layer else { return }
                coordinator?.onReadyForDisplay?(layer.isReadyForDisplay)
            }
        }
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) {
        context.coordinator.onReadyForDisplay = onReadyForDisplay
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.prefersFill = fill
        view.preferredGravity = preferredGravity
    }
    static func dismantleUIView(_ view: PlayerLayerView, coordinator: Coordinator) {
        coordinator.observation = nil
        coordinator.onReadyForDisplay = nil
        view.playerLayer.player = nil
    }
    final class Coordinator {
        var observation: NSKeyValueObservation?
        var onReadyForDisplay: ((Bool) -> Void)?
    }
}
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var prefersFill = true { didSet { if prefersFill != oldValue { updateGravity() } } }
    var preferredGravity: AVLayerVideoGravity? { didSet { if preferredGravity != oldValue { updateGravity() } } }
    // Portrait videos fill a tall container. On a wide container (iPhone Duo inner
    // display, split view) fill would crop the face and hands, so fit instead.
    // Decided from the live bounds, never from device model or orientation.
    override func layoutSubviews() {
        super.layoutSubviews()
        updateGravity()
    }
    private func updateGravity() {
        let size = bounds.size
        let tall = size.height > 0 && size.width / size.height < 0.8
        let gravity = preferredGravity ?? (prefersFill && tall ? .resizeAspectFill : .resizeAspect)
        if playerLayer.videoGravity != gravity { playerLayer.videoGravity = gravity }
    }
}
func durationLabel(_ seconds: Double) -> String {
    let safe = seconds.isFinite ? max(0, seconds) : 0
    let number = Int(min(safe, 359999))
    return String(format: "%d:%02d", number / 60, number % 60)
}
