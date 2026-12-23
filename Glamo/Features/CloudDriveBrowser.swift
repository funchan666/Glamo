import SwiftUI

struct CloudDriveSearchScope: Hashable {
    let owner: ServiceID
    let text: String
}

@MainActor
private final class CloudDirectoryPages: ObservableObject {
    @Published private(set) var nodes: [CloudDriveNode] = []
    @Published private var details: [String: DriveCollection] = [:]
    @Published private(set) var loading = false
    @Published private(set) var loadFailed = false
    @Published private(set) var hasMore = false
    @Published private(set) var hasLoaded = false
    private var nextPage = 1
    private var generation = UUID()
    private var completedRevision: UInt?
    private var completedRefresh: Int?
    private let loadsDetails: Bool

    init(loadsDetails: Bool = false) { self.loadsDetails = loadsDetails }

    var displayNodes: [CloudDriveNode] { nodes.map(displayNode) }

    func displayNode(_ node: CloudDriveNode) -> CloudDriveNode {
        guard node.flowDetail == nil, let link = node.externalLinks?.nilIfBlank else { return node }
        return node.withFlowDetail(details[link])
    }

    func refresh(api: APIClient, owner: ServiceID, parentID: Int64?, keyword: String? = nil,
                 refresh: Int = 0) async {
        let revision = api.cloudDriveRevision
        guard completedRevision != revision || completedRefresh != refresh else { return }
        generation = UUID()
        nextPage = 1
        loading = false
        if await load(api: api, owner: owner, parentID: parentID, keyword: keyword) {
            completedRevision = revision
            completedRefresh = refresh
        }
    }

    @discardableResult
    func load(api: APIClient, owner: ServiceID, parentID: Int64?, keyword: String? = nil) async -> Bool {
        guard !loading, api.session?.userId == owner else { return false }
        let ticket = generation
        let page = nextPage
        loading = true
        loadFailed = false
        defer { if ticket == generation { loading = false } }
        do {
            let result = try await api.cloudDrivePage(parentID: parentID, keyword: keyword, page: page, owner: owner)
            try Task.checkCancellation()
            guard ticket == generation, api.session?.userId == owner else { return false }
            var seen = Set(page == 1 ? [] : nodes.map(\.id))
            let newNodes = result.list.filter { seen.insert($0.id).inserted }
            if page == 1 { details = [:] }
            nodes = page == 1 ? newNodes : nodes + newNodes
            hasLoaded = true
            hasMore = !result.list.isEmpty && page * CloudDrivePage.pageSize < result.total
            nextPage = page + 1
            if loadsDetails {
                let links = newNodes.compactMap(\.supplementalLink)
                let supplemental = try? await api.cloudResourceDetails(links: links, owner: owner)
                try Task.checkCancellation()
                guard ticket == generation, api.session?.userId == owner else { return false }
                if let supplemental, !supplemental.isEmpty {
                    details.merge(supplemental) { _, updated in updated }
                }
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            if generation == ticket, api.session?.userId == owner {
                loadFailed = true
            }
            return false
        }
    }
}

private struct CloudListVersion: Equatable {
    let revision: UInt
    let refresh: Int
    let owner: ServiceID
    let historyLinks: [String]?
}

private extension IconButton {
    func cloudToolbarBackground() -> some View {
        background {
            Circle().fill(GlamoStyle.surface)
                .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
                .allowsHitTesting(false)
        }
    }
}

struct CloudDriveListing: View {
    let owner: ServiceID
    let parentID: Int64?
    var keyword: String? = nil
    var history: [CloudDriveNode]? = nil
    var showsEmptyState = true
    var refresh = 0
    var canUseGrid = false
    var path: [String] = []
    var emptyAction: (() -> Void)? = nil
    var folderUpload: (() -> Void)? = nil
    var browseDevice: (() -> Void)? = nil
    @AppStorage("drive.cloudGrid") private var useGrid = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var ads: RewardedAds
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @Environment(\.locale) private var locale
    @StateObject private var pages = CloudDirectoryPages(loadsDetails: true)
    @EnvironmentObject private var library: LibraryStore
    var viewingHistory = false
    @State private var historyDetails: [String: DriveCollection] = [:]
    private var displayNodes: [CloudDriveNode] {
        guard let history else { return pages.displayNodes }
        return history.map { node in node.withFlowDetail(historyDetails[node.externalLinks ?? ""]) }
    }
    @State private var folder: CloudDriveNode?
    @State private var options: CloudDriveNode?
    @Environment(\.incomingShareID) private var incomingShareID
    @State private var media: Media?
    @State private var resolving: CloudDriveNode?
    @State private var unlock = false
    @State private var storagePlans = false
    @State private var mediaError: String?
    @State private var guide = false
    @State private var played = false
    @State private var playingNode: CloudDriveNode?

    private enum Media: Identifiable {
        case mixed(CloudDriveNode, [CloudDriveNode])
        case video(RemotePlaybackRequest, [String: CloudDriveNode])

        var id: String {
            switch self {
            case .mixed(let node, _): return "mixed-\(node.id)"
            case .video(let request, _): return request.id.uuidString
            }
        }
    }

    var body: some View {
        let nodes = displayNodes
        return VStack(alignment: .leading, spacing: 8) {
            if history == nil, keyword == nil, let used = capacity.usedBytes, let limit = capacity.capacityBytes, used >= limit {
                Button {
                    if commerce.hasVerifiedMembership { unlock = true }
                    else { storagePlans = true }
                } label: {
                    HStack {
                        Glyph(symbol: .lock, size: 24, tint: GlamoStyle.danger)
                        VStack(alignment: .leading, spacing: 4) {
                            LocalizedText("Cloud storage full").font(.glam(.headline))
                            Text(verbatim: "\(driveBytes(used)) / \(driveBytes(limit))").font(.glam(.footnote))
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        LocalizedText(commerce.hasVerifiedMembership ? "Cloud storage" : "Get Plus").font(.glam(.footnote, weight: .semibold))
                            .multilineTextAlignment(.center).foregroundStyle(.white).padding(.horizontal, 12).frame(minHeight: 44)
                            .background(DriveStyle.link, in: Capsule())
                    }.multilineTextAlignment(.leading).padding(12).foregroundStyle(GlamoStyle.danger)
                    .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(GlamoStyle.danger.opacity(0.26)) }
                }.buttonStyle(PressStyle())
            }
            if let mediaError { ErrorNote(message: mediaError) }
            if !nodes.isEmpty {
                if keyword != nil {
                    LocalizedText("Cloud drive").driveFont(17, relativeTo: .headline, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                }
                if canUseGrid && !typeSize.isAccessibilitySize {
                    HStack {
                        Spacer(minLength: 0)
                        IconButton(symbol: useGrid ? .driveList : .driveGrid, label: useGrid ? "List view" : "Grid view",
                                   tint: DriveStyle.secondary, glyphSize: 17) { useGrid.toggle() }
                            .cloudToolbarBackground()
                    }
                }
                if useGrid && canUseGrid && !typeSize.isAccessibilitySize {
                    LazyVGrid(columns: DriveStyle.fileColumns, spacing: 12) {
                        ForEach(nodes) { node in
                            VStack(alignment: .leading, spacing: 2) {
                                Button { open(node) } label: {
                                    CloudNodeCover(node: node, owner: owner, wide: true, allowsPreview: capacity.isLocked(node) == false)
                                }.buttonStyle(PressStyle()).accessibilityHidden(true)
                                HStack(spacing: 0) {
                                    Button { open(node) } label: { nodeLabel(node, withCover: false) }
                                        .buttonStyle(PressStyle())
                                    moreButton(node)
                                }
                            }.padding(8).driveCard(radius: 16)
                        }
                    }
                } else {
                    DriveGroupedRows(items: nodes) { node in
                        HStack(spacing: 4) {
                            Button { open(node) } label: { nodeLabel(node, withCover: true) }
                                .buttonStyle(PressStyle())
                            moreButton(node)
                        }
                    }
                }
            } else if showsEmptyState, pages.hasLoaded, !pages.loading, !pages.loadFailed {
                emptyState
            }
            if history == nil {
                CloudPageFooter(pages: pages, showsFailureArtwork: showsEmptyState, browseDevice: browseDevice) {
                    Task { await pages.load(api: api, owner: owner, parentID: parentID, keyword: keyword) }
                }
            }
        }
        .task(id: CloudListVersion(revision: api.cloudDriveRevision, refresh: refresh, owner: owner,
                                   historyLinks: history?.compactMap(\.externalLinks))) {
            if let history {
                let links = history.compactMap(\.supplementalLink)
                let details = try? await api.cloudResourceDetails(links: links, owner: owner)
                guard !Task.isCancelled, api.session?.userId == owner else { return }
                historyDetails = details ?? [:]
                return
            }
            if keyword != nil {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            await pages.refresh(api: api, owner: owner, parentID: parentID, keyword: keyword, refresh: refresh)
        }
        .task(id: resolving?.id) {
            guard let resolving else { return }
            await resolveMedia(resolving)
        }
        .onChange(of: incomingShareID) { _, _ in
            guide = false
            storagePlans = false
            played = false
            resolving = nil
            media = nil
            folder = nil
        }
        .fullScreenCover(item: $folder) { node in
            CloudFolderPage(node: node, owner: owner, parentPath: path)
        }
        .driveDialog(item: $options) { node in
            CloudDriveEditor(owner: owner, parentID: node.parentId, node: node)
        }
        .fullScreenCover(isPresented: $storagePlans) { MembershipView() }
        .driveDialog(isPresented: $unlock) { CloudSpaceNotice(insufficient: true) }
        .interstitialGuide(isPresented: $guide, ads: ads)
        .fullScreenCover(item: $media, onDismiss: returnedFromMedia) { item in
            switch item {
            case .mixed(let node, let files):
                FilePreviewPager(items: files, selected: node.id) { file in
                    OwnedPreviewPage(node: file, owner: owner) { played = true }
                }
                .environment(\.sharedPreviewOwner, owner.value)
                .environment(\.ownedCloudPlayback, true)
            case .video(let request, let nodes):
                LinkedVideoView(search: "", initialClips: request.clips, selectedClipID: request.selectedID,
                                onPlaybackStarted: { played = true }, authorizeCloudClip: { clip in
                                    guard let node = nodes[clip.id] else { throw GlamoError.invalidResponse }
                                    var current = try await authorizedNode(node)
                                    if current.playbackURL == nil, let link = current.externalLinks?.nilIfBlank {
                                        current = current.withFlowDetail(try await api.cloudResourceDetail(link: link, owner: owner))
                                    }
                                    guard let source = current.playbackURL else {
                                        throw GlamoError.service("Preview unavailable for this file.")
                                    }
                                    try Task.checkCancellation()
                                    try capacity.requireUnlocked(current)
                                    playingNode = current
                                    return playbackClip(for: pages.displayNode(current), source: source)
                                })
                    .environment(\.ownedCloudPlayback, true)
                    .environment(\.sharedPreviewOwner, owner.value)
                    .onChange(of: playingNode.flatMap { capacity.isLocked($0) }) { _, locked in
                        if locked == true {
                            played = false
                            media = nil
                        }
                    }
            }
        }
        .task(id: phase) {
            if phase == .active { ads.preloadInterstitial(commerce: commerce) }
        }
    }

    private func moreButton(_ node: CloudDriveNode) -> some View {
        IconButton(symbol: .driveMore, label: node.isFolder ? "Folder options" : "File options",
                   tint: DriveStyle.secondary, glyphSize: 16) {
            resolving = nil
            options = node
        }.accessibilityValue(Text(verbatim: node.name))
    }

    private func nodeLabel(_ node: CloudDriveNode, withCover: Bool) -> some View {
        let position = viewingHistory ? library.viewingPosition("cloud-\(node.id)", owner: owner.value, owned: true) : nil
        let duration = node.videoDuration.map(DriveRemoteVideoRows.time)
        let language = AppLanguage.from(locale)
        let locked = capacity.isLocked(node) == true
        let kind = node.isFolder ? L10n.text("Folder", language: language) : nil
        let detail = locked ? L10n.text("Locked", language: language)
            : position?.resumeLabel ?? [kind, duration, node.displayFileSize.map(driveBytes)].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: withCover ? 11 : 4) {
            if withCover {
                CloudNodeCover(node: node, owner: owner).overlay(alignment: .bottom) {
                    if let position { DriveMeter(value: position.fraction, thickness: 4) }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: node.name).driveFont(15, relativeTo: .subheadline)
                    .lineLimit((withCover ? 1 : 2)...)
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .driveFont(12, relativeTo: .caption, weight: locked ? .semibold : .regular)
                        .foregroundStyle(locked ? GlamoStyle.danger : DriveStyle.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if resolving?.id == node.id { ProgressView() }
        }
        .multilineTextAlignment(.leading).padding(.leading, withCover ? 5 : 0)
        .padding(.vertical, 5).frame(minHeight: withCover ? 60 : 64)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var emptyState: some View {
        if keyword != nil {
            DriveEmptyHint(artwork: "DriveSearchEmptyArtwork", title: "No results", message: "Try a different search.")
        } else if parentID == 0 {
            DriveWorkspaceEmpty(artwork: "DriveCloudArtwork", artworkWidth: 176,
                                title: "No files yet", message: "Upload files or save them from a shared link.") {
                Button { emptyAction?() } label: { LocalizedText("Upload to Ecloud") }
                    .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                    .disabled(emptyAction == nil)
                    .accessibilityIdentifier("drive.upload")
            }
            .padding(.top, 36)
        } else {
            DriveWorkspaceEmpty(artwork: "DriveFolderArtwork", artworkWidth: 140,
                                title: "This folder is empty", message: nil) {
                if let folderUpload {
                    Button(action: folderUpload) { LocalizedText("Upload files") }.buttonStyle(DrivePrimaryButtonStyle())
                }
                if let emptyAction {
                    Button(action: emptyAction) { LocalizedText("New folder") }
                        .buttonStyle(DriveEmptyActionStyle())
                }
            }
            .padding(.top, 24)
        }
    }

    private func open(_ node: CloudDriveNode) {
        guard api.session?.userId == owner else { return }
        mediaError = nil
        resolving = nil
        if capacity.isLocked(node) == true {
            unlock = true
        } else if node.isFolder {
            folder = node
        } else if node.photoURL != nil || (node.playbackURL == nil && node.originalURL != nil) {
            openMixed(node)
        } else if let source = node.playbackURL {
            openVideo(node, url: source)
        } else { resolving = node }
    }

    private func authorizedNode(_ node: CloudDriveNode) async throws -> CloudDriveNode {
        if capacity.isLocked(node) == true { try capacity.requireUnlocked(node) }
        async let fetched = api.ownedPreviewNode(node, owner: owner)
        if capacity.isLocked(node) == nil { try await capacity.refresh(api: api, owner: owner, force: true) }
        let current = pages.displayNode(try await fetched)
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        try capacity.requireUnlocked(current)
        return current
    }

    private func resolveMedia(_ node: CloudDriveNode) async {
        defer { if !Task.isCancelled, resolving?.id == node.id { resolving = nil } }
        do {
            let detail: DriveCollection?
            var detailError: Error?
            if let link = node.externalLinks?.nilIfBlank {
                do { detail = try await api.cloudResourceDetail(link: link, owner: owner) }
                catch {
                    detail = nil
                    detailError = error
                }
            } else { detail = nil }
            try Task.checkCancellation()
            guard api.session?.userId == owner, resolving?.id == node.id else { return }
            if let clip = detail?.clip {
                openVideo(node.withFlowDetail(detail), url: clip.playbackURL)
                return
            }
            let current = try await authorizedNode(node)
            guard api.session?.userId == owner, resolving?.id == node.id else { return }
            if let source = current.playbackURL {
                openVideo(current, url: source)
            } else if current.withFlowDetail(detail).photoURL != nil || current.withFlowDetail(detail).documentURL != nil {
                openMixed(current.withFlowDetail(detail))
            } else if let detailError {
                throw detailError
            } else { throw GlamoError.service("Preview unavailable for this file.") }
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled, api.session?.userId == owner, resolving?.id == node.id {
                mediaError = error.localizedDescription
            }
        }
    }

    private func openMixed(_ selected: CloudDriveNode) {
        let files = displayNodes.map { $0.id == selected.id ? selected : $0 }.filter {
            !$0.isFolder && capacity.isLocked($0) != true
        }
        guard files.contains(where: { $0.id == selected.id }) else { return }
        played = false
        pauseLocalPlayback()
        media = .mixed(selected, files)
    }

    private func openVideo(_ selected: CloudDriveNode, url: URL) {
        guard media == nil, api.session?.userId == owner, capacity.isLocked(selected) != true else { return }
        pauseLocalPlayback()
        ads.atContentBreak(.playTap, commerce: commerce, owner: owner.value, showGuide: { guide = true }) {
            guard media == nil, capacity.isLocked(selected) != true else { return }
            presentVideo(selected, url: url)
        }
    }

    private func presentVideo(_ selected: CloudDriveNode, url: URL) {
        if displayNodes.contains(where: { !$0.isFolder && $0.id != selected.id && $0.playbackURL == nil && capacity.isLocked($0) != true }) {
            openMixed(selected)
            return
        }
        var cloudNodes: [String: CloudDriveNode] = [:]
        let clips = displayNodes.compactMap { item -> LessonClip? in
            let node = item.id == selected.id ? selected : item
            guard !node.isFolder, capacity.isLocked(node) != true,
                  let source = node.id == selected.id ? url : node.playbackURL else { return nil }
            let clip = playbackClip(for: node, source: source)
            cloudNodes[clip.id] = node
            return clip
        }
        let selectedID = "cloud-\(selected.id)"
        guard clips.contains(where: { $0.id == selectedID }) else { return }
        played = false
        media = .video(RemotePlaybackRequest(clips: clips, selectedID: selectedID), cloudNodes)
    }

    private func playbackClip(for node: CloudDriveNode, source: URL) -> LessonClip {
        LessonClip(id: "cloud-\(node.id)", title: node.name, playbackURL: source, coverURL: node.coverURL,
                   shortLink: node.externalLinks, channel: "", duration: node.videoDuration,
                   byteCount: node.displayFileSize)
    }

    private func returnedFromMedia() {
        defer { played = false; playingNode = nil }
        guard played, parentID != nil, api.session?.userId == owner, phase == .active,
              !capacity.isSaving else { return }
        ads.atContentBreak(.folderReturn, commerce: commerce, owner: owner.value, showGuide: { guide = true })
    }
}

struct CloudFilesUnavailable: View {
    let showsDeviceFiles: Bool
    var browseDevice: (() -> Void)? = nil
    let retry: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        DriveWorkspaceEmpty(artwork: "DriveConnectionArtwork", artworkWidth: verticalSizeClass == .compact ? 72 : 112,
                            title: showsDeviceFiles ? "Couldn’t load cloud files" : "Couldn’t load files",
                            message: showsDeviceFiles ? "You can still browse files on this device." : nil,
                            messageWidth: 280) {
            Button(action: retry) { LocalizedText("Try again") }
                .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
            if let browseDevice {
                Button(action: browseDevice) { LocalizedText("On this device") }
                    .buttonStyle(DriveEmptyActionStyle())
            }
        }
        .padding(.top, verticalSizeClass == .compact ? 4 : 18)
    }
}

private struct CloudPageFooter: View {
    @ObservedObject var pages: CloudDirectoryPages
    var showsFailureArtwork = false
    var browseDevice: (() -> Void)? = nil
    let load: () -> Void

    var body: some View {
        if pages.loadFailed {
            if showsFailureArtwork && pages.nodes.isEmpty {
                CloudFilesUnavailable(showsDeviceFiles: browseDevice != nil, browseDevice: browseDevice, retry: load)
            } else {
                LocalizedText("Couldn’t load files")
                    .driveFont(14, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                Button(action: load) { LocalizedText("Try again") }
                    .buttonStyle(DriveEmptyActionStyle())
            }
        } else if pages.loading || !pages.hasLoaded {
            ProgressView().frame(maxWidth: .infinity, minHeight: 44).accessibilityLabel("Loading…")
        } else if pages.hasMore {
            Button(action: load) { LocalizedText("Load more") }
                .buttonStyle(DriveEmptyActionStyle()).frame(maxWidth: .infinity)
        }
    }
}

private struct CloudNodeCover: View {
    let node: CloudDriveNode
    let owner: ServiceID
    @EnvironmentObject private var capacity: CloudSpaceStore
    var wide = false
    var allowsPreview = false
    private var previewVideo: URL? {
        guard wide, allowsPreview, !node.isFolder, node.coverURL == nil,
              let url = node.playbackURL,
              url.isFileURL || (url.scheme == "https" && ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())) else { return nil }
        return url
    }
    @State private var preview: (url: URL, image: UIImage)?

    var body: some View {
        if wide {
            (node.isFolder ? Color.clear : GlamoStyle.paper).aspectRatio(1.6, contentMode: .fit).overlay {
                if let preview, preview.url == previewVideo {
                    GeometryReader { area in
                        Image(uiImage: preview.image).resizable().scaledToFill()
                            .frame(width: area.size.width, height: area.size.height)
                    }
                    .allowsHitTesting(false)
                } else { content.allowsHitTesting(false) }
            }
            .task(id: previewVideo) {
                preview = nil
                guard let previewVideo,
                      let frame = await makeVideoThumbnail(previewVideo, edge: 480),
                      !Task.isCancelled else { return }
                preview = (previewVideo, frame)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                if !node.isFolder, node.playbackURL != nil {
                    Glyph(symbol: .play, size: 13, tint: .white).padding(7)
                        .background(.black.opacity(0.46), in: Circle()).padding(7)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
        } else if node.isFolder {
            content.frame(width: 44, height: 44)
                .contentShape(Rectangle())
        } else {
            content.frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 7)).accessibilityHidden(true)
        }
    }

    @ViewBuilder private var content: some View {
        if node.isFolder {
            DriveFolderCover(url: node.coverURL ?? capacity.cachedFolderCover(node, owner: owner),
                             maxArtworkWidth: wide ? 96 : 44)
        } else {
            FileThumbnailOrIconView(name: node.name, url: node.coverURL,
                                    hint: node.isAudio ? .music : node.playbackURL != nil ? .film : nil)
        }
    }
}

struct CloudFolderPage: View {
    let node: CloudDriveNode?
    let owner: ServiceID
    var parentPath: [String] = []
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var picker = DriveMediaPicker()
    @State private var adding = false
    @State private var uploadPhotos: Bool?
    @State private var createAfterClosing = false
    @State private var refresh = 0
    @State private var detail: DriveCollection?

    var body: some View {
        let folderID = node?.id ?? 0
        let title = node?.withFlowDetail(detail).name ?? L10n.text("Cloud drive")
        let locked = node.flatMap { capacity.isLocked($0) } == true
        return GeometryReader { container in
            VStack(spacing: 8) {
                HStack {
                    IconButton(symbol: .back, label: node == nil ? "Back" : "Parent folder", glass: true) { dismiss() }
                    Group {
                        if node == nil {
                            LocalizedText("Cloud drive").multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            DriveInlineTitle(text: title)
                        }
                    }
                    .driveFont(18, relativeTo: .headline, weight: .semibold)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                    IconButton(symbol: .driveAdd, label: "Add files") { adding = true }
                        .cloudToolbarBackground()
                        .disabled(locked)
                }
                ScrollView {
                    if !parentPath.isEmpty {
                        Text(verbatim: (parentPath + [title]).joined(separator: " / "))
                            .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 8)
                    }
                    let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
                    let width = container.size.width - pane.leading - pane.trailing
                    CloudDriveListing(owner: owner, parentID: folderID, refresh: refresh,
                                      canUseGrid: width >= 300 && !driveHasReservedRegion(container),
                                      path: parentPath + [title],
                                      emptyAction: locked ? nil : { if node == nil { adding = true } else { creating = true } },
                                      folderUpload: locked ? nil : { adding = true })
                        .padding(.top, 12).padding(.bottom, 28)
                }
                .refreshable {
                    refresh &+= 1
                    try? await capacity.refreshPlanAndUsage(commerce: commerce, owner: owner)
                }
            }
            .padding(.horizontal, DriveStyle.pageInset).padding(.top, 8)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)
            .padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground()
        .task(id: refresh) {
            guard let node, node.flowDetail == nil || refresh > 0,
                  let link = node.externalLinks?.nilIfBlank,
                  let value = try? await api.cloudResourceDetail(link: link, owner: owner),
                  !Task.isCancelled, api.session?.userId == owner else { return }
            detail = value
        }
        .modifier(DriveUploadPresenter(picker: $picker, destination: node))
        .driveDialog(isPresented: $adding, title: "Add files", onDismiss: {
            guard !locked, api.session?.userId == owner else { return }
            if createAfterClosing { createAfterClosing = false; creating = true; return }
            if let photos = uploadPhotos {
                uploadPhotos = nil
                picker.openUpload(owner: owner, photos: photos)
            }
        }) {
            VStack(spacing: 8) {
                Button { uploadPhotos = true; adding = false } label: { LocalizedText("Upload from Photos") }
                    .buttonStyle(DriveDialogButtonStyle())
                Button { uploadPhotos = false; adding = false } label: { LocalizedText("Upload from Files") }
                    .buttonStyle(DriveDialogButtonStyle())
                Button { createAfterClosing = true; adding = false } label: { LocalizedText("New folder") }
                    .buttonStyle(DriveDialogButtonStyle())
            }
        }
        .driveDialog(isPresented: $creating) {
            CloudDriveEditor(owner: owner, parentID: folderID, node: nil, parentNode: node)
        }
        .onChange(of: api.session?.userId, initial: true) { _, value in
            if value != owner { dismiss() }
        }
        .onChange(of: locked, initial: true) { _, locked in
            if locked { dismiss() }
        }
    }
}

struct CloudDriveEditor: View {
    let owner: ServiceID
    let parentID: Int64
    let node: CloudDriveNode?
    let parentNode: CloudDriveNode?
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode
    private let suffix: String
    @State private var name: String
    @State private var destinations: [CloudDriveNode] = []
    @State private var saving = false
    @State private var downloading = false
    @State private var sharing = false
    @State private var error: String?

    private enum Mode { case actions, name, move, delete }

    init(owner: ServiceID, parentID: Int64, node: CloudDriveNode?, parentNode: CloudDriveNode? = nil) {
        self.owner = owner
        self.parentID = parentID
        self.node = node
        self.parentNode = parentNode
        let original = node?.name ?? ""
        let ext = node?.isFolder == false ? (original as NSString).pathExtension : ""
        let ending = ext.isEmpty ? "" : "." + ext
        suffix = ending
        _name = State(initialValue: String(original.dropLast(ending.count)))
        _mode = State(initialValue: node == nil ? .name : .actions)
    }

    private var destinationID: Int64 { destinations.last?.id ?? 0 }
    private var itemLocked: Bool? {
        if let node { return capacity.isLocked(node) }
        if let parentNode { return capacity.isLocked(parentNode) }
        return capacity.isLocked(id: parentID)
    }

    private var destinationAccessible: Bool {
        destinations.last.map { capacity.isLocked($0) == false } ?? true
    }

    var body: some View {
        Group {
            if sharing, let node { CloudSharePanel(node: node, owner: owner) }
            else { editor }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Group {
                    switch mode {
                    case .actions: Text(verbatim: node?.name ?? "")
                    case .name: Text(LocalizedStringKey(node == nil ? "New folder" : "Rename"))
                    case .move: Text("Move to folder")
                    case .delete: Text("Delete")
                    }
                }
                .driveFont(20, relativeTo: .headline, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if mode == .actions {
                    ModalCloseButton { dismiss() }
                }
            }
            if let error { ErrorNote(message: error) }
            switch mode {
            case .actions:
                if let node {
                    if itemLocked != true, let title = node.downloadActionTitle {
                        menuButton(title, glyph: .download) { downloading = true }
                    }
                    if itemLocked == false {
                        menuButton("Create share link", glyph: .driveShare) { sharing = true }
                        menuButton("Rename", glyph: .edit) { mode = .name }
                        menuButton("Move to folder", glyph: .move) { mode = .move }
                            .disabled(!capacity.canMove(node))
                        if node.isFolder && !capacity.canMove(node) {
                            LocalizedText("Some items in this folder can’t be moved.")
                                .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                        }
                    } else if itemLocked == true {
                        LocalizedText("This item is locked. Free up cloud space to unlock it.")
                            .driveFont(15, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                    } else {
                        spaceCheckStatus
                    }
                    Divider()
                    menuButton("Delete", glyph: .trash, tint: GlamoStyle.danger) { mode = .delete }
                }
            case .name:
                if itemLocked == nil { spaceCheckStatus }
                FileNameField(title: node == nil ? "Enter folder name" : "New name", value: $name, suffix: suffix) {
                    if itemLocked == false, name.nilIfBlank != nil { saveName() }
                }.onChange(of: name) { _, _ in error = nil }
                if node?.customName?.nilIfBlank != nil, node?.flowNetDiskId != nil {
                    Button { saveName(restoringOriginal: true) } label: { LocalizedText("Use original name") }
                        .buttonStyle(DriveEmptyActionStyle())
                }
                actionButtons(node == nil ? "Create folder" : "Save name",
                              disabled: itemLocked != false || name.nilIfBlank == nil || node?.name == (name.nilIfBlank ?? "") + suffix) { saveName() }
            case .delete:
                if let node {
                    Text(verbatim: node.name).driveFont(17, relativeTo: .subheadline, weight: .medium)
                    LocalizedText(node.isFolder
                                  ? "Remove this folder and everything inside it from your cloud drive?"
                                  : "Remove this file from your cloud drive?")
                        .driveFont(15, relativeTo: .body).foregroundStyle(DriveStyle.secondary)
                    LocalizedText("This can’t be undone.").font(.glam(.footnote)).foregroundStyle(GlamoStyle.danger)
                    actionButtons("Delete", destructive: true) {
                        mutate { try await api.deleteCloudNode(id: node.id, owner: owner) }
                    }
                }
            case .move:
                if let node {
                    LocalizedText("Moving: %@", node.name).driveFont(15, relativeTo: .body)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider().overlay(GlamoStyle.line)
                    HStack(alignment: .center, spacing: 8) {
                        if !destinations.isEmpty {
                            IconButton(symbol: .back, label: "Parent folder", glass: true) { destinations.removeLast() }
                        }
                        Text(verbatim: ([L10n.text("Cloud drive")] + destinations.map(\.name)).joined(separator: " / "))
                            .driveFont(15, relativeTo: .subheadline, weight: .semibold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    CloudDestinationLevel(owner: owner, parentID: destinationID, excluded: node.id) { destinations.append($0) }
                        .id(destinationID)
                    actionButtons("Move here", disabled: !destinationAccessible || !capacity.canMove(node) || destinationID == node.parentId) {
                        let id = destinationID
                        mutate {
                            try capacity.requireUnlocked(node)
                            guard capacity.canMove(node) else { throw GlamoError.service("Some items in this folder can’t be moved.") }
                            if let target = destinations.last { try capacity.requireUnlocked(target) }
                            try await api.moveCloudNode(id: node.id, parentID: id, owner: owner)
                        }
                    }
                }
            }
            if saving {
                ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading…")
            }
        }
        .disabled(saving || api.session?.userId != owner)
        .padding(20).foregroundStyle(DriveStyle.ink)
        .interactiveDismissDisabled(saving)
        .task {
            if itemLocked == nil { try? await capacity.refresh(api: api, owner: owner, force: true) }
        }
        .fullScreenCover(isPresented: $downloading) {
            if let node { CloudFileDownloadView(node: node, owner: owner) }
        }
        .onChange(of: api.session?.userId, initial: true) { _, value in
            if value != owner { dismiss() }
        }
        .onChange(of: itemLocked) { _, locked in
            guard locked == true else { return }
            if node == nil { dismiss() }
            else if mode != .delete { mode = .actions; downloading = false; sharing = false }
        }
    }

    @ViewBuilder private var spaceCheckStatus: some View {
        if capacity.isRefreshing {
            ProgressView().accessibilityLabel("Calculating…")
        } else {
            ErrorNote(message: capacity.refreshError ?? "Cloud space could not be calculated.")
            Button { Task { try? await capacity.refreshPlanAndUsage(commerce: commerce, owner: owner) } } label: {
                LocalizedText("Retry")
            }.buttonStyle(DriveEmptyActionStyle())
        }
    }

    private func menuButton(_ title: String, glyph: GlamoGlyph, tint: Color = DriveStyle.link,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Glyph(symbol: glyph, size: 24, tint: tint).frame(width: 32, height: 32)
                LocalizedText(title).driveFont(16, relativeTo: .body).foregroundStyle(glyph == .trash ? GlamoStyle.danger : DriveStyle.ink)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }

    private func actionButtons(_ title: String, destructive: Bool = false, disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        DriveDialogActions {
            Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
            Button(action: action) { LocalizedText(title) }
                .buttonStyle(DriveDialogButtonStyle(primary: true, destructive: destructive)).disabled(disabled)
        }
    }

    private func saveName(restoringOriginal: Bool = false) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
        guard restoringOriginal || (name.nilIfBlank != nil && node?.name != value) else { return }
        mutate {
            if let node {
                try capacity.requireUnlocked(node)
                _ = try await api.renameCloudNode(id: node.id, name: restoringOriginal ? nil : value, owner: owner)
            } else {
                guard itemLocked == false else { throw CloudSpaceError.unavailable }
                _ = try await api.createCloudFolder(name: value, parentID: parentID, owner: owner)
            }
        }
    }

    private func mutate(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !saving, api.session?.userId == owner else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await operation()
                if api.session?.userId == owner { dismiss() }
            } catch {
                if api.session?.userId == owner { self.error = error.localizedDescription }
            }
        }
    }
}

struct CloudDestinationLevel: View {
    let owner: ServiceID
    let parentID: Int64
    let excluded: Int64
    let open: (CloudDriveNode) -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var capacity: CloudSpaceStore
    @StateObject private var pages = CloudDirectoryPages()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(pages.nodes.filter { $0.isFolder && $0.id != excluded }) { folder in
                Button { open(folder) } label: {
                    HStack(spacing: 10) {
                        CloudNodeCover(node: folder, owner: owner)
                        Text(verbatim: folder.name).driveFont(15, relativeTo: .subheadline)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        if capacity.isLocked(folder) == true {
                            LocalizedText("Locked").driveFont(12, relativeTo: .caption).foregroundStyle(GlamoStyle.danger)
                        } else {
                            Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                        }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).disabled(capacity.isLocked(folder) != false)
            }
            CloudPageFooter(pages: pages) {
                Task { await pages.load(api: api, owner: owner, parentID: parentID) }
            }
        }
        .task(id: api.cloudDriveRevision) {
            await pages.refresh(api: api, owner: owner, parentID: parentID)
        }
    }
}
