import SwiftUI

struct CloudResourceFileRow: View {
    let item: DriveCollection
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                AsyncImage(url: item.coverURL) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { Glyph(symbol: .link, size: 22, tint: DriveStyle.secondary) }
                }
                .frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title).driveFont(15, relativeTo: .subheadline)
                        .lineLimit(2).truncationMode(.middle)
                    if let bytes = item.byteCount {
                        Text(verbatim: bytes.formatted(.byteCount(style: .file)))
                            .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 16).padding(.vertical, 5)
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
        let capacity: Int64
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
                CloudPhotoPreview(url: url, title: item.title, owner: owner)
            } else if allowed, locked != true, let clip = resolved?.clip {
                LinkedVideoView(search: "", initialClips: [clip], selectedClipID: clip.id, onPlaybackStarted: onPlaybackStarted)
                    .environment(\.sharedPreviewOwner, owner)
                    .environment(\.ownedCloudPlayback, owned)
            } else {
                CloudMediaStatus(title: item.title, loading: "Preparing file…", error: error,
                                retry: resolved == nil ? { attempt += 1 } : nil)
            }
        }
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
                if item.previewImageURL != nil || item.clip != nil {
                    resource = item
                } else if let link = item.externalLinks {
                    resource = try await api.sharedResource(link: link, owner: ServiceID(owner))
                } else { resource = item }
                try Task.checkCancellation()
                guard allowed else { return }
                resolved = resource
                if resource.previewImageURL == nil && resource.clip == nil { error = "Preview unavailable for this file." }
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

struct CloudPhotoPreview: View {
    let url: URL
    let title: String
    let owner: String
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = 0
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 8) {
                CloudMediaHeader(title: title)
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
                                .simultaneousGesture(MagnifyGesture()
                                    .updating($pinch) { value, state, _ in state = value.magnification }
                                    .onEnded { zoom = min(4, max(1, zoom * $0.magnification)) })
                                .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
                            }
                        case .failure:
                            VStack(spacing: 12) {
                                LocalizedText("Couldn’t load image")
                                ActionButton(title: "Try again") { attempt += 1 }
                            }.frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity)
                        @unknown default: EmptyView()
                        }
                    }.id(attempt)
                }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground()
        .onChange(of: api.session?.userId.value) { _, value in if value != owner { dismiss() } }
    }
}

struct CloudMediaHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 12) {
            IconButton(symbol: .back, label: "Back", glass: true) { dismiss() }
            Text(verbatim: title).driveFont(17, relativeTo: .headline, weight: .semibold)
                .lineLimit(2).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 6)
    }
}

struct CloudMediaStatus: View {
    let title: String
    let loading: String
    let error: String?
    let retry: (() -> Void)?

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 12) {
                CloudMediaHeader(title: title)
                ScrollView {
                    VStack(spacing: 12) {
                        if let error {
                            ErrorNote(message: error)
                            if let retry { ActionButton(title: "Try again", action: retry) }
                        } else { AccountLoadingIndicator(title: loading) }
                    }.padding(20).frame(maxWidth: 460).frame(maxWidth: .infinity)
                }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.driveScreenBackground()
    }
}
