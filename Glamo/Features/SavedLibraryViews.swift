import SwiftUI
import MessageUI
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

private enum CloudSaveOutcome: Hashable, Identifiable {
    case saved, savedWithEmailInvite, existing

    var id: Self { self }

    @MainActor
    init(result: CloudSpaceStore.BatchResult, email: EmailAccount, owner: String) {
        if result.newlySaved.isEmpty {
            self = .existing
        } else if result.savedVideo && email.canInvite(.videoSaved, ownerID: owner) {
            self = .savedWithEmailInvite
        } else {
            self = .saved
        }
    }
}

private struct CloudSaveConfirmation: View {
    let outcome: CloudSaveOutcome
    let owner: String
    var savedCount = 1
    var destination: CloudDriveNode? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var email: EmailAccount
    @State private var linkingEmail = false
    @State private var showingFolder = false
    @State private var adGuide = false

    var body: some View {
        Group {
            if showingFolder {
                CloudFolderPage(node: destination, owner: ServiceID(owner))
                    .environment(\.sharedPreviewOwner, nil)
            } else {
                let invite = outcome == .savedWithEmailInvite && email.owner?.value == owner && email.status == .unlinked
                DriveFloatingDialog(bottom: invite) {
                    VStack(alignment: .leading, spacing: 10) {
                        SheetHeading(title: outcome == .existing ? "Already Saved" : "Saved to Ecloud", inset: false) { dismiss() }
                            .padding(.bottom, invite ? 0 : 5)
                        if outcome == .existing {
                            LocalizedText("Already in your cloud drive.").dialogMessageStyle()
                            action("OK", primary: true) { dismiss() }.accessibilityIdentifier("save.cancel")
                        } else if invite {
                            HStack(spacing: 10) {
                                Glyph(symbol: .check, size: 22, tint: .green)
                                VStack(alignment: .leading, spacing: 3) {
                                    LocalizedText("Saved Successfully").driveFont(15, relativeTo: .subheadline, weight: .bold)
                                        .foregroundStyle(Color(red: 0.04, green: 0.44, blue: 0.29))
                                    summary.driveFont(13, relativeTo: .footnote)
                                }
                            }
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                            emailInvitation
                        } else {
                            summary.dialogMessageStyle()
                            action("View files", primary: true) { showingFolder = true }.accessibilityIdentifier("save.openFolder")
                            action("Done", primary: false) { dismiss() }.accessibilityIdentifier("save.cancel")
                        }
                    }
                    .padding(DriveStyle.dialogInset)
                }
            }
        }
        .fullScreenCover(isPresented: $linkingEmail) { AccountEmailPage(startEditing: true) }
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .onChange(of: api.session?.userId.value, initial: true) { _, current in
            if current != owner { dismiss() }
        }
    }

    private var summary: some View {
        let folder = destination?.name ?? L10n.text("Cloud drive")
        return LocalizedText(savedCount == 1 ? "%@ item saved to %@." : "%@ items saved to %@.", savedCount.formatted(), folder)
            .foregroundStyle(contrast == .increased ? DriveStyle.ink : DriveStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var emailInvitation: some View {
        if outcome == .savedWithEmailInvite, email.owner?.value == owner, email.status == .unlinked {
            VStack(spacing: 8) {
                Image(commerce.canOfferEmailBonus ? "DriveEmailBonus" : "DriveCloudArtwork").resizable().scaledToFit().frame(height: 88).accessibilityHidden(true)
                LocalizedText("Link email (optional)").font(.glam(.headline))
                if commerce.canOfferEmailBonus {
                    LocalizedText("Link your email for 1 free day of Plus. No automatic renewal.")
                        .font(.glam(.subheadline)).multilineTextAlignment(.center)
                }
            }.padding(14).frame(maxWidth: .infinity).background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            VStack(spacing: 10) {
                Button { linkingEmail = true } label: { LocalizedText("Link email") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true)).accessibilityIdentifier("save.linkEmail")
                Button { dismiss() } label: { LocalizedText("Not now") }
                    .buttonStyle(DriveDialogButtonStyle()).accessibilityIdentifier("save.cancel")
            }
            .onAppear { email.markInviteShown(ownerID: owner) }
        }
    }

    private func action(_ title: String, primary: Bool, perform: @escaping () -> Void) -> some View {
        return Button {
            guard outcome != .existing else { perform(); return }
            ads.atContentBreak(.cloudSave, commerce: commerce, owner: owner, showGuide: { adGuide = true }, then: perform)
        } label: {
            LocalizedText(title)
        }
        .buttonStyle(DriveDialogButtonStyle(primary: primary))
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
    @State private var confirmation: CloudSaveOutcome?
    @State private var request: UUID?
    @State private var failure: String?
    @State private var showFailure = false
    @State private var retryRequested = false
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
        .driveDialog(isPresented: $showSpace, bottom: true) { CloudSpaceNotice(insufficient: true) }
        .fullScreenCover(isPresented: $showFailure, onDismiss: {
            guard retryRequested else { return }
            retryRequested = false
            save()
        }) {
            AccountDecisionDialog(title: "Couldn’t save files", message: failure ?? "", confirmTitle: "Try again",
                                  cancel: { showFailure = false }) {
                retryRequested = true
                showFailure = false
            }
        }
        .fullScreenCover(item: $confirmation) { CloudSaveConfirmation(outcome: $0, owner: owner) }
        .transaction(value: confirmation?.id) { $0.disablesAnimations = true }
        .onChange(of: showFailure || showSpace || confirmation != nil) { _, presented in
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
                try await space.ensurePlan(commerce: commerce, owner: ServiceID(owner))
                guard request == token else { return }
                let result = try await space.saveSelection([item], api: api, owner: ServiceID(owner)) {
                    request == token
                }
                if let failure = result.failure { throw failure }
                guard request == token, api.session?.userId.value == owner else { return }
                confirmation = CloudSaveOutcome(result: result, email: email, owner: owner)
            } catch is CancellationError { }
            catch {
                guard request == token, api.session?.userId.value == owner else { return }
                switch error {
                case CloudSpaceError.insufficientSpace: showSpace = true
                default: failure = UserFacingErrorMapper.message(error); showFailure = true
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

    init(title: String, @ViewBuilder preview: () -> Preview, @ViewBuilder metadata: () -> Metadata) {
        self.title = title
        self.preview = preview()
        self.metadata = metadata()
    }

    var body: some View {
        HStack(spacing: 12) {
            preview.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).driveFont(15, relativeTo: .subheadline)
                    .foregroundStyle(DriveStyle.ink)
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

private struct DriveRemoteFolderRow: View {
    let folder: DriveCollection
    let open: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                DriveRemoteListLabel(title: folder.title) {
                    DriveFolderCover(url: folder.coverURL).frame(width: 36, height: 36)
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

            if sharedOwner == nil {
                if library.savedVideo(clip.id)?.state == .failed {
                    Button { library.offline.enqueue(clip.id) } label: { LocalizedText("Retry") }
                        .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                }
                DriveRemoteMoreButton(clip: clip)
            }
        }
        .task(id: sharedOwner == nil ? source : nil) {
            if sharedOwner == nil { await readDuration() }
        }
    }

    private var rowLabel: some View {
        DriveRemoteListLabel(title: title) {
            thumbnail.frame(width: 32, height: 32)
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
        DriveRemotePreview(coverURL: clip.coverURL, size: 44, progress: viewingHistory ? position?.fraction : nil)
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { metadataItems }
                VStack(alignment: .leading, spacing: 3) { metadataItems }
            }
        }
    }

    @ViewBuilder private var metadataItems: some View {
        if viewingHistory, let position {
            Text(verbatim: position.resumeLabel)
                .monospacedDigit().environment(\.layoutDirection, .leftToRight)
        } else if let duration = suppliedDuration ?? measuredDuration {
            let format = source.pathExtension.uppercased()
            Text(verbatim: [format, DriveRemoteVideoRows.time(duration)].filter { !$0.isEmpty }.joined(separator: " · ")).monospacedDigit()
        } else {
            LocalizedText(measuringDuration ? "Loading…" : "Duration unavailable")
        }
        if sharedOwner == nil, let record = library.savedVideo(clip.id) {
            LocalizedText(record.state.title)
                .foregroundStyle(record.state == .failed ? GlamoStyle.danger : record.state == .ready ? DriveStyle.link : GlamoStyle.secondary)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background((record.state == .failed ? GlamoStyle.danger : DriveStyle.link).opacity(0.08), in: Capsule())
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
    @EnvironmentObject private var feedback: DriveFeedback
    let clips: [LessonClip]
    @EnvironmentObject private var safety: ShareSafety
    @State private var reporting: DriveCollection?
    var viewingHistory = false
    var playbackQueue: [LessonClip]? = nil
    var searchContinuation: SearchPlaybackContinuation? = nil
    var fileListStyle = false
    var rowInset: CGFloat = 16
    var rowDate: String? = nil
    var selection: Binding<Set<String>>? = nil
    var showLocation = false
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
    private var sharedListing: Bool { sharedOwner != nil || searchContinuation != nil }
    private var visibleClips: [LessonClip] { sharedListing ? clips.filter { safety.allowsClip($0) } : clips }

    var body: some View {
        Group {
            rowStack
        }
        .foregroundStyle(DriveStyle.ink)
        .interstitialGuide(isPresented: $adGuide, ads: ads)
        .fullScreenCover(item: $reporting) { item in
            ShareSafetyDialog(item: item, source: item.shareChannel)
        }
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
            let items = visibleClips.filter { !feedback.hidden("offline-" + $0.id) && !feedback.hidden("recent-" + $0.id) }
            if sharedListing && items.isEmpty && !clips.isEmpty {
                LocalizedText("This share is hidden.").font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            }
            ForEach(items) { clip in
                if clip.id != items.first?.id {
                    DriveRowSeparator(leading: viewingHistory ? 88 : 56)
                }
                if let selection {
                    Pickable(active: true, selected: selection.wrappedValue.contains(clip.id), grid: false, label: clip.title.driveTitle, toggle: {
                        if !selection.wrappedValue.insert(clip.id).inserted { selection.wrappedValue.remove(clip.id) }
                    }) {
                        HStack {
                            DriveRemotePreview(coverURL: clip.coverURL, size: 40, progress: nil)
                            Text(verbatim: clip.title.driveTitle).lineLimit(2)
                            Spacer(minLength: 44)
                        }.frame(minHeight: 58)
                    }
                } else if viewingHistory {
                    DriveSwipe(remove: {
                        let store = library, owner = sharedOwner
                        feedback.schedule(["recent-" + clip.id]) {
                            try store.updateLibrary { data in
                                data.remotePlayback?.removeAll { $0.id == clip.id && $0.owner == owner && $0.owned != true }
                            }
                        }
                    }) { DriveRemoteVideoRow(clip: clip, viewingHistory: true, play: canPlay ? { open(clip) } : nil) }
                } else if fileListStyle || sharedOwner != nil {
                    HStack(spacing: 4) {
                        DriveRemoteVideoRow(clip: clip, viewingHistory: viewingHistory,
                                            play: canPlay ? { open(clip) } : nil)
                        if sharedListing && clip.isDirect != true {
                            IconButton(symbol: .driveMore, label: "Report or block", tint: DriveStyle.secondary, glyphSize: 16) {
                                reporting = DriveCollection(id: clip.id, title: clip.title, coverURL: clip.coverURL,
                                                           isFolder: false, clip: clip, externalLinks: clip.shortLink,
                                                           shareChannel: clip.channel.nilIfBlank)
                            }
                        }
                    }
                } else {
                    savedRow(clip)
                    if showLocation {
                        let folder = library.savedVideo(clip.id)?.folderID
                        Text(verbatim: ([L10n.text("On this device")] + library.folderPath(to: folder).map(\.name)).joined(separator: " / "))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func open(_ clip: LessonClip) {
        guard canPlay, playing == nil else { return }
        var queue = playbackQueue ?? clips
        if sharedListing { queue = queue.filter { safety.allowsClip($0) } }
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
                                                  : AnyLayout(HStackLayout(spacing: 12))
        return HStack(spacing: 2) {
            Button {
                open(clip)
            } label: {
                HStack(spacing: 6) {
                    layout {
                        DriveRemotePreview(coverURL: clip.coverURL, size: viewingHistory ? 64 : 34,
                                           progress: position.map { $0.seconds / max(1, $0.duration) })
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: (library.favorites.first(where: { $0.id == clip.id })?.title ?? clip.title).driveTitle)
                                .driveFont(15, relativeTo: .subheadline)
                                .fixedSize(horizontal: false, vertical: true)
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
            if record?.state == .failed, !viewingHistory {
                Button { library.offline.enqueue(clip.id) } label: {
                    LocalizedText("Retry").font(.glam(.footnote, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundStyle(DriveStyle.link).background(DriveStyle.link.opacity(0.1), in: Capsule())
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
            }
            DriveRemoteMoreButton(clip: clip)
        }
    }

    private func savedMetadata(_ record: SavedVideo?, clip: LessonClip,
                               position: FileViewingPosition?) -> some View {
        let duration = position.map { Self.time($0.seconds) + " / " + Self.time($0.duration) }
            ?? (record?.duration ?? clip.duration).map(Self.time)
        let ext = (clip.title as NSString).pathExtension.nilIfBlank ?? clip.playbackURL.pathExtension
        let format = viewingHistory ? nil : ext.uppercased().nilIfBlank
        let bytes = viewingHistory ? nil : (record?.byteCount ?? clip.byteCount).map(driveBytes)
        let detail = [format, duration, bytes, rowDate].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            if !detail.isEmpty { Text(verbatim: detail).monospacedDigit() }
            if let record, !viewingHistory {
                LocalizedText(record.state.title)
                    .foregroundStyle(record.state == .failed ? GlamoStyle.danger : record.state == .ready ? DriveStyle.link : DriveStyle.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background((record.state == .failed ? GlamoStyle.danger : DriveStyle.link).opacity(0.08), in: Capsule())
            } else if detail.isEmpty {
                LocalizedText("Video")
            }
        }
        .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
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
        FileThumbnailOrIconView(name: "", url: coverURL, hint: .film)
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
        .driveDialog(isPresented: $showingMenu, bottom: true) { DriveRemoteVideoActions(clip: clip) }
    }
}

struct DriveRemoteVideoActions: View {
    @EnvironmentObject private var feedback: DriveFeedback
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
    @State private var downloadAfterSaving = false
    @State private var resumeSavingAfterPrompt = false
    @State private var error: String?
    private var saved: Bool { library.isSaved(clip) }
    private var title: String { library.favorites.first { $0.id == clip.id }?.title ?? clip.title }

    var body: some View {
        Group {
            if renaming {
                VStack(alignment: .leading, spacing: 15) {
                    SheetHeading(title: "Rename", inset: false) { renaming = false }
                    DriveNameForm(startingName: title, file: true, cancel: { renaming = false }) {
                        try library.renameSavedVideo(clip.id, to: $0)
                        renaming = false
                    }
                }.padding(20).preference(key: DriveDialogBottom.self, value: false)
            } else if moving {
                SavedVideoMoveSheet(clip: clip, cancel: { moving = false }).padding(20)
                    .preference(key: DriveDialogBottom.self, value: true)
            } else if deleting {
                VStack(alignment: .leading, spacing: 10) {
                    SheetHeading(title: "Remove offline copy?", inset: false) { deleting = false }.padding(.bottom, 5)
                    LocalizedText("%@ will be removed from this device. The original file will be kept.", title.driveTitle)
                        .driveFont(16, relativeTo: .body).lineSpacing(3.5).foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true).frame(minHeight: 45.8)
                    if let error { ErrorNote(message: error) }
                    DriveDialogActions {
                        Button { deleting = false } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                        Button {
                            let store = library, id = clip.id
                            feedback.schedule(["offline-" + id]) { try store.removeOfflineCopy(id) }
                            dismiss()
                        } label: { LocalizedText("Delete") }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                    }
                }.padding(20).preference(key: DriveDialogBottom.self, value: false)
            } else {
                VStack(spacing: 15) {
                    SheetHeading(title: title.driveTitle, inset: false) { dismiss() }
                    if let record = library.savedVideo(clip.id),
                       record.state == .paused || record.state == .downloading || record.state == .failed {
                        OfflineProgressPanel(cache: library.offline, record: record) { deleting = true }
                    } else {
                        menuActions
                    }
                }
                .padding(20).preference(key: DriveDialogBottom.self, value: false)
            }
        }
        .foregroundStyle(DriveStyle.ink)
        .preferredColorScheme(.light)
        .accessibilityAction(.escape) { dismiss() }
        .fullScreenCover(isPresented: $exporting) { RemoteVideoExportView(clip: clip) }
        .fullScreenCover(isPresented: $collectionPrompt, onDismiss: {
            guard resumeSavingAfterPrompt else { return }
            resumeSavingAfterPrompt = false
            if !saved, quota.mayCollect(premium: commerce.premium) { save(moveAfter: moveAfterSaving, download: downloadAfterSaving) }
        }) {
            WatchLimitPrompt(showingMembership: $collectionMembership, kind: .collect, finish: finishSaving)
                .fullScreenCover(isPresented: $collectionMembership, onDismiss: {
                    if commerce.premium { finishSaving() }
                }) { MembershipView() }
        }
    }

    private var menuActions: some View {
        VStack(spacing: 0) {
            DriveRemoteDownloadOption(clipID: clip.id, record: library.savedVideo(clip.id),
                                      saved: saved, cache: library.offline) { save(moveAfter: false, download: true) }
            menuDivider
            DriveRemoteMenuOption(title: "Export video", hint: "MP4 and M4A export", glyph: .exportFile,
                                  tint: Color(red: 0.16, green: 0.72, blue: 0.90)) { exporting = true }
            menuDivider
            DriveRemoteMenuOption(title: "Rename", hint: saved ? nil : "Save this video first.", glyph: .edit) {
                renaming = true
            }.disabled(!saved)
            menuDivider
            DriveRemoteMenuOption(title: "Move to folder", hint: saved ? nil : "Saves the video before moving it.",
                                  glyph: .move, tint: Color(red: 0.22, green: 0.68, blue: 0.37)) {
                if saved { moving = true } else { save(moveAfter: true) }
            }
            if let record = library.savedVideo(clip.id), record.state != .bookmarked {
                menuDivider
                DriveRemoteMenuOption(title: "Remove offline copy", glyph: .trash, tint: GlamoStyle.danger,
                                      role: .destructive) { deleting = true }
            }
            if let error { ErrorNote(message: error).padding(.horizontal, 10) }
        }
    }

    private var menuDivider: some View {
        DriveStyle.separator.frame(height: 0.5).padding(.bottom, -0.5)
            .accessibilityHidden(true)
    }

    private func save(moveAfter: Bool, download: Bool = false) {
        downloadAfterSaving = download
        moveAfterSaving = moveAfter
        guard quota.mayCollect(premium: commerce.premium) else { collectionPrompt = true; return }
        var charged = false
        do {
            if !library.isSaved(clip) {
                try quota.recordCollection(premium: commerce.premium)
                charged = !commerce.premium
                try library.saveVideo(clip, download: download)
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
    @Environment(\.isEnabled) private var enabled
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
        HStack(spacing: 10) {
            Glyph(symbol: glyph, size: 23, tint: !enabled ? DriveStyle.secondary : role == .destructive ? GlamoStyle.danger : DriveStyle.link)
                .frame(width: 23, height: 24)
            VStack(alignment: .leading, spacing: 4) {
                LocalizedText(title).driveFont(15.36, relativeTo: .subheadline)
                    .foregroundStyle(!enabled ? DriveStyle.secondary : role == .destructive || selected ? tint : DriveStyle.ink)
                if let progress {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { downloadProgress(progress) }
                        VStack(alignment: .leading, spacing: 5) { downloadProgress(progress) }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let detail {
                LocalizedText(detail).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if action != nil, role != .destructive {
                Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 5).padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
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

private struct OfflineProgressPanel: View {
    @ObservedObject var cache: OfflineVideoCache
    let record: SavedVideo
    let remove: () -> Void

    var body: some View {
        let failed = record.state == .failed
        let running = record.state == .downloading
        let title = failed ? "Download failed" : running ? "Downloading" : "Paused"
        VStack(alignment: .leading, spacing: 10) {
            LocalizedText(record.failure == DeviceSpaceFailure.downloadMessage ? "Not enough device space" : title)
                .driveFont(12.96, relativeTo: .caption).foregroundStyle(failed ? GlamoStyle.danger : DriveStyle.secondary)
                .frame(minHeight: 17.25)
                .accessibilityHint(Text(verbatim: record.failure.map { L10n.text($0) } ?? ""))
            DriveMeter(value: cache.progress[record.id] ?? 0, thickness: 6).padding(.top, 7).padding(.bottom, 2)
            Button {
                if running { cache.pause(record.id) }
                else { cache.enqueue(record.id) }
            } label: { LocalizedText(failed ? "Retry" : running ? "Pause" : "Resume") }
                .buttonStyle(DriveDialogButtonStyle(primary: true))
            Button(action: remove) { LocalizedText("Remove offline copy") }
                .buttonStyle(DriveDialogButtonStyle())
        }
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
                              glyph: record?.state == .failed ? .retry : .download,
                              tint: Color(red: 0.98, green: 0.58, blue: 0.15), progress: progress,
                              action: record?.state == .ready || record?.state == .downloading ? nil : {
            if saved { cache.enqueue(clipID) } else { save() }
        })
    }
}

private struct SupportReportMail: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let report: String
    let finish: (MFMailComposeResult) -> Void

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MFMailComposeViewControllerDelegate {
        let finish: (MFMailComposeResult) -> Void
        init(finish: @escaping (MFMailComposeResult) -> Void) { self.finish = finish }

        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            finish(error == nil ? result : .failed)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients([recipient])
        controller.setSubject(subject)
        controller.setMessageBody(report, isHTML: false)
        return controller
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}
}

struct ReportReasonPicker: View {
    let reasons: [String]
    @Binding var reason: String
    var share = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(reasons, id: \.self) { choice in
                Button {
                    reason = choice
                } label: {
                    HStack {
                        LocalizedText(choice).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Circle().strokeBorder(choice == reason ? DriveStyle.link : DriveStyle.secondary, lineWidth: 1.5)
                            .frame(width: 20, height: 20).overlay { if choice == reason { Circle().fill(DriveStyle.link).frame(width: 12, height: 12) } }
                            .accessibilityHidden(true)
                    }.frame(minHeight: share ? 52 : 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityAddTraits(choice == reason ? .isSelected : [])
                    .overlay(alignment: .top) {
                        if choice != reasons.first { DriveStyle.separator.frame(height: 0.5).allowsHitTesting(false) }
                    }
            }
        }
        .padding(.horizontal, share ? 17 : 14)
        .padding(.vertical, share ? 4 : 0)
        .background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct ReportEmailActions: View {
    let subject: String
    let report: String
    var confirmExternal = false
    var canCompose: () -> Bool = { true }
    let onSent: () -> Void
    @EnvironmentObject private var api: APIClient
    @Environment(\.openURL) private var openURL
    @State private var unavailable = false
    @State private var copied = false
    @State private var composing = false
    @State private var failed = false
    @State private var externalMail = false

    var body: some View {
        VStack(spacing: 12) {
            if failed { ErrorNote(message: "Couldn’t send the report. Please try again.") }
            if !unavailable {
                Button(action: email) { LocalizedText(confirmExternal ? "Report & hide" : "Contact Ecloud support") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
            } else {
                LocalizedText("No email app is available. Copy the report to share with Ecloud support.")
                    .font(.glam(.footnote))
                Button {
                    UIPasteboard.general.string = [ShareSafety.contact, subject, report].joined(separator: "\n")
                    copied = true
                } label: { LocalizedText(copied ? "Copied" : "Copy report") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
                Button(action: email) { LocalizedText("Contact Ecloud support") }
                    .buttonStyle(DriveDialogButtonStyle())
            }
            if confirmExternal && (externalMail || copied) {
                Button(action: onSent) { LocalizedText("I sent the email") }
                    .buttonStyle(DriveDialogButtonStyle())
            }
        }
        .sheet(isPresented: $composing) {
            SupportReportMail(recipient: ShareSafety.contact, subject: subject, report: report) { result in
                composing = false
                if result == .sent { onSent() }
                failed = result == .failed
            }
        }
        .onChange(of: report) { _, _ in
            copied = false
            externalMail = false
            failed = false
        }
        .onChange(of: api.session?.userId) { _, _ in composing = false }
    }

    private func email() {
        guard canCompose() else { return }
        failed = false
        unavailable = false
        externalMail = false
        copied = false
        if MFMailComposeViewController.canSendMail() {
            composing = true
            return
        }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = ShareSafety.contact
        components.queryItems = [URLQueryItem(name: "subject", value: subject),
                                 URLQueryItem(name: "body", value: report)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { unavailable = true; return }
        openURL(url) { accepted in
            unavailable = !accepted
            externalMail = accepted
        }
    }
}

private struct ShareSafetyDialog: View {
    let item: DriveCollection
    let source: String?
    @EnvironmentObject private var safety: ShareSafety
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var reason = "Harmful or explicit content"
    @State private var sent = false
    @State private var reporter: ServiceID?
    private var subject: String { "Ecloud · " + L10n.text("Report by email") }
    private let reasons = ["Harmful or explicit content", "Spam or fraud", "Privacy or copyright", "Other"]

    private func reference(_ value: String) -> String {
        let code = DriveCollection.linkID(value)
        guard code.count <= 180, !code.isEmpty, code.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else { return "" }
        return code
    }

    private var report: String {
        let identifiers: [(String, String?)] = [
            ("ID", item.id), ("externalLinks", item.externalLinks), ("landingPage", item.openingLink), ("source", source)
        ]
        var lines = ["Ecloud", L10n.text(reason)]
        for (field, value) in identifiers {
            guard let value, let code = reference(value).nilIfBlank else { continue }
            lines.append("\(field) = \(code)")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        DriveFloatingDialog(bottom: true) {
            if sent {
                VStack(spacing: 14) {
                    Glyph(symbol: .check, size: 34, tint: .green)
                    LocalizedText("Report sent to Ecloud").font(.glam(.headline))
                        .accessibilityAddTraits(.isHeader)
                    LocalizedText("This share is hidden.").font(.glam(.subheadline))
                        .foregroundStyle(DriveStyle.secondary)
                    Button { dismiss() } label: { LocalizedText("Done") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }.padding(20).multilineTextAlignment(.center)
            } else {
                form
            }
        }
        .onChange(of: api.session?.userId) { _, _ in dismiss() }
    }

    private func reportSent() {
        guard let reporter, reporter == api.session?.userId, !sent else { return }
        safety.block(item)
        sent = true
    }

    @ViewBuilder private var hideActions: some View {
        Button {
            dismiss()
            safety.block(item)
        } label: {
            LocalizedText("Hide on this device only").foregroundStyle(DriveStyle.link)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        if let source = source?.nilIfBlank {
            Button {
                dismiss()
                safety.block(item, channel: source)
            } label: {
                LocalizedText("Block this source").foregroundStyle(GlamoStyle.danger)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: item.isFolder ? "Report this share" : "Report this file", inset: false) { dismiss() }
                .padding(.bottom, 4)
            HStack(spacing: 10) {
                FileThumbnailOrIconView(name: item.title, url: item.coverURL ?? item.previewImageURL, folder: item.isFolder, hint: item.isSharedVideo ? .film : nil)
                    .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.isFolder ? item.title : item.title.driveTitle)
                        .driveFont(14.4, relativeTo: .subheadline, weight: .bold).lineLimit(2)
                    let kind = L10n.text(item.isFolder ? "Shared folder" : "Shared file")
                    Text(verbatim: [kind, item.byteCount.map(driveBytes)].compactMap { $0 }.joined(separator: " · "))
                        .driveFont(13, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 12).padding(.vertical, 10).driveCard(radius: 14)
            LocalizedText("Select a reason").driveFont(13, relativeTo: .footnote)
                .frame(minHeight: 17).foregroundStyle(DriveStyle.secondary)
            ReportReasonPicker(reasons: reasons, reason: $reason, share: true)
                .driveFont(15.36, relativeTo: .body)
            HStack(alignment: .top, spacing: 8) {
                Glyph(symbol: .lock, size: 16, tint: DriveStyle.link)
                LocalizedText("Review the codes before sending. Reporting hides this share here.")
                    .driveFont(13.28, relativeTo: .footnote).foregroundStyle(DriveStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 59, alignment: .leading)
                .background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            ReportEmailActions(subject: subject, report: report, confirmExternal: true, canCompose: {
                guard let owner = api.session?.userId else { return false }
                reporter = owner
                return true
            }, onSent: reportSent)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { hideActions }
                VStack(spacing: 4) { hideActions }
            }
            .buttonStyle(PressStyle()).driveFont(14.4, relativeTo: .subheadline, weight: .medium)
            .padding(.vertical, -3)
            LocalizedText("Blocks apply on this device. Manage them in Help & feedback.")
                .driveFont(13, relativeTo: .footnote).lineSpacing(1.5)
                .padding(.vertical, 0.75).foregroundStyle(DriveStyle.secondary)
        }.padding(20).foregroundStyle(DriveStyle.ink)
    }
}

struct DriveCollectionRows: View {
    let collections: [DriveCollection]
    var openFolder: ((DriveCollection) -> Void)? = nil
    var parent: DriveCollection? = nil
    var nextPage = 1
    var hasMore = false
    var searchPage: SearchPlaybackContinuation? = nil
    var pageFooter: AnyView? = nil
    @Environment(\.sharedPreviewOwner) private var sharedOwner
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var safety: ShareSafety
    var body: some View {
        if let owner = sharedOwner ?? api.session?.userId.value, api.session?.userId.value == owner {
            SharedDriveList(collections: collections.filter { safety.allows($0) }, owner: owner, openFolder: openFolder,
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
    let parent: DriveCollection?
    let nextPage: Int
    let hasMore: Bool
    let searchPage: SearchPlaybackContinuation?
    let pageFooter: AnyView?
    @State private var destination: CloudDriveNode?
    @State private var choosingDestination = false
    @State private var saveError: String?
    @State private var retryAfterDismissal = false
    private var parentID: Int64 { destination?.id ?? 0 }

    @AppStorage("Ecloud.sharedGrid") private var grid = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    @State private var selectByDefault = true
    @State private var exceptions = Set<String>()
    @State private var activeSave: UUID?
    private var working: Bool { activeSave != nil }
    @State private var measurement: CloudSpaceStore.Selection?
    @State private var notice: String?
    @State private var previewDenied = false
    @State private var previewTarget: DriveCollection?
    @State private var savingPreview = false
    @State private var insufficient = false
    @State private var showingSavedFolder = false
    @State private var confirmation: CloudSaveOutcome?
    @State private var savedOffer = false
    @State private var savedPlans = false
    @EnvironmentObject private var email: EmailAccount
    @State private var savedCount = 0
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
    @State private var reporting: DriveCollection?
    @EnvironmentObject private var safety: ShareSafety

    private struct SharedPlayback: Identifiable {
        let id = UUID()
        let owner: String
        let clips: [LessonClip]
        let selected: String
    }

    var body: some View {
        Group {
            if let pageFooter {
                GeometryReader { container in
                    VStack(spacing: 0) {
                        selectionTools
                            .padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 6)
                            .frame(maxWidth: 680).frame(maxWidth: .infinity)
                        ScrollView {
                            VStack(spacing: 12) { listing; pageFooter }
                                .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 16)
                                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                        }
                        .frame(maxHeight: .infinity)
                        if !choosingDestination && !collections.isEmpty {
                            let actions = saveBar.padding(.horizontal, DriveStyle.pageInset).padding(.top, 9)
                                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                            ViewThatFits(in: .vertical) {
                                actions.fixedSize(horizontal: false, vertical: true)
                                ScrollView { actions }
                                    .defaultScrollAnchor(.bottom)
                                    .scrollBounceBehavior(.basedOnSize)
                                    .frame(maxHeight: container.size.height / 2)
                            }
                            .padding(.bottom, -DriveStyle.bottomOverlap(container.safeAreaInsets.bottom, inset: 20))
                            .background(DriveStyle.background)
                            .overlay(alignment: .top) { DriveStyle.separator.frame(height: 0.5).allowsHitTesting(false) }
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    listing
                    if !choosingDestination { saveBar }
                }
            }
        }
        .disabled(working)
        .fullScreenCover(item: $reporting) { item in
            ShareSafetyDialog(item: item, source: item.shareChannel ?? parent?.shareChannel ?? parent?.listingLink)
        }
        .driveDialog(isPresented: $choosingDestination, bottom: true) {
            SaveDestinationPicker(owner: ServiceID(owner), selected: destination) { folder in
                destination = folder
                remainingFiles.removeAll()
                notice = nil
            }
        }
        .driveDialog(isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } }), onDismiss: {
            guard retryAfterDismissal else { return }
            retryAfterDismissal = false
            prepare()
        }) {
            VStack(alignment: .leading, spacing: 10) {
                SheetHeading(title: "Couldn’t save files", inset: false) { saveError = nil }.padding(.bottom, 5)
                LocalizedText(UserFacingErrorMapper.retryMessage(saveError ?? ""))
                    .dialogMessageStyle()
                DriveDialogActions {
                    Button { saveError = nil } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button { retryAfterDismissal = true; saveError = nil } label: { LocalizedText("Try again") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }.padding(20)
        }
        .task(id: SelectionKey(files: selected, parentID: parentID, revision: api.cloudDriveRevision, owner: space.owner)) {
            measurement = nil
            let visitor = ServiceID(owner)
            guard space.owner == visitor, collections.contains(where: { $0.externalLinks != nil }) else { return }
            do {
                if selected.isEmpty || !space.hasCurrentInventory {
                    try await space.refresh(api: api, owner: visitor)
                }
                guard !selected.isEmpty, space.usedBytes != nil else { return }
                try await Task.sleep(for: .milliseconds(220))
                let plan = try await space.measure(selected, api: api, owner: visitor, parentID: parentID, repeatSaved: true)
                try Task.checkCancellation()
                measurement = plan
            } catch {}
        }
        .driveDialog(isPresented: $insufficient, bottom: true) { CloudSpaceNotice(insufficient: true) }
        .fullScreenCover(isPresented: $showingSavedFolder) {
            CloudFolderPage(node: destination, owner: ServiceID(owner))
                .environment(\.sharedPreviewOwner, nil)
        }
        .driveDialog(isPresented: $previewDenied, onDismiss: finishPreviewInvitation) {
            PlusInvitation(title: "Preview with Plus", message: "Preview shared photos and videos before saving.",
                           save: canSavePreview ? { savingPreview = true } : nil)
        }
        .fullScreenCover(item: $confirmation) { CloudSaveConfirmation(outcome: $0, owner: owner, savedCount: savedCount, destination: destination) }
        .transaction(value: confirmation?.id) { $0.disablesAnimations = true }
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
            savingPreview = false
            previewTarget = nil
            previewDenied = false
            showingSavedFolder = false
        }
        .fullScreenCover(item: $opened) {
            DriveCollectionBrowser(initial: $0, parent: parent).environment(\.sharedPreviewOwner, owner)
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
            Glyph(symbol: .crown, size: 18, tint: DriveStyle.link)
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
        .driveCard(radius: 18)
    }

    private func isSaved(_ item: DriveCollection) -> Bool {
        space.hasSavedCopy(item, owner: ServiceID(owner), parentID: parentID)
    }

    private func displayedSize(_ item: DriveCollection) -> Int64? {
        if let link = item.externalLinks, let bytes = measurement?.sizes[link] { return bytes }
        return item.byteCount.flatMap { $0 > 0 ? $0 : nil }
    }

    private var selectedBytes: Int64? {
        if let measurement { return measurement.bytes }
        var links = Set<String>()
        var bytes: Int64 = 0
        for item in selected {
            guard !item.isFolder, let link = item.externalLinks?.nilIfBlank,
                  let size = item.byteCount, size > 0 else { return nil }
            guard links.insert(link).inserted else { continue }
            guard size <= Int64.max - bytes else { return nil }
            bytes += size
        }
        return bytes
    }

    private var selectable: [DriveCollection] {
        collections.filter { $0.externalLinks?.nilIfBlank != nil }
    }
    private var retryFiles: [DriveCollection] { remainingFiles.filter { safety.allows($0) && !isSaved($0) } }
    private var morePages: Bool { (parent != nil && hasMore) || searchPage?.hasMore == true }
    private var canSelect: Bool { !selectable.isEmpty || morePages }
    private var selected: [DriveCollection] { selectable.filter { selectByDefault != exceptions.contains($0.id) } }
    private var allSelected: Bool {
        canSelect && selected.count == selectable.count && (selectByDefault || !morePages)
    }
    private var canSave: Bool { !selected.isEmpty || (selectByDefault && morePages) }
    @ViewBuilder private var selectionTools: some View {
        if collections.count > 1 || morePages {
            HStack {
                if canSelect {
                    Button {
                        selectByDefault = !allSelected
                        exceptions.removeAll()
                        remainingFiles.removeAll()
                        notice = nil
                    } label: {
                        LocalizedText(allSelected ? "Deselect all" : "Select all")
                            .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(DriveStyle.link)
                            .padding(.horizontal, 16).frame(minHeight: 44).driveToolSurface(in: Capsule())
                    }.buttonStyle(PressStyle())
                }
                Spacer()
                if !typeSize.isAccessibilitySize {
                    IconButton(symbol: grid ? .driveList : .driveGrid, label: grid ? "List view" : "Grid view",
                               tint: DriveStyle.secondary, glyphSize: 20) { grid.toggle() }
                        .driveToolSurface(in: Circle())
                }
            }
        }
    }

    private var listing: some View {
        VStack(alignment: .leading, spacing: 8) {
            if collections.isEmpty {
                LocalizedText("This share is hidden.").font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            }
            if pageFooter == nil { selectionTools }
            if savedOffer, confirmation == nil, commerce.hasVerifiedRightsForCurrentAccount, !commerce.hasVerifiedMembership {
                savedPlusEntry.overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(DriveStyle.accent.opacity(0.28)) }
            }
            if let notice { LocalizedText(notice).font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary) }
            if !retryFiles.isEmpty {
                HStack(spacing: 8) {
                    Glyph(symbol: .retry, size: 17, tint: GlamoStyle.danger)
                    LocalizedText("%@ failed", retryFiles.count.formatted(.number.locale(AppLanguage.current.locale)))
                        .font(.glam(.footnote, weight: .semibold))
                }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
            }
            if grid && collections.count > 1 && !typeSize.isAccessibilitySize { cards }
            else { rows }
        }
    }

    private var saveBar: some View {
        VStack(spacing: 0) {
            if space.isRefreshing && space.remainingBytes == nil {
                LocalizedText("Calculating…").font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if space.owner == ServiceID(owner), space.refreshError != nil {
                Button {
                    Task { try? await space.refreshPlanAndUsage(commerce: commerce, owner: ServiceID(owner)) }
                } label: {
                    HStack { LocalizedText("Cloud storage"); Spacer(); LocalizedText("Retry").foregroundStyle(DriveStyle.link) }
                        .font(.glam(.subheadline)).frame(minHeight: 44)
                }.buttonStyle(PressStyle())
            }
            let allSaved = !morePages && !collections.isEmpty && collections.allSatisfy { isSaved($0) }
            if allSaved {
                Button { showingSavedFolder = true } label: {
                    Label {
                        LocalizedText("Open in Files")
                    } icon: {
                        Glyph(symbol: .driveFolder, size: 18, tint: DriveStyle.link)
                    }
                    .font(.glam(.subheadline, weight: .semibold))
                    .foregroundStyle(DriveStyle.link)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle())
            }
            if allSaved || canSelect || !retryFiles.isEmpty {
                Button { choosingDestination = true } label: {
                    HStack(spacing: 8) {
                        let label = LocalizedText("Save to").foregroundStyle(DriveStyle.secondary)
                        let location = Text(verbatim: destination?.name ?? L10n.text("Cloud drive"))
                            .foregroundStyle(DriveStyle.link)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { label; location }.fixedSize()
                            VStack(alignment: .leading, spacing: 4) {
                                label
                                if let destination {
                                    DriveInlineTitle(text: destination.name).foregroundStyle(DriveStyle.link)
                                } else {
                                    location
                                }
                            }
                        }
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if space.owner == ServiceID(owner), let remaining = space.remainingBytes {
                            AvailableSpaceBadge(remaining: remaining, requested: selectedBytes)
                        }
                        Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                    }.driveFont(15.36, relativeTo: .subheadline).padding(.horizontal, 5).frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle())
            }
            if canSelect || !retryFiles.isEmpty {
                Button(action: prepare) {
                    if working { ProgressView().tint(.white) }
                    else if !retryFiles.isEmpty {
                        Text(verbatim: "\(L10n.text("Retry remaining files")) (\(retryFiles.count))")
                    } else if !canSave {
                        LocalizedText("Save")
                    } else if space.owner == ServiceID(owner), let remaining = space.remainingBytes, let bytes = selectedBytes, bytes > remaining {
                        LocalizedText("Get more space · %@", driveBytes(bytes))
                    } else if selectByDefault && morePages {
                        LocalizedText(exceptions.isEmpty ? "Save all" : "Save selected")
                    } else {
                        let size = selectedBytes.map { " · " + driveBytes($0) } ?? ""
                        Text(verbatim: "\(L10n.text("Save")) (\(selected.count))\(size)")
                        .contentTransition(.numericText(value: Double(selected.count)))
                        .driveAnimation(selected.count, duration: 0.16)
                    }
                }.buttonStyle(DrivePrimaryButtonStyle()).disabled((!canSave && retryFiles.isEmpty) || space.isSaving)
            }
        }
    }

    private var rows: some View {
        LazyVGrid(columns: [GridItem(.flexible(minimum: 0))], spacing: 0) {
            ForEach(collections) { item in
                HStack(spacing: 4) {
                    Button { open(item) } label: {
                        HStack(spacing: 8) {
                            cover(item).frame(width: 50, height: 50)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.isFolder ? item.title : item.title.driveTitle).font(.glam(.subheadline, weight: .medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                let kind = item.isFolder && displayedSize(item) == nil ? L10n.text("Folder", language: AppLanguage.from(locale)) : nil
                                let details = [kind, displayedSize(item).map(driveBytes)].compactMap { $0 }
                                if !details.isEmpty {
                                    Text(verbatim: details.joined(separator: " · "))
                                        .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                badge(item)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            if item.isFolder {
                                Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary)
                                    .rotationEffect(.degrees(180)).accessibilityHidden(true)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .padding(.leading, 1).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
                        .allowsHitTesting(false)
                        .background(DriveStyle.background)
                        .contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                    reportButton(item)
                    checkbox(item).padding(.trailing, -6)
                }
                .overlay(alignment: .top) {
                    if item.id != collections.first?.id { DriveRowSeparator().allowsHitTesting(false) }
                }
            }
        }
    }

    private func reportButton(_ item: DriveCollection) -> some View {
        IconButton(symbol: .driveMore, label: "Report or block", tint: DriveStyle.secondary, glyphSize: grid && !typeSize.isAccessibilitySize ? 16 : 19) {
            reporting = item
        }.accessibilityHint(Text(verbatim: item.title))
    }

    @ViewBuilder private func badge(_ item: DriveCollection) -> some View {
        let failed = remainingFiles.contains { $0.id == item.id } && !isSaved(item)
        if failed || isSaved(item) {
            LocalizedText(failed ? "Failed" : "Saved")
                .font(.glam(.caption, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(failed ? GlamoStyle.danger : Color(red: 0.01, green: 0.43, blue: 0.25))
                .padding(.horizontal, 8).padding(.vertical, 4).background(.white, in: Capsule())
        }
    }

    private func cover(_ item: DriveCollection) -> some View {
        FileThumbnailOrIconView(name: item.title, url: item.coverURL ?? item.previewImageURL,
                                folder: item.isFolder, hint: item.isSharedVideo ? .film : nil)
    }

    private var cards: some View {
        LazyVGrid(columns: DriveStyle.fileColumns, spacing: 12) {
            ForEach(collections) { item in
                VStack(alignment: .leading, spacing: 7) {
                    Color.clear.aspectRatio(item.isFolder ? 1.95 : 1.6, contentMode: .fit)
                        .overlay {
                            Button { open(item) } label: {
                                cover(item)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .clipped()
                                    .contentShape(.interaction, RoundedRectangle(cornerRadius: 9))
                            }.buttonStyle(PressStyle()).accessibilityHidden(true)
                        }
                        .overlay(alignment: .topTrailing) { checkbox(item).padding(-2) }
                    HStack(alignment: .top, spacing: 0) {
                        Button { open(item) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.isFolder ? item.title : item.title.driveTitle)
                                    .driveFont(14.24, relativeTo: .subheadline, weight: .semibold)
                                    .lineLimit(2).frame(minHeight: 20)
                                HStack(spacing: 3) {
                                    if let size = displayedSize(item) {
                                        Text(verbatim: driveBytes(size)).lineLimit(1).minimumScaleFactor(0.8)
                                    }
                                    badge(item)
                                }.driveFont(12.32, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                                    .frame(minHeight: 16)
                            }.fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading).padding(.leading, 2)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(PressStyle())
                        reportButton(item).frame(height: 20).padding(.trailing, -6)
                    }
                }.padding(8).padding(.bottom, 2).driveCard()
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
                PickMark(checked: checked).contentShape(Rectangle())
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
            else {
                previewTarget = item
                previewDenied = true
            }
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

    private var canSavePreview: Bool {
        guard let item = previewTarget, api.session?.userId.value == owner,
              !working, !space.isSaving, retryFiles.isEmpty, safety.allows(item), !isSaved(item) else { return false }
        return selectable.contains { $0.id == item.id && $0.externalLinks == item.externalLinks }
    }

    private func finishPreviewInvitation() {
        defer {
            savingPreview = false
            previewTarget = nil
        }
        guard savingPreview, canSavePreview, let item = previewTarget else { return }
        ads.cancelForegroundOpportunity()
        savedOffer = false
        ads.preloadInterstitial(commerce: commerce)
        submit([item])
    }

    private func completeSelection() async throws -> [DriveCollection] {
        var items = selected
        guard selectByDefault else { return items }
        var seen = Set(collections.map(\.id))
        var page = nextPage
        var more = hasMore
        while more, let parent {
            let result = try await api.collectionPage(link: parent.listingLink, page: page, sort: parent.sort)
            let loaded = result.list.compactMap { $0.collection(inheritedChannel: parent.shareChannel ?? parent.listingLink) }
            let files = loaded.filter { seen.insert($0.id).inserted }
            guard loaded.count == result.list.count, !files.isEmpty || result.list.isEmpty else { throw GlamoError.invalidResponse }
            items += files
            more = result.hasMore(after: page)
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
        return items.filter { $0.externalLinks?.nilIfBlank != nil && safety.allows($0) }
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
                guard !files.isEmpty else { throw GlamoError.invalidResponse }
                submit(files)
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
                try await space.ensurePlan(commerce: commerce, owner: ServiceID(owner))
                guard activeSave == request else { return }
                let result = try await space.saveSelection(files, api: api, owner: ServiceID(owner), parentID: parentID, repeatSaved: true) {
                    activeSave == request
                }
                guard activeSave == request, api.session?.userId.value == owner else { return }
                if let failure = result.failure {
                    remainingFiles = files.filter { !result.confirmed.contains($0.externalLinks ?? "") && !isSaved($0) }
                    selectByDefault = false
                    exceptions = Set(remainingFiles.map(\.id))
                    handle(failure)
                    return
                }
                savedCount = result.newlySaved.count
                finishSaving(CloudSaveOutcome(result: result, email: email, owner: owner))
            } catch {
                if activeSave == request { handle(error) }
            }
        }
    }

    private func finishSaving(_ outcome: CloudSaveOutcome) {
        remainingFiles.removeAll()
        selectByDefault = false
        exceptions.removeAll()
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
    let parent: DriveCollection?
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
        let trail = [parent?.title ?? L10n.text("Shared files"), initial.title] + (index.map { Array(path.prefix($0 + 1)).map(\.title) } ?? [])
        return DriveCollectionContents(collection: resource, trail: trail, jump: { level in
            if level == 0 { dismiss() }
            else { path = Array(path.prefix(level - 1)) }
        }, source: parent?.sourceTitle ?? initial.sourceTitle, openFolder: { path.append($0) }, back: {
            if path.isEmpty { dismiss() } else { path.removeLast() }
        })
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct IncomingSharedResourceView: View {
    let link: String
    let back: () -> Void
    @EnvironmentObject private var safety: ShareSafety
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var library: LibraryStore
    @State private var resource: DriveCollection?
    @State private var resourceOwner: String?
    @State private var path: [DriveCollection] = []
    @State private var error: String?
    @State private var retry = UUID()
    var body: some View {
        Group {
            if safety.isBlocked(link) || resource.map({ !safety.allows($0) }) == true {
                VStack {
                    AppNavigationHeader(title: "Shared files", back: back)
                    LocalizedText("This share is hidden.").padding()
                    Spacer()
                }.driveScreenBackground()
            } else if let resource, resource.isFolder, let resourceOwner, api.session?.userId.value == resourceOwner {
                DriveCollectionContents(collection: path.last ?? resource,
                                        trail: [resource.title] + path.map(\.title),
                                        jump: { path = Array(path.prefix($0)) },
                                        source: resource.sourceTitle, openFolder: { path.append($0) }, back: {
                    if path.isEmpty { back() } else { path.removeLast() }
                })
                    .id(path.last?.id ?? resource.id)
                    .environment(\.sharedPreviewOwner, resourceOwner)
                    .id(resourceOwner)
            } else {
                singleFile
            }
        }
        .task(id: "\(api.session?.userId.value ?? ""):\(retry.uuidString)") {
            guard !safety.isBlocked(link), let owner = api.session?.userId.value, owner != resourceOwner || resource == nil else { return }
            error = nil
            do {
                var item = try await api.sharedResource(link: link, owner: ServiceID(owner))
                try Task.checkCancellation()
                guard owner == api.session?.userId.value else { return }
                if item.isFolder { item.openingLink = link }
                path.removeAll()
                resource = item
                resourceOwner = owner
                if safety.allows(item) { library.record(link: link, title: item.title) }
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
                AppNavigationHeader(title: "Shared files",
                                    subtitle: resource == nil ? nil : L10n.format("%@ item", [1.formatted(.number.locale(AppLanguage.current.locale))]),
                                    back: back)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                Group {
                    VStack(alignment: .leading, spacing: 16) {
                        if api.session == nil { ConnectionPanel() }
                        else if let resource, let resourceOwner, resourceOwner == api.session?.userId.value {
                            DriveCollectionRows(collections: [resource], pageFooter: AnyView(EmptyView()))
                                .environment(\.sharedPreviewOwner, resourceOwner)
                        } else if let error {
                            ScrollView {
                                DriveWorkspaceEmpty(artwork: "DriveConnectionArtwork",
                                                    artworkWidth: min(container.size.width * 0.48, 190),
                                                    title: "Couldn’t load shared files", message: UserFacingErrorMapper.clean(error)) {
                                    Button { retry = UUID() } label: { LocalizedText("Try again") }
                                        .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                                }.padding(20).frame(minHeight: max(0, container.size.height - 100))
                            }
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

private struct SharedFolderLoading: View {
    @AppStorage("Ecloud.sharedGrid") private var grid = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { pane in
            let showTools = pane.size.height >= 320 && !typeSize.isAccessibilitySize
            VStack(spacing: 0) {
                if showTools {
                    HStack {
                        LocalizedText("Deselect all").font(.glam(.subheadline, weight: .semibold))
                            .foregroundStyle(DriveStyle.link)
                            .padding(.horizontal, 16).frame(minHeight: 44).driveToolSurface(in: Capsule())
                        Spacer()
                        Glyph(symbol: grid ? .driveList : .driveGrid, size: 20, tint: DriveStyle.secondary)
                            .frame(width: 44, height: 44).driveToolSurface(in: Circle())
                    }.padding(.vertical, 6).opacity(0.45)
                }
                ScrollView {
                    FileSkeleton(grid: grid && !typeSize.isAccessibilitySize)
                        .padding(.bottom, 16)
                }.scrollDisabled(true)
                if showTools {
                    HStack(spacing: 8) {
                        LocalizedText("Save to").foregroundStyle(DriveStyle.secondary)
                        LocalizedText("Cloud drive").foregroundStyle(DriveStyle.link)
                        Spacer()
                        Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                    }.driveFont(15.36, relativeTo: .subheadline)
                        .padding(.horizontal, 5).frame(minHeight: 44).padding(.top, 9).opacity(0.45)
                    LocalizedText("Loading…").driveFont(16, relativeTo: .body, weight: .semibold)
                        .foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: DriveStyle.buttonHeight)
                        .background(DriveStyle.link.opacity(0.44), in: Capsule())
                        .padding(.bottom, -DriveStyle.bottomOverlap(pane.safeAreaInsets.bottom, inset: 20))
                }
            }
            .padding(.horizontal, DriveStyle.pageInset)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: L10n.text("Loading…")))
        }
    }
}

private struct DriveCollectionContents: View {
    @EnvironmentObject private var safety: ShareSafety
    @State private var reporting = false
    let collection: DriveCollection
    let trail: [String]
    var jump: ((Int) -> Void)? = nil
    var source: String? = nil
    let openFolder: ((DriveCollection) -> Void)?
    let back: () -> Void
    @EnvironmentObject private var api: APIClient
    @StateObject private var store = DriveCollectionStore()

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        IconButton(symbol: .back, label: "Back", glyphSize: 15, action: back).driveToolSurface(in: Circle())
                        VStack(spacing: 3) {
                            Text(verbatim: source ?? collection.sourceTitle).lineLimit(1).driveFont(18, relativeTo: .headline, weight: .bold)
                            if store.loading && store.items.isEmpty {
                                LocalizedText("Loading…").driveFont(13, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                            } else if !store.hasMore && !store.loading && store.error == nil {
                                let sizes = store.items.compactMap(\.byteCount)
                                let detail = !sizes.isEmpty && sizes.count == store.items.count ? " · " + driveBytes(sizes.reduce(0, +)) : ""
                                Text(verbatim: L10n.format("%@ items", [store.items.count.formatted()]) + detail)
                                    .driveFont(13, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                            }
                        }
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                            .frame(maxWidth: .infinity)
                        IconButton(symbol: .driveMore, label: "Report or block") { reporting = true }.driveToolSurface(in: Circle())
                            .disabled(!safety.allows(collection))
                    }.frame(minHeight: 60)
                    if !trail.isEmpty && safety.allows(collection) {
                        FolderTrail(labels: trail) { index in jump?(index) }.padding(.vertical, -7.25)
                    }
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.top, DriveStyle.headerClearance(container))
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                Group {
                    if !safety.allows(collection) {
                        LocalizedText("This share is hidden.").padding().frame(maxHeight: .infinity, alignment: .top)
                    } else if !store.items.isEmpty {
                        DriveCollectionRows(collections: store.items, openFolder: openFolder,
                                            parent: collection, nextPage: store.page, hasMore: store.hasMore,
                                            pageFooter: AnyView(paging))
                    } else if store.loading {
                        SharedFolderLoading()
                    } else {
                        ScrollView {
                            VStack(spacing: 12) {
                                if let error = store.error {
                                    DriveWorkspaceEmpty(artwork: "DriveConnectionArtwork",
                                                        artworkWidth: 135,
                                                        title: "Couldn’t load shared files", message: UserFacingErrorMapper.clean(error)) {
                                        Button { load() } label: { LocalizedText("Try again") }
                                            .buttonStyle(DrivePrimaryButtonStyle())
                                    }
                                } else {
                                    DriveWorkspaceEmpty(artwork: "DriveFolderArtwork",
                                                        artworkWidth: min(container.size.width * 0.4, container.size.height * 0.32, 164),
                                                        title: "This folder is empty", message: "No files to show.") {
                                        Button(action: back) { LocalizedText("Go back") }
                                            .buttonStyle(DrivePrimaryButtonStyle())
                                    }
                                }
                            }.padding(.horizontal, 2 * DriveStyle.pageInset)
                        }
                    }
                }.refreshable { if safety.allows(collection) { await store.load(collection, api: api, refresh: true) } }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.driveScreenBackground()
            .task { if safety.allows(collection) { await store.load(collection, api: api) } }
            .fullScreenCover(isPresented: $reporting) {
                ShareSafetyDialog(item: collection, source: collection.shareChannel)
            }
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
    let cancel: () -> Void
    @State private var creatingFolder = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryStore
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let current = library.savedVideo(clip.id)?.folderID
            SheetHeading(title: creatingFolder ? "New folder" : "Move to folder", inset: false) {
                if creatingFolder { creatingFolder = false } else { cancel() }
            }.padding(.bottom, 15)
            if creatingFolder {
                Text(verbatim: path(current)).foregroundStyle(DriveStyle.secondary).padding(.bottom, 10)
                DriveNameForm(startingName: "", creatingFolder: true, cancel: { creatingFolder = false }) { name in
                    try library.createFolder(named: name, parentID: current)
                    creatingFolder = false
                }
            } else {
                let name = (library.favorites.first { $0.id == clip.id }?.title ?? clip.title).driveTitle
                LocalizedText("Moving %@", name).driveFont(13.28, relativeTo: .footnote)
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(DriveStyle.link)
                    .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                BatchFolderButton { error = nil; creatingFolder = true }
                VStack(spacing: 0) {
                    destination(nil)
                    ForEach(library.folders.sorted { path($0.id).localizedStandardCompare(path($1.id)) == .orderedAscending }) { folder in
                        DriveRowSeparator()
                        destination(folder)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 4).driveCard()
            }
            if let error { ErrorNote(message: error) }
        }
        .foregroundStyle(DriveStyle.ink)
    }
    private func path(_ id: UUID?) -> String {
        ([L10n.text("On this device")] + library.folderPath(to: id).map(\.name)).joined(separator: " / ")
    }
    private func destination(_ folder: VideoFolder?) -> some View {
        Button {
            do { try library.moveSavedVideo(clip.id, into: folder?.id); dismiss() }
            catch { self.error = error.localizedDescription }
        } label: {
            HStack(spacing: 12) {
                let current = library.savedVideo(clip.id)?.folderID == folder?.id
                Glyph(symbol: .driveFolder, size: 18, tint: current ? DriveStyle.secondary : DriveStyle.link)
                let label = folder.map { library.folderPath(to: $0.id).map(\.name).joined(separator: " / ") } ?? L10n.text("On this device")
                Text(verbatim: label).driveFont(15.36, relativeTo: .body).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(current ? DriveStyle.secondary : DriveStyle.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if current {
                    LocalizedText("Current location").font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                } else {
                    Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                }
            }.padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).disabled(library.savedVideo(clip.id)?.folderID == folder?.id)
    }
}

struct OfflineTransferRow: View {
    @EnvironmentObject private var commerce: CommerceStore
    @ObservedObject var cache: OfflineVideoCache
    let record: SavedVideo
    let time: String
    let remove: () -> Void
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var playing: LessonClip?
    @State private var showingDeviceSpace = false

    var body: some View {
        transferRow(record)
            .fullScreenCover(item: $playing) { clip in
                LinkedVideoView(search: "", initialClips: [clip], selectedClipID: clip.id)
            }
            .onChange(of: record.failure) { _, value in
                if value == DeviceSpaceFailure.downloadMessage { showingDeviceSpace = true }
            }
            .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(message: DeviceSpaceFailure.downloadMessage,
                    required: library.favorites.first { $0.id == record.id }?.byteCount ?? record.byteCount) }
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
                    FileThumbnailOrIconView(name: clip?.title ?? "", url: clip?.coverURL, hint: .film)
                    .frame(width: 92, height: 56).clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 3) {
                        if let clip {
                            Text(verbatim: clip.title.driveTitle).font(.glam(.subheadline, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            LocalizedText("Video").driveFont(15, relativeTo: .subheadline)
                        }
                        transferStatus(record, progress: cache.progress[record.id])
                        Text(verbatim: [time, size].compactMap { $0 }.joined(separator: " · "))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                transferAction(record)
            }
            if let failure = record.failure { ErrorNote(message: failure) }
            if record.state == .failed {
                Button(action: remove) { LocalizedText("Remove record") }.buttonStyle(DriveEmptyActionStyle())
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 53)
    }

    private func transferStatus(_ record: SavedVideo, progress: Double?) -> some View {
        Group {
            if record.state == .downloading, let progress {
                let percent = progress.formatted(.percent.precision(.fractionLength(0)).locale(locale))
                let percentage = commerce.hasVerifiedMembership ? percent : percent + " · " + driveBytes(Int64(TransferLimits.freeDownloadRate)) + "/s"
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
                    .foregroundStyle(record.state == .failed ? GlamoStyle.danger : record.state == .ready ? Color.green : DriveStyle.secondary)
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
        } else if record.state == .ready {
            IconButton(symbol: .play, label: "Play", tint: DriveStyle.link) {
                playing = library.favorites.first { $0.id == record.id }
            }
        } else if record.state == .failed {
            Button { cache.enqueue(record.id) } label: {
                LocalizedText("Retry").driveFont(14, relativeTo: .subheadline, weight: .semibold)
                    .foregroundStyle(.white).padding(.horizontal, 14).frame(minHeight: 34)
                    .background(DriveStyle.link, in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
        } else {
            IconButton(symbol: .download, label: "Resume download", tint: DriveStyle.link) { cache.enqueue(record.id) }
        }
    }
}

struct PlaybackSettingsSheet: View {
    @ObservedObject private var preferences = PlaybackPreferences.shared
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 7), count: typeSize.isAccessibilitySize ? 1 : typeSize >= .xxLarge ? 2 : 4)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                LocalizedText("Default speed").driveFont(16, relativeTo: .headline, weight: .bold)
                LazyVGrid(columns: columns, spacing: 7) {
                    ForEach(PlaybackPreferences.rates, id: \.self) { rate in
                        let selected = preferences.speed == rate
                        let shape = RoundedRectangle(cornerRadius: 11)
                        Button { preferences.speed = rate } label: {
                            VStack(spacing: 4) {
                                Text(verbatim: driveRateText(rate, locale: locale))
                                    .environment(\.layoutDirection, .leftToRight)
                            }
                            .driveFont(14, relativeTo: .subheadline, weight: .semibold)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(6)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .foregroundStyle(selected ? .white : DriveStyle.ink)
                            .background(selected ? DriveStyle.link : DriveStyle.background, in: shape)
                            .contentShape(shape)
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 16).driveCard()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    LocalizedText("Default quality").driveFont(16, relativeTo: .headline, weight: .bold)
                    Spacer()
                    Text(verbatim: preferences.resolution == 0 ? L10n.text("Auto") : "\(preferences.resolution)p")
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                }
                HStack(spacing: 2) {
                    ForEach([0, 1080, 720, 480], id: \.self) { height in
                        Button { preferences.resolution = height } label: {
                            Text(verbatim: height == 0 ? L10n.text("Auto") : "\(height)p")
                                .driveFont(15, relativeTo: .subheadline, weight: preferences.resolution == height ? .semibold : .regular).minimumScaleFactor(0.75)
                                .foregroundStyle(preferences.resolution == height ? DriveStyle.link : DriveStyle.secondary)
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(preferences.resolution == height ? DriveStyle.link.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                        }.buttonStyle(PressStyle()).accessibilityAddTraits(preferences.resolution == height ? .isSelected : [])
                    }
                }.padding(3).driveToolSurface(in: RoundedRectangle(cornerRadius: 17))
            }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 16).driveCard()
            VStack(spacing: 0) {
            setting("Resume playback", detail: "Continue from where you stopped.", value: $preferences.resume)
            Divider()
            setting("Loop playback", detail: "Replay the current file when it ends.", value: $preferences.loop)
            Divider()
            setting("Auto-play next", detail: "Continue to the next available video.", value: $preferences.autoAdvance)
                .disabled(preferences.loop).opacity(preferences.loop ? 0.55 : 1)
            }.padding(.horizontal, 17).padding(.vertical, 4).driveCard()
        }
        .foregroundStyle(DriveStyle.ink)
    }
    private func setting(_ title: String, detail: String, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 4) {
                LocalizedText(title).driveFont(15.36, relativeTo: .headline, weight: .bold)
                LocalizedText(detail).driveFont(12.44, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                    .lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: typeSize >= .xxLarge ? .infinity : 117.1, alignment: .leading)
            }
        }.toggleStyle(.switch).tint(DriveStyle.accent).frame(minHeight: 52).padding(.vertical, 10)
        .sensoryFeedback(.selection, trigger: value.wrappedValue)
    }
}

struct StorageManagementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @EnvironmentObject private var library: LibraryStore
    @State private var deleting: PracticeRecording?
    @State private var clearing: SavedVideo?
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error { ErrorNote(message: error) }
            if deleting != nil || clearing != nil {
                SheetHeading(title: clearing == nil ? "Delete file?" : "Remove offline copy?", inset: false) { reset() }
                    .padding(.bottom, 5)
                let name = deleting?.displayName ?? library.favorites.first(where: { $0.id == clearing?.id })?.title.driveTitle
                Group {
                    if let name { LocalizedText("%@ will be removed from this device.", name) }
                    else { LocalizedText("This can’t be undone.") }
                }
                .dialogMessageStyle().frame(minHeight: 45.8, alignment: .topLeading)
                DriveDialogActions {
                    Button { reset() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button {
                        pauseLocalPlayback()
                        if let deleting { library.delete(deleting) }
                        if let clearing {
                            do { try library.removeOfflineCopy(clearing.id) }
                            catch { self.error = UserFacingErrorMapper.message(error); return }
                        }
                        reset()
                    } label: { LocalizedText("Delete") }
                        .buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            } else {
                SheetHeading(title: "On this device", inset: false) { dismiss() }
                DeviceUsageSummary()
                let copies = library.savedVideos.filter { $0.state == .ready }
                ForEach(library.movies) { file in
                    fileRow(name: file.displayName, size: file.byteCount, movie: file) { deleting = file }
                }
                ForEach(copies) { record in
                    if let clip = library.favorites.first(where: { $0.id == record.id }) {
                        fileRow(name: clip.title, size: record.byteCount, cover: clip.coverURL) { clearing = record }
                    }
                }
                if library.movies.isEmpty && copies.isEmpty {
                    DriveEmptyHint(artwork: "DriveFolderArtwork", title: "No files yet",
                                   message: "Add your first file to keep everything in one place.")
                }
            }
        }.padding(20).foregroundStyle(DriveStyle.ink)
        .preference(key: DriveDialogBottom.self, value: deleting != nil || clearing != nil ? false : nil)
    }

    private func reset() { deleting = nil; clearing = nil; error = nil }

    private func fileRow(name: String, size: Int64?, movie: PracticeRecording? = nil, cover: URL? = nil,
                         remove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Group {
                if let movie { DriveThumbnail(movie: movie) }
                else { FileThumbnailOrIconView(name: name, url: cover, hint: .film) }
            }.frame(width: 50, height: 50).clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).driveFont(16, relativeTo: .body).lineLimit(2).truncationMode(.middle)
                if let size { Text(verbatim: driveBytes(size)).driveFont(13, relativeTo: .caption).foregroundStyle(DriveStyle.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: .trash, label: "Delete", tint: GlamoStyle.danger, action: remove)
        }.padding(.vertical, 9)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct RemoteVideoExportView: View {
    let clip: LessonClip
    @Environment(\.openURL) private var openURL
    @State private var canOpenPhotoSettings = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @StateObject private var editor = VideoEditor()
    @State private var job: Task<Void, Never>?
    @State private var result: PracticeRecording?
    @State private var viewingExports = false
    @State private var share: SharedFile?
    @State private var sharePresentationID: UUID?
    @State private var preparingShare = false
    @State private var shareError: String?
    @State private var shareOutcome: ShareSheet.Outcome?
    @State private var exportingFormat: String?
    @State private var audioOnly = false
    @State private var exportWasCancelled = false
    @State private var showingDeviceSpace = false
    @State private var paywall = false
    @State private var cancelPrompt = false
    @State private var message: String?
    @State private var failure: String?
    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                AppNavigationHeader(title: viewingExports ? "Exports" : exportingFormat == nil ? "Export cloud video" : "Export") {
                    if exportingFormat != nil {
                        cancelPrompt = true
                    } else if viewingExports {
                        viewingExports = false
                    } else if result == nil, editor.duration > 0, exportWasCancelled || failure != nil || editor.error != nil {
                        exportWasCancelled = false
                        failure = nil
                        editor.error = nil
                    } else {
                        dismiss()
                    }
                }
                    .disabled(job != nil && exportingFormat == nil)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if result == nil && !exportWasCancelled && failure == nil && editor.error == nil {
                            ExportSourcePreview(editor: editor, title: clip.title, bytes: clip.byteCount)
                        }
                        if let format = exportingFormat {
                            ExportProgressPanel(format: format, progress: Double(editor.progress)) { cancelPrompt = true }
                        } else if preparingShare {
                            AccountLoadingIndicator(title: "Preparing to share…")
                        } else if job != nil {
                            AccountLoadingIndicator(title: "Preparing file…")
                        }
                        if let file = result {
                            ExportOutcome(browsing: $viewingExports, completed: true) {
                                shareFeedback
                                ActionButton(title: shareTitle, primary: false) { shareFile(file) }.disabled(job != nil || share != nil)
                                if !file.isAudio {
                                    ActionButton(title: "Save to Photos", primary: false) { saveToPhotos(file) }.disabled(job != nil)
                                }
                            }
                        }
                        if let message { LocalizedText(message).font(.glam(.subheadline)).foregroundStyle(DriveStyle.accent) }
                        if job == nil, result == nil, exportingFormat == nil, editor.duration > 0 {
                            if exportWasCancelled || failure != nil || editor.error != nil {
                                ExportOutcome(browsing: .constant(false), reason: exportWasCancelled ? nil : failure ?? editor.error, cloudSource: true, retry: {
                                    export(audio: audioOnly)
                                }) { EmptyView() }
                            } else {
                                ExportFormatSelector(audio: $audioOnly) { export(audio: $0) }
                            }
                        } else if let error = failure ?? editor.error {
                            ErrorNote(message: error)
                            if canOpenPhotoSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                                ActionButton(title: "Open Settings", primary: false) { openURL(settings) }
                            }
                            if job == nil, result == nil, exportingFormat == nil, !cancelPrompt, editor.duration <= 0 {
                                ActionButton(title: "Try again", primary: false) { Task { await editor.open(library.playbackURL(for: clip)) } }
                            }
                        }
                    }.padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 28).frame(maxWidth: 560).frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            }.padding(.top, DriveStyle.headerClearance(container)).padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground().interactiveDismissDisabled(job != nil)
        .allowsHitTesting(!cancelPrompt).accessibilityHidden(cancelPrompt)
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
        .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(title: "Not enough space", message: "Free up space on your device to export this file.") }
        .overlay {
            if cancelPrompt {
                StopExportConfirmDialog(resume: { cancelPrompt = false }) {
                    job?.cancel()
                    editor.cancelExport()
                    cancelPrompt = false
                }
            }
        }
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
        canOpenPhotoSettings = false
        message = nil
        failure = nil
        job = Task {
            defer { job = nil }
            do {
                try commerce.requireMediaExport()
                var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
                if status == .restricted {
                    throw GlamoError.service("This device restricts saving videos to Photos.")
                }
                guard status == .authorized || status == .limited else {
                    canOpenPhotoSettings = status == .denied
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

struct SaveDestinationPicker: View {
    let owner: ServiceID
    let selected: CloudDriveNode?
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

    private func finish(_ target: CloudDriveNode?) {
        guard api.session?.userId == owner else { return }
        if let target, space.isLocked(target) != false {
            error = "This item is locked. Free up cloud space to unlock it."
            return
        }
        choose(target)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: creating ? "New folder" : "Save to", inset: false) { dismiss() }
            if !path.isEmpty || creating {
                FolderTrail(labels: [L10n.text("Cloud drive")] + path.map(\.name)) { index in
                    path = Array(path.prefix(index))
                    error = nil
                }.disabled(creating)
            }
            if creating {
                FileNameField(title: "Folder name", value: $name)
                DriveDialogActions {
                    Button { creating = false; name = ""; error = nil } label: { LocalizedText("Cancel") }
                        .buttonStyle(DriveDialogButtonStyle())
                    Button(action: create) { LocalizedText("Create") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(name.nilIfBlank == nil)
                }
            } else {
                BatchFolderButton { creating = true; error = nil }
                VStack(spacing: 0) {
                    Button { finish(path.last) } label: {
                        HStack(spacing: 10) {
                            Glyph(symbol: .driveFolder, size: 18, tint: DriveStyle.link)
                            Text(verbatim: path.last?.name ?? L10n.text("Cloud drive")).driveFont(16, relativeTo: .body)
                            Spacer(minLength: 0)
                            LocalizedText(selected?.id == path.last?.id ? "Selected" : "Save here")
                                .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                            Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                        }.frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                    Divider().overlay(DriveStyle.separator)
                    CloudDestinationLevel(owner: owner, parentID: parentID, excluded: -1,
                                          selectedID: selected?.id, select: { finish($0) }) {
                        path.append($0)
                        error = nil
                    }.id(parentID)
                }.padding(.horizontal, 14).padding(.vertical, 4).driveCard()
            }
            if busy { ProgressView() }
            if let error { ErrorNote(message: error) }
        }.padding(20).disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: api.session?.userId) { _, next in if next != owner { dismiss() } }
    }

    private func create() {
        guard !busy, let value = name.nilIfBlank else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if let target = path.last { try space.requireUnlocked(target) }
                let folder = try await api.createCloudFolder(name: value, parentID: parentID, owner: owner)
                guard api.session?.userId == owner else { return }
                path.append(folder)
                name = ""
                creating = false
                try await space.refresh(api: api, owner: owner, force: true)
                finish(folder)
            } catch { self.error = UserFacingErrorMapper.message(error) }
        }
    }
}
