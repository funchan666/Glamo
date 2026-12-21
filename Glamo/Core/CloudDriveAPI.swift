import Foundation
import UniformTypeIdentifiers

struct CloudDriveNode: Decodable, Hashable, Identifiable {
    let id: Int64
    let parentId: Int64
    let customName: String?
    let isFolder: Bool
    let externalLinks: String?
    let childrenSyncStatus: Int?
    let fileSize: Int64?

    private let sourceName: String?
    private let sourceID: ServiceID?
    private let coverImage: String?
    private let coverUrl: String?
    private let videoCover: String?
    private let cover: String?
    private let coverURLValue: String?
    private let shortCover: String?
    private let previewUrl: String?
    private let m3u8Url: String?
    private let fileUrl: String?
    private let originUrl: String?
    private let mimeType: String?
    private let timestamp: ServiceID?
    private(set) var flowDetail: DriveCollection? = nil

    var flowNetDiskId: String? { sourceID?.value }
    var createTime: String? { timestamp?.value }
    var name: String {
        if let customName = customName?.nilIfBlank { return customName }
        if let title = flowDetail?.title.nilIfBlank, title != L10n.text("Untitled clip") { return title }
        return sourceName?.nilIfBlank ?? L10n.text("Untitled clip")
    }
    var coverURL: URL? {
        [coverURLValue, coverUrl, coverImage, shortCover, videoCover, cover].lazy.compactMap(WebAddress.cover).first
            ?? flowDetail?.coverURL ?? WebAddress.cover(previewUrl) ?? flowDetail?.previewImageURL
    }
    var originalURL: URL? {
        [WebAddress.media(originUrl), WebAddress.media(fileUrl), flowDetail?.fileURL]
            .compactMap { $0 }.first { $0.pathExtension.lowercased() != "m3u8" }
    }
    private var fileType: UTType? {
        if let mimeType, let type = UTType(mimeType: mimeType), type != .data { return type }
        return UTType(filenameExtension: ((sourceName ?? name) as NSString).pathExtension)
    }
    var isAudio: Bool { fileType?.conforms(to: .audio) == true || flowDetail?.mediaKind == .audio }
    var documentURL: URL? {
        if isAudio, let stream = WebAddress.media(m3u8Url) { return stream }
        return originalURL ?? flowDetail?.previewFileURL ?? WebAddress.media(previewUrl)
    }
    var photoURL: URL? {
        if let detail = flowDetail, detail.isImage { return detail.previewImageURL }
        guard fileType?.conforms(to: .image) == true else { return nil }
        return WebAddress.media(previewUrl) ?? originalURL
    }
    var playbackURL: URL? {
        guard !isAudio else { return nil }
        if let source = WebAddress.media(m3u8Url) ?? flowDetail?.clip?.playbackURL { return source }
        if let stream = [fileUrl, originUrl].compactMap(WebAddress.media).first(where: { $0.pathExtension.lowercased() == "m3u8" }) {
            return stream
        }
        return fileType?.conforms(to: .movie) == true ? originalURL : nil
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
        childrenSyncStatus = try integer(.childrenSyncStatus).flatMap { Int(exactly: $0) }
        fileSize = try integer(.fileSize)
        sourceName = try fields.decodeIfPresent(String.self, forKey: .sourceName)
        sourceID = try fields.decodeIfPresent(ServiceID.self, forKey: .sourceID)
        timestamp = try fields.decodeIfPresent(ServiceID.self, forKey: .timestamp)
        coverImage = try? fields.decode(String.self, forKey: .coverImage)
        coverUrl = try? fields.decode(String.self, forKey: .coverUrl)
        coverURLValue = try? fields.decode(String.self, forKey: .coverURLValue)
        videoCover = try? fields.decode(String.self, forKey: .videoCover)
        cover = try? fields.decode(String.self, forKey: .cover)
        shortCover = try? fields.decode(String.self, forKey: .shortCover)
        previewUrl = try? fields.decode(String.self, forKey: .previewUrl)
        m3u8Url = try? fields.decode(String.self, forKey: .m3u8Url)
        fileUrl = try? fields.decode(String.self, forKey: .fileUrl)
        originUrl = try? fields.decode(String.self, forKey: .originUrl)
        mimeType = try? fields.decode(String.self, forKey: .mimeType)
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentId, customName, isFolder, externalLinks, childrenSyncStatus, fileSize
        case sourceName = "name"
        case sourceID = "flowNetDiskId"
        case timestamp = "createTime"
        case coverImage, coverUrl, shortCover, videoCover, cover, previewUrl, m3u8Url, originUrl, fileUrl, mimeType
        case coverURLValue = "coverURL"
    }
}

struct CloudDrivePage: Decodable {
    static let pageSize = 10
    let list: [CloudDriveNode]
    let total: Int

    init(from decoder: Decoder) throws {
        struct Page: Decodable { let list: [CloudDriveNode]; let total: ServiceID }
        let page = try Page(from: decoder)
        guard let count = Int(page.total.value), count >= 0 else { throw GlamoError.invalidResponse }
        list = page.list
        total = count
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
    // The server searches across names and short links. A fuzzy match alone
    // doesn't establish that a guest saved the requested resource.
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

    func ownedCloudNode(_ node: CloudDriveNode, owner: ServiceID) async throws -> CloudDriveNode {
        let link = node.externalLinks?.nilIfBlank
        guard let current = try await findCloudNode(link: link, id: node.id, parentID: link == nil ? node.parentId : nil, owner: owner),
              !current.isFolder else {
            throw GlamoError.service("This file is no longer in your cloud drive.")
        }
        return current
    }
}
