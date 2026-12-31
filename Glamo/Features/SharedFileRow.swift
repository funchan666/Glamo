import SwiftUI

struct CloudResourceFileRow: View {
    let item: DriveCollection
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                FileThumbnailOrIconView(name: item.title, url: item.coverURL ?? item.previewImageURL,
                                        folder: item.isFolder, hint: item.isSharedVideo ? .film : nil)
                    .frame(maxWidth: item.isFolder ? 36 : 40)
                    .frame(width: 40, height: 40)
                Text(verbatim: item.isFolder ? item.title : item.title.driveTitle).driveFont(15, relativeTo: .subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 53).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).foregroundStyle(DriveStyle.ink)
        .multilineTextAlignment(.leading).accessibilityElement(children: .combine)
    }
}

struct CloudResourcePreview: View {
    let item: DriveCollection
    let owner: String
    let owned: Bool
    var onPlaybackStarted: () -> Void = {}
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var space: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var resolved: DriveCollection?
    @State private var error: String?
    @State private var attempt = 0

    private struct PreviewRequest: Equatable {
        let attempt: Int
        let locked: Bool?
        let capacity: Int64?
        let revision: UInt
    }

    private var allowed: Bool { api.session?.userId.value == owner && (owned || commerce.hasVerifiedMembership) }
    private var locked: Bool? {
        guard let link = item.externalLinks, let node = space.node(forLink: link, owner: ServiceID(owner)) else { return nil }
        return space.isLocked(node)
    }

    var body: some View {
        Group {
            if allowed, locked != true, let resource = resolved, resource.isImage, let url = resource.previewImageURL {
                CloudPhotoPreview(url: url, title: item.title.driveTitle, owner: owner)
            } else if allowed, locked != true, let clip = resolved?.clip {
                LinkedVideoView(search: "", initialClips: [clip], selectedClipID: clip.id, onPlaybackStarted: onPlaybackStarted)
                    .environment(\.sharedPreviewOwner, owner)
                    .environment(\.ownedCloudPlayback, owned)
            } else if allowed, locked != true, let resource = resolved, let url = resource.documentURL {
                CloudFilePreview(url: url, title: item.title.driveTitle, audio: resource.mediaKind == .audio, cover: resource.coverURL)
            } else {
                CloudMediaStatus(title: item.title.driveTitle, loading: "Preparing file…", error: error,
                                retry: resolved == nil ? { attempt += 1 } : nil)
            }
        }
        .environment(\.previewActions, .shared(item.byteCount))
        .task(id: PreviewRequest(attempt: attempt, locked: locked, capacity: space.capacityBytes, revision: api.cloudDriveRevision)) {
            guard allowed else { dismiss(); return }
            error = nil
            do {
                if let link = item.externalLinks {
                    let node = try await space.accessibleSharedNode(link: link, owner: ServiceID(owner), api: api)
                    guard node != nil || (!owned && commerce.hasVerifiedMembership) else {
                        throw GlamoError.service("Save this file to Ecloud to preview it.")
                    }
                } else if owned { throw CloudSpaceError.unavailable }
                let resource: DriveCollection
                if item.previewImageURL != nil || item.clip != nil || item.fileURL != nil {
                    resource = item
                } else if item.openingLink != nil || item.externalLinks != nil {
                    resource = try await api.sharedResource(link: item.listingLink, owner: ServiceID(owner))
                } else { resource = item }
                try Task.checkCancellation()
                guard allowed else { return }
                resolved = resource
                if resource.previewImageURL == nil && resource.clip == nil && resource.documentURL == nil { error = "Preview unavailable for this file." }
            } catch {
                if !Task.isCancelled, allowed {
                    resolved = nil
                    self.error = error.localizedDescription
                }
            }
        }
        .onChange(of: allowed) { _, value in if !value { dismiss() } }
    }
}

private struct PhotoNavigation {
    let index: Int
    let count: Int
    let move: (Int) -> Void
}

private struct PhotoToolbarVisible: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct CloudPhotoPreview: View {
    @Environment(\.photoNavigation) private var navigation
    @Environment(\.previewActions) private var actions
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    let url: URL
    let title: String
    let owner: String
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = 0
    @State private var loaded = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            VStack(spacing: 0) {
                CloudMediaHeader(title: title, showsActions: true, overPhoto: true, fileExtension: url.pathExtension)
                if owner == api.session?.userId.value {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .empty:
                            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        case .success(let image):
                            GeometryReader { area in
                                let scale = min(4, max(1, zoom * pinch))
                                ScrollView([.horizontal, .vertical]) {
                                    image.resizable().scaledToFit()
                                        .frame(width: area.size.width * scale, height: area.size.height * scale)
                                        .accessibilityLabel(Text(verbatim: title))
                                }
                                .scrollIndicators(.hidden)
                                .preference(key: PreviewInteraction.self, value: scale > 1 || pinch != 1)
                                .simultaneousGesture(MagnifyGesture()
                                    .updating($pinch) { value, state, _ in state = value.magnification }
                                    .onEnded { zoom = min(4, max(1, zoom * $0.magnification)) })
                                .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
                            }
                            .onAppear { loaded = true }
                        case .failure:
                            VStack(spacing: 12) {
                                Glyph(symbol: .photo, size: 52, tint: DriveStyle.link)
                                LocalizedText("Couldn’t load image").font(.glam(.headline))
                                LocalizedText("Check your connection and try again.").foregroundStyle(.white.opacity(0.78))
                                ActionButton(title: "Try again") { attempt += 1 }
                            }.multilineTextAlignment(.center).padding(.horizontal, 32).frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity)
                        @unknown default: EmptyView()
                        }
                    }.id(attempt)
                    .overlay(alignment: .bottom) {
                        if let message = feedback.message {
                            Text(verbatim: message).padding(12).background(.regularMaterial, in: Capsule())
                                .padding(.bottom, 10).allowsHitTesting(false)
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { paging; Spacer(minLength: 0); tools }
                        VStack(spacing: 4) { paging; HStack(spacing: 10) { tools } }
                    }
                    .padding(.horizontal, DriveStyle.pageInset).padding(.top, 9)
                    .padding(.bottom, pane.bottom == 0 ? -DriveStyle.bottomOverlap(container.safeAreaInsets.bottom, inset: 20) : 0)
                }
            }
            .padding(.top, pane.top == 0 ? DriveStyle.headerClearance(container) : 0)
            .padding(pane)
        }
        .preference(key: PhotoToolbarVisible.self, value: true)
        .glamoScreenBackground(DriveStyle.mediaBackground).foregroundStyle(.white).preferredColorScheme(.dark)
        .onChange(of: url) { _, _ in loaded = false; zoom = 1 }
        .onChange(of: api.session?.userId.value) { _, value in if value != owner { dismiss() } }
    }

    @ViewBuilder private var paging: some View {
        if let navigation {
            HStack(spacing: 6) {
                IconButton(symbol: .back, label: "Previous", tint: .white, glyphSize: 20) { navigation.move(-1) }
                    .background(.white.opacity(0.16), in: Circle()).disabled(navigation.index == 0)
                Text(verbatim: "\(navigation.index + 1) / \(navigation.count)").monospacedDigit()
                    .driveFont(13.12, relativeTo: .caption, weight: .semibold)
                    .fixedSize().frame(minWidth: 44)
                IconButton(symbol: .back, label: "Next", tint: .white, glyphSize: 20) { navigation.move(1) }
                    .background(.white.opacity(0.16), in: Circle()).rotationEffect(.degrees(180))
                    .disabled(navigation.index + 1 == navigation.count)
            }
        }
    }

    @ViewBuilder private var tools: some View {
        Button { zoom = zoom == 1 ? 2 : 1 } label: {
            Text(zoom, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                .driveFont(13.76, relativeTo: .footnote).fixedSize().padding(.horizontal, 11)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).accessibilityLabel("Zoom")
        .accessibilityValue(Text(zoom, format: .percent.precision(.fractionLength(0))))
        .opacity(loaded ? 1 : 0).disabled(!loaded).accessibilityHidden(!loaded)
        if case let .owned(node, account) = actions, let label = node.downloadActionTitle,
           api.session?.userId == account, capacity.isLocked(node) == false {
            IconButton(symbol: .download, label: label, tint: .white, glyphSize: 20) {
                guard api.session?.userId == account, capacity.isLocked(node) == false else { return }
                _ = transfers.submit(.download(node, owner: account, api: api, capacity: capacity,
                                               commerce: commerce, library: library), feedback: feedback)
            }.background(.white.opacity(0.16), in: Circle())
        }
    }
}

private enum PreviewActions {
    case owned(CloudDriveNode, ServiceID)
    case shared(Int64?)
}

private enum PreviewActionsKey: EnvironmentKey {
    static let defaultValue: PreviewActions? = nil
}

private extension EnvironmentValues {
    @Entry var photoNavigation: PhotoNavigation? = nil
    @Entry var previewPosition: String? = nil
    var previewActions: PreviewActions? {
        get { self[PreviewActionsKey.self] }
        set { self[PreviewActionsKey.self] = newValue }
    }
}

struct CloudPreviewDetails: View {
    let title: String
    let bytes: Int64?
    let fileExtension: String
    let photo: Bool
    var audio = false
    let close: () -> Void

    private var kind: String {
        let suffix = fileExtension.count <= 8 && fileExtension.allSatisfy { $0.isLetter || $0.isNumber }
            ? fileExtension.uppercased() : ""
        let category = photo ? L10n.text("Photo") : audio ? L10n.text("Audio") : ""
        return [category, suffix].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: "File details", inset: false, close: close).padding(.bottom, 5)
            Text(verbatim: title).driveFont(16, relativeTo: .body, weight: .bold)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let bytes, bytes > 0 {
                Text(verbatim: driveBytes(bytes)).driveFont(13, relativeTo: .footnote)
                    .foregroundStyle(photo ? Color.white.opacity(0.76) : DriveStyle.secondary)
            }
            if !kind.isEmpty { Text(verbatim: kind).driveFont(16, relativeTo: .body) }
            Button(action: close) { LocalizedText("Done") }.buttonStyle(DriveDialogButtonStyle(primary: true))
        }.padding(20).preference(key: DriveMediaMenu.self, value: photo)
    }
}

struct CloudMediaHeader: View {
    let title: String
    var showsActions = false
    var overPhoto = false
    var fileExtension = ""
    var isAudio = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.previewActions) private var actions
    @Environment(\.previewPosition) private var position
    @State private var options = false

    var body: some View {
        HStack(spacing: 12) {
            IconButton(symbol: .back, label: "Back", tint: .primary, glass: true) { dismiss() }
            VStack(spacing: 3) {
                DriveInlineTitle(text: isAudio ? L10n.text("Audio") : title)
                    .driveFont(18, relativeTo: .headline, weight: .bold)
                if let position {
                    Text(verbatim: position).driveFont(13, relativeTo: .caption).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity)
            if showsActions, let actions {
                IconButton(symbol: .driveMore, label: "File options", tint: .primary, glass: true) { options = true }
                    .driveDialog(isPresented: $options, bottom: true) {
                        switch actions {
                        case let .owned(node, owner):
                            CloudDriveEditor(owner: owner, parentID: node.parentId, node: node, mediaPreview: overPhoto)
                        case .shared(let bytes):
                            CloudPreviewDetails(title: title, bytes: bytes, fileExtension: fileExtension,
                                                photo: overPhoto, audio: isAudio) { options = false }
                        }
                    }
            } else {
                Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
            }
        }.padding(.horizontal, DriveStyle.pageInset).frame(minHeight: 60)
    }
}

struct CloudMediaStatus: View {
    let title: String
    let loading: String
    let error: String?
    let retry: (() -> Void)?
    var progress: Double? = nil
    var totalBytes: Int64? = nil
    var cancel: (() -> Void)? = nil
    var filePending = false

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 12) {
                CloudMediaHeader(title: title)
                ScrollView {
                    VStack(spacing: 12) {
                        if let error {
                            Image(filePending ? "DriveDownloadArtwork" : "DriveConnectionArtwork")
                                .resizable().scaledToFit().frame(height: 120).accessibilityHidden(true)
                            LocalizedText(filePending ? "Download file" : (cancel == nil ? "Couldn’t load files" : "Download failed"))
                                .font(.glam(.headline))
                            LocalizedText(UserFacingErrorMapper.clean(error)).foregroundStyle(DriveStyle.secondary)
                            if let retry { ActionButton(title: "Try again", action: retry) }
                        } else if let progress {
                            LocalizedText(loading)
                            ProgressView(value: progress)
                            if let totalBytes, totalBytes > 0, progress.isFinite {
                                let received = Int64(clamping: UInt64(Double(totalBytes) * min(1, max(0, progress))))
                                Text(verbatim: driveBytes(received) + " / " + driveBytes(totalBytes))
                                    .font(.glam(.subheadline)).monospacedDigit().foregroundStyle(DriveStyle.secondary)
                            }
                            Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        } else { AccountLoadingIndicator(title: loading) }
                        if let cancel { ActionButton(title: "Cancel", primary: false, action: cancel) }
                    }.multilineTextAlignment(.center).padding(20).frame(maxWidth: 420, minHeight: max(180, container.size.height - 110))
                    .frame(maxWidth: .infinity)
                }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.driveScreenBackground()
    }
}

struct PreviewInteraction: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct FilePreviewPager<Item: Identifiable, Page: View>: View {
    let items: [Item]
    let selected: Item.ID
    @ViewBuilder let page: (Item) -> Page
    @State private var current: Item.ID?
    @State private var interacting = false
    @State private var photoToolbar = false
    @Environment(\.layoutDirection) private var direction
    @GestureState private var drag: CGFloat = 0
    @State private var showHint = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var index: Int { items.firstIndex { $0.id == (current ?? selected) } ?? 0 }

    var body: some View {
        GeometryReader { geometry in
            if items.indices.contains(index) {
                let item = items[index]
                page(item)
                    .environment(\.previewPosition, items.count > 1 ? "\(index + 1) / \(items.count)" : nil)
                    .environment(\.photoNavigation, items.count > 1 ? PhotoNavigation(index: index, count: items.count, move: move) : nil)
                    .id(item.id)
                    .onPreferenceChange(PhotoToolbarVisible.self) { photoToolbar = $0 }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if items.count > 1 && !photoToolbar {
                            HStack(spacing: 22) {
                                IconButton(symbol: .back, label: "Previous", tint: .white) { move(-1) }
                                    .disabled(index == 0)
                                Text(verbatim: "\(index + 1) / \(items.count)").monospacedDigit()
                                    .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(.white)
                                IconButton(symbol: .back, label: "Next", tint: .white) { move(1) }
                                    .rotationEffect(.degrees(180)).disabled(index == items.count - 1)
                            }.padding(.horizontal, 12).background(Color.black.opacity(0.6), in: Capsule())
                                .padding(.bottom, 8)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if showHint && items.count > 1 && !interacting && !photoToolbar {
                            LocalizedText("Swipe left or right for another file").font(.glam(.footnote))
                                .foregroundStyle(.white).padding(12).background(.black.opacity(0.72), in: Capsule())
                                .padding(.bottom, 66).padding(.horizontal, 20).allowsHitTesting(false)
                        }
                    }
                    .task {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        showHint = false
                    }
                    .onPreferenceChange(PreviewInteraction.self) { interacting = $0 }
                    .offset(x: reduceMotion || interacting ? 0 : drag)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: drag == 0)
                    .simultaneousGesture(DragGesture(minimumDistance: 25)
                        .updating($drag) { gesture, offset, _ in
                            guard !interacting, abs(gesture.translation.width) > abs(gesture.translation.height) * 1.8 else { return }
                            offset = max(-88, min(88, gesture.translation.width * 0.4))
                        }
                        .onEnded { gesture in
                            let distance = gesture.translation.width
                            guard !interacting, abs(distance) > abs(gesture.translation.height) * 1.8,
                                  abs(distance) >= min(90, geometry.size.width * 0.24)
                                    || abs(gesture.predictedEndTranslation.width) >= 190 else { return }
                            move((distance < 0) == (direction == .leftToRight) ? 1 : -1)
                        })
                    .accessibilityScrollAction { edge in
                        switch edge {
                        case .trailing: move(1)
                        case .leading: move(-1)
                        default: break
                        }
                    }
            }
        }.glamoScreenBackground(DriveStyle.mediaBackground)
    }

    private func move(_ offset: Int) {
        let target = index + offset
        guard items.indices.contains(target) else { return }
        interacting = false
        showHint = false
        current = items[target].id
    }
}

struct OwnedPreviewPage: View {
    let node: CloudDriveNode
    let owner: ServiceID
    let started: () -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var verified: CloudDriveNode?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let verified, capacity.isLocked(verified) == false, api.session?.userId == owner {
                if let image = verified.photoURL {
                    CloudPhotoPreview(url: image, title: verified.displayTitle, owner: owner.value)
                } else if let source = verified.playbackURL {
                    let clip = LessonClip(id: "cloud-\(verified.id)", title: verified.displayTitle, playbackURL: source,
                                          coverURL: verified.coverURL, shortLink: verified.externalLinks, channel: "",
                                          duration: verified.flowDetail?.clip?.duration, byteCount: verified.displayFileSize)
                    LinkedVideoView(search: "", initialClips: [clip], selectedClipID: clip.id, onPlaybackStarted: started,
                                    authorizeCloudClip: { clip in
                                        try capacity.requireUnlocked(verified)
                                        return clip
                                    })
                } else if let url = verified.documentURL {
                    CloudFilePreview(url: url, title: verified.displayTitle, audio: verified.isAudio, cover: verified.coverURL)
                }
            } else {
                CloudMediaStatus(title: node.name, loading: "Preparing file…", error: error, retry: { attempt += 1 })
            }
        }
        .environment(\.previewActions, verified.map { PreviewActions.owned($0, owner) })
        .task(id: [String(api.cloudDriveRevision), String(attempt), capacity.capacityBytes.map { String($0) } ?? "unknown"]) {
            verified = nil
            error = nil
            do {
                try await capacity.refresh(api: api, owner: owner)
                var current = try await api.ownedPreviewNode(node, owner: owner)
                try capacity.requireUnlocked(current)
                if current.photoURL == nil, current.playbackURL == nil, current.originalURL == nil, let link = current.externalLinks {
                    current = current.withFlowDetail(try await api.cloudResourceDetail(link: link, owner: owner))
                }
                try Task.checkCancellation()
                try capacity.requireUnlocked(current)
                guard current.photoURL != nil || current.playbackURL != nil || current.documentURL != nil else {
                    throw GlamoError.service("Preview unavailable for this file.")
                }
                verified = current
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onChange(of: api.session?.userId) { _, user in if user != owner { dismiss() } }
        .onChange(of: capacity.isLocked(node)) { _, locked in if locked == true { dismiss() } }
    }
}
