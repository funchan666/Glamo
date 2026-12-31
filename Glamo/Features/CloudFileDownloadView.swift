import SwiftUI
import UIKit
import QuickLook
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

@MainActor final class DriveTransfers: ObservableObject {
    @Published private(set) var jobs: [CloudTransfer] = []
    @Published private(set) var receipts: [UploadReceipt] = []
    private(set) var owner: ServiceID?

    private func persist() {
        guard let owner, let data = try? JSONEncoder().encode(receipts) else { return }
        UserDefaults.standard.set(data, forKey: UploadReceipt.key(owner))
    }

    private func record(_ receipt: UploadReceipt, for job: CloudTransfer) {
        guard owner == job.owner, job.hasCurrentOwner else { return }
        if let index = receipts.firstIndex(where: { $0.id == receipt.id }) {
            receipts[index] = receipt
        } else {
            receipts.insert(receipt, at: 0)
        }
        persist()
    }

    func removeReceipt(_ id: UUID) {
        receipts.removeAll { $0.id == id }
        persist()
    }

    func removeReceipts(_ ids: Set<UUID>, owner expectedOwner: ServiceID) {
        guard owner == expectedOwner, !ids.isEmpty else { return }
        let active = Set(jobs.filter(\.uploading).map(\.receiptID))
        receipts.removeAll { ids.contains($0.id) && !active.contains($0.id) }
        persist()
    }

    func submit(_ job: CloudTransfer, feedback: DriveFeedback) -> Bool {
        guard job.canStart else { return false }
        if owner != job.owner { reset(owner: job.owner) }
        if jobs.contains(where: { $0.running && $0.owner == job.owner &&
            (job.uploading ? $0.uploading : $0.node?.id == job.node?.id) }) {
            feedback.notify(L10n.text("Transfer already in progress"))
            return false
        }
        if !jobs.contains(where: { $0.id == job.id }) { jobs.insert(job, at: 0) }
        job.record = { [weak self, weak job] receipt in
            guard let job else { return }
            self?.record(receipt, for: job)
        }
        job.changed = { [weak self, weak job] in
            guard let self, let job else { return }
            if job.uploading && !job.running && job.error == nil { jobs.removeAll { $0.id == job.id } }
            else { objectWillChange.send() }
        }
        job.start()
        feedback.notify(L10n.text(job.uploading ? "Upload started · Transfers" : "Download started · Transfers"))
        return true
    }
    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.running else { return }
        if job.uploading { removeReceipt(job.receiptID) }
        jobs.removeAll { $0.id == id }
    }

    func reset(owner: ServiceID?) {
        guard self.owner != owner else { return }
        for job in jobs where job.owner != owner {
            job.record = nil
            job.changed = nil
            job.cancel()
        }
        jobs.removeAll { $0.owner != owner }
        self.owner = owner
        if let owner, let data = UserDefaults.standard.data(forKey: UploadReceipt.key(owner)) {
            receipts = (try? JSONDecoder().decode([UploadReceipt].self, from: data)) ?? []
        } else { receipts = [] }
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
    fileprivate let files: [URL]
    fileprivate var sizes: [URL: Int64] = [:]
    private var pause = TransferPause()
    var isPaused: Bool { pause.paused }
    fileprivate var displayedBytes: Int64? { totalBytes ?? node?.displayFileSize }
    fileprivate var maximumSize: Int64? { TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy).maximum }
    private let destination: CloudDriveNode?
    private var retained: [StagedUploadVideo]
    private var folder: UploadFolder?
    private var createdFolders: [String: Int64] = [:]
    private var uploadParent: Int64?
    private var operation: Task<Void, Never>?
    private var checkpoint: CloudUploadCheckpoint?
    private var attempt = -1
    @Published fileprivate private(set) var preparing = true
    private var totalBytes: Int64?
    private var failure: Error?
    private var uploadedBytes: Int64 = 0
    private var finished: Bool {
        guard let folder else { return current == files.count }
        return current == files.count && createdFolders.count == folder.directories.count
    }
    fileprivate var file: CloudExportCopy?
    var changed: (() -> Void)?
    fileprivate var record: ((UploadReceipt) -> Void)?
    private(set) var receiptID = UUID()
    fileprivate var hasCurrentOwner: Bool { api.session?.userId == owner }

    private func saveReceipt(_ status: UploadReceipt.Status) {
        guard uploading else { return }
        record?(UploadReceipt(id: receiptID, name: name, date: Date(), status: status))
    }
    var uploading: Bool { node == nil }
    var offlineID: String?
    var uncertain = false
    var error: String?
    var running: Bool { operation != nil }
    var name: String {
        if let node { return node.displayTitle }
        guard !files.isEmpty else { return folder?.root.lastPathComponent ?? L10n.text("Upload to Ecloud") }
        let file = files[min(current, files.count - 1)]
        return folder?.relativePath(file) ?? file.lastPathComponent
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
                     retained: [StagedUploadVideo] = [], folder: UploadFolder? = nil, api: APIClient, capacity: CloudSpaceStore,
                     commerce: CommerceStore, library: LibraryStore) {
        self.owner = owner
        self.node = node
        self.files = files
        self.destination = destination
        self.retained = retained
        self.folder = folder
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
        pause = TransferPause()
        failure = nil
        error = nil
        attempt += 1
        saveReceipt(.interrupted)
        operation = Task {
            if let node { await download(node) } else { await upload() }
            if let failure { error = UserFacingErrorMapper.message(failure) }
            if Task.isCancelled && file == nil && !uncertain && (node != nil || !finished) { error = L10n.text("Cancelled") }
            if uncertain { saveReceipt(.uncertain) }
            else if error != nil { saveReceipt(Task.isCancelled ? .cancelled : .failed) }
            if error == nil { progress = 1 }
            if error == nil || uncertain { retained.removeAll(); folder = nil }
            pause.setPaused(false)
            operation = nil
            objectWillChange.send()
            changed?()
        }
        objectWillChange.send()
        changed?()
    }
    fileprivate var uploadComplete: Bool { uploading && !running && finished && error == nil && !uncertain }
    fileprivate var canTogglePause: Bool { running && (!uploading || !finished) && (isPaused || progress < 0.99) }
    fileprivate var downloadFailureTitle: String {
        if waitingForFile { return "File not ready" }
        if (failure as? CloudDownloadError) == .incomplete { return "Incomplete download" }
        return "Download failed"
    }
    fileprivate var waitingForFile: Bool {
        guard let cause = failure as? CloudDownloadError else { return false }
        return cause == .notReady || cause == .addressUnavailable
    }

    func togglePause() {
        guard canTogglePause else { return }
        pause.setPaused(!isPaused)
        objectWillChange.send()
    }

    func cancel() {
        operation?.cancel()
        pause.setPaused(false)
        objectWillChange.send()
    }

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
                try await pause.checkpoint()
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
                                                                  accelerated: commerce.hasVerifiedMembership, pause: pause) {
                        if self.operation != nil, request == self.attempt, self.failure == nil, !self.isPaused, !self.preparing, self.file == nil { self.progress = max(self.progress, $0) }
                    }
                    try await pause.checkpoint()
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
    fileprivate func checkUpload() async throws -> Bool {
        guard uncertain, hasCurrentOwner, let uploadParent, files.indices.contains(current),
              let size = sizes[files[current]] else { throw CloudSpaceError.unavailable }
        let name = files[current].lastPathComponent
        try await capacity.refresh(api: api, owner: owner, force: true)
        guard hasCurrentOwner else { throw CancellationError() }
        return capacity.matchingFiles(name, owner: owner).contains {
            !$0.isFolder && $0.parentId == uploadParent && $0.name == name && $0.displayFileSize == size
        }
    }

    private func uploadedParent(of url: URL) throws -> Int64 {
        guard let id = createdFolders[url.deletingLastPathComponent().path] else { throw GlamoError.invalidResponse }
        return id
    }

    private func upload() async {
        do {
            if !commerce.hasVerifiedRightsForCurrentAccount { await commerce.refresh() }
            guard owner == api.session?.userId, commerce.hasVerifiedRightsForCurrentAccount else {
                throw CloudSpaceError.unavailable
            }
            try await capacity.prepareForWrite(api: api, owner: owner)
            if let destination { try capacity.requireUnlocked(destination) }
            guard var free = capacity.remainingBytes else { throw CloudSpaceError.unavailable }
            let initial = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            for (offset, file) in files.dropFirst(current).enumerated() {
                if offset.isMultiple(of: 32) { await Task.yield() }
                try Task.checkCancellation()
                let access = file.startAccessingSecurityScopedResource()
                defer { if access { file.stopAccessingSecurityScopedResource() } }
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size > 0 else { throw CloudVideoUploadError.invalidFile }
                try initial.checkUpload(size: Int64(size))
                guard free >= Int64(size) else { throw CloudSpaceError.insufficientSpace }
                sizes[file] = Int64(size)
                free -= Int64(size)
            }
            if let folder {
                for directory in folder.directories where createdFolders[directory.path] == nil {
                    try await pause.checkpoint()
                    guard api.session?.userId == owner else { throw GlamoError.unauthorized }
                    let parent = directory == folder.root ? (destination?.id ?? 0) : try uploadedParent(of: directory)
                    let created = try await api.createCloudFolder(name: directory.lastPathComponent, parentID: parent, owner: owner)
                    guard created.isFolder, created.parentId == parent else { throw GlamoError.invalidResponse }
                    createdFolders[directory.path] = created.id
                }
            }
            if files.isEmpty { saveReceipt(.completed) }
            while !finished {
                try await pause.checkpoint()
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
                if let folder {
                    let path = url.resolvingSymlinksInPath().pathComponents
                    guard path.starts(with: folder.root.resolvingSymlinksInPath().pathComponents) else {
                        throw CloudVideoUploadError.changedFile
                    }
                }
                let parent = folder == nil ? (destination?.id ?? 0) : try uploadedParent(of: url)
                uploadParent = parent
                try await api.uploadCloudFile(file: url, name: url.lastPathComponent, owner: owner, parentID: parent,
                                              limits: limits, available: available, pause: pause, checkpoint: checkpoint,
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
                    if current == index, operation != nil, !isPaused { progress = min(1, max(progress, value)) }
                })
                checkpoint = nil
                progress = 0
                saveReceipt(.completed)
                current += 1
                if !finished {
                    receiptID = UUID()
                    saveReceipt(.interrupted)
                }
            }
            try? await capacity.refresh(api: api, owner: owner)
        } catch is CancellationError {
            if !finished { error = L10n.text("Cancelled") }
        }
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
    @Environment(\.locale) private var locale
    @EnvironmentObject private var capacity: CloudSpaceStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    @State private var export = false
    let showDetail: () -> Void

    private var summary: some View {
        HStack(spacing: 10) {
            Glyph(symbol: job.uploading ? .upload : .download, size: 20, tint: DriveStyle.link)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: job.name.driveTitle).driveFont(15, relativeTo: .subheadline, weight: .semibold).lineLimit(2)
                if let error = job.error { ErrorNote(message: error) }
                else if job.running {
                    let percent = min(job.fraction, 0.99).formatted(.percent.precision(.fractionLength(0)).locale(locale))
                    Text(verbatim: [job.isPaused ? L10n.text("Paused") : nil, percent, job.limit].compactMap { $0 }.joined(separator: " · "))
                        .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                } else { LocalizedText(job.uploading ? "Uploaded to Ecloud" : "Ready to save").font(.glam(.caption)) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if job.running || job.error != nil {
                    Button(action: showDetail) { summary.contentShape(Rectangle()) }
                        .buttonStyle(PressStyle()).accessibilityIdentifier(job.uploading ? "transfer.upload" : "transfer.download")
                } else { summary }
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

private struct UploadThumbnail: View {
    let url: URL
    @State private var preview: UIImage?

    var body: some View {
        Group {
            if let preview { Image(uiImage: preview).resizable().scaledToFill() }
            else { FileThumbnailOrIconView(name: url.lastPathComponent) }
        }
        .frame(width: 50, height: 50).clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
        .task(id: url) {
            preview = nil
            guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if type.conforms(to: .movie) {
                let frame = await makeVideoThumbnail(url, edge: 240)
                if !Task.isCancelled { preview = frame }
            } else if type.conforms(to: .image) {
                let frame = await Task.detached(priority: .utility) { [url] () -> CGImage? in
                    guard let image = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                                    kCGImageSourceThumbnailMaxPixelSize: 240]
                    return CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary)
                }.value
                if !Task.isCancelled, let frame { preview = UIImage(cgImage: frame) }
            }
        }
    }
}

struct TransferDetail: View {
    @ObservedObject var job: CloudTransfer
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var plans = false

    @State private var checking = false
    @State private var checkMessage: String?
    private var resolved: Bool { !job.uploading && !job.running && job.error == nil }
    private var percent: String {
        min(job.fraction, job.running ? 0.99 : 1).formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    var body: some View {
        Group {
            if api.session?.userId != job.owner { Color.clear }
            else if job.uploadComplete {
                VStack(alignment: .leading, spacing: 14) {
                    SheetHeading(title: "Upload complete", inset: false) { dismiss() }
                    Group {
                        if job.files.isEmpty { LocalizedText("Uploaded to Ecloud") }
                        else if job.files.count == 1 { LocalizedText("1 file uploaded to Cloud drive.") }
                        else { LocalizedText("%@ files uploaded to Cloud drive.", job.files.count.formatted()) }
                    }.font(.glam(.body)).foregroundStyle(DriveStyle.secondary)
                    Button { dismiss() } label: { LocalizedText("Done") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                }.padding(DriveStyle.dialogInset).preference(key: DriveDialogBottom.self, value: false)
            }
            else if job.uploading { upload }
            else { download }
        }
        .onChange(of: api.session?.userId, initial: true) { _, value in
            if value != job.owner { dismiss() }
        }
        .onChange(of: resolved, initial: true) { _, complete in
            if complete && !plans { dismiss() }
        }
        .fullScreenCover(isPresented: $plans, onDismiss: {
            if resolved { dismiss() }
        }) { MembershipView(requiredBenefit: .transfers) }
    }

    private var upload: some View {
        VStack(alignment: .leading, spacing: job.error == nil ? 12 : 10) {
            SheetHeading(title: job.uncertain ? "Checking upload status" : job.error == nil ? "Uploading" : "Upload failed", inset: false) { dismiss() }
                .padding(.bottom, job.error == nil ? 0 : 5)
            if let error = job.error {
                if let checkMessage {
                    Text(verbatim: checkMessage).dialogMessageStyle()
                } else if job.uncertain {
                    LocalizedText("Upload not confirmed. Check the status before uploading again.")
                        .dialogMessageStyle()
                } else {
                    LocalizedText(UserFacingErrorMapper.retryMessage(error))
                        .dialogMessageStyle()
                }
                DriveDialogActions {
                    Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    if job.uncertain {
                        Button { checking = true } label: {
                            LocalizedText(checking ? "Loading…" : "Check again")
                        }.buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(checking)
                        .task(id: checking) {
                            guard checking else { return }
                            defer { checking = false }
                            do {
                                let match = try await job.checkUpload()
                                checkMessage = L10n.text(match ? "A file with the same name and size is in this folder." : "Ecloud couldn’t confirm this upload.")
                            } catch is CancellationError {
                            } catch { checkMessage = UserFacingErrorMapper.message(error) }
                        }
                    } else { retry }
                }
            } else {
                if job.files.isEmpty {
                    Text(verbatim: job.name).font(.glam(.headline))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(job.files.indices, id: \.self) { i in
                                let url = job.files[i]
                                if i > 0 { Divider() }
                                HStack(spacing: 10) {
                                    UploadThumbnail(url: url)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: url.lastPathComponent.driveTitle).font(.glam(.subheadline, weight: .semibold)).lineLimit(2)
                                        if let bytes = job.sizes[url] {
                                            Text(verbatim: driveBytes(bytes)).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.padding(.vertical, 10)
                            }
                        }
                    }.frame(height: CGFloat(min(job.files.count, 3)) * 72).scrollBounceBehavior(.basedOnSize)
                }
                rate
                meter
                DriveDialogActions {
                    pauseButton.buttonStyle(DriveDialogButtonStyle())
                    Button { dismiss() } label: { LocalizedText("Background") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }
        }.padding(20)
    }

    private var download: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                HStack {
                    IconButton(symbol: .back, label: "Back", tint: DriveStyle.ink, glass: true, glyphSize: 13) { dismiss() }
                    DriveInlineTitle(text: job.name.driveTitle).driveFont(18, relativeTo: .headline, weight: .semibold)
                        .frame(maxWidth: .infinity)
                    Color.clear.frame(width: 44, height: 44)
                }.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
                ScrollView {
                    VStack(spacing: 12) {
                        Image(job.error == nil ? "DriveDownloadArtwork" : "DriveConnectionArtwork")
                            .resizable().scaledToFit().frame(width: 135, height: 135).accessibilityHidden(true)
                        if let error = job.error {
                            LocalizedText(job.downloadFailureTitle).driveFont(19.2, relativeTo: .title2, weight: .bold).frame(minHeight: 24.5)
                            Text(verbatim: L10n.text(error)).driveFont(16, relativeTo: .body).lineSpacing(3.5).foregroundStyle(DriveStyle.secondary)
                                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 1.8)
                            retry.padding(.bottom, -2)
                        } else if job.preparing && !job.isPaused {
                            LocalizedText("Preparing file").driveFont(19.2, relativeTo: .title2, weight: .bold).frame(minHeight: 24.5)
                            if let size = job.displayedBytes {
                                Text(verbatim: driveBytes(size)).driveFont(16, relativeTo: .body).foregroundStyle(DriveStyle.secondary).frame(minHeight: 23)
                            }
                        } else {
                            LocalizedText(job.isPaused ? "Paused" : "Downloading").driveFont(19.2, relativeTo: .title2, weight: .bold).frame(minHeight: 24.5)
                            if let size = job.displayedBytes {
                                Text(verbatim: driveBytes(size)).driveFont(16, relativeTo: .body).foregroundStyle(DriveStyle.secondary).frame(minHeight: 23)
                            }
                            VStack(spacing: 10) {
                                rate
                                VStack(spacing: 12) { meter }.padding(.top, job.limit == nil ? 0 : 7)
                                pauseButton.buttonStyle(DriveDialogButtonStyle(primary: true))
                                Button { dismiss() } label: { LocalizedText("Run in background") }.buttonStyle(DriveDialogButtonStyle())
                            }.padding(.bottom, -2)
                        }
                        Button {
                            if job.running { job.cancel() }
                            dismiss()
                        } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    }.multilineTextAlignment(.center).padding(.top, 20).padding(.horizontal, DriveStyle.pageInset * 2).padding(.bottom, 16)
                }.scrollBounceBehavior(.basedOnSize)
            }.frame(maxWidth: 660).frame(maxWidth: .infinity)
                .padding(.top, DriveStyle.headerClearance(container))
                .padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }
        .driveScreenBackground()
    }

    private var retry: some View {
        Button {
            if !job.running { _ = transfers.submit(job, feedback: feedback) }
        } label: { LocalizedText(job.waitingForFile ? "Check again" : "Try again") }
            .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(!job.canStart)
    }

    private var pauseButton: some View {
        Button { job.togglePause() } label: { LocalizedText(job.isPaused ? "Resume" : "Pause") }
            .disabled(!job.canTogglePause)
    }

    @ViewBuilder private var rate: some View {
        if job.limit != nil {
            HStack(spacing: 8) {
                Group {
                    if job.uploading, let maximum = job.maximumSize { LocalizedText("Standard speed · %@ max", driveBytes(maximum)) }
                    else { LocalizedText("Standard speed") }
                }.driveFont(12, relativeTo: .caption, weight: .semibold).foregroundStyle(DriveStyle.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3).background(DriveStyle.link.opacity(0.06), in: Capsule())
                if job.uploading { Spacer(minLength: 0) }
                Button { plans = true } label: {
                    LocalizedText("Faster with Plus").driveFont(14.4, relativeTo: .footnote, weight: .semibold).foregroundStyle(DriveStyle.link)
                        .frame(minHeight: 44).contentShape(Rectangle())
                        .padding(.vertical, job.uploading ? 0 : -12.33)
                }.buttonStyle(PressStyle())
            }
        }
    }

    @ViewBuilder private var meter: some View {
        DriveMeter(value: job.fraction, thickness: 6)
        Text(verbatim: percent).font(.glam(.footnote, weight: .medium)).foregroundStyle(DriveStyle.secondary)
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
    let report: @MainActor @Sendable (Double) -> Void

    let pause: TransferPause?
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        Task { @MainActor [pause] in pause?.attach(task) }
    }

    init(pause: TransferPause?, report: @escaping @MainActor @Sendable (Double) -> Void) {
        self.pause = pause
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

    private static func limitedDownload(_ url: URL, session: URLSession, expectedBytes: Int64?, pause: TransferPause?,
                                        progress: @MainActor @Sendable (Double) -> Void) async throws -> (URL, URLResponse) {
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        await pause?.attach(bytes.task)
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
                    try await pause?.checkpoint()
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

    static func download(_ address: URL, name: String, expectedBytes: Int64? = nil, accelerated: Bool, pause: TransferPause? = nil,
                         progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async throws -> CloudExportCopy {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response): (URL, URLResponse)
        if accelerated { (temp, response) = try await session.download(from: address, delegate: DownloadProgress(pause: pause, report: progress)) }
        else { (temp, response) = try await limitedDownload(address, session: session, expectedBytes: expectedBytes, pause: pause, progress: progress) }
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
    var cover: URL?
    @EnvironmentObject private var commerce: CommerceStore
    @State private var document: CloudExportCopy?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        GeometryReader { container in
            VStack(spacing: audio ? 0 : 8) {
                CloudMediaHeader(title: title, showsActions: true, fileExtension: url.pathExtension, isAudio: audio)
                if audio {
                    CloudAudioPlayer(url: url, title: title, cover: cover)
                } else if let document {
                    LocalDocumentPreview(file: document)
                        .clipShape(RoundedRectangle(cornerRadius: DriveStyle.cardRadius))
                        .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 16)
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
            }.padding(.top, DriveStyle.headerClearance(container))
                .padding(drivePaneMargins(in: container, includesHorizontalFold: true))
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
    let title: String
    let cover: URL?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @Environment(\.pauseLocalPlayback) private var pauseLocalPlayback
    @StateObject private var playback = PlaybackController()
    @State private var scrubbing = false

    var body: some View {
        GeometryReader { area in
            ScrollView {
                let side = min(212, max(0, area.size.width - 72))
                VStack(spacing: 0) {
                    AsyncImage(url: cover) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Glyph(symbol: .music, size: min(80, side * 0.4), tint: .purple)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.purple.opacity(0.07))
                        }
                    }
                    .frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: 24))
                    .accessibilityHidden(true)
                    Text(verbatim: title.driveTitle).driveFont(19.2, relativeTo: .headline, weight: .bold)
                        .multilineTextAlignment(.center).frame(minHeight: 25)
                        .padding(.top, 12).padding(.bottom, 20)
                    if let error = playback.error {
                        ErrorNote(message: error)
                        ActionButton(title: "Retry") { playback.load(url, autoplay: true) }
                    } else {
                        PlayerProgressControl(playback: playback, timeline: playback.timeline, enabled: !playback.isLoading,
                                              canResume: phase == .active, scrubbing: $scrubbing,
                                              tint: DriveStyle.link, compactTimeline: true)
                            .padding(.vertical, typeSize.isAccessibilitySize ? 0 : -13.5)
                        DrivePlaybackControls(playback: playback, queue: true)
                            .frame(maxWidth: .infinity, minHeight: 66)
                        Button {
                            let speeds = PlaybackPreferences.rates
                            playback.setSpeed(speeds.first(where: { $0 > playback.speed }) ?? speeds.first ?? 1)
                        } label: {
                            Text(verbatim: driveRateText(playback.speed, locale: .current))
                        }.buttonStyle(CompactActionStyle()).accessibilityLabel("Playback speed")
                    }
                }.padding(.vertical, 20).padding(.horizontal, DriveStyle.pageInset)
                    .frame(maxWidth: 480).frame(maxWidth: .infinity)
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
        case folder(URL)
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
    private var pickingFolder: Bool {
        if case .folder = selection.source { return true }
        return false
    }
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
                case .folder(let url):
                    FolderPreparation(url: url, owner: selection.owner, destination: target, reselect: reselect)
                case .photos(let videos):
                    CloudVideoPreparation(videos: videos, owner: selection.owner, destination: target, reselect: reselect)
                }
            }.id(current.id)
        }
        .fileImporter(isPresented: $pickFiles, allowedContentTypes: pickingFolder ? [.folder] : CloudUploadSource.fileTypes,
                      allowsMultipleSelection: !pickingFolder) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first {
                    replacement = UploadSelection(source: pickingFolder ? .folder(first) : .files(urls), owner: selection.owner)
                }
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
        case .files, .folder: pickFiles = true
        case .photos: pickMedia = true
        }
    }
}

private struct FolderPreparation: View {
    let url: URL
    let owner: ServiceID
    let destination: CloudDriveNode?
    let reselect: (CloudDriveNode?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var folder: UploadFolder?
    @State private var failure: String?

    var body: some View {
        if let folder {
            CloudUploadForm(files: folder.files, owner: owner, destination: destination, folder: folder, reselect: reselect)
        } else {
            VStack(spacing: 16) {
                SheetHeading(title: "Upload folder", inset: false) { dismiss() }
                if let failure {
                    ErrorNote(message: failure)
                    ActionButton(title: "Choose folder") { reselect(destination) }
                } else { AccountLoadingIndicator(title: "Loading files…") }
                ActionButton(title: "Cancel", primary: false) { dismiss() }
            }.padding(20)
            .task {
                let read = Task.detached(priority: .userInitiated) { [url] in try UploadFolder(url) }
                do {
                    let result = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
                    try Task.checkCancellation()
                    folder = result
                } catch is CancellationError { }
                catch { failure = UserFacingErrorMapper.message(error) }
            }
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
    let folder: UploadFolder?
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var restrictedFile: URL?
    @State private var insufficient = false

    let reselect: (CloudDriveNode?) -> Void
    init(files: [URL], owner: ServiceID, destination: CloudDriveNode?, staged: [StagedUploadVideo] = [], folder: UploadFolder? = nil,
         reselect: @escaping (CloudDriveNode?) -> Void) {
        self.reselect = reselect
        _files = State(initialValue: files)
        self.owner = owner
        _destination = State(initialValue: destination)
        self.staged = staged
        self.folder = folder
    }



    var body: some View {
        Group {
            if let file = restrictedFile {
                VStack(alignment: .leading, spacing: 10) {
                    SheetHeading(title: "File too large", inset: false) { restrictedFile = nil }
                        .padding(.bottom, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        if let maximum = TransferLimits(plus: false, policy: commerce.release?.cloudStoragePolicy).maximum {
                            LocalizedText("%@ Free limit", driveBytes(maximum))
                                .font(.glam(.caption, weight: .semibold))
                                .foregroundStyle(GlamoStyle.danger)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(GlamoStyle.danger.opacity(0.09), in: Capsule())
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: file.lastPathComponent).lineLimit(2).truncationMode(.middle)
                            if let size = sizes[file] {
                                Text(verbatim: driveBytes(size)).foregroundStyle(DriveStyle.secondary).layoutPriority(1)
                            }
                        }.font(.glam(.subheadline))
                    }.frame(minHeight: 53)
                    Button { plans = true } label: { LocalizedText("Upgrade to Plus") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                    Button { reselect(destination) } label: { LocalizedText(folder == nil ? "Choose another file" : "Choose folder") }.buttonStyle(DriveDialogButtonStyle())
                }.padding(20).preference(key: DriveDialogBottom.self, value: false)
            } else if insufficient {
                CloudSpaceNotice(insufficient: true)
            } else { uploadContent }
        }
        .driveDialog(isPresented: $choosing, bottom: true) {
            SaveDestinationPicker(owner: owner, selected: destination) { destination = $0; choosing = false }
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
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(title: "Upload files", inset: false) { dismiss() }
            let bytes = files.compactMap { sizes[$0] }
            let total = bytes.count == files.count && !files.isEmpty ? " · " + driveBytes(bytes.reduce(0, +)) : ""
            if files.isEmpty { LocalizedText("This folder is empty").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary) }
            if let folder {
                HStack {
                    Glyph(symbol: .driveFolder, size: 24, tint: DriveStyle.link)
                    Text(verbatim: folder.root.lastPathComponent).font(.glam(.subheadline, weight: .medium))
                }
            }
            LazyVStack(spacing: 10) {
                ForEach(0..<files.count, id: \.self) { index in
                    HStack {
                        UploadThumbnail(url: files[index])
                        VStack(alignment: .leading) {
                            Text(verbatim: folder?.relativePath(files[index]) ?? files[index].lastPathComponent.driveTitle).font(.glam(.subheadline, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if let size = sizes[files[index]] {
                                Text(verbatim: driveBytes(size)).font(.glam(.caption)).foregroundStyle(DriveStyle.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if files.count > 1 || folder == nil {
                            IconButton(symbol: .close, label: "Remove", tint: DriveStyle.secondary, glyphSize: 14) {
                                guard files.indices.contains(index) else { return }
                                if files.count == 1 { dismiss(); return }
                                files.remove(at: index)
                                error = nil
                            }
                        }
                    }
                }
            }
            Button { choosing = true } label: {
                HStack {
                    LocalizedText("Upload to").foregroundStyle(DriveStyle.secondary)
                    Text(verbatim: destination?.name ?? L10n.text("Cloud drive")).lineLimit(1).foregroundStyle(DriveStyle.link)
                    Spacer()
                    if capacity.owner == owner, let remaining = capacity.remainingBytes {
                        AvailableSpaceBadge(remaining: remaining, requested: bytes.reduce(0, +))
                    }
                    Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                }.font(.glam(.subheadline)).padding(.horizontal, 14).frame(minHeight: 60)
                    .background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            let limits = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy)
            if let maximum = limits.maximum {
                HStack {
                    LocalizedText("Standard speed · %@ max", driveBytes(maximum))
                        .driveFont(12, relativeTo: .caption, weight: .semibold).foregroundStyle(DriveStyle.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3).background(DriveStyle.link.opacity(0.06), in: Capsule())
                    Spacer(minLength: 4)
                    Button { plans = true } label: {
                        LocalizedText("Faster with Plus").driveFont(14, relativeTo: .footnote, weight: .semibold).foregroundStyle(DriveStyle.link)
                            .frame(minHeight: 44)
                    }.buttonStyle(PressStyle())
                }
            }
            if let error { ErrorNote(message: error) }
            Group {
                Button {
                    if let maximum = limits.maximum, let large = files.first(where: { (sizes[$0] ?? 0) > maximum }) {
                        restrictedFile = large
                        return
                    }
                    if let available = capacity.remainingBytes, bytes.reduce(0,+) > available { insufficient = true; return }
                    let job = CloudTransfer(owner: owner, files: files, destination: destination, retained: staged, folder: folder,
                                            api: api, capacity: capacity, commerce: commerce, library: library)
                    if transfers.submit(job, feedback: feedback) { dismiss() }
                    else { error = "Transfer already in progress" }
                } label: {
                    Text(verbatim: L10n.text("Upload") + " (\(files.count))" + total)
                }
                .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(capacity.isSaving || (files.isEmpty && folder == nil) || api.session?.userId != owner || files.contains { sizes[$0] == nil } && checkingSizes)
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
    let count: Int?
    var showsUpgrade = false
    @State private var plans = false
    @EnvironmentObject private var commerce: CommerceStore
    var body: some View {
        let limit = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy).activeLinks
        let used = count.map { String($0) } ?? "—"
        let full = if let count, let limit { count >= limit } else { false }
        HStack(spacing: 5) {
            LocalizedText("Active links").font(.glam(.footnote, weight: .bold))
            Text(verbatim: "· " + (limit.map { "\(used) / \($0)" } ?? used))
                .font(.glam(.footnote)).foregroundStyle(full ? GlamoStyle.danger : DriveStyle.ink)
            Spacer(minLength: 4)
            if showsUpgrade && limit != nil {
                Button { plans = true } label: {
                    LocalizedText("Upgrade").font(.glam(.footnote, weight: .semibold))
                        .foregroundStyle(DriveStyle.link).frame(minHeight: 44)
                }.buttonStyle(PressStyle())
            }
        }.padding(.horizontal, 12).frame(minHeight: 40).driveCard(radius: 14)
            .fullScreenCover(isPresented: $plans) { MembershipView(requiredBenefit: .sharing) }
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

    private var allowance: some View {
        let limit = TransferLimits(plus: commerce.hasVerifiedMembership, policy: commerce.release?.cloudStoragePolicy).activeLinks
        let used = active.map(String.init) ?? "—"
        let counter = limit.map { "\(used) / \($0)" } ?? used
        let color = restricted ? GlamoStyle.danger : DriveStyle.link
        return Text(verbatim: counter + " " + L10n.text("Active links"))
            .driveFont(12, relativeTo: .footnote, weight: .semibold)
            .foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.09), in: Capsule())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: restricted ? "Share limit reached" : link == nil ? "Create share link?" : "Share link", inset: false) { dismiss() }
                .padding(.bottom, 5)
            if let error { ErrorNote(message: error) }
            if restricted {
                allowance
                LocalizedText("You’ve reached the free plan’s active link limit.")
                    .dialogMessageStyle()
                Button { plans = true } label: { LocalizedText("Upgrade to Plus") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
                Button { manageLinks = true } label: { LocalizedText("Manage shares") }
                    .buttonStyle(DriveDialogButtonStyle())
            } else if let link {
                HStack(spacing: 4) {
                    Text(verbatim: link.absoluteString).driveFont(16, relativeTo: .body)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ShareLink(item: link) {
                        Glyph(symbol: .driveShare, size: 18, tint: DriveStyle.link)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityLabel(Text(verbatim: L10n.text("Share link")))
                }.padding(.leading, 14).frame(minHeight: 47)
                    .background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 14))
                Button {
                    UIPasteboard.general.string = link.absoluteString
                    toast = "Link copied"
                } label: { LocalizedText("Copy link") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                Button { manageLinks = true } label: { LocalizedText("My shares") }.buttonStyle(DriveDialogButtonStyle())
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: node.displayTitle + " · " + L10n.text(node.isFolder ? "Anyone with this link can access the shared files." : "Anyone with this link can access this file."))
                        .driveFont(16, relativeTo: .body).lineSpacing(0).fixedSize(horizontal: false, vertical: true)
                    allowance
                    LocalizedText("Only share files you have permission to distribute. Abusive, explicit or harmful content is prohibited.")
                        .driveFont(12, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DriveDialogActions {
                    Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button { Task { await create() } } label: { LocalizedText(busy ? "Please wait…" : "Create link") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }
        }
        .preference(key: DriveDialogBottom.self, value: false)
        .disabled(busy).interactiveDismissDisabled(busy)
        .padding(20).foregroundStyle(DriveStyle.ink)
        .modifier(ToastOverlay(message: $toast))
        .task(id: [manageLinks, plans, commerce.hasVerifiedMembership, link != nil]) {
            guard !manageLinks && !plans else { return }
            if commerce.hasVerifiedMembership { restricted = false }
            guard let rows = try? await api.activeShares(owner: owner),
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
        .fullScreenCover(isPresented: $plans) { MembershipView(requiredBenefit: .sharing) }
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
        VStack(alignment: .leading, spacing: 0) {
            if !loading && failure == nil { ShareAllowance(count: rows.count, showsUpgrade: true).padding(.bottom, 4) }
            if loading { AccountLoadingIndicator(title: "Loading files…").frame(maxWidth: .infinity) }
            else if let failure {
                DriveWorkspaceEmpty(artwork: "DriveConnectionArtwork", artworkWidth: 135,
                                    title: "Couldn’t load shares", message: failure) {
                    Button { attempt += 1 } label: { LocalizedText("Try again") }
                        .buttonStyle(DrivePrimaryButtonStyle())
                }.padding(.horizontal, DriveStyle.pageInset)
            } else if rows.isEmpty && showEmpty {
                DriveWorkspaceEmpty(artwork: "DriveFolderArtwork", artworkWidth: 135,
                                    title: "No sharing history yet", message: "Files you share will appear here.") { EmptyView() }
                    .padding(.horizontal, DriveStyle.pageInset)
            } else {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { DriveRowSeparator() }
                    row(rows[index])
                }
            }
        }
        .driveDialog(item: $removal, maxWidth: 420) { target in
            VStack(alignment: .leading, spacing: 10) {
                SheetHeading(title: removalFailed ? "Couldn’t stop sharing" : "Stop sharing?", inset: false) {
                    if !removing { removal = nil }
                }.padding(.bottom, 5)
                let name = target.item.collection()?.isFolder == true ? target.title : target.title.driveTitle
                LocalizedText("%@ will no longer be available through this link.", name).dialogMessageStyle()
                if removalFailed {
                    ErrorNote(message: "Couldn’t confirm that sharing stopped. Refresh to check the link.")
                }
                DriveDialogActions {
                    Button { removal = nil } label: { LocalizedText("Cancel") }
                        .buttonStyle(DriveDialogButtonStyle())
                    if removalFailed {
                        Button { removal = nil; attempt += 1 } label: { LocalizedText("Refresh") }
                            .buttonStyle(DriveDialogButtonStyle(primary: true))
                    } else {
                        Button { stopSharing(target) } label: {
                            if removing { ProgressView() } else { LocalizedText("Stop sharing") }
                        }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                    }
                }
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
        return HStack(spacing: 8) {
            FileThumbnailOrIconView(name: name, url: cover, folder: folder,
                                    hint: file?.isSharedVideo == true ? .film : nil)
                .frame(maxWidth: folder ? 46 : 50)
                .frame(width: 50, height: 50)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: file?.isFolder == true ? name : name.driveTitle).driveFont(16, relativeTo: .body, weight: .bold)
                    .fixedSize(horizontal: false, vertical: true)
                if link != nil { LocalizedText("Anyone with the link").driveFont(12.96, relativeTo: .caption).foregroundStyle(DriveStyle.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let link {
                IconButton(symbol: .copy, label: "Copy link", tint: DriveStyle.link) {
                    UIPasteboard.general.string = link
                    toast = "Link copied"
                }
            }
            if let id = fields["id"]?.text.nilIfBlank, let owner = rowsOwner, owner == api.session?.userId {
                IconButton(symbol: .driveMore, label: "Stop sharing", tint: DriveStyle.ink, glyphSize: 17) {
                    removalFailed = false
                    removal = ShareRemoval(id: id, owner: owner, item: item, title: name)
                }.accessibilityHint(Text(verbatim: file?.isFolder == true ? name : name.driveTitle))
            }
        }.padding(.vertical, 8).padding(.horizontal, 1).frame(minHeight: 68)
    }
}
