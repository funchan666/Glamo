import Foundation
import UniformTypeIdentifiers

enum CloudDownloadError: LocalizedError {
    case notReady, addressUnavailable, incomplete

    var errorDescription: String? {
        switch self {
        case .notReady: return "This file isn’t ready to download yet. Try again shortly."
        case .addressUnavailable: return "No download address is available for this file."
        case .incomplete: return "The file is incomplete. Try downloading it again."
        }
    }

    static func validate(_ response: URLResponse, expectedBytes: Int64?, received: Int64? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw GlamoError.invalidResponse }
        if [401, 403, 404, 410].contains(http.statusCode) || http.mimeType?.lowercased().contains("mpegurl") == true {
            throw Self.addressUnavailable
        }
        guard http.statusCode == 200 || http.statusCode == 206 else { throw GlamoError.service("Download failed") }
        var length = expectedBytes.flatMap { $0 > 0 ? $0 : nil }
        if let range = http.value(forHTTPHeaderField: "Content-Range") {
            let parts = range.lowercased().split(separator: "/")
            guard parts.count == 2, let total = Int64(parts[1]), total > 0,
                  parts[0] == "bytes 0-\(total - 1)", length == nil || length == total else { throw Self.incomplete }
            length = total
        } else if http.statusCode == 206 {
            throw Self.incomplete
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        if (encoding == nil || encoding == "identity"), http.expectedContentLength >= 0 {
            guard length == nil || length == http.expectedContentLength else { throw Self.incomplete }
            length = http.expectedContentLength
        }
        if let received, received <= 0 || (length != nil && received != length) { throw Self.incomplete }
    }

    static func validatePrefix(_ data: Data, video: Bool, mimeType: String?) throws {
        let start = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).lowercased()
        if start.hasPrefix("#extm3u") { throw Self.addressUnavailable }
        guard video else { return }
        let type = mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" || type.hasSuffix("+json")
            || start.hasPrefix("<") || start.hasPrefix("{") || start.hasPrefix("[") {
            throw Self.addressUnavailable
        }
    }
}

extension String {
    var cloudFileBytes: Int64? {
        let raw = trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let bytes = Int64(first), bytes >= 0,
              parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })) else { return nil }
        return bytes
    }
}

struct CloudDriveNode: Decodable, Hashable, Identifiable {
    let id: Int64
    let parentId: Int64
    let customName: String?
    let isFolder: Bool
    let externalLinks: String?
    let childrenSyncStatus: Int?
    fileprivate(set) var fileSize: Int64?

    private let sourceName: String?
    private let sourceID: ServiceID?
    private let nestedSourceID: ServiceID?
    private let coverImage: String?
    private let coverUrl: String?
    private let videoCover: String?
    private let cover: String?
    private let coverURLValue: String?
    private let thumbnailURL: String?
    private let shortCover: String?
    private let previewUrl: String?
    private let streamURL: URL?
    private let embeddedStreamURL: URL?
    private let treeDuration: Double?
    let treeFileURLs: [URL]
    private let mimeType: String?
    private let timestamp: ServiceID?
    private(set) var flowDetail: DriveCollection? = nil
    var storageMediaKind: DriveCollection.MediaKind?
    var needsStorageMediaKind: Bool {
        guard !isFolder, externalLinks?.nilIfBlank != nil, storageMediaKind == nil,
              playbackURL == nil, photoURL == nil, !isAudio else { return false }
        return (name as NSString).pathExtension.isEmpty || fileType?.isDynamic != false || fileType == .data
    }

    var flowNetDiskId: String? { sourceID?.value }
    var storageSourceID: String? {
        if let id = flowNetDiskId?.nilIfBlank, id != "0" { return id }
        guard !isFolder, let id = nestedSourceID?.value.nilIfBlank, id != "0" else { return nil }
        return id
    }
    var createTime: String? { timestamp?.value }
    var name: String {
        if let customName = customName?.nilIfBlank { return customName }
        if let title = flowDetail?.title.nilIfBlank, title != L10n.text("Untitled clip") { return title }
        return sourceName?.nilIfBlank ?? L10n.text("Untitled clip")
    }
    var coverURL: URL? {
        [thumbnailURL, coverURLValue, coverUrl, coverImage, shortCover, videoCover, cover].lazy.compactMap(WebAddress.cover).first
            ?? flowDetail?.coverURL ?? WebAddress.cover(previewUrl) ?? flowDetail?.previewImageURL
    }
    var originalURL: URL? { treeFileURLs.first ?? flowDetail?.fileURL }
    var treePlaylist: URL? { WebAddress.downloadPlaylist([embeddedStreamURL, streamURL]) }
    var videoDuration: Double? { treeDuration ?? flowDetail?.clip?.duration }
    var supplementalLink: String? {
        guard let link = externalLinks?.nilIfBlank, flowDetail == nil else { return nil }
        if isFolder || (fileSize ?? 0) <= 0 || (customName?.nilIfBlank ?? sourceName?.nilIfBlank) == nil { return link }
        if treeFileURLs.isEmpty || coverURL == nil || fileType == nil { return link }
        if playbackURL != nil && treeDuration == nil { return link }
        return nil
    }
    private var fileType: UTType? {
        if let mimeType, let type = UTType(mimeType: mimeType), type != .data { return type }
        return UTType(filenameExtension: ((sourceName ?? name) as NSString).pathExtension)
    }
    var isUploadedMovie: Bool {
        !isFolder && externalLinks?.nilIfBlank == nil && fileType?.conforms(to: .movie) == true
    }
    var needsPreviewRefresh: Bool {
        guard !isFolder, externalLinks?.nilIfBlank == nil else { return false }
        if isUploadedMovie { return playbackURL == nil }
        return photoURL == nil && playbackURL == nil && documentURL == nil
    }
    var downloadActionTitle: String? {
        guard !isFolder else { return nil }
        let offlineVideo = originalURL == nil && (treePlaylist != nil || flowDetail?.downloadPlaylist != nil)
        return offlineVideo ? "Download video" : "Download file"
    }
    var needsDownloadRefresh: Bool {
        !isFolder && externalLinks?.nilIfBlank == nil && treeFileURLs.isEmpty && treePlaylist == nil
    }
    var isAudio: Bool { fileType?.conforms(to: .audio) == true || flowDetail?.mediaKind == .audio }
    var documentURL: URL? {
        if isAudio, let streamURL { return streamURL }
        return originalURL ?? flowDetail?.previewFileURL ?? WebAddress.media(previewUrl)
    }
    var photoURL: URL? {
        if let detail = flowDetail, detail.isImage { return detail.previewImageURL }
        guard fileType?.conforms(to: .image) == true else { return nil }
        return WebAddress.media(previewUrl) ?? originalURL
    }
    var playbackURL: URL? {
        guard !isAudio else { return nil }
        if let source = streamURL ?? flowDetail?.clip?.playbackURL ?? embeddedStreamURL { return source }
        guard fileType?.conforms(to: .movie) == true else { return nil }
        if let originalURL { return originalURL }
        guard let preview = WebAddress.media(previewUrl),
              ["m3u8", "mp4", "mov", "m4v"].contains(preview.pathExtension.lowercased()) else { return nil }
        return preview
    }
    var displayFileSize: Int64? {
        if let fileSize, fileSize > 0 { return fileSize }
        return flowDetail?.byteCount ?? (isFolder ? nil : fileSize.flatMap { $0 >= 0 ? $0 : nil })
    }

    func withFlowDetail(_ detail: DriveCollection?) -> Self {
        guard let detail, detail.isFolder == isFolder else { return self }
        var node = self
        node.flowDetail = detail
        return node
    }

    func verifiedBinding(expectedBytes: Int64) throws -> Self {
        guard expectedBytes >= 0, isFolder || expectedBytes > 0 else { throw GlamoError.invalidResponse }
        if fileSize == expectedBytes { return self }
        guard !isFolder, (fileSize ?? 0) == 0 else { throw GlamoError.invalidResponse }
        var node = self
        node.fileSize = expectedBytes
        return node
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func integer(_ key: CodingKeys) throws -> Int64? {
            guard let raw = try fields.decodeIfPresent(ServiceID.self, forKey: key) else { return nil }
            guard let number = Int64(raw.value) else { throw GlamoError.invalidResponse }
            return number
        }
        guard let node = try integer(.id), node > 0, let parent = try integer(.parentId), parent >= 0 else {
            throw GlamoError.invalidResponse
        }
        id = node
        parentId = parent
        customName = try fields.decodeIfPresent(String.self, forKey: .customName)
        guard let folder = try fields.decode(LandingValue.self, forKey: .isFolder).flag else {
            throw GlamoError.invalidResponse
        }
        isFolder = folder
        externalLinks = try fields.decodeIfPresent(String.self, forKey: .externalLinks)
        childrenSyncStatus = try? integer(.childrenSyncStatus).flatMap { Int(exactly: $0) }
        let detail = try? fields.nestedContainer(keyedBy: CodingKeys.self, forKey: .netDiskInfo)
        let direct = (try? fields.decode(ServiceID.self, forKey: .fileSize))?.value.cloudFileBytes
        if let direct, direct > 0 {
            fileSize = direct
        } else {
            fileSize = (try? detail?.decode(ServiceID.self, forKey: .fileSize))?.value.cloudFileBytes ?? direct
        }
        sourceName = (try fields.decodeIfPresent(String.self, forKey: .sourceName))?.nilIfBlank
            ?? (try? detail?.decode(String.self, forKey: .sourceName))
        sourceID = try fields.decodeIfPresent(ServiceID.self, forKey: .sourceID)
        nestedSourceID = try? detail?.decode(ServiceID.self, forKey: .id)
        timestamp = try fields.decodeIfPresent(ServiceID.self, forKey: .timestamp)
        coverImage = try? fields.decode(String.self, forKey: .coverImage)
        coverUrl = try? fields.decode(String.self, forKey: .coverUrl)
        thumbnailURL = (try? fields.decode(String.self, forKey: .thumbnailURL))
            ?? (try? fields.decode(String.self, forKey: .thumbnailUrl))
        coverURLValue = try? fields.decode(String.self, forKey: .coverURLValue)
        videoCover = try? fields.decode(String.self, forKey: .videoCover)
        cover = try? fields.decode(String.self, forKey: .cover)
        shortCover = try? fields.decode(String.self, forKey: .shortCover)
        previewUrl = (try? fields.decode(String.self, forKey: .previewUrl))?.nilIfBlank
            ?? (try? detail?.decode(String.self, forKey: .previewUrl))
        func address(_ key: CodingKeys) -> URL? { WebAddress.media(try? fields.decode(String.self, forKey: key)) }
        func nested(_ key: CodingKeys) -> URL? { WebAddress.media(try? detail?.decode(String.self, forKey: key)) }
        let original = address(.originUrl)
        let file = address(.fileUrl)
        let nestedOriginal = nested(.originUrl)
        let nestedFile = nested(.fileUrl)
        streamURL = address(.m3u8Url) ?? nested(.m3u8Url)
        embeddedStreamURL = [file, original, nestedFile, nestedOriginal].compactMap { $0 }
            .first { $0.pathExtension.lowercased() == "m3u8" }
        treeFileURLs = WebAddress.originalFiles([original, file, nestedOriginal, nestedFile])
        let length = (try? fields.decode(ServiceID.self, forKey: .length))?.value
        treeDuration = LandingResource.duration(length) ?? LandingResource.duration((try? detail?.decode(ServiceID.self, forKey: .length))?.value)
        mimeType = (try? fields.decode(String.self, forKey: .mimeType))?.nilIfBlank
            ?? (try? detail?.decode(String.self, forKey: .mimeType))
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentId, customName, isFolder, externalLinks, childrenSyncStatus, fileSize, netDiskInfo
        case sourceName = "name"
        case sourceID = "flowNetDiskId"
        case timestamp = "createTime"
        case coverImage, coverUrl, shortCover, videoCover, cover, previewUrl, m3u8Url, originUrl, fileUrl, mimeType, length
        case thumbnailURL, thumbnailUrl
        case coverURLValue = "coverURL"
    }
}

struct CloudDrivePage: Decodable {
    static let pageSize = 10
    private(set) var list: [CloudDriveNode]
    let total: Int

    @MainActor
    mutating func applyConfirmedSizes(_ sizes: ConfirmedCloudSizes, owner: ServiceID) {
        for index in list.indices where !list[index].isFolder && (list[index].fileSize ?? 0) <= 0 {
            if let bytes = sizes.size(for: list[index], owner: owner) {
                list[index].fileSize = bytes
            }
        }
    }

    init(from decoder: Decoder) throws {
        struct Page: Decodable { let list: [CloudDriveNode]; let total: ServiceID }
        let page = try Page(from: decoder)
        guard let count = Int(page.total.value), count >= 0 else { throw GlamoError.invalidResponse }
        list = page.list
        total = count
    }
}

@MainActor
final class ConfirmedCloudSizes {
    private struct Entry: Codable {
        let nodeID: Int64
        let flowID: String?
        let bytes: Int64
        var link: String? = nil
        var requiresSource: Bool? = nil
    }
    private let defaults: UserDefaults
    private var loadedOwner: ServiceID?
    private var entries: [Entry] = []
    private var pendingParents: [ServiceID: [Int64: Int64]] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ owner: ServiceID) -> String { "Ecloud.uploadSizes.v1." + owner.value }

    private func load(_ owner: ServiceID) {
        guard loadedOwner != owner else { return }
        loadedOwner = owner
        entries = defaults.data(forKey: key(owner)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func size(for node: CloudDriveNode, owner: ServiceID) -> Int64? {
        load(owner)
        guard let entry = entries.first(where: { $0.nodeID == node.id }), entry.bytes > 0 else { return nil }
        if let flowID = entry.flowID, let current = node.storageSourceID, current != flowID { return nil }
        if entry.requiresSource == true, entry.flowID != node.storageSourceID { return nil }
        if let link = entry.link, link != node.externalLinks?.nilIfBlank { return nil }
        return entry.bytes
    }

    func record(owner: ServiceID, id: Int64, parentID: Int64, flowID: String?, bytes: Int64) {
        pendingParents[owner, default: [:]][id] = parentID
        store([Entry(nodeID: id, flowID: flowID, bytes: bytes)], owner: owner)
    }

    func recordBindings(_ nodes: [CloudDriveNode], owner: ServiceID) {
        for node in nodes {
            pendingParents[owner, default: [:]][node.id] = node.parentId
        }
        rememberFiles(nodes, owner: owner)
    }

    func rememberFiles(_ nodes: [CloudDriveNode], owner: ServiceID) {
        let files = nodes.compactMap { node -> Entry? in
            guard !node.isFolder, let bytes = node.fileSize, bytes > 0 else { return nil }
            let link = node.externalLinks?.nilIfBlank
            guard link != nil || node.storageSourceID != nil else { return nil }
            return Entry(nodeID: node.id, flowID: node.storageSourceID, bytes: bytes, link: link, requiresSource: link == nil)
        }
        store(files, owner: owner)
    }

    private func store(_ files: [Entry], owner: ServiceID) {
        guard !files.isEmpty else { return }
        load(owner)
        let ids = Set(files.map(\.nodeID))
        entries.removeAll { ids.contains($0.nodeID) }
        entries.append(contentsOf: files)
        if entries.count > 512 {
            let excess = entries.count - 512
            let discard = Set(entries.lazy.filter { $0.link != nil }.prefix(excess).map(\.nodeID))
            entries.removeAll { discard.contains($0.nodeID) }
            if entries.count > 512 { entries.removeFirst(entries.count - 512) }
        }
        defaults.set(try? JSONEncoder().encode(entries), forKey: key(owner))
    }

    func pendingWrites(owner: ServiceID) -> [Int64: Int64] {
        pendingParents[owner] ?? [:]
    }

    func confirmListing(owner: ServiceID, listed: Set<Int64>) {
        pendingParents[owner] = pendingParents[owner]?.filter { !listed.contains($0.key) }
    }

    func clear(owner: ServiceID) {
        pendingParents[owner] = nil
        defaults.removeObject(forKey: key(owner))
        if loadedOwner == owner { entries.removeAll(); loadedOwner = nil }
    }

    func remove(owner: ServiceID, id: Int64) {
        pendingParents[owner] = pendingParents[owner]?.filter { $0.key != id && $0.value != id }
        load(owner)
        guard let index = entries.firstIndex(where: { $0.nodeID == id }) else { return }
        entries.remove(at: index)
        defaults.set(try? JSONEncoder().encode(entries), forKey: key(owner))
    }
}

struct CloudDriveServiceError: LocalizedError {
    let code: Int
    let message: String?

    var errorDescription: String? {
        message?.nilIfBlank ?? "The request could not be completed."
    }
}

extension APIClient {
    func findCloudNode(link: String?, id: Int64? = nil, parentID: Int64? = nil, owner: ServiceID) async throws -> CloudDriveNode? {
        guard link != nil || id != nil else { return nil }
        var page = 1
        while true {
            try Task.checkCancellation()
            let result = try await cloudDrivePage(parentID: parentID, keyword: link, page: page, owner: owner)
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            if let node = result.list.first(where: { (link == nil || $0.externalLinks == link) && (id == nil || $0.id == id) }) {
                return node
            }
            guard !result.list.isEmpty, page * CloudDrivePage.pageSize < result.total else { return nil }
            page += 1
        }
    }

    func ownedPreviewNode(_ node: CloudDriveNode, owner: ServiceID) async throws -> CloudDriveNode {
        var current = try await ownedCloudNode(node, owner: owner)
        for delay in [500, 1_000] {
            guard current.needsPreviewRefresh else { break }
            try await Task.sleep(for: .milliseconds(delay))
            current = try await ownedCloudNode(current, owner: owner)
        }
        if current.needsPreviewRefresh, !current.isUploadedMovie {
            throw GlamoError.service("This file isn’t ready to preview yet. Try again shortly.")
        }
        if current.isUploadedMovie, current.playbackURL == nil {
            throw GlamoError.service("This video isn’t ready to play yet. Try again shortly.")
        }
        return current
    }

    func ownedCloudNode(_ node: CloudDriveNode, owner: ServiceID, checkParent: Bool = false) async throws -> CloudDriveNode {
        let link = node.externalLinks?.nilIfBlank
        var match = try await findCloudNode(link: link, id: node.id, parentID: link == nil ? node.parentId : nil, owner: owner)
        if checkParent, match == nil, let link,
           let child = try await findCloudNode(link: nil, id: node.id, parentID: node.parentId, owner: owner),
           child.parentId == node.parentId, child.externalLinks.map(DriveCollection.linkID) == DriveCollection.linkID(link) {
            match = child
        }
        guard let current = match, !current.isFolder else {
            throw GlamoError.service("This file is no longer in your cloud drive.")
        }
        return current
    }
}
