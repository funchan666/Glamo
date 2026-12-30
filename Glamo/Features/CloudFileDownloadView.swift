import SwiftUI
import UIKit
import QuickLook
import PhotosUI
import UniformTypeIdentifiers

@MainActor final class DriveTransfers: ObservableObject {
    @Published private(set) var jobs: [CloudTransfer] = []

    func submit(_ job: CloudTransfer, feedback: DriveFeedback) -> Bool {
        guard job.canStart else { return false }
        if jobs.contains(where: { $0.running && $0.owner == job.owner &&
            (job.uploading ? $0.uploading : $0.node?.id == job.node?.id) }) {
            feedback.notify(L10n.text("Transfer already in progress"))
            return false
        }
        if !jobs.contains(where: { $0.id == job.id }) { jobs.insert(job, at: 0) }
        job.changed = { [weak self] in self?.objectWillChange.send() }
        job.start()
        feedback.notify(L10n.text(job.uploading ? "Upload started · Transfers" : "Download started · Transfers"))
        return true
    }
    func remove(_ id: UUID) { jobs.removeAll { $0.id == id && !$0.running } }
    func reset(owner: ServiceID?) {
        for job in jobs where job.owner != owner { job.cancel() }
        jobs.removeAll { $0.owner != owner }
    }
}

@MainActor final class CloudTransfer: ObservableObject, Identifiable {
    let id = UUID()
    let owner: ServiceID
    let node: CloudDriveNode?
    private let api: APIClient
    private let capacity: CloudSpaceStore
    private let commerce: CommerceStore
    private let library: LibraryStore
    private let files: [URL]
    private let destination: CloudDriveNode?
    private var retained: [StagedUploadVideo]
    private var operation: Task<Void, Never>?
    private var checkpoint: CloudUploadCheckpoint?
    private var attempt = -1
    private var preparing = true
    private var totalBytes: Int64?
    private var failure: Error?
    private var uploadedBytes: Int64 = 0
    private var finished: Bool { current == files.count }
    fileprivate var file: CloudExportCopy?
    var changed: (() -> Void)?
    var uploading: Bool { node == nil }
    var offlineID: String?
    var uncertain = false
    var error: String?
    var running: Bool { operation != nil }
    var name: String {
        if let node { return node.displayTitle }
        guard !files.isEmpty else { return L10n.text("Upload to Ecloud") }
        return files[min(current, files.count-1)].lastPathComponent.driveTitle
    }
    var fraction: Double {
        uploading ? min(1, (Double(current) + progress) / Double(max(1, files.count))) : progress
    }
    var limit: String? {
        guard !commerce.hasVerifiedMembership else { return nil }
        let rate = uploading ? TransferLimits(plus: false, policy: commerce.release?.cloudStoragePolicy).rate : TransferLimits.freeDownloadRate
        return rate.map { driveBytes(Int64($0)) + "/s" }
    }
    @Published private var current = 0
    @Published private var progress = 0.0

    fileprivate init(owner: ServiceID, node: CloudDriveNode? = nil, files: [URL] = [], destination: CloudDriveNode? = nil,
                     retained: [StagedUploadVideo] = [], api: APIClient, capacity: CloudSpaceStore,
                     commerce: CommerceStore, library: LibraryStore) {
        self.owner = owner
        self.node = node
        self.files = files
        self.destination = destination
        self.retained = retained
        self.api = api
        self.capacity = capacity
        self.commerce = commerce
        self.library = library
    }
    static func download(_ node: CloudDriveNode, owner: ServiceID, api: APIClient, capacity: CloudSpaceStore,
                         commerce: CommerceStore, library: LibraryStore) -> CloudTransfer {
        CloudTransfer(owner: owner, node: node, api: api, capacity: capacity, commerce: commerce, library: library)
    }
    var canStart: Bool {
        !running && !uncertain && api.session?.userId == owner && (node != nil || !finished)
    }
    fileprivate func start() {
        guard canStart else { return }
        failure = nil
        error = nil
        attempt += 1
        operation = Task {
            if let node { await download(node) } else { await upload() }
            if let failure { error = UserFacingErrorMapper.message(failure) }
            if Task.isCancelled && file == nil && !uncertain && (node != nil || !finished) { error = L10n.text("Cancelled") }
            if error == nil { retained.removeAll(); progress = 1 }
            else if uncertain { retained.removeAll() }
            operation = nil
            objectWillChange.send()
            changed?()
        }
        objectWillChange.send()
        changed?()
    }
    func cancel() { operation?.cancel() }

    private func startOffline(_ current: CloudDriveNode, url: URL, bytes: Int64?) throws {
        let clip = LessonClip(id: "cloud-\(current.id)", title: current.name, playbackURL: url, coverURL: current.coverURL,
                              shortLink: current.externalLinks, channel: "", duration: current.videoDuration,
                              isDirect: current.externalLinks?.nilIfBlank == nil, byteCount: bytes)
        try library.downloadCloudVideo(clip)
        offlineID = clip.id
    }

    private func download(_ node: CloudDriveNode) async {
        guard offlineID == nil, file == nil else { return }
        failure = nil
        let request = attempt
        do {
            var rejected = Set<URL>()
            var interrupted: URL?
            var previousFailure: CloudDownloadError?
            for pass in 0...2 {
                preparing = true
                progress = 0
                totalBytes = nil
                let refresh = request > 0 || pass > 0
                let current = try await capacity.downloadNode(node, api: api, owner: owner, refreshAddress: refresh)
                let source: (url: URL, bytes: Int64?)
                do {
                    source = try await api.downloadSource(for: current, owner: owner, refresh: refresh,
                                                          excluding: rejected, retrying: interrupted)
                } catch CloudDownloadError.addressUnavailable {
                    throw previousFailure ?? CloudDownloadError.addressUnavailable
                }
                try Task.checkCancellation()
                guard request == attempt, api.session?.userId == owner else { return }
                try capacity.requireUnlocked(current)
                preparing = false
                if source.url.pathExtension.lowercased() == "m3u8" {
                    try startOffline(current, url: source.url, bytes: source.bytes)
                    return
                }
                totalBytes = source.bytes ?? node.displayFileSize
                do {
                    let copy = try await CloudExportCopy.download(source.url, name: node.name, expectedBytes: source.bytes,
                                                                  accelerated: commerce.hasVerifiedMembership) {
                        if self.operation != nil, request == self.attempt, self.failure == nil, !self.preparing, self.file == nil { self.progress = max(self.progress, $0) }
                    }
                    try Task.checkCancellation()
                    guard api.session?.userId == owner, request == attempt else { return }
                    try capacity.requireUnlocked(current)
                    file = copy
                    return
                } catch let error as CloudDownloadError where pass < 2 {
                    previousFailure = error
                    rejected.insert(source.url)
                    interrupted = nil
                } catch let failure as URLError where pass < 2 && !rejected.contains(source.url)
                    && [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(failure.code) {
                    rejected.insert(source.url)
                    interrupted = source.url
                    try await Task.sleep(for: .milliseconds(350))
                }
            }
        } catch {
            if !Task.isCancelled, request == attempt, api.session?.userId == owner {
                failure = GlamoError.connectionFailure(error)
            }
        }
    }
    @MainActor private func upload() async {

        error = nil

        do {
            if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
            guard owner == api.session?.userId, commerce.hasVerifiedRightsForCurrentAccount else {
                throw CloudSpaceError.unavailable
            }
            try await capacity.prepareForWrite(api: api, owner: owner)
            if let destination { try capacity.requireUnlocked(destination) }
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
                uploadedBytes = 0
                guard owner == api.session?.userId else { throw GlamoError.unauthorized }
                if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
                guard commerce.hasVerifiedRightsForCurrentAccount else { throw CloudSpaceError.unavailable }
                try await capacity.prepareForWrite(api: api, owner: owner)
                guard let available = capacity.remainingBytes else { throw CloudSpaceError.unavailable }
                let index = current
                let url = files[index]

                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
                if let destination { try capacity.requireUnlocked(destination) }
                try await api.uploadCloudFile(file: url, name: url.lastPathComponent, owner: owner, parentID: destination?.id ?? 0,
                                              limits: limits, available: available, checkpoint: checkpoint,
                                              remember: { [self] in checkpoint = $0 }, preflight: { [self] size in
                    try await capacity.prepareForWrite(api: api, owner: owner)
                    guard commerce.hasVerifiedRightsForCurrentAccount, let free = capacity.remainingBytes else {
                        throw CloudSpaceError.unavailable
                    }
                    if let destination { try capacity.requireUnlocked(destination) }
                    let latest = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
                    try latest.checkUpload(size: size)
                    guard free >= size else { throw CloudSpaceError.insufficientSpace }
                }, transferred: { [self] sent in
                    if current == index, operation != nil { uploadedBytes = max(uploadedBytes, sent) }
                }, progress: { [self] value in
                    if current == index, operation != nil { progress = min(1, max(progress, value)) }
                })
                checkpoint = nil
                progress = 0
                current += 1
            }
            try? await capacity.refresh(api: api, owner: owner)
        } catch is CancellationError { }
        catch TransferRestriction.upload { error = "Upload limit reached" }
        catch CloudSpaceError.insufficientSpace { error = "Not enough cloud space" }
        catch CloudVideoUploadError.confirmationUncertain {
            uncertain = true
            error = "Ecloud couldn’t confirm this upload."
            try? api.confirmCloudDriveChange(owner: owner)
        } catch { self.error = UserFacingErrorMapper.message(error) }
    }
}

struct CloudTransferRow: View {
    @ObservedObject var job: CloudTransfer
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    @State private var export = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Glyph(symbol: job.uploading ? .upload : .download, size: 20, tint: DriveStyle.link)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: job.name).font(.glam(.subheadline, weight: .medium)).lineLimit(2)
                    if let error = job.error { ErrorNote(message: error) }
                    else if job.running {
                        Text(verbatim: [job.fraction.formatted(.percent), job.limit].compactMap { $0 }.joined(separator: " · "))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                    } else { LocalizedText(job.uploading ? "Uploaded to Ecloud" : "Ready to save").font(.glam(.caption)) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if job.running {
                    IconButton(symbol: .close, label: "Cancel") { job.cancel() }
                } else if job.error != nil && !job.uncertain {
                    Button { _ = transfers.submit(job, feedback: feedback) } label: { LocalizedText("Retry").frame(minHeight: 44) }.buttonStyle(PressStyle())
                } else if job.file != nil {
                    Button { export = true } label: { LocalizedText("Save").frame(minHeight: 44) }.buttonStyle(PressStyle())
                        .disabled(job.node.map { capacity.isLocked($0) != false } ?? true)
                }
            }
            if job.running { DriveMeter(value: job.fraction, thickness: 5) }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !job.running {
                Button(role: .destructive) {
                    feedback.schedule([job.id.uuidString]) { transfers.remove(job.id) }
                } label: { LocalizedText("Remove record") }
            }
        }
        .sheet(isPresented: $export) {
            if let file = job.file, api.session?.userId == job.owner, let node = job.node, capacity.isLocked(node) == false {
                CloudDocumentExporter(file: file) { export = false }
            }
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
    let report: @MainActor @Sendable (Double) -> Void

    init(report: @escaping @MainActor @Sendable (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        Task { @MainActor [report] in report(fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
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

    private static func limitedDownload(_ url: URL, session: URLSession, expectedBytes: Int64?,
                                        progress: @MainActor @Sendable (Double) -> Void) async throws -> (URL, URLResponse) {
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        try CloudDownloadError.validate(response, expectedBytes: expectedBytes)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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
                    if response.expectedContentLength > 0 {
                        await progress(min(1, Double(total) / Double(response.expectedContentLength)))
                    }
                    try output.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            total += buffer.count
            try await Task.sleep(until: start.advanced(by: .seconds(Double(total) / Double(rate))), clock: .continuous)
            try output.write(contentsOf: buffer)
            return (target, response)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    static func download(_ address: URL, name: String, expectedBytes: Int64? = nil, accelerated: Bool,
                         progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> CloudExportCopy {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response): (URL, URLResponse)
        if accelerated { (temp, response) = try await session.download(from: address, delegate: DownloadProgress(report: progress)) }
        else { (temp, response) = try await limitedDownload(address, session: session, expectedBytes: expectedBytes, progress: progress) }
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        let received = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let received else { throw GlamoError.storage }
        try CloudDownloadError.validate(response, expectedBytes: expectedBytes, received: Int64(received))
        let handle = try FileHandle(forReadingFrom: temp)
        let prefix = try handle.read(upToCount: 64) ?? Data()
        try handle.close()
        let video = [(name as NSString).pathExtension, address.pathExtension].contains {
            UTType(filenameExtension: $0)?.conforms(to: .movie) == true
        }
        try CloudDownloadError.validatePrefix(prefix, video: video, mimeType: response.mimeType)
        return try CloudExportCopy(temporaryFile: temp, name: name, sourceName: response.suggestedFilename)
    }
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
                CloudMediaHeader(title: title, showsActions: true)
                if audio {
                    CloudAudioPlayer(url: url)
                } else if let document {
                    LocalDocumentPreview(file: document).padding(.horizontal, 20)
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
                if !Task.isCancelled { self.error = UserFacingErrorMapper.message(error) }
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
        GeometryReader { area in
            ScrollView {
                VStack(spacing: 18) {
                    Glyph(symbol: .music, size: 80, tint: .purple)
                        .frame(maxWidth: .infinity, minHeight: 156).accessibilityHidden(true)
                    if let error = playback.error {
                        ErrorNote(message: error)
                        ActionButton(title: "Retry") { playback.load(url, autoplay: true) }
                    } else {
                        PlayerProgressControl(playback: playback, timeline: playback.timeline, enabled: !playback.isLoading,
                                              canResume: phase == .active, scrubbing: $scrubbing,
                                              tint: DriveStyle.link, showsInlineTimes: true)
                        DrivePlaybackControls(playback: playback)
                        Button {
                            let speeds = PlaybackPreferences.rates
                            playback.setSpeed(speeds.first(where: { $0 > playback.speed }) ?? speeds.first ?? 1)
                        } label: {
                            Text(verbatim: driveRateText(playback.speed, locale: .current))
                        }.buttonStyle(CompactActionStyle()).accessibilityLabel("Playback speed")
                    }
                }.padding(20).driveCard().padding(.horizontal, DriveStyle.pageInset)
                    .frame(maxWidth: 480).frame(maxWidth: .infinity)
                    .frame(minHeight: area.size.height)
            }.scrollBounceBehavior(.basedOnSize)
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
    let destination: CloudDriveNode?

    @State private var replacement: UploadSelection?
    @State private var newDestination: CloudDriveNode?
    @State private var destinationChanged = false
    @State private var pickFiles = false
    @State private var pickMedia = false
    @State private var media: [PhotosPickerItem] = []
    @State private var pickerError: String?

    var body: some View {
        let current = replacement ?? selection
        let target = destinationChanged ? newDestination : destination
        VStack(spacing: 4) {
            if let pickerError { ErrorNote(message: pickerError) }
            Group {
                switch current.source {
                case .files(let files):
                    CloudUploadForm(files: files, owner: selection.owner, destination: target, reselect: reselect)
                case .photos(let videos):
                    CloudVideoPreparation(videos: videos, owner: selection.owner, destination: target, reselect: reselect)
                }
            }.id(current.id)
        }
        .fileImporter(isPresented: $pickFiles, allowedContentTypes: [.data, .audiovisualContent, .movie, .video, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                if !urls.isEmpty { replacement = UploadSelection(source: .files(urls), owner: selection.owner) }
            case .failure(let error): pickerError = DriveMediaPicker.errorMessage(error)
            }
        }
        .photosPicker(isPresented: $pickMedia, selection: $media, maxSelectionCount: nil, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: pickMedia ? [] : media) { _, items in
            guard !items.isEmpty else { return }
            replacement = UploadSelection(source: .photos(items), owner: selection.owner)
            media = []
        }
    }

    private func reselect(_ target: CloudDriveNode?) {
        newDestination = target
        destinationChanged = true
        pickerError = nil
        switch selection.source {
        case .files: pickFiles = true
        case .photos: pickMedia = true
        }
    }
}

private final class StagedUploadVideo {
    let url: URL

    init(_ movie: ImportedMovie) { url = movie.url }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct CloudVideoPreparation: View {
    let videos: [PhotosPickerItem]
    let owner: ServiceID
    let destination: CloudDriveNode?
    let reselect: (CloudDriveNode?) -> Void
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var staged: [StagedUploadVideo] = []
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        if staged.count == videos.count {
            CloudUploadForm(files: staged.map(\.url), owner: owner, destination: destination, staged: staged, reselect: reselect)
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
                        AccountLoadingIndicator(title: "Loading files…")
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
                    failure = "Couldn’t load files"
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
    @State private var files: [URL]
    let owner: ServiceID
    @State private var destination: CloudDriveNode?
    @State private var choosing = false
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    @EnvironmentObject private var library: LibraryStore
    let staged: [StagedUploadVideo]
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var restrictedFile: URL?
    @State private var insufficient = false

    let reselect: (CloudDriveNode?) -> Void
    init(files: [URL], owner: ServiceID, destination: CloudDriveNode?, staged: [StagedUploadVideo] = [],
         reselect: @escaping (CloudDriveNode?) -> Void) {
        self.reselect = reselect
        _files = State(initialValue: files)
        self.owner = owner
        _destination = State(initialValue: destination)
        self.staged = staged
    }



    var body: some View {
        Group {
            if let file = restrictedFile {
                VStack(alignment: .leading, spacing: 14) {
                    SheetHeading(title: "Upload limit reached", inset: false) { restrictedFile = nil }
                    Text(verbatim: file.lastPathComponent)
                        .font(.glam(.headline)).fixedSize(horizontal: false, vertical: true)
                    if let size = sizes[file] {
                        Text(verbatim: driveBytes(size)).foregroundStyle(DriveStyle.secondary)
                    }
                    if let maximum = TransferLimits(plus: false, policy: commerce.release?.cloudStoragePolicy).maximum {
                        LocalizedText("Free upload limit: %@", driveBytes(maximum))
                    }
                    Button { plans = true } label: { LocalizedText("Get Plus") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                    Button { reselect(destination) } label: { LocalizedText("Choose files") }.buttonStyle(DriveDialogButtonStyle())
                }.padding(20)
            } else if insufficient {
                CloudSpaceNotice(insufficient: true)
            } else { uploadContent }
        }
        .driveDialog(isPresented: $choosing) {
            SaveDestinationPicker(owner: owner) { destination = $0; choosing = false }
        }
        .fullScreenCover(isPresented: $plans, onDismiss: { restrictedFile = nil }) { MembershipView(requiredBenefit: .transfers) }
        .onChange(of: api.session?.userId) { _, currentOwner in
            if currentOwner != owner { dismiss() }
        }
    }

    @State private var plans = false
    @State private var sizes: [URL: Int64] = [:]
    @State private var checkingSizes = true

    private var uploadContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: "Upload to Ecloud", inset: false) { dismiss() }
            let bytes = files.compactMap { sizes[$0] }
            let total = bytes.count == files.count ? " · " + driveBytes(bytes.reduce(0, +)) : ""
            let count = files.count == 1 ? L10n.text("1 file") : L10n.format("%@ items", [files.count.formatted()])
            Text(verbatim: count + total).font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            Group {
                ForEach(0..<files.count, id: \.self) { index in
                    HStack {
                        FileThumbnailOrIconView(name: files[index].lastPathComponent).frame(width: 36, height: 36)
                        VStack(alignment: .leading) {
                            Text(verbatim: files[index].lastPathComponent).font(.glam(.subheadline))
                                .fixedSize(horizontal: false, vertical: true)
                            if let size = sizes[files[index]] {
                                Text(verbatim: driveBytes(size)).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if files.count > 1 {
                            IconButton(symbol: .close, label: "Remove", tint: DriveStyle.secondary, glyphSize: 14) {
                                guard files.indices.contains(index) else { return }
                                files.remove(at: index)
                                error = nil
                            }
                        }
                    }
                }
            }
            Button { choosing = true } label: {
                HStack {
                    LocalizedText("Save to").foregroundStyle(DriveStyle.secondary)
                    Text(verbatim: destination?.name ?? L10n.text("Cloud drive")).lineLimit(1)
                    Spacer()
                    Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                }.frame(minHeight: 44)
            }.buttonStyle(PressStyle())
            let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            if let maximum = limits.maximum, let rate = limits.rate {
                Text(verbatim: L10n.format("Free upload limit: %@", [driveBytes(maximum)]) + " · " + driveBytes(Int64(rate)) + "/s")
                    .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            }
            if let error { ErrorNote(message: error) }
            DriveDialogActions {
                Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                Button {
                    if let maximum = limits.maximum, let large = files.first(where: { (sizes[$0] ?? 0) > maximum }) {
                        restrictedFile = large
                        return
                    }
                    if let available = capacity.remainingBytes, bytes.reduce(0,+) > available { insufficient = true; return }
                    let job = CloudTransfer(owner: owner, files: files, destination: destination, retained: staged,
                                            api: api, capacity: capacity, commerce: commerce, library: library)
                    if transfers.submit(job, feedback: feedback) { dismiss() }
                    else { error = "Transfer already in progress" }
                } label: { LocalizedText("Start upload") }
                .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(capacity.isSaving || files.isEmpty || api.session?.userId != owner || files.contains { sizes[$0] == nil } && checkingSizes)
            }
        }.padding(20).foregroundStyle(DriveStyle.ink)
        .task(id: files) {
            checkingSizes = true
            let urls = files
            let values = await Task.detached(priority: .utility) {
                var values: [URL: Int64] = [:]
                for url in urls {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    if let count = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize { values[url] = Int64(count) }
                }
                return values
            }.value
            guard !Task.isCancelled, urls == files else { return }
            checkingSizes = false
            sizes = values
        }
    }


}

private struct ShareAllowance: View {
    let count: Int
    @EnvironmentObject private var commerce: CommerceStore
    var body: some View {
        let limit = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy).activeLinks
        LocalizedText("Active links: %@", limit.map { "\(count) / \($0)" } ?? String(count))
            .font(.glam(.subheadline, weight: .medium))
            .foregroundStyle(limit.map { count >= $0 } == true ? GlamoStyle.danger : DriveStyle.link)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12).driveCard(radius: 14)
    }
}

struct CloudSharePanel: View {
    @State private var active: Int?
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
    @State private var plans = false
    @State private var toast: String?
    @State private var managementToast: String?
    @State private var manageLinks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: restricted ? "Share link limit reached" : link == nil ? "Share link" : "Share link ready", inset: false) { dismiss() }
            if let active { ShareAllowance(count: active) }
            Text(verbatim: node.displayTitle).font(.glam(.headline)).fixedSize(horizontal: false, vertical: true)
            if !restricted {
                LocalizedText(node.isFolder ? "Anyone with this link can access the shared files." : "Anyone with this link can access this file.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            }
            if let error { ErrorNote(message: error) }
            if restricted {
                LocalizedText("You’ve reached the free plan’s active link limit.")
                ActionButton(title: "Get Plus") { plans = true }
                ActionButton(title: "Manage links", primary: false) { manageLinks = true }
            } else if let link {
                HStack(spacing: 6) {
                    Text(verbatim: link.absoluteString).font(.glam(.footnote)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    IconButton(symbol: .copy, label: "Copy link", tint: DriveStyle.link) {
                        UIPasteboard.general.string = link.absoluteString
                        toast = "Link copied"
                    }
                }.padding(10).background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 12))
                ShareLink(item: link) {
                    HStack {
                        Glyph(symbol: .driveShare, size: 18, tint: .white)
                        LocalizedText("Share link")
                    }
                }.buttonStyle(DriveDialogButtonStyle(primary: true))
            } else {
                LocalizedText("Only share files you have permission to distribute. Abusive, explicit or harmful content is prohibited.")
                    .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ActionButton(title: "Create share link", busy: busy) { Task { await create() } }
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy)
        .padding(20).foregroundStyle(DriveStyle.ink)
        .modifier(ToastOverlay(message: $toast))
        .task(id: [manageLinks, plans, commerce.hasVerifiedMembership, link != nil]) {
            guard !manageLinks && !plans, let rows = try? await api.activeShares(owner: owner),
                  !Task.isCancelled else { return }
            active = rows.count
            let limit = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy).activeLinks
            restricted = link == nil && limit.map { rows.count >= $0 } == true
        }
        .fullScreenCover(isPresented: $manageLinks) {
            VStack {
                AppNavigationHeader(title: "My shares") { manageLinks = false }
                ScrollView { ActiveShareRows(showEmpty: true, toast: $managementToast).glamoPage() }
                    .modifier(ToastOverlay(message: $managementToast))
            }.driveScreenBackground()
        }
        .fullScreenCover(isPresented: $plans, onDismiss: { restricted = false }) { MembershipView(requiredBenefit: .sharing) }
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
            try await capacity.refresh(api: api, owner: owner)
            try capacity.requireShareable(node, owner: owner)
            let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            let created = try await api.createShare(node: node, owner: owner, freeLimit: limits.activeLinks)
            try capacity.requireShareable(node, owner: owner)
            link = created
        } catch TransferRestriction.sharing { restricted = true }
        catch let failure as CloudDriveServiceError where failure.code == 400 || (500...599).contains(failure.code) {
            error = "Sharing is unavailable right now. Try again later."
        } catch { self.error = UserFacingErrorMapper.message(error) }
    }
}

struct ActiveShareRows: View {
    private struct ShareRemoval: Identifiable {
        let id: String
        let owner: ServiceID
        let item: LandingResource
        let title: String
    }

    let showEmpty: Bool
    @EnvironmentObject private var api: APIClient
    @State private var rows: [LandingResource] = []
    @State private var rowsOwner: ServiceID?
    @State private var removal: ShareRemoval?
    @State private var removing = false
    @State private var removalFailed = false
    @State private var loading = true
    @State private var failure: String?
    @State private var attempt = 0
    @Binding var toast: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !loading && failure == nil { ShareAllowance(count: rows.count) }
            if loading { AccountLoadingIndicator(title: "Loading files…").frame(maxWidth: .infinity) }
            else if let failure {
                DriveEmptyHint(artwork: "DriveConnectionArtwork", title: "Couldn’t load shared files", message: failure)
                Button { attempt += 1 } label: { LocalizedText("Try again") }
                    .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                    .frame(maxWidth: .infinity)
            } else if rows.isEmpty && showEmpty {
                ZStack {
                    Color.clear.containerRelativeFrame(.vertical) { height, _ in max(0, height - 40) }
                        .allowsHitTesting(false).accessibilityHidden(true)
                    DriveWorkspaceEmpty(artwork: "DriveLinkEmptyArtwork", artworkWidth: 136,
                                        title: "No sharing history yet", message: "Files you share will appear here.") { EmptyView() }
                }
            } else {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { DriveRowSeparator() }
                    row(rows[index])
                }
            }
        }
        .driveDialog(item: $removal, maxWidth: 420) { target in
            VStack(alignment: .leading, spacing: 12) {
                LocalizedText(removalFailed ? "Couldn’t stop sharing" : "Stop sharing?").font(.glam(.headline)).accessibilityAddTraits(.isHeader)
                Text(verbatim: target.title).fixedSize(horizontal: false, vertical: true)
                if let code = target.item.fields["externalLinks"]?.text.nilIfBlank {
                    LocalizedText("Share code: %@", code).font(.glam(.footnote))
                        .fixedSize(horizontal: false, vertical: true).privacySensitive()
                }
                LocalizedText(target.item.collection()?.isFolder == false
                              ? "This link will stop working. The original file will stay in your cloud drive."
                              : "This link will stop working. Your original files will stay in your cloud drive.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                if removalFailed {
                    ErrorNote(message: "Couldn’t confirm that sharing stopped. Refresh to check the link.")
                    Button {
                        removal = nil
                        attempt += 1
                    } label: { LocalizedText("Refresh") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                } else {
                    Button { stopSharing(target) } label: {
                        if removing { ProgressView() } else { LocalizedText("Stop sharing") }
                    }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
                Button { removal = nil } label: { LocalizedText("Cancel") }
                    .buttonStyle(DriveDialogButtonStyle())
            }.padding(20).foregroundStyle(DriveStyle.ink)
                .disabled(removing).interactiveDismissDisabled(removing)
        }
        .task(id: "\(api.session?.userId.value ?? "")-\(attempt)") {
            rows = []
            rowsOwner = nil
            removal = nil
            removing = false
            failure = nil
            loading = true
            guard let owner = api.session?.userId else { loading = false; return }
            do {
                let items = try await api.activeShares(owner: owner)
                guard api.session?.userId == owner, !Task.isCancelled else { return }
                rowsOwner = owner
                rows = items
            } catch {
                guard !Task.isCancelled else { return }
                failure = UserFacingErrorMapper.message(error)
            }
            loading = false
        }
    }

    private func stopSharing(_ target: ShareRemoval) {
        guard !removing, target.owner == api.session?.userId, target.owner == rowsOwner else { return }
        removing = true
        Task {
            do {
                try await api.stopSharing(target.item, owner: target.owner)
                guard api.session?.userId == target.owner, removal?.id == target.id else { return }
                rows.removeAll { $0.fields["id"]?.text == target.id }
                removing = false
                removal = nil
                toast = "Sharing stopped"
            } catch {
                guard removal?.owner == target.owner, removal?.id == target.id else { return }
                removing = false
                removalFailed = true
            }
        }
    }

    private func row(_ item: LandingResource) -> some View {
        let file = item.collection()
        let fields = item.fields
        let channel = fields["channelName"]?.text.nilIfBlank ?? fields["name"]?.text.nilIfBlank
        let name = file?.title ?? fields["folderName"]?.text.nilIfBlank ?? channel ?? L10n.text("Shared files")
        let source = fields["netDiskInfo"]?.object ?? fields
        let folder = file?.isFolder ?? source["isFolder"]?.flag ?? fields["isFolder"]?.flag ?? false
        let cover = folder ? item.coverURL ?? file?.coverURL : item.coverURL
        let links = [fields["shareUrl"]?.text, fields["shortLink"]?.text, fields["landingPage"]?.text,
                     source["landingPage"]?.text, source["shortLink"]?.text]
        let url = links.compactMap { $0 }.compactMap { URL(string: $0) }.first {
            $0.scheme?.lowercased() == "https" && $0.host != nil && $0.user == nil && $0.password == nil
        }
        let link = url?.absoluteString ?? item.shortLinkAliases.first
        return HStack(spacing: 12) {
            FileThumbnailOrIconView(name: name, url: cover, folder: folder,
                                    hint: file?.isSharedVideo == true ? .film : nil)
                .frame(maxWidth: folder ? 36 : 44)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: file?.isFolder == true ? name : name.driveTitle).font(.glam(.subheadline, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let size = file?.byteCount { Text(verbatim: driveBytes(size)).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let link {
                IconButton(symbol: .copy, label: "Copy link", tint: DriveStyle.link) {
                    UIPasteboard.general.string = link
                    toast = "Link copied"
                }
            }
            if let id = fields["id"]?.text.nilIfBlank, let owner = rowsOwner, owner == api.session?.userId {
                IconButton(symbol: .trash, label: "Stop sharing", tint: GlamoStyle.danger, glyphSize: 17) {
                    removalFailed = false
                    removal = ShareRemoval(id: id, owner: owner, item: item, title: name)
                }.accessibilityHint(Text(verbatim: file?.isFolder == true ? name : name.driveTitle))
            }
        }.padding(.vertical, 8)
    }
}
