import Foundation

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
    private let m3u8Url: String?
    private let timestamp: ServiceID?
    private(set) var flowDetail: DriveCollection? = nil

    var flowNetDiskId: String? { sourceID?.value }
    var createTime: String? { timestamp?.value }
    var name: String {
        if let customName = customName?.nilIfBlank { return customName }
        if let title = flowDetail?.title.nilIfBlank, title != L10n.text("Untitled clip") { return title }
        return sourceName?.nilIfBlank ?? L10n.text("Untitled clip")
    }
    var coverURL: URL? { WebAddress.media(coverImage) ?? flowDetail?.coverURL ?? flowDetail?.previewImageURL }
    var playbackURL: URL? { WebAddress.media(m3u8Url) ?? flowDetail?.clip?.playbackURL }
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

    private enum CodingKeys: String, CodingKey {
        case id, parentId, customName, isFolder, externalLinks, childrenSyncStatus, fileSize
        case sourceName = "name"
        case sourceID = "flowNetDiskId"
        case timestamp = "createTime"
        case coverImage, m3u8Url
    }
}

struct CloudDrivePage: Decodable {
    static let pageSize = 10
    let list: [CloudDriveNode]
    let total: Int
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
