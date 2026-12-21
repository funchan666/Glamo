import SwiftUI
import Photos
@preconcurrency import AVFoundation

private struct LocalPlaybackPauseKey: EnvironmentKey { static let defaultValue: () -> Void = {} }
private struct OwnedCloudPlaybackKey: EnvironmentKey { static let defaultValue = false }
private struct SharedPreviewOwnerKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var ownedCloudPlayback: Bool {
        get { self[OwnedCloudPlaybackKey.self] }
        set { self[OwnedCloudPlaybackKey.self] = newValue }
    }
    var pauseLocalPlayback: () -> Void {
        get { self[LocalPlaybackPauseKey.self] }
        set { self[LocalPlaybackPauseKey.self] = newValue }
    }
    var sharedPreviewOwner: String? {
        get { self[SharedPreviewOwnerKey.self] }
        set { self[SharedPreviewOwnerKey.self] = newValue }
    }
}

extension CommerceStore {
    func canPlaySharedPreview(owner: String?, owned: Bool = false) -> Bool {
        guard let owner else { return !owned }
        return api.session?.userId.value == owner && (owned || hasVerifiedMembership)
    }
}

private enum CloudSaveOutcome: String, Identifiable {
    case saved = "Saved Successfully"
    case existing = "Already Saved"

    var id: String { rawValue }
}

private struct CloudSaveConfirmation: View {
    let outcome: CloudSaveOutcome
    let owner: String
    var destination: CloudDriveNode? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @State private var showingFolder = false
    @State private var adGuide = false

    var body: some View {
        Group {
            if showingFolder {
                CloudFolderPage(node: destination, owner: ServiceID(owner))
                    .environment(\.sharedPreviewOwner, nil)
            } else {
                DriveFloatingDialog {
                    VStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 16) {
                            LocalizedText(outcome.rawValue)
                                .driveFont(20, relativeTo: .title3, weight: .semibold)
                                .foregroundStyle(DriveStyle.ink)
                                .accessibilityAddTraits(.isHeader)
                            Text(verbatim: L10n.text("Saved to drive") + " · " + (destination?.name ?? L10n.text("Cloud drive")))
                                .driveFont(14, relativeTo: .subheadline)
                                .foregroundStyle(contrast == .increased ? DriveStyle.ink : DriveStyle.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)

                        action("Open in Files", primary: true) { showingFolder = true }
                            .accessibilityIdentifier("save.openFolder")
                        action("Done", primary: false) { dismiss() }
                            .accessibilityIdentifier("save.cancel")
                    }
                    .padding(16)
                    .background(GlamoStyle.surface)
                }
            }
        }
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .onChange(of: api.session?.userId.value, initial: true) { _, current in
            if current != owner { dismiss() }
        }
    }

    private func action(_ title: String, primary: Bool, perform: @escaping () -> Void) -> some View {
        let blue = contrast == .increased ? DriveStyle.link : DriveStyle.accent
        return Button {
            guard outcome == .saved else { perform(); return }
            ads.atContentBreak(.cloudSave, commerce: commerce, owner: owner, showGuide: { adGuide = true }, then: perform)
        } label: {
            LocalizedText(title)
                .driveFont(20, relativeTo: .body, weight: .semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(primary ? GlamoStyle.onAccent : DriveStyle.ink)
                .background(primary ? blue : GlamoStyle.raised, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

private struct SavedVideoInvitation: ViewModifier {
    @Binding var invitation: EmailInvite?
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @Environment(\.incomingShareID) private var incomingShareID
    @State private var presentedOwner: String?
    @State private var adGuide = false

    func body(content: Content) -> some View {
        content.driveDialog(item: $invitation, maxWidth: 420, onDismiss: {
            guard let owner = presentedOwner else { return }
            presentedOwner = nil
            ads.atContentBreak(.cloudSave, commerce: commerce, owner: owner, showGuide: { adGuide = true })
        }) { invite in
            EmailAccountSheet(invitation: invite)
                .onAppear { presentedOwner = invite.ownerID }
        }
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .onChange(of: incomingShareID) { _, _ in presentedOwner = nil; adGuide = false }
    }
}

@MainActor
struct SharedCloudSaveButton: View {
    let link: String
    let owner: String
    let onPresentationChange: (Bool) -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var space: CloudSpaceStore
    @EnvironmentObject private var email: EmailAccount
    @State private var emailInvite: EmailInvite?
    @State private var confirmation: CloudSaveOutcome?
    @State private var request: UUID?
    @State private var failure: String?
    @State private var showFailure = false
    @State private var showSpace = false

    private var item: DriveCollection {
        DriveCollection(id: link, title: "", coverURL: nil, isFolder: false, clip: nil,
                        externalLinks: link, mediaKind: .video)
    }

    private var saved: Bool {
        space.hasSavedCopy(item, owner: ServiceID(owner)) || space.node(forLink: link, owner: ServiceID(owner)) != nil
    }

    var body: some View {
        Button(action: save) {
            Group {
                if request != nil { ProgressView().controlSize(.small).tint(.white) }
                else { AssetMask(name: saved ? "PlayerSaved" : "PlayerSave", tint: .white).frame(width: 19, height: 19) }
            }
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .glamoGlass(in: Capsule(), interactive: true, mediaBackdrop: true)
        .disabled(saved || request != nil || space.isSaving || api.session?.userId.value != owner)
        .accessibilityLabel(LocalizedStringKey(saved ? "Saved to Ecloud" : "Save to Ecloud"))
        .driveDialog(isPresented: $showSpace) { CloudSpaceNotice(insufficient: true) }
        .fullScreenCover(isPresented: $showFailure) {
            AccountDecisionDialog(title: "Save to Ecloud", message: failure ?? "", confirmTitle: "OK") { showFailure = false }
        }
        .modifier(SavedVideoInvitation(invitation: $emailInvite))
        .fullScreenCover(item: $confirmation) { CloudSaveConfirmation(outcome: $0, owner: owner) }
        .onChange(of: showFailure || showSpace || emailInvite != nil || confirmation != nil) { _, presented in
            onPresentationChange(presented)
        }
        .onDisappear { request = nil }
    }

    private func save() {
        guard !saved, !space.isSaving, request == nil, api.session?.userId.value == owner else { return }
        ads.cancelForegroundOpportunity()
        ads.preloadInterstitial(commerce: commerce)
        let token = UUID()
        request = token
        Task {
            defer { if request == token { request = nil } }
            do {
                let result = try await space.saveSelection([item], api: api, owner: ServiceID(owner))
                if let failure = result.failure { throw failure }
                guard request == token, api.session?.userId.value == owner else { return }
                if result.savedVideo, email.canInvite(.videoSaved, ownerID: owner) {
                    emailInvite = EmailInvite(ownerID: owner)
                } else {
                    confirmation = result.newlySaved.isEmpty ? .existing : .saved
                }
            } catch is CancellationError { }
            catch {
                guard request == token, api.session?.userId.value == owner else { return }
                switch error {
                case CloudSpaceError.insufficientSpace: showSpace = true
                default: failure = error.localizedDescription; showFailure = true
                }
            }
        }
    }
}

struct RemotePlaybackRequest: Identifiable {
    let id = UUID()
    let clips: [LessonClip]
    let selectedID: String
}

private struct DriveRemoteListLabel<Preview: View, Metadata: View>: View {
    let title: String
    let preview: Preview
    let metadata: Metadata
    @Environment(\.dynamicTypeSize) private var typeSize

    init(title: String, @ViewBuilder preview: () -> Preview, @ViewBuilder metadata: () -> Metadata) {
        self.title = title
        self.preview = preview()
        self.metadata = metadata()
    }

    var body: some View {
        HStack(spacing: 12) {
            preview.frame(width: 32, height: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).driveFont(15, relativeTo: .subheadline)
                    .foregroundStyle(DriveStyle.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 1).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                metadata.driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
        }
        .multilineTextAlignment(.leading)
        .padding(.leading, 16).padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 53, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct DriveRemoteFolderCover: View {
    let url: URL?

    var body: some View {
        let edge: CGFloat = 32
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
                    .frame(width: edge, height: edge)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Glyph(symbol: .folder, size: 28, tint: DriveStyle.folder)
                    .frame(width: edge, height: edge)
            }
        }
        .frame(width: edge, height: edge)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct DriveRemoteFolderRow: View {
    let folder: DriveCollection
    let open: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                DriveRemoteListLabel(title: folder.title) {
                    DriveRemoteFolderCover(url: folder.coverURL)
                } metadata: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { details }
                        VStack(alignment: .leading, spacing: 3) { details }
                    }
                }
                Glyph(symbol: .back, size: 11, tint: DriveStyle.secondary)
                    .rotationEffect(.degrees(180))
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var details: some View {
        LocalizedText("Folder")
        if let date = folder.addedAt {
            Text(verbatim: date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
        }
    }
}

@MainActor
private enum DriveRemoteDurationCache {
    static let values: NSCache<NSURL, NSNumber> = {
        let cache = NSCache<NSURL, NSNumber>()
        cache.countLimit = 128
        return cache
    }()
}

@MainActor
private struct DriveRemoteVideoRow: View {
    let clip: LessonClip
    var viewingHistory = false
    let play: (() -> Void)?
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.sharedPreviewOwner) private var sharedOwner
    @State private var measuredDuration: Double?
    @State private var measuringDuration = false

    private var title: String {
        sharedOwner == nil ? library.favorites.first { $0.id == clip.id }?.title ?? clip.title : clip.title
    }
    private var source: URL { library.playbackURL(for: clip) }
    private var position: FileViewingPosition? { library.viewingPosition(clip.id, owner: sharedOwner, owned: false) }
    private var suppliedDuration: Double? {
        [library.savedVideo(clip.id)?.duration, clip.duration, position?.duration]
            .compactMap { $0 }.first { $0.isFinite && $0 > 0 }
    }

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if let play {
                    Button(action: play) { rowLabel }.buttonStyle(PressStyle())
                } else {
                    rowLabel
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            if sharedOwner == nil { DriveRemoteMoreButton(clip: clip) }
        }
        .task(id: sharedOwner == nil ? source : nil) {
            if sharedOwner == nil { await readDuration() }
        }
    }

    private var rowLabel: some View {
        DriveRemoteListLabel(title: title) {
            thumbnail
        } metadata: {
            if sharedOwner == nil || viewingHistory {
                metadata
            } else {
                sharedMetadata
            }
        }
    }

    @ViewBuilder private var sharedMetadata: some View {
        if let duration = clip.duration, duration.isFinite, duration > 0 {
            LocalizedText("Duration · %@", DriveRemoteVideoRows.time(duration)).monospacedDigit()
        }
    }

    private var thumbnail: some View {
        DriveRemotePreview(coverURL: clip.coverURL, size: 32)
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { metadataItems }
                VStack(alignment: .leading, spacing: 3) { metadataItems }
            }
            if viewingHistory, let position, position.duration > 0 {
                DriveMeter(value: position.seconds / position.duration, tint: DriveStyle.accent)
            }
        }
    }

    @ViewBuilder private var metadataItems: some View {
        if viewingHistory, let position {
            Text(verbatim: DriveRemoteVideoRows.time(position.seconds) + " / " + DriveRemoteVideoRows.time(position.duration))
                .monospacedDigit().environment(\.layoutDirection, .leftToRight)
        } else if let duration = suppliedDuration ?? measuredDuration {
            LocalizedText("Duration · %@", DriveRemoteVideoRows.time(duration)).monospacedDigit()
        } else {
            LocalizedText(measuringDuration ? "Loading…" : "Duration unavailable")
        }
        if sharedOwner == nil, let record = library.savedVideo(clip.id) {
            LocalizedText(record.state.title)
                .foregroundStyle(record.state == .failed ? GlamoStyle.danger : GlamoStyle.secondary)
        }
    }

    private func readDuration() async {
        measuredDuration = nil
        measuringDuration = false
        guard suppliedDuration == nil else { return }
        let url = source
        if let cached = DriveRemoteDurationCache.values.object(forKey: url as NSURL) {
            measuredDuration = cached.doubleValue
            return
        }
        measuringDuration = true
        defer { if !Task.isCancelled { measuringDuration = false } }
        let asset = AVURLAsset(url: url)
        let seconds = try? await withTaskCancellationHandler {
            try await asset.load(.duration).seconds
        } onCancel: { asset.cancelLoading() }
        guard !Task.isCancelled, source == url, let seconds, seconds.isFinite, seconds > 0 else { return }
        measuredDuration = seconds
        DriveRemoteDurationCache.values.setObject(NSNumber(value: seconds), forKey: url as NSURL)
    }
}

struct DriveRemoteVideoRows: View {
    let clips: [LessonClip]
    var viewingHistory = false
    var playbackQueue: [LessonClip]? = nil
    var searchContinuation: SearchPlaybackContinuation? = nil
    var fileListStyle = false
    var hasCard = true
    var rowInset: CGFloat = 16
    var rowDate: String? = nil
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var ads: RewardedAds
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.sharedPreviewOwner) private var sharedOwner
    @Environment(\.incomingShareID) private var incomingShareID
    @State private var playing: RemotePlaybackRequest?
    @State private var adGuide = false

    private var canPlay: Bool { commerce.canPlaySharedPreview(owner: sharedOwner) }

    var body: some View {
        Group {
            if hasCard { rowStack.driveGlassCard() }
            else { rowStack }
        }
        .foregroundStyle(DriveStyle.ink)
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .fullScreenCover(item: $playing) { request in
            LinkedVideoView(search: searchContinuation?.query ?? "", initialClips: request.clips,
                            selectedClipID: request.selectedID, initialSearchPage: searchContinuation)
                .environment(\.sharedPreviewOwner, sharedOwner)
        }
        .onChange(of: incomingShareID) { _, _ in playing = nil; adGuide = false }
        .onChange(of: api.session?.userId.value) { _, owner in
            if let sharedOwner, owner != sharedOwner {
                playing = nil
            }
        }
    }

    private var rowStack: some View {
        LazyVStack(spacing: 0) { rows }
    }

    private var rows: some View {
        Group {
            ForEach(clips) { clip in
                if clip.id != clips.first?.id {
                    DriveRowSeparator(leading: viewingHistory ? 88 : 56)
                }
                if fileListStyle || sharedOwner != nil {
                    DriveRemoteVideoRow(clip: clip, viewingHistory: viewingHistory,
                                        play: canPlay ? { open(clip) } : nil)
                } else { savedRow(clip) }
            }
        }
    }

    private func open(_ clip: LessonClip) {
        guard canPlay, playing == nil else { return }
        var queue = playbackQueue ?? clips
        if !queue.contains(where: { $0.id == clip.id }) { queue.insert(clip, at: 0) }
        let request = RemotePlaybackRequest(clips: queue, selectedID: clip.id)
        pauseLocalPlayback()
        ads.atContentBreak(.playTap, commerce: commerce, owner: api.session?.userId.value, showGuide: { adGuide = true }) {
            if canPlay { playing = request }
        }
    }

    private func savedRow(_ clip: LessonClip) -> some View {
        let record = library.savedVideo(clip.id)
        let position = viewingHistory ? library.viewingPosition(clip.id, owner: sharedOwner, owned: false) : nil
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                                  : AnyLayout(HStackLayout(spacing: 8))
        return HStack(spacing: 2) {
            Button {
                open(clip)
            } label: {
                HStack(spacing: 6) {
                    layout {
                        DriveRemotePreview(coverURL: clip.coverURL, size: viewingHistory ? 64 : 32,
                                           progress: position.map { $0.seconds / max(1, $0.duration) })
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: library.favorites.first(where: { $0.id == clip.id })?.title ?? clip.title)
                                .driveFont(15, relativeTo: .subheadline)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                            savedMetadata(record, clip: clip, position: position)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.leading, rowInset).padding(.vertical, viewingHistory ? 8 : 5)
                .frame(minHeight: viewingHistory ? 80 : 53)
                .contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            DriveRemoteMoreButton(clip: clip)
        }
    }

    private func savedMetadata(_ record: SavedVideo?, clip: LessonClip,
                               position: FileViewingPosition?) -> some View {
        let duration = position.map { Self.time($0.seconds) + " / " + Self.time($0.duration) }
            ?? (record?.duration ?? clip.duration).map(Self.time)
        let detail = [rowDate, duration].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            if !detail.isEmpty { Text(verbatim: detail).monospacedDigit().lineLimit(2) }
            if let record, !viewingHistory, record.state != .ready || detail.isEmpty {
                LocalizedText(record.state.title)
                    .foregroundStyle(record.state == .failed ? GlamoStyle.danger : DriveStyle.secondary)
            } else if detail.isEmpty {
                LocalizedText("Video")
            }
        }
        .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) else { return "0:00" }
        let value = Int(seconds)
        return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
            : String(format: "%d:%02d", value / 60, value % 60)
    }
}

private struct DriveRemotePreview: View {
    let coverURL: URL?
    let size: CGFloat
    var progress: Double? = nil

    var body: some View {
        AsyncImage(url: coverURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Glyph(symbol: .feed, size: size > 32 ? 23 : 16, tint: DriveStyle.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(GlamoStyle.paper)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottom) {
            if let progress { DriveMeter(value: progress, tint: DriveStyle.accent) }
        }
        .clipShape(RoundedRectangle(cornerRadius: size > 32 ? 12 : 8))
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}

private struct DriveRemoteMoreButton: View {
    let clip: LessonClip
    @EnvironmentObject private var library: LibraryStore
    @State private var showingMenu = false
    private var title: String { library.favorites.first { $0.id == clip.id }?.title ?? clip.title }
    var body: some View {
        IconButton(symbol: .driveMore, label: "Video options", tint: DriveStyle.secondary, glyphSize: 16) {
            showingMenu = true
        }
        .frame(width: 44, height: 44).fixedSize()
        .accessibilityValue(Text(verbatim: title))
        .driveDialog(isPresented: $showingMenu) { DriveRemoteVideoActions(clip: clip) }
    }
}

struct DriveRemoteVideoActions: View {
    let clip: LessonClip
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var quota: QuotaStore
    @State private var renaming = false
    @State private var moving = false
    @State private var deleting = false
    @State private var exporting = false
    @State private var collectionPrompt = false
    @State private var collectionMembership = false
    @State private var moveAfterSaving = false
    @State private var resumeSavingAfterPrompt = false
    @State private var error: String?
    private var saved: Bool { library.isSaved(clip) }
    private var title: String { library.favorites.first { $0.id == clip.id }?.title ?? clip.title }

    var body: some View {
        VStack(spacing: 8) {
            fileSummary(compact: false)
            menuDivider
            menuActions
        }
        .padding(16)
        .foregroundStyle(DriveStyle.ink)
        .preferredColorScheme(.light)
        .accessibilityAction(.escape) { dismiss() }
        .driveDialog(isPresented: $renaming) {
            DriveNameSheet(title: "Rename", startingName: title) { try library.renameSavedVideo(clip.id, to: $0) }
        }
        .driveDialog(isPresented: $moving, maxWidth: 420, title: "Move to folder") { SavedVideoMoveSheet(clip: clip) }
        .fullScreenCover(isPresented: $exporting) { RemoteVideoExportView(clip: clip) }
        .fullScreenCover(isPresented: $deleting) {
            AccountDecisionDialog(title: "Remove saved video", message: "The offline copy will be removed. Your playback history and original video stay available.",
                                  confirmTitle: "Remove saved video", destructive: true, cancel: { deleting = false }) {
                do { try library.removeSavedVideo(clip.id); deleting = false; dismiss() }
                catch { self.error = error.localizedDescription; deleting = false }
            }
        }
        .fullScreenCover(isPresented: $collectionPrompt, onDismiss: {
            guard resumeSavingAfterPrompt else { return }
            resumeSavingAfterPrompt = false
            if !saved, quota.mayCollect(premium: commerce.premium) { save(moveAfter: moveAfterSaving) }
        }) {
            WatchLimitPrompt(showingMembership: $collectionMembership, kind: .collect, finish: finishSaving)
                .fullScreenCover(isPresented: $collectionMembership, onDismiss: {
                    if commerce.premium { finishSaving() }
                }) { MembershipView() }
        }
    }

    private func fileSummary(compact: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if !compact, !typeSize.isAccessibilitySize {
                AsyncImage(url: clip.coverURL) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else {
                        Glyph(symbol: .feed, size: 24, tint: GlamoStyle.accent)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(GlamoStyle.paper)
                    }
                }
                .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title).font(.glam(.subheadline, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityLabel(Text(verbatim: title))
                LocalizedText(saved ? "Video saved" : "Not saved")
                    .font(.glam(.caption, weight: .medium))
                    .foregroundStyle(saved ? GlamoStyle.accent : GlamoStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            IconButton(symbol: .close, label: "Close", glyphSize: 13) { dismiss() }
                .frame(width: 44, height: 44).fixedSize()
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 8).padding(.top, 6).padding(.bottom, 4)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var menuActions: some View {
        VStack(spacing: 2) {
            DriveRemoteMenuOption(title: saved ? "Video saved" : "Save video",
                                  hint: saved ? nil : "Saves a copy for offline playback.",
                                  image: saved ? "PlayerSaved" : "PlayerSave", selected: saved,
                                  action: saved ? nil : { save(moveAfter: false) })
            DriveRemoteDownloadOption(clipID: clip.id, record: library.savedVideo(clip.id),
                                      saved: saved, cache: library.offline) { save(moveAfter: false) }
            if let record = library.savedVideo(clip.id), record.state == .failed {
                ErrorNote(message: record.failure ?? "Download failed").padding(.horizontal, 8)
            }
            DriveRemoteMenuOption(title: "Export video", hint: "MP4 and M4A export", glyph: .driveShare,
                                  tint: Color(red: 0.16, green: 0.72, blue: 0.90)) { exporting = true }
            DriveRemoteMenuOption(title: "Rename", hint: saved ? nil : "Save this video first.", glyph: .edit) {
                renaming = true
            }.disabled(!saved)
            DriveRemoteMenuOption(title: "Move to folder", hint: saved ? nil : "Saves the video before moving it.",
                                  glyph: .driveFolder, tint: Color(red: 0.22, green: 0.68, blue: 0.37)) {
                if saved { moving = true } else { save(moveAfter: true) }
            }
            menuDivider.padding(.vertical, 5)
            DriveRemoteMenuOption(title: "Delete", detail: saved ? "Removes the saved copy only." : nil,
                                  hint: saved ? nil : "No saved copy to remove.",
                                  glyph: .close, tint: GlamoStyle.danger, role: .destructive) { deleting = true }
                .disabled(!saved)
            if let error { ErrorNote(message: error).padding(.horizontal, 10) }
        }
    }

    private var menuDivider: some View {
        Divider().overlay(GlamoStyle.line).padding(.horizontal, 10)
            .accessibilityHidden(true)
    }

    private func save(moveAfter: Bool) {
        moveAfterSaving = moveAfter
        guard quota.mayCollect(premium: commerce.premium) else { collectionPrompt = true; return }
        var charged = false
        do {
            if !library.isSaved(clip) {
                try quota.recordCollection(premium: commerce.premium)
                charged = !commerce.premium
                try library.saveVideo(clip)
            }
            if moveAfter { moving = true }
        } catch {
            if charged { quota.refundCollection() }
            self.error = error.localizedDescription
        }
    }
    private func finishSaving() {
        resumeSavingAfterPrompt = !saved && quota.mayCollect(premium: commerce.premium)
        collectionPrompt = false
    }
}

private struct DriveRemoteMenuOption: View {
    let title: String
    var detail: String? = nil
    var hint: String? = nil
    var glyph: GlamoGlyph = .feed
    var image: String? = nil
    var tint: Color = GlamoStyle.accent
    var selected = false
    var progress: Double? = nil
    var role: ButtonRole? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(role: role, action: action) { label }.buttonStyle(PressStyle())
            } else {
                label.accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityHint(LocalizedStringKey(hint ?? ""))
    }

    private var label: some View {
        HStack(spacing: 8) {
            Group {
                if let image { Image(image).resizable().scaledToFit() }
                else {
                    Glyph(symbol: glyph, size: 17, tint: .white)
                        .frame(width: 32, height: 32)
                        .background(tint, in: RoundedRectangle(cornerRadius: 9))
                }
            }
            .frame(width: 32, height: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                LocalizedText(title).driveFont(16, relativeTo: .subheadline, weight: .medium)
                    .foregroundStyle(role == .destructive || selected ? tint : DriveStyle.ink)
                if let detail {
                    LocalizedText(detail).font(.glam(.caption))
                        .foregroundStyle(GlamoStyle.secondary)
                }
                if let progress {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { downloadProgress(progress) }
                        VStack(alignment: .leading, spacing: 5) { downloadProgress(progress) }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(selected ? GlamoStyle.accent.opacity(0.09) : role == .destructive ? GlamoStyle.danger.opacity(0.05) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func downloadProgress(_ value: Double) -> some View {
        DriveMeter(value: value, tint: tint, thickness: 3).frame(minWidth: 40)
        Text(value, format: .percent.precision(.fractionLength(0)))
            .font(.glam(.caption, weight: .medium)).monospacedDigit().foregroundStyle(GlamoStyle.secondary)
            .fixedSize()
    }
}

private struct DriveRemoteDownloadOption: View {
    let clipID: String
    let record: SavedVideo?
    let saved: Bool
    @ObservedObject var cache: OfflineVideoCache
    let save: () -> Void

    private var title: String {
        switch record?.state {
        case .downloading: "Downloading…"
        case .paused: "Resume download"
        case .ready: "Available offline"
        case .failed: "Retry download"
        default: "Download video"
        }
    }

    private var detail: String? {
        guard saved else { return nil }
        if record?.state == .ready, let size = record?.byteCount, size > 0 {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        if record?.state == .queued { return record?.state.title }
        return nil
    }

    private var progress: Double? {
        guard record?.state == .downloading || record?.state == .paused,
              let value = cache.progress[clipID], value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    var body: some View {
        DriveRemoteMenuOption(title: title, detail: detail,
                              hint: record?.state == .failed ? record?.failure : saved ? nil : "Saves the video before downloading.",
                              glyph: .driveActivity,
                              tint: Color(red: 0.98, green: 0.58, blue: 0.15), progress: progress,
                              action: record?.state == .ready || record?.state == .downloading ? nil : {
            if saved { cache.enqueue(clipID) } else { save() }
        })
    }
}

struct DriveCollectionRows: View {
    let collections: [DriveCollection]
    var openFolder: ((DriveCollection) -> Void)? = nil
    var hasCard = true
    var parent: DriveCollection? = nil
    var nextPage = 1
    var hasMore = false
    var searchPage: SearchPlaybackContinuation? = nil
    var pageFooter: AnyView? = nil
    @Environment(\.sharedPreviewOwner) private var sharedOwner
    @EnvironmentObject private var api: APIClient
    var body: some View {
        if let owner = sharedOwner ?? api.session?.userId.value, api.session?.userId.value == owner {
            SharedDriveList(collections: collections, owner: owner, openFolder: openFolder, hasCard: hasCard,
                            parent: parent, nextPage: nextPage, hasMore: hasMore, searchPage: searchPage, pageFooter: pageFooter)
                .environment(\.sharedPreviewOwner, owner)
                .id(owner)
        } else { ConnectionPanel() }
    }
}

private struct SharedDriveList: View {
    let collections: [DriveCollection]
    let owner: String
    let openFolder: ((DriveCollection) -> Void)?
    let hasCard: Bool
    let parent: DriveCollection?
    let nextPage: Int
    let hasMore: Bool
    let searchPage: SearchPlaybackContinuation?
    let pageFooter: AnyView?
    @State private var destination: CloudDriveNode?
    @State private var choosingDestination = false
    @State private var saveError: String?
    private var parentID: Int64 { destination?.id ?? 0 }

    @AppStorage("Ecloud.sharedGrid") private var grid = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selectByDefault = true
    @State private var exceptions = Set<String>()
    @State private var activeSave: UUID?
    private var working: Bool { activeSave != nil }
    @State private var byteCount: Int64?
    @State private var notice: String?
    @State private var previewDenied = false
    @State private var insufficient = false
    @State private var dailySpace = false
    @State private var confirmation: CloudSaveOutcome?
    @State private var savedOffer = false
    @State private var savedPlans = false
    @EnvironmentObject private var email: EmailAccount
    @State private var emailInvite: EmailInvite?
    @State private var waitingSelection: [DriveCollection]?
    @State private var remainingFiles: [DriveCollection] = []
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var space: CloudSpaceStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var opened: DriveCollection?
    @Environment(\.incomingShareID) private var incomingShareID
    @State private var playing: SharedPlayback?
    @State private var preview: DriveCollection?

    private struct SharedPlayback: Identifiable {
        let id = UUID()
        let owner: String
        let clips: [LessonClip]
        let selected: String
    }

    var body: some View {
        Group {
            if let pageFooter {
                ScrollView {
                    VStack(spacing: 12) { listing; pageFooter }
                        .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 28)
                        .frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    saveBar.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
                        .frame(maxWidth: 680).frame(maxWidth: .infinity)
                        .background(.regularMaterial)
                }
            } else {
                VStack(spacing: 10) { listing; saveBar }
            }
        }
        .driveDialog(isPresented: $choosingDestination) {
            SaveDestinationPicker(owner: ServiceID(owner)) { folder in
                destination = folder
                remainingFiles.removeAll()
                notice = nil
            }
        }
        .driveDialog(isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                LocalizedText("Couldn’t save files").font(.glam(.headline))
                LocalizedText(saveError ?? "").foregroundStyle(DriveStyle.secondary)
                DriveDialogActions {
                    Button { saveError = nil } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button { saveError = nil; prepare() } label: { LocalizedText("Try again") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }.padding(20)
        }
        .disabled(working)
        .task(id: SelectionKey(files: selected, parentID: parentID, revision: api.cloudDriveRevision, owner: space.owner)) {
            byteCount = nil
            let visitor = ServiceID(owner)
            guard space.owner == visitor, collections.contains(where: { $0.externalLinks != nil }) else { return }
            do {
                try await space.refresh(api: api, owner: visitor)
                guard !selected.isEmpty else { return }
                try await Task.sleep(for: .milliseconds(220))
                let plan = try await space.measure(selected, api: api, owner: visitor, parentID: parentID)
                try Task.checkCancellation()
                byteCount = plan.bytes
            } catch {}
        }
        .driveDialog(isPresented: $insufficient) { CloudSpaceNotice(insufficient: true) }
        .driveDialog(isPresented: $dailySpace, onDismiss: {
            if let files = waitingSelection {
                waitingSelection = nil
                submit(files)
            }
        }) { CloudSpaceNotice(insufficient: false, beforeSave: true, cancelSave: { waitingSelection = nil }) }
        .driveDialog(isPresented: $previewDenied) { PlusInvitation(title: "Plus preview", message: "Save files to open them in Files, or preview them here with Ecloud Plus.") }
        .modifier(SavedVideoInvitation(invitation: $emailInvite))
        .fullScreenCover(item: $confirmation) { CloudSaveConfirmation(outcome: $0, owner: owner, destination: destination) }
        .fullScreenCover(isPresented: $savedPlans, onDismiss: {
            savedOffer = false
        }) {
            MembershipView()
        }
        .onChange(of: incomingShareID) { _, _ in
            activeSave = nil
            confirmation = nil
            savedOffer = false
            opened = nil
            preview = nil
            playing = nil
            previewDenied = false
            emailInvite = nil
            waitingSelection = nil
            dailySpace = false
        }
        .fullScreenCover(item: $opened) {
            DriveCollectionBrowser(initial: $0).environment(\.sharedPreviewOwner, owner)
        }
        .task {
            if scenePhase == .active, api.session?.userId.value == owner {
                ads.preloadInterstitial(commerce: commerce)
            }
        }
        .fullScreenCover(item: $preview) { item in
            let files = collections.filter { !$0.isFolder }
            FilePreviewPager(items: files, selected: item.id) { file in
                CloudResourcePreview(item: file, owner: owner, owned: false)
            }
        }
        .fullScreenCover(item: $playing) { request in
            LinkedVideoView(search: "", initialClips: request.clips, selectedClipID: request.selected,
                            initialCollection: parent, collectionNextPage: nextPage, collectionHasMore: hasMore,
                            initialSearchPage: searchPage)
                .environment(\.sharedPreviewOwner, request.owner)
        }
    }

    private struct SelectionKey: Equatable {
        let files: [DriveCollection]
        let parentID: Int64
        let revision: UInt
        let owner: ServiceID?
    }

    private var savedPlusEntry: some View {
        HStack(alignment: .top, spacing: 8) {
            Button {
                savedPlans = true
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    LocalizedText("Get up to 10 TB and faster transfers with Ecloud Plus.")
                        .driveFont(14, relativeTo: .subheadline)
                        .foregroundStyle(DriveStyle.ink)
                    LocalizedText("View plans")
                        .driveFont(14, relativeTo: .subheadline, weight: .semibold)
                        .foregroundStyle(DriveStyle.link)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityIdentifier("save.viewPlans")
            IconButton(symbol: .close, label: "Dismiss message", tint: DriveStyle.secondary, glyphSize: 14) {
                savedOffer = false
            }
        }
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 10)
        .driveGlassCard(radius: 18)
    }

    private func isSaved(_ item: DriveCollection) -> Bool {
        space.hasSavedCopy(item, owner: ServiceID(owner), parentID: parentID)
    }

    private var selectable: [DriveCollection] {
        collections.filter { $0.externalLinks?.nilIfBlank != nil }
    }
    private var retryFiles: [DriveCollection] { remainingFiles.filter { !isSaved($0) } }
    private var morePages: Bool { (parent != nil && hasMore) || searchPage?.hasMore == true }
    private var canSelect: Bool { !selectable.isEmpty || morePages }
    private var selected: [DriveCollection] { selectable.filter { selectByDefault != exceptions.contains($0.id) } }
    private var allSelected: Bool {
        canSelect && selected.count == selectable.count && (selectByDefault || !morePages)
    }
    private var canSave: Bool { !selected.isEmpty || (selectByDefault && morePages) }
    private var listing: some View {
        VStack(alignment: .leading, spacing: 8) {
            if collections.count > 1 || morePages {
                HStack {
                    if !typeSize.isAccessibilitySize {
                        IconButton(symbol: grid ? .driveList : .driveGrid, label: grid ? "List view" : "Grid view",
                                   tint: DriveStyle.link, glyphSize: 18) { grid.toggle() }
                    }
                    Spacer()
                    if canSelect {
                        Button {
                            selectByDefault = !allSelected
                            exceptions.removeAll()
                            remainingFiles.removeAll()
                            notice = nil
                        } label: {
                            LocalizedText(allSelected ? "Deselect all" : "Select all")
                                .font(.glam(.subheadline, weight: .semibold))
                                .foregroundStyle(DriveStyle.link).frame(minHeight: 44)
                        }.buttonStyle(PressStyle())
                    }
                }
            }
            if savedOffer, confirmation == nil, commerce.hasVerifiedRightsForCurrentAccount, !commerce.hasVerifiedMembership {
                savedPlusEntry.overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(DriveStyle.accent.opacity(0.28)) }
            }
            if let notice { LocalizedText(notice).font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary) }
            if !retryFiles.isEmpty {
                LocalizedText("Some files could not be saved.").font(.glam(.footnote))
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
            }
            if grid && collections.count > 1 && !typeSize.isAccessibilitySize { cards }
            else { rows }
        }
    }

    private var saveBar: some View {
        VStack(spacing: 4) {
            if canSelect || !retryFiles.isEmpty {
                Button { choosingDestination = true } label: {
                    HStack(spacing: 8) {
                        LocalizedText("Save to").foregroundStyle(DriveStyle.secondary)
                        Text(verbatim: destination?.name ?? L10n.text("Cloud drive"))
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(DriveStyle.link)
                        Spacer()
                        Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                    }.font(.glam(.subheadline)).frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle())
                Button(action: prepare) {
                    if working { ProgressView().tint(.white) }
                    else if !retryFiles.isEmpty {
                        Text(verbatim: "\(L10n.text("Retry remaining files")) (\(retryFiles.count))")
                    } else if selectByDefault && morePages {
                        LocalizedText(exceptions.isEmpty ? "Save all" : "Save selected")
                    } else {
                        let size = byteCount.map { " · " + driveBytes($0) } ?? ""
                        Text(verbatim: "\(L10n.text("Save")) (\(selected.count))\(size)")
                    }
                }.buttonStyle(DrivePrimaryButtonStyle()).disabled((!canSave && retryFiles.isEmpty) || space.isSaving)
            }
        }
    }

    private var rows: some View {
        LazyVStack(spacing: 0) {
            ForEach(collections) { item in
                if item.id != collections.first?.id { DriveRowSeparator() }
                HStack(spacing: 4) {
                    Button { open(item) } label: {
                        HStack(spacing: 12) {
                            cover(item).frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.title).font(.glam(.subheadline, weight: .medium))
                                    .lineLimit(2).truncationMode(.middle)
                                HStack(spacing: 6) {
                                    if item.isFolder { LocalizedText("Folder") }
                                    if let size = item.byteCount { Text(verbatim: driveBytes(size)) }
                                    badge(item)
                                }.font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.multilineTextAlignment(.leading).padding(.vertical, 10).contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                    checkbox(item)
                }
            }
        }
    }

    @ViewBuilder private func badge(_ item: DriveCollection) -> some View {
        let failed = remainingFiles.contains { $0.id == item.id }
        if failed || isSaved(item) {
            LocalizedText(failed ? "Failed" : "Saved")
                .font(.glam(.caption, weight: .semibold))
                .foregroundStyle(failed ? GlamoStyle.danger : Color(red: 0.01, green: 0.43, blue: 0.25))
                .padding(.horizontal, 8).padding(.vertical, 4).background(.white, in: Capsule())
        }
    }

    private func cover(_ item: DriveCollection) -> some View {
        FileThumbnailOrIconView(name: item.title, url: item.coverURL ?? item.previewImageURL,
                                folder: item.isFolder, hint: item.isSharedVideo ? .film : nil)
    }

    private var cards: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 133), spacing: 12)], spacing: 12) {
            ForEach(collections) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Button { open(item) } label: {
                        Color.clear.aspectRatio(1.5, contentMode: .fit).overlay { cover(item) }
                            .overlay(alignment: .topLeading) { badge(item).padding(5) }
                            .overlay(alignment: .bottomLeading) {
                                if item.isFolder {
                                    Glyph(symbol: .folder, size: 16, tint: DriveStyle.folder)
                                        .padding(5).background(.white, in: Circle()).padding(4)
                                }
                            }
                    }.buttonStyle(PressStyle()).accessibilityHidden(true)
                    .overlay(alignment: .topTrailing) { checkbox(item) }
                    Button { open(item) } label: {
                        Text(verbatim: item.title).font(.glam(.footnote, weight: .medium))
                            .lineLimit(2, reservesSpace: true).truncationMode(.middle).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.buttonStyle(PressStyle())
                }.padding(8).background(.white, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    @ViewBuilder private func checkbox(_ item: DriveCollection) -> some View {
        if item.externalLinks?.nilIfBlank != nil {
            let checked = selectByDefault != exceptions.contains(item.id)
            Button {
                if !exceptions.insert(item.id).inserted { exceptions.remove(item.id) }
                remainingFiles.removeAll()
                notice = nil
            } label: {
                Glyph(symbol: .check, size: 17, tint: checked ? .white : .clear)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(checked ? DriveStyle.link : .white, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(checked ? DriveStyle.link : DriveStyle.secondary) }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
                .accessibilityLabel(Text(verbatim: item.title))
                .accessibilityAddTraits(checked ? .isSelected : [])
                .accessibilityValue(LocalizedStringKey(checked ? "Selected" : "Not selected"))
        }
    }

    private func open(_ item: DriveCollection) {
        guard api.session?.userId.value == owner else { return }
        guard commerce.hasVerifiedMembership else {
            if isSaved(item) { confirmation = .existing }
            else { previewDenied = true }
            return
        }
        if item.isFolder {
            if let openFolder { openFolder(item) } else { opened = item }
        } else if let clip = item.clip, !collections.contains(where: { !$0.isFolder && $0.clip == nil }) {
            playing = SharedPlayback(owner: owner, clips: collections.compactMap(\.clip), selected: clip.id)
        } else {
            preview = item
        }
    }

    private func completeSelection() async throws -> [DriveCollection] {
        var items = selected
        guard selectByDefault else { return items }
        var seen = Set(collections.map(\.id))
        var page = nextPage
        var more = hasMore
        while more, let parent {
            let result = try await api.collectionPage(link: parent.listingLink, page: page, sort: parent.sort)
            let loaded = result.list.compactMap { $0.collection() }
            let files = loaded.filter { seen.insert($0.id).inserted }
            guard loaded.count == result.list.count, !files.isEmpty || result.list.isEmpty else { throw GlamoError.invalidResponse }
            items += files
            more = !result.list.isEmpty && (result.total.flatMap { Int($0.value) }.map { page * 10 < $0 } ?? (result.list.count >= 10))
            page += 1
        }
        if let searchPage {
            var cursor = searchPage.cursor
            var cursors = Set<String>()
            var fetch = searchPage.hasMore
            var feedID = searchPage.feedID
            while fetch {
                guard let value = cursor?.nilIfBlank, cursors.insert(value).inserted else { throw GlamoError.invalidResponse }
                let result = try await api.feed(query: searchPage.query, feedID: feedID, cursor: value)
                let loaded = result.list.compactMap(\.resource)
                guard loaded.count == result.list.count else { throw GlamoError.invalidResponse }
                items += loaded.filter { seen.insert($0.id).inserted }
                cursor = result.nextCursor
                feedID = result.feedId ?? feedID
                fetch = result.hasMore
            }
        }
        return items.filter { $0.externalLinks?.nilIfBlank != nil }
    }

    private func prepare() {
        guard !working, canSave || !retryFiles.isEmpty, !space.isSaving else { return }
        ads.cancelForegroundOpportunity()
        let retries = retryFiles
        if !retries.isEmpty { submit(retries); return }
        let request = UUID()
        activeSave = request
        notice = nil
        savedOffer = false
        ads.preloadInterstitial(commerce: commerce)
        Task {
            do {
                let files = try await completeSelection()
                guard activeSave == request else { return }
                let unsaved = files.filter { !isSaved($0) }
                guard !unsaved.isEmpty else {
                    activeSave = nil
                    if !files.isEmpty { finishSaving(.existing) }
                    return
                }
                let plan = try await space.measure(unsaved, api: api, owner: ServiceID(owner), parentID: parentID)
                guard activeSave == request else { return }
                guard !plan.files.isEmpty else {
                    activeSave = nil
                    finishSaving(.existing)
                    return
                }
                guard let available = space.remainingBytes else { throw CloudSpaceError.unavailable }
                guard plan.bytes <= available else { throw CloudSpaceError.insufficientSpace }
                if commerce.hasVerifiedRightsForCurrentAccount && !commerce.hasVerifiedMembership,
                   DailyOffer.claim("space", owner: owner) {
                    waitingSelection = plan.files
                    activeSave = nil
                    dailySpace = true
                } else { submit(plan.files) }
            } catch {
                guard activeSave == request else { return }
                activeSave = nil
                handle(error)
            }
        }
    }

    private func submit(_ files: [DriveCollection]) {
        guard !files.isEmpty else { return }
        let request = UUID()
        activeSave = request
        notice = nil
        Task {
            defer { if activeSave == request { activeSave = nil } }
            do {
                let result = try await space.saveSelection(files, api: api, owner: ServiceID(owner), parentID: parentID)
                guard activeSave == request, api.session?.userId.value == owner else { return }
                if let failure = result.failure {
                    remainingFiles = files.filter { !result.confirmed.contains($0.externalLinks ?? "") }
                    for item in collections where result.confirmed.contains(item.externalLinks ?? "") {
                        if selectByDefault { exceptions.insert(item.id) } else { exceptions.remove(item.id) }
                    }
                    handle(failure)
                    return
                }
                finishSaving(result.newlySaved.isEmpty ? .existing : .saved, savedVideo: result.savedVideo)
            } catch {
                if activeSave == request { handle(error) }
            }
        }
    }

    private func finishSaving(_ outcome: CloudSaveOutcome, savedVideo: Bool = false) {
        remainingFiles.removeAll()
        selectByDefault = false
        exceptions.removeAll()
        if savedVideo, email.canInvite(.videoSaved, ownerID: owner) {
            notice = "Saved to Ecloud"
            emailInvite = EmailInvite(ownerID: owner)
            return
        }
        confirmation = outcome
        savedOffer = outcome == .saved && commerce.hasVerifiedRightsForCurrentAccount && !commerce.hasVerifiedMembership
    }

    private func handle(_ error: Error) {
        switch error {
        case CloudSpaceError.insufficientSpace: insufficient = true
        default:
            if remainingFiles.isEmpty { saveError = UserFacingErrorMapper.message(error) }
            else { notice = nil }
        }
    }

}

struct DriveCollectionBrowser: View {
    let initial: DriveCollection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sharedPreviewOwner) private var sharedOwner
    @EnvironmentObject private var api: APIClient
    @State private var path: [DriveCollection] = []
    var body: some View {
        NavigationStack(path: $path) {
            contents(initial)
                .navigationDestination(for: DriveCollection.self) { contents($0) }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: api.session?.userId.value) { _, owner in
            if let sharedOwner, owner != sharedOwner { dismiss() }
        }
    }
    private func contents(_ resource: DriveCollection) -> some View {
        let index = path.firstIndex(where: { $0.id == resource.id })
        let trail = [initial.title] + (index.map { Array(path.prefix($0 + 1)).map(\.title) } ?? [])
        return DriveCollectionContents(collection: resource, trail: trail, openFolder: { path.append($0) }, back: {
            if path.isEmpty { dismiss() } else { path.removeLast() }
        })
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct IncomingSharedResourceView: View {
    let link: String
    let back: () -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var library: LibraryStore
    @State private var resource: DriveCollection?
    @State private var resourceOwner: String?
    @State private var error: String?
    @State private var retry = UUID()
    var body: some View {
        Group {
            if let resource, resource.isFolder, let resourceOwner, api.session?.userId.value == resourceOwner {
                DriveCollectionContents(collection: resource, trail: [resource.title], openFolder: nil, back: back)
                    .environment(\.sharedPreviewOwner, resourceOwner)
                    .id(resourceOwner)
            } else {
                singleFile
            }
        }
        .task(id: "\(api.session?.userId.value ?? ""):\(retry.uuidString)") {
            guard let owner = api.session?.userId.value, owner != resourceOwner || resource == nil else { return }
            error = nil
            do {
                var item = try await api.sharedResource(link: link, owner: ServiceID(owner))
                try Task.checkCancellation()
                guard owner == api.session?.userId.value else { return }
                if item.isFolder { item.openingLink = link }
                resource = item
                resourceOwner = owner
                library.record(link: link, title: item.title)
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled, owner == api.session?.userId.value {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private var singleFile: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    IconButton(symbol: .back, label: "Back", glass: true, action: back)
                    LocalizedText("Shared files").driveFont(18, relativeTo: .headline, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                Group {
                    VStack(alignment: .leading, spacing: 16) {
                        if api.session == nil { ConnectionPanel() }
                        else if let resource, let resourceOwner, resourceOwner == api.session?.userId.value {
                            DriveCollectionRows(collections: [resource], pageFooter: AnyView(EmptyView()))
                                .environment(\.sharedPreviewOwner, resourceOwner)
                        } else if let error {
                            ErrorNote(message: error)
                            ActionButton(title: "Try again") { retry = UUID() }
                        } else {
                            AccountLoadingIndicator(title: "Opening link…")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground()
    }
}

private struct DriveCollectionContents: View {
    let collection: DriveCollection
    let trail: [String]
    let openFolder: ((DriveCollection) -> Void)?
    let back: () -> Void
    @EnvironmentObject private var api: APIClient
    @StateObject private var store = DriveCollectionStore()

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        IconButton(symbol: .back, label: "Back", glass: true, glyphSize: 13, action: back)
                        Text(verbatim: collection.title).driveFont(18, relativeTo: .headline, weight: .semibold)
                            .multilineTextAlignment(.center).lineLimit(2).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                            .frame(maxWidth: .infinity)
                        Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                    }
                    if trail.count > 1 {
                        Text(verbatim: trail.joined(separator: " / "))
                            .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            .padding(.horizontal, 12)
                    }
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                Group {
                    if !store.items.isEmpty {
                        DriveCollectionRows(collections: store.items, openFolder: openFolder,
                                            parent: collection, nextPage: store.page, hasMore: store.hasMore,
                                            pageFooter: AnyView(paging))
                    } else {
                        ScrollView {
                            VStack(spacing: 12) {
                        if store.loading { AccountLoadingIndicator(title: "Loading files…").frame(maxWidth: .infinity) }
                        if let error = store.error {
                            if store.items.isEmpty {
                                DriveWorkspaceEmpty(artwork: "DriveConnectionArtwork",
                                                    artworkWidth: min(container.size.width * 0.56, container.size.height * 0.35, 240),
                                                    title: "Couldn’t load files", message: error) {
                                    Button { load() } label: { LocalizedText("Try again") }
                                        .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false, radius: 8))
                                }
                                .padding(.vertical, 32)
                            } else {
                                ErrorNote(message: error)
                                ActionButton(title: "Try again", primary: false) { load() }
                            }
                        } else if store.items.isEmpty && !store.loading {
                            DriveWorkspaceEmpty(artwork: "DriveFolderArtwork",
                                                artworkWidth: min(container.size.width * 0.4, container.size.height * 0.32, 164),
                                                title: "This folder is empty", message: nil) {
                                Button(action: back) { LocalizedText("Back") }.buttonStyle(DriveEmptyActionStyle())
                            }
                        }
                            }.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 28)
                        }
                    }
                }.refreshable { await store.load(collection, api: api, refresh: true) }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.driveScreenBackground()
            .task { await store.load(collection, api: api) }
    }
    @ViewBuilder private var paging: some View {
        if store.loading { AccountLoadingIndicator(title: "Loading files…") }
        else if let error = store.error {
            ErrorNote(message: error)
            ActionButton(title: "Try again", primary: false) { load() }
        } else if store.hasMore {
            ActionButton(title: "Load more files", primary: false) { load() }.onAppear { load() }
        }
    }

    private func load(refresh: Bool = false) { Task { await store.load(collection, api: api, refresh: refresh) } }
}

struct SavedVideoMoveSheet: View {
    let clip: LessonClip
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryStore
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: clip.title).font(.glam(.headline))
            LocalizedText("Current location").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            Text(verbatim: path(library.savedVideo(clip.id)?.folderID)).font(.glam(.subheadline))
            destination(nil)
            ForEach(library.folders.sorted { path($0.id).localizedStandardCompare(path($1.id)) == .orderedAscending }) { folder in
                destination(folder)
            }
            if let error { ErrorNote(message: error) }
        }
        .foregroundStyle(DriveStyle.ink)
    }
    private func path(_ id: UUID?) -> String {
        ([L10n.text("All Files")] + library.folderPath(to: id).map(\.name)).joined(separator: " / ")
    }
    private func destination(_ folder: VideoFolder?) -> some View {
        Button {
            do { try library.moveSavedVideo(clip.id, into: folder?.id); dismiss() }
            catch { self.error = error.localizedDescription }
        } label: {
            HStack(spacing: 12) {
                Glyph(symbol: .driveFolder, size: 20, tint: DriveStyle.accent)
                Text(verbatim: path(folder?.id)).font(.glam(.subheadline)).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if library.savedVideo(clip.id)?.folderID == folder?.id {
                    LocalizedText("Current location").font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                }
            }.padding(12).frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).glamoCard(radius: 14)
    }
}

struct OfflineTransfersSection: View {
    @ObservedObject var cache: OfflineVideoCache
    let records: [SavedVideo]
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingDeviceSpace = false

    var body: some View {
        let byDay = Dictionary(grouping: records) { calendar.startOfDay(for: $0.addedAt) }
        return LazyVStack(alignment: .leading, spacing: 22) {
            ForEach(byDay.keys.sorted(by: >), id: \.self) { day in
                if let records = byDay[day] {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
                            .driveFont(20, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                            .padding(.horizontal, 12)
                            .accessibilityAddTraits(.isHeader)
                        DriveGroupedRows(items: records.sorted { $0.addedAt > $1.addedAt }) { record in
                            transferRow(record)
                        }
                    }
                }
            }
        }
        .onChange(of: records) { previous, current in
            let priorFailures = Set(previous.filter { $0.failure == DeviceSpaceFailure.downloadMessage }.map(\.id))
            if current.contains(where: { $0.failure == DeviceSpaceFailure.downloadMessage && !priorFailures.contains($0.id) }) {
                showingDeviceSpace = true
            }
        }
        .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(message: DeviceSpaceFailure.downloadMessage) }
    }

    private func transferRow(_ record: SavedVideo) -> some View {
        let clip = library.favorites.first { $0.id == record.id }
        let size = (record.byteCount ?? clip?.byteCount).flatMap { bytes in
            bytes > 0 ? bytes.formatted(.byteCount(style: .file).locale(locale)) : nil
        }
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                                  : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                layout {
                    DriveRemotePreview(coverURL: clip?.coverURL, size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        if let clip {
                            Text(verbatim: clip.title).driveFont(15, relativeTo: .subheadline)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                        } else {
                            LocalizedText("Video").driveFont(15, relativeTo: .subheadline)
                        }
                        transferStatus(record, progress: cache.progress[record.id])
                        if typeSize.isAccessibilitySize, let size {
                            Text(verbatim: size).driveFont(12, relativeTo: .caption)
                                .foregroundStyle(DriveStyle.secondary).monospacedDigit()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !typeSize.isAccessibilitySize, let size {
                    Text(verbatim: size).driveFont(14, relativeTo: .footnote)
                        .foregroundStyle(DriveStyle.secondary).lineLimit(1).fixedSize()
                }
                transferAction(record)
            }
            if let failure = record.failure { ErrorNote(message: failure) }
        }
        .padding(.leading, 6).padding(.vertical, 5)
        .frame(minHeight: 53)
    }

    private func transferStatus(_ record: SavedVideo, progress: Double?) -> some View {
        Group {
            if record.state == .downloading, let progress {
                let percentage = progress.formatted(.percent.precision(.fractionLength(0)).locale(locale))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        DriveMeter(value: progress, tint: DriveStyle.accent).frame(minWidth: 28)
                        Text(verbatim: percentage).monospacedDigit().fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: percentage).monospacedDigit()
                        DriveMeter(value: progress, tint: DriveStyle.accent)
                    }
                }
                .accessibilityLabel(Text(LocalizedStringKey(record.state.title)))
                .accessibilityValue(Text(verbatim: percentage))
            } else {
                LocalizedText(record.failure == DeviceSpaceFailure.downloadMessage ? "Not enough device space" : record.state.title)
                    .foregroundStyle(record.state == .failed ? GlamoStyle.danger : DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .driveFont(12, relativeTo: .caption)
        .foregroundStyle(DriveStyle.secondary)
    }

    @ViewBuilder private func transferAction(_ record: SavedVideo) -> some View {
        if record.state == .downloading {
            IconButton(symbol: .pause, label: "Pause download", tint: DriveStyle.secondary, glyphSize: 14) {
                cache.pause(record.id)
            }
        } else if record.state != .ready {
            IconButton(symbol: .play, label: record.state == .failed ? "Retry download" : "Resume download",
                       tint: DriveStyle.secondary, glyphSize: 14) { cache.enqueue(record.id) }
        }
    }
}

struct PlaybackSettingsSheet: View {
    @ObservedObject private var preferences = PlaybackPreferences.shared
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = [GridItem(typeSize >= .xxLarge ? .flexible() : .adaptive(minimum: 96), spacing: 8)]
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                LocalizedText("Default playback speed").font(.glam(.headline))
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(PlaybackPreferences.rates, id: \.self) { rate in
                        let selected = preferences.speed == rate
                        let shape = RoundedRectangle(cornerRadius: 14)
                        Button { preferences.speed = rate } label: {
                            VStack(spacing: 4) {
                                Text(verbatim: driveRateText(rate, locale: locale))
                                    .environment(\.layoutDirection, .leftToRight)
                                if selected { LocalizedText("Selected").font(.glam(.caption)) }
                            }
                            .font(.glam(.subheadline, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(8)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(selected ? .white : DriveStyle.ink)
                            .glamoGlass(in: shape, tint: selected ? DriveStyle.link : GlamoStyle.surface,
                                        interactive: true, prominent: selected)
                            .contentShape(shape)
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            setting("Resume playback", detail: "Continue from where you stopped.", value: $preferences.resume)
            setting("Loop playback", detail: "Replay the current video when it ends.", value: $preferences.loop)
        }
        .foregroundStyle(DriveStyle.ink)
    }
    private func setting(_ title: String, detail: String, value: Binding<Bool>) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            VStack(alignment: .leading, spacing: 6) {
                let name = LocalizedText(title).font(.glam(.headline))
                let state = LocalizedText(value.wrappedValue ? "On" : "Off").font(.glam(.subheadline, weight: .semibold))
                    .foregroundStyle(value.wrappedValue ? DriveStyle.link : DriveStyle.secondary)
                DriveSettingLabel(label: name, value: state)
                LocalizedText(detail).font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .padding(16).frame(maxWidth: .infinity, minHeight: 60).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).glamoGlass(in: RoundedRectangle(cornerRadius: 16), tint: .white)
            .accessibilityValue(LocalizedStringKey(value.wrappedValue ? "On" : "Off"))
    }
}

struct StorageManagementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @EnvironmentObject private var library: LibraryStore
    @State private var options: PracticeRecording?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(library.movies) { file in
                Button { options = file } label: {
                    Text(verbatim: file.displayName).font(.glam(.subheadline, weight: .medium))
                        .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                        .padding(14).frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(PressStyle()).glamoCard(radius: 14)
            }
            if !library.favorites.isEmpty {
                LocalizedText("Saved").font(.glam(.headline))
                DriveRemoteVideoRows(clips: library.favorites)
            }
            if library.movies.isEmpty, library.favorites.isEmpty {
                GlamoEmptyState(title: "No files yet", message: "Add your first file to keep everything in one place.", art: "DriveShelf") {
                    ActionButton(title: "Done", primary: false) { dismiss() }
                }
            }
        }
        .foregroundStyle(DriveStyle.ink)
        .driveDialog(item: $options) { DriveItemSheet(item: .file($0), pausePlayback: pauseLocalPlayback) }
    }
}

struct RemoteVideoExportView: View {
    let clip: LessonClip
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @StateObject private var editor = VideoEditor()
    @State private var job: Task<Void, Never>?
    @State private var result: PracticeRecording?
    @State private var share: SharedFile?
    @State private var sharePresentationID: UUID?
    @State private var preparingShare = false
    @State private var shareError: String?
    @State private var shareOutcome: ShareSheet.Outcome?
    @State private var exportingFormat: String?
    @State private var previousExportFormat: String?
    @State private var exportWasCancelled = false
    @State private var showingDeviceSpace = false
    @State private var paywall = false
    @State private var cancelPrompt = false
    @State private var message: String?
    @State private var failure: String?
    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                SheetHeading(title: "Export video") { if exportingFormat != nil { cancelPrompt = true } else { dismiss() } }
                    .disabled(job != nil && exportingFormat == nil)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: clip.title).font(.glam(.headline)).fixedSize(horizontal: false, vertical: true)
                        if editor.isLoading { AccountLoadingIndicator(title: "Preparing video…") }
                        if editor.duration > 0 {
                            VideoSurface(player: editor.preview.player, fill: false).aspectRatio(16 / 9, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                        }
                        if let format = exportingFormat {
                            exportProgress(format: format)
                        } else if preparingShare {
                            AccountLoadingIndicator(title: "Preparing to share…")
                        } else if job != nil {
                            AccountLoadingIndicator(title: "Preparing file…")
                        }
                        if let file = result {
                            Text(verbatim: file.displayName).font(.glam(.subheadline, weight: .semibold))
                            let size = file.byteCount?.formatted(.byteCount(style: .file).locale(locale))
                            Text(verbatim: [file.fileExtension.uppercased(), size].compactMap { $0 }.joined(separator: " · "))
                                .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                            LocalizedText("Your exported file is still in your library.").font(.glam(.footnote))
                            shareFeedback
                            ActionButton(title: shareTitle) { shareFile(file) }.disabled(job != nil || share != nil)
                            if !file.isAudio {
                                ActionButton(title: "Save to Photos", primary: false) { saveToPhotos(file) }.disabled(job != nil)
                            }
                        }
                        if let message { LocalizedText(message).font(.glam(.subheadline)).foregroundStyle(DriveStyle.accent) }
                        if job == nil, result == nil, editor.duration > 0 {
                            if exportWasCancelled {
                                MessagePanel(title: "Export cancelled", message: "Your original video will stay available.")
                            } else if let error = failure ?? editor.error {
                                MessagePanel(title: "Export failed", message: error)
                            }
                            exportButton(audio: false)
                            exportButton(audio: true)
                        } else if let error = failure ?? editor.error {
                            ErrorNote(message: error)
                            if job == nil, result == nil, editor.duration <= 0 {
                                ActionButton(title: "Try again", primary: false) { Task { await editor.open(library.playbackURL(for: clip)) } }
                            }
                        }
                    }.padding(20).frame(maxWidth: 560).frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground().interactiveDismissDisabled(job != nil)
        .task { await editor.open(library.playbackURL(for: clip)) }
        .onDisappear { job?.cancel(); editor.close() }
        .fullScreenCover(isPresented: $paywall) { MembershipView(requiredBenefit: .mediaExport) }
        .sheet(item: $share) { item in
            ShareSheet(items: [item.url]) { [id = item.id, recordingID = item.recordingID] outcome in
                guard sharePresentationID == id else { return }
                shareOutcome = outcome
                if case .completed = outcome, let recordingID { library.recordSharedFile(recordingID) }
            }
        }
        .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice() }
        .overlay {
            if cancelPrompt {
                AccountDecisionDialog(title: "Stop export?", message: "Your original video will stay available.",
                                      confirmTitle: "Stop export", destructive: true, cancel: { cancelPrompt = false }) {
                    job?.cancel(); editor.cancelExport(); cancelPrompt = false
                }
            }
        }
    }

    private func exportButton(audio: Bool) -> some View {
        Button { export(audio: audio) } label: {
            let format = audio ? "M4A" : "MP4"
            if previousExportFormat == format, exportWasCancelled || failure != nil || editor.error != nil {
                LocalizedText("Export %@ again", format)
            } else {
                LocalizedText(audio ? "Export M4A" : "Export MP4")
            }
        }
        .buttonStyle(GlamoActionStyle(primary: !audio))
    }

    private func exportProgress(format: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    LocalizedText("Exporting…").font(.glam(.headline))
                    Spacer(minLength: 8)
                    Text(verbatim: format).font(.glam(.subheadline, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 4) {
                    LocalizedText("Exporting…").font(.glam(.headline))
                    Text(verbatim: format).font(.glam(.subheadline, weight: .semibold))
                }
            }
            if editor.isExporting {
                let amount = Double(editor.progress)
                Text(verbatim: amount.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
                    .font(.glam(.subheadline, weight: .semibold)).monospacedDigit()
                DriveMeter(value: amount, tint: DriveStyle.accent)
            } else {
                AccountLoadingIndicator(title: "Preparing file…")
            }
            ActionButton(title: "Cancel export", primary: false) { cancelPrompt = true }
        }
        .padding(14)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 16), tint: .white)
    }

    private var shareTitle: String {
        if shareError != nil { return "Retry sharing" }
        switch shareOutcome {
        case .some(.failed(_)): return "Retry sharing"
        case .some(.completed), .some(.cancelled): return "Share again"
        case nil: return "Share file"
        }
    }

    @ViewBuilder private var shareFeedback: some View {
        if let shareError { MessagePanel(title: "Share preparation failed", message: shareError) }
        else if let shareOutcome {
            switch shareOutcome {
            case .completed: LocalizedText("Share complete").foregroundStyle(DriveStyle.accent)
            case .cancelled: LocalizedText("Share cancelled").foregroundStyle(DriveStyle.secondary)
            case .failed(let reason): MessagePanel(title: "Share failed", message: reason)
            }
        }
    }

    private func export(audio: Bool) {
        guard job == nil else { return }
        guard commerce.canExportMedia else { paywall = true; return }
        failure = nil; message = nil
        exportWasCancelled = false
        exportingFormat = audio ? "M4A" : "MP4"
        previousExportFormat = exportingFormat
        let owner = commerce.api.session?.userId.value
        job = Task {
            defer {
                exportWasCancelled = Task.isCancelled && result == nil
                cancelPrompt = false
                job = nil
                exportingFormat = nil
            }
            guard let output = await editor.export(audioOnly: audio) else {
                showingDeviceSpace = editor.error == DeviceSpaceFailure.message
                return
            }
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                try Task.checkCancellation()
                try commerce.requireMediaExport()
                guard commerce.api.session?.userId.value == owner else { throw GlamoError.unauthorized }
                result = try await library.importMovie(output, exported: true, title: clip.title,
                                                        folderID: library.savedVideo(clip.id)?.folderID)
            } catch is CancellationError { }
            catch { reportFailure(error) }
        }
    }
    private func shareFile(_ file: PracticeRecording) {
        guard job == nil, share == nil else { return }
        shareError = nil
        shareOutcome = nil
        sharePresentationID = nil
        preparingShare = true
        job = Task {
            defer { job = nil; preparingShare = false }
            do {
                let prepared = SharedFile(url: try await library.shareFile(for: file, commerce: commerce), recordingID: file.id)
                try Task.checkCancellation()
                sharePresentationID = prepared.id
                share = prepared
            } catch is CancellationError { }
            catch {
                let reason = DeviceSpaceFailure.description(for: error)
                shareError = reason
                showingDeviceSpace = reason == DeviceSpaceFailure.message
            }
        }
    }
    private func saveToPhotos(_ file: PracticeRecording) {
        guard job == nil else { return }
        message = nil
        failure = nil
        job = Task {
            defer { job = nil }
            do {
                try commerce.requireMediaExport()
                let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard status == .authorized || status == .limited else {
                    throw GlamoError.service("Allow photo access in Settings to save this video.")
                }
                try Task.checkCancellation()
                let fileURL = library.url(for: file)
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                }
                message = "Saved to Photos"
            } catch is CancellationError { }
            catch { reportFailure(error) }
        }
    }

    private func reportFailure(_ error: Error) {
        let reason = DeviceSpaceFailure.description(for: error)
        failure = reason
        showingDeviceSpace = reason == DeviceSpaceFailure.message
    }
}

private struct SaveDestinationPicker: View {
    let owner: ServiceID
    let choose: (CloudDriveNode?) -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var space: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var path: [CloudDriveNode] = []
    @State private var name = ""
    @State private var creating = false
    @State private var busy = false
    @State private var error: String?
    private var parentID: Int64 { path.last?.id ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(creating ? "New folder" : "Save to").font(.glam(.title3, weight: .semibold))
            HStack {
                if !path.isEmpty && !creating {
                    IconButton(symbol: .back, label: "Back") { path.removeLast(); error = nil }
                }
                Text(verbatim: ([L10n.text("Cloud drive")] + path.map(\.name)).joined(separator: " / "))
                    .lineLimit(2).truncationMode(.middle).font(.glam(.subheadline))
            }
            if creating {
                FileNameField(title: "Folder name", value: $name)
            } else {
                CloudDestinationLevel(owner: owner, parentID: parentID, excluded: -1) {
                    path.append($0)
                    error = nil
                }.id(parentID)
                Button { creating = true; error = nil } label: { LocalizedText("New folder") }
                    .buttonStyle(DriveEmptyActionStyle())
            }
            if busy { ProgressView() }
            if let error { ErrorNote(message: error) }
            DriveDialogActions {
                Button {
                    if creating { creating = false; name = ""; error = nil } else { dismiss() }
                } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                Button {
                    if creating { create() }
                    else { choose(path.last); dismiss() }
                } label: { LocalizedText(creating ? "Create folder" : "Done") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(creating && name.nilIfBlank == nil)
            }
        }.padding(20).disabled(busy)
        .onChange(of: api.session?.userId) { _, next in if next != owner { dismiss() } }
    }

    private func create() {
        guard !busy, let value = name.nilIfBlank else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let folder = try await api.createCloudFolder(name: value, parentID: parentID, owner: owner)
                guard api.session?.userId == owner else { return }
                path.append(folder)
                name = ""
                creating = false
                try await space.refresh(api: api, owner: owner, force: true)
            } catch { self.error = UserFacingErrorMapper.message(error) }
        }
    }
}
