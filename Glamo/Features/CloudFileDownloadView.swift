import SwiftUI
import UIKit
import QuickLook
import PhotosUI

struct CloudFileDownloadView: View {
    let node: CloudDriveNode
    let owner: ServiceID
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var commerce: CommerceStore
    @Environment(\.dismiss) private var dismiss
    @State private var file: CloudExportCopy?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let file, api.session?.userId == owner, capacity.isLocked(node) == false {
                CloudDocumentExporter(file: file) { dismiss() }
            } else {
                CloudMediaStatus(title: node.name, loading: "Downloading…", error: error, retry: { attempt += 1 })
            }
        }
        .task(id: attempt) { await download() }
        .onChange(of: api.session?.userId) { _, current in if current != owner { dismiss() } }
        .onChange(of: capacity.isLocked(node)) { _, locked in if locked == true { dismiss() } }
    }

    private func download() async {
        guard !node.isFolder, file == nil else {
            if file == nil { error = "No download address is available for this file." }
            return
        }
        error = nil
        do {
            try await capacity.refresh(api: api, owner: owner)
            let current = try await api.ownedCloudNode(node, owner: owner)
            try capacity.requireUnlocked(current)
            var source = current.originalURL
            if source == nil, let link = current.externalLinks?.nilIfBlank {
                source = try await api.sharedResource(link: link, owner: owner).fileURL
            }
            guard let address = source else {
                throw GlamoError.service("No download address is available for this file.")
            }
            try capacity.requireUnlocked(current)
            let copy = try await CloudExportCopy.download(address, name: node.name, accelerated: commerce.hasVerifiedMembership)
            try Task.checkCancellation()
            guard api.session?.userId == owner else { throw GlamoError.unauthorized }
            try capacity.requireUnlocked(current)
            file = copy
        } catch {
            if !Task.isCancelled, api.session?.userId == owner { self.error = error.localizedDescription }
        }
    }
}

private final class CloudExportCopy: Sendable {
    let url: URL
    private let directory: URL

    private init(temporaryFile: URL, name: String, sourceName: String?) throws {
        let files = FileManager.default
        directory = files.temporaryDirectory.appendingPathComponent("EcloudDownload-" + UUID().uuidString, isDirectory: true)
        let reserved = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var component = name.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if component.isEmpty { component = "Ecloud" }
        while component.utf8.count > 200 { component.removeLast() }
        let sourceExtension = ((sourceName ?? "") as NSString).pathExtension
        if (component as NSString).pathExtension.isEmpty, !sourceExtension.isEmpty, sourceExtension.count <= 12,
           sourceExtension.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) {
            component += "." + sourceExtension
        }
        url = directory.appendingPathComponent(component, isDirectory: false)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do { try files.moveItem(at: temporaryFile, to: url) }
        catch { try? files.removeItem(at: directory); throw error }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func limitedDownload(_ url: URL, session: URLSession) async throws -> (URL, URLResponse) {
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw GlamoError.service("Download failed") }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { bytes.task.cancel() }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw GlamoError.storage }
        do {
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            let rate = TransferLimits.freeDownloadRate
            let start = ContinuousClock.now
            var total = 0
            var buffer = Data()
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count == rate / 10 {
                    total += buffer.count
                    try await Task.sleep(until: start.advanced(by: .seconds(Double(total) / Double(rate))), clock: .continuous)
                    try output.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            total += buffer.count
            guard total > 0, response.expectedContentLength < 0 || response.expectedContentLength == Int64(total) else {
                throw GlamoError.service("Download failed")
            }
            try await Task.sleep(until: start.advanced(by: .seconds(Double(total) / Double(rate))), clock: .continuous)
            try output.write(contentsOf: buffer)
            return (target, response)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    static func download(_ address: URL, name: String, accelerated: Bool) async throws -> CloudExportCopy {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response): (URL, URLResponse)
        if accelerated { (temp, response) = try await session.download(from: address) }
        else { (temp, response) = try await limitedDownload(address, session: session) }
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw GlamoError.service("Download failed")
        }
        let handle = try FileHandle(forReadingFrom: temp)
        let prefix = try handle.read(upToCount: 16) ?? Data()
        try handle.close()
        guard !prefix.starts(with: Data("#EXTM3U".utf8)),
              response.mimeType?.lowercased().contains("mpegurl") != true else {
            throw GlamoError.service("No download address is available for this file.")
        }
        return try CloudExportCopy(temporaryFile: temp, name: name, sourceName: response.suggestedFilename)
    }
}

struct DocumentPreviewArea: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct CloudFilePreview: View {
    let url: URL
    let title: String
    let audio: Bool
    @EnvironmentObject private var commerce: CommerceStore
    @State private var document: CloudExportCopy?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        GeometryReader { container in
            VStack(spacing: 8) {
                CloudMediaHeader(title: title)
                if audio {
                    CloudAudioPlayer(url: url)
                } else if let document {
                    // Leave document scrolling to Quick Look. The heading and hint handle file changes.
                    LocalizedText("Swipe up or down for another file").font(.glam(.footnote))
                        .foregroundStyle(DriveStyle.secondary).padding(.vertical, 6)
                    LocalDocumentPreview(file: document)
                        .background {
                            GeometryReader { area in
                                Color.clear.preference(key: DocumentPreviewArea.self,
                                                       value: area.frame(in: .named("file-preview")))
                            }
                        }
                } else {
                    ScrollView {
                        VStack(spacing: 12) {
                            if let error {
                                ErrorNote(message: error)
                                ActionButton(title: "Try again") { attempt += 1 }
                            } else { AccountLoadingIndicator(title: "Preparing file…") }
                        }.padding(20).frame(maxWidth: 460).frame(maxWidth: .infinity)
                    }
                }
            }.padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground()
        .task(id: attempt) {
            guard !audio, document == nil else { return }
            error = nil
            do {
                let copy = try await CloudExportCopy.download(url, name: title, accelerated: commerce.hasVerifiedMembership)
                try Task.checkCancellation()
                guard QLPreviewController.canPreview(copy.url as NSURL) else {
                    throw GlamoError.service("Preview unavailable for this file.")
                }
                document = copy
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct LocalDocumentPreview: UIViewControllerRepresentable {
    let file: CloudExportCopy

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: CloudExportCopy
        init(_ file: CloudExportCopy) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            file.url as NSURL
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(file) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}

private struct CloudAudioPlayer: View {
    let url: URL
    @Environment(\.scenePhase) private var phase
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @StateObject private var playback = PlaybackController()
    @State private var scrubbing = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if let error = playback.error {
                    ErrorNote(message: error)
                    ActionButton(title: "Retry") { playback.load(url, autoplay: true) }
                } else {
                    PlayerProgressControl(playback: playback, timeline: playback.timeline, enabled: !playback.isLoading,
                                          canResume: phase == .active, scrubbing: $scrubbing,
                                          tint: DriveStyle.link, showsInlineTimes: true)
                    DrivePlaybackControls(playback: playback)
                }
            }.padding(20).driveGlassCard().padding(.horizontal, DriveStyle.pageInset)
                .frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
        .preference(key: PreviewInteraction.self, value: scrubbing)
        .onAppear {
            pauseLocalPlayback()
            playback.load(url, autoplay: phase == .active)
        }
        .onChange(of: phase) { _, state in if state != .active { playback.pause() } }
        .onDisappear { playback.release() }
    }
}

private struct CloudDocumentExporter: UIViewControllerRepresentable {
    let file: CloudExportCopy
    let finish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish() }
    }
}

struct UploadSelection: Identifiable {
    enum Source {
        case files([URL])
        case photos([PhotosPickerItem])
    }

    let id = UUID()
    let source: Source
    let owner: ServiceID
}

struct CloudUploadPanel: View {
    let selection: UploadSelection

    var body: some View {
        switch selection.source {
        case .files(let files):
            CloudUploadForm(files: files, owner: selection.owner)
        case .photos(let videos):
            CloudVideoPreparation(videos: videos, owner: selection.owner)
        }
    }
}

// ImportedMovie creates a private temporary directory for each Photos transfer.
// Retain these copies through confirmation and retries, never delete Files URLs.
private final class StagedUploadVideo {
    let url: URL

    init(_ movie: ImportedMovie) { url = movie.url }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct CloudVideoPreparation: View {
    let videos: [PhotosPickerItem]
    let owner: ServiceID
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var staged: [StagedUploadVideo] = []
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        if staged.count == videos.count {
            CloudUploadForm(files: staged.map(\.url), owner: owner)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeading(title: "Upload to Ecloud", inset: false) { dismiss() }
                if let failure {
                    ErrorNote(message: failure)
                    ActionButton(title: "Try again") {
                        self.failure = nil
                        attempt += 1
                    }
                } else {
                    VStack(spacing: 8) {
                        AccountLoadingIndicator(title: "Loading videos…")
                        Text(verbatim: "\(staged.count) / \(videos.count)")
                            .font(.glam(.footnote)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                }
                ActionButton(title: "Cancel", primary: false) { dismiss() }
            }
            .padding(20).foregroundStyle(DriveStyle.ink)
            .task(id: attempt) { await prepare() }
            .onChange(of: api.session?.userId) { _, current in
                if current != owner { dismiss() }
            }
        }
    }

    @MainActor private func prepare() async {
        guard failure == nil else { return }
        do {
            for item in videos.dropFirst(staged.count) {
                try Task.checkCancellation()
                guard api.session?.userId == owner else { dismiss(); return }
                guard let movie = try await item.loadTransferable(type: ImportedMovie.self) else {
                    failure = "Couldn’t load videos"
                    return
                }
                let copy = StagedUploadVideo(movie)
                try Task.checkCancellation()
                guard api.session?.userId == owner else { dismiss(); return }
                staged.append(copy)
            }
        } catch {
            guard !Task.isCancelled else { return }
            failure = DeviceSpaceFailure.description(for: error)
        }
    }
}

private struct CloudUploadForm: View {
    let files: [URL]
    let owner: ServiceID
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var operation: Task<Void, Never>?
    @State private var checkpoint: CloudUploadCheckpoint?
    @State private var current = 0
    @State private var progress = 0.0
    @State private var error: String?
    @State private var restricted = false
    @State private var insufficient = false
    @State private var uncertain = false

    private var finished: Bool { current == files.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: finished ? "Uploaded to Ecloud" : "Upload to Ecloud", inset: false) {
                operation?.cancel()
                dismiss()
            }
            if !finished {
                if operation == nil && !uncertain {
                    ForEach(current..<files.count, id: \.self) { index in
                        Text(verbatim: files[index].lastPathComponent)
                            .font(.glam(.subheadline)).lineLimit(2).truncationMode(.middle)
                    }
                } else {
                    Text(verbatim: files[current].lastPathComponent).font(.glam(.headline))
                        .lineLimit(3).truncationMode(.middle)
                }
            }
            ProgressView(value: (Double(current) + progress) / Double(files.count))
                .tint(DriveStyle.link)
            Text(verbatim: "\(current) / \(files.count)").font(.glam(.footnote)).monospacedDigit()
            if let error { ErrorNote(message: error) }
            if finished || uncertain {
                ActionButton(title: "OK") { dismiss() }
            } else if operation != nil {
                ActionButton(title: "Cancel", primary: false) { operation?.cancel(); dismiss() }
            } else {
                ActionButton(title: error == nil ? "Upload to Ecloud" : "Try again") {
                    guard operation == nil else { return }
                    operation = Task { await upload() }
                }.disabled(capacity.isSaving)
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .interactiveDismissDisabled(operation != nil)
        .driveDialog(isPresented: $restricted) {
            PlusInvitation(title: "Upload to Ecloud", message: "This file exceeds the free upload limit.")
        }
        .driveDialog(isPresented: $insufficient) { CloudSpaceNotice(insufficient: true) }
        .onChange(of: api.session?.userId) { _, currentOwner in
            if currentOwner != owner { operation?.cancel(); dismiss() }
        }
    }

    @MainActor private func upload() async {
        defer { operation = nil }
        error = nil
        do {
            if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
            guard owner == api.session?.userId, commerce.hasVerifiedRightsForCurrentAccount else {
                throw CloudSpaceError.unavailable
            }
            try await capacity.refresh(api: api, owner: owner, force: true)
            guard var free = capacity.remainingBytes else { throw CloudSpaceError.unavailable }
            let initial = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            for file in files.dropFirst(current) {
                try Task.checkCancellation()
                let access = file.startAccessingSecurityScopedResource()
                defer { if access { file.stopAccessingSecurityScopedResource() } }
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true, let size = info.fileSize, size > 0 else { throw CloudVideoUploadError.invalidFile }
                try initial.checkUpload(size: Int64(size))
                guard free >= Int64(size) else { throw CloudSpaceError.insufficientSpace }
                free -= Int64(size)
            }
            while !finished {
                try Task.checkCancellation()
                progress = 0
                guard owner == api.session?.userId else { throw GlamoError.unauthorized }
                if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
                guard commerce.hasVerifiedRightsForCurrentAccount else { throw CloudSpaceError.unavailable }
                try await capacity.refresh(api: api, owner: owner)
                guard let available = capacity.remainingBytes else { throw CloudSpaceError.unavailable }
                let index = current
                let url = files[index]
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
                try await api.uploadCloudFile(file: url, name: url.lastPathComponent, owner: owner,
                                              limits: limits, available: available, checkpoint: checkpoint,
                                              remember: { checkpoint = $0 }, preflight: { size in
                    try await capacity.refresh(api: api, owner: owner, force: true)
                    guard commerce.hasVerifiedRightsForCurrentAccount, let free = capacity.remainingBytes else {
                        throw CloudSpaceError.unavailable
                    }
                    let latest = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
                    try latest.checkUpload(size: size)
                    guard free >= size else { throw CloudSpaceError.insufficientSpace }
                }, progress: { value in
                    if current == index, operation != nil { progress = min(1, max(progress, value)) }
                })
                checkpoint = nil
                progress = 0
                current += 1
            }
            // All writes are confirmed. A read failure must not retry the upload.
            try? await capacity.refresh(api: api, owner: owner, force: true)
        } catch is CancellationError { }
        catch TransferRestriction.upload { restricted = true }
        catch CloudSpaceError.insufficientSpace { insufficient = true }
        catch CloudVideoUploadError.confirmationUncertain {
            uncertain = true
            error = "Ecloud couldn’t confirm this upload."
            try? api.confirmCloudDriveChange(owner: owner)
        } catch { self.error = error.localizedDescription }
    }
}

struct CloudSharePanel: View {
    let node: CloudDriveNode
    let owner: ServiceID
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var link: URL?
    @State private var error: String?
    @State private var busy = false
    @State private var restricted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: "Create share link", inset: false) { dismiss() }
            Text(verbatim: node.name).font(.glam(.headline)).lineLimit(3).truncationMode(.middle)
            LocalizedText("Anyone with this link can access the shared files.")
                .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            if let error { ErrorNote(message: error) }
            if let link {
                Text(verbatim: link.absoluteString).font(.glam(.footnote)).textSelection(.enabled)
                ShareLink(item: link) {
                    HStack {
                        Glyph(symbol: .driveShare, size: 18, tint: .white)
                        LocalizedText("Share link")
                    }
                }.buttonStyle(DrivePrimaryButtonStyle())
            } else {
                ActionButton(title: "Create share link", busy: busy) { Task { await create() } }
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy)
        .padding(20).foregroundStyle(DriveStyle.ink)
        .driveDialog(isPresented: $restricted) {
            PlusInvitation(title: "Create share link", message: "You’ve reached the free plan’s active link limit.")
        }
        .onChange(of: capacity.isLocked(node)) { _, locked in if locked == true { dismiss() } }
        .onChange(of: api.session?.userId) { _, user in if user != owner { dismiss() } }
    }

    @MainActor private func create() async {
        guard !busy, link == nil else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
            guard commerce.hasVerifiedRightsForCurrentAccount else { throw CloudSpaceError.unavailable }
            try await capacity.refresh(api: api, owner: owner, force: true)
            try capacity.requireShareable(node, owner: owner)
            let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            let created = try await api.createShare(node: node, owner: owner, freeLimit: limits.activeLinks)
            try capacity.requireShareable(node, owner: owner)
            link = created
        } catch TransferRestriction.sharing { restricted = true }
        catch { self.error = error.localizedDescription }
    }
}
