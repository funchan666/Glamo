import Foundation
import Combine
import UniformTypeIdentifiers
import CryptoKit

@MainActor
final class ShareSafety: ObservableObject {
    static let contact = "LinnenSteenland6370@outlook.com"
    @Published private(set) var blocked = Set<String>()
    @Published private(set) var blockCount = 0
    private var owner: ServiceID?
    private func key(_ owner: ServiceID) -> String { "Ecloud.blockedShares.v1." + owner.value }

    func configure(_ user: ServiceID?) {
        guard owner != user else { return }
        owner = user
        reloadBlocks()
    }

    func reloadBlocks() {
        blockCount = owner.map { UserDefaults.standard.integer(forKey: key($0) + ".count") } ?? 0
        blocked = owner.map { Set(UserDefaults.standard.stringArray(forKey: key($0)) ?? []) } ?? []
    }

    func reset() {
        if let owner {
            UserDefaults.standard.removeObject(forKey: key(owner))
            UserDefaults.standard.removeObject(forKey: key(owner) + ".count")
        }
        blockCount = 0
        blocked.removeAll()
    }

    private func token(_ reference: String) -> String {
        Data(SHA256.hash(data: Data(DriveCollection.linkID(reference).utf8))).base64EncodedString()
    }

    func block(_ item: DriveCollection, channel: String? = nil) {
        saveBlock(item, channel: channel)
        reloadBlocks()
    }

    func saveBlock(_ item: DriveCollection, channel: String? = nil) {
        guard let owner else { return }
        let links = [item.id, item.externalLinks, item.openingLink, channel].compactMap { $0?.nilIfBlank }
        let saved = Set(UserDefaults.standard.stringArray(forKey: key(owner)) ?? [])
        let updated = saved.union(links.map { token($0) })
        guard updated != saved else { return }
        UserDefaults.standard.set(Array(updated), forKey: key(owner))
        let countKey = key(owner) + ".count"
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: countKey) + 1, forKey: countKey)
    }

    func isBlocked(_ reference: String?) -> Bool {
        guard !blocked.isEmpty, let reference = reference?.nilIfBlank else { return false }
        return blocked.contains(token(reference))
    }

    func allows(_ item: DriveCollection) -> Bool {
        Self.allowsName(item.title) && !isBlocked(item.id) && !isBlocked(item.externalLinks)
            && !isBlocked(item.openingLink) && !isBlocked(item.shareChannel)
    }

    func allowsClip(_ clip: LessonClip) -> Bool {
        Self.allowsName(clip.title) && !isBlocked(clip.id) && !isBlocked(clip.shortLink) && !isBlocked(clip.channel)
    }

    static func allowsName(_ name: String) -> Bool {
        let normalized = name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                      locale: Locale(identifier: "en_US_POSIX"))
        let suffix = (normalized as NSString).pathExtension
        if ["mobileconfig", "exe", "scr", "bat", "cmd", "vbs", "ps1", "apk", "ipa"].contains(suffix) { return false }
        let words = normalized.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        return !["childporn", "revengeporn", "rapeclip", "gorevideo", "nudesleak", "pornografiainfantil",
                 "pornografianak", "色情视频", "未成年色情", "児童ポルノ", "아동포르노",
                 "اباحيةالاطفال"].contains(where: { words.contains($0) })
    }
}

enum LandingValue: Decodable {
    case text(String), number(Double), flag(Bool), object([String: LandingValue]), array([LandingValue]), null
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() { self = .null }
        else if let value = try? box.decode(Bool.self) { self = .flag(value) }
        else if let value = try? box.decode(String.self) { self = .text(value) }
        else if let value = try? box.decode(Int64.self) { self = .text(String(value)) }
        else if let value = try? box.decode(Double.self) { self = .number(value) }
        else if let value = try? box.decode([String: Self].self) { self = .object(value) }
        else { self = .array(try box.decode([Self].self)) }
    }
    var text: String {
        switch self {
        case .text(let value): value.trimmingCharacters(in: .whitespacesAndNewlines)
        case .number(let value): value.isFinite && value.rounded() == value && abs(value) < Double(Int64.max) ? String(Int64(value)) : String(value)
        default: ""
        }
    }
    var object: [String: Self] { if case .object(let value) = self { return value }; return [:] }
    var flag: Bool? {
        if case .flag(let value) = self { return value }
        switch text {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }
}

struct DriveCollection: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let coverURL: URL?
    let isFolder: Bool
    let clip: LessonClip?
    var sort: String = "1"
    var addedAt: Date? = nil
    var externalLinks: String?
    enum MediaKind: String, Codable { case image, video, audio }
    var mediaKind: MediaKind?
    var previewImageURL: URL?
    var fileURL: URL?
    var alternateFileURL: URL? = nil
    var downloadPlaylist: URL? = nil
    var byteCount: Int64?
    var openingLink: String? = nil
    var previewFileURL: URL? = nil
    var shareChannel: String? = nil
    var sharer: String? = nil
    var sourceTitle: String {
        sharer.map { L10n.format("Shared by %@", [$0]) } ?? L10n.text("Shared files")
    }
    var documentURL: URL? { fileURL ?? previewFileURL }

    var isImage: Bool { mediaKind == .image }
    var isSharedVideo: Bool { !isFolder && (mediaKind == .video || (mediaKind == nil && clip != nil)) }
    var listingLink: String { openingLink?.nilIfBlank ?? externalLinks?.nilIfBlank ?? id }

    static func linkID(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: #"\]\([^)]+\)"#, options: .regularExpression) {
            value = String(value[range].dropFirst(2).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let url = URLComponents(string: value) {
            if let nested = url.queryItems?.first(where: { $0.name.lowercased() == "link" })?.value?.nilIfBlank {
                return nested
            }
            if let segment = url.path.split(separator: "/").last { return String(segment) }
        }
        return value
    }
    static func incomingLinks(_ url: URL) -> [String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let names = ["url", "shortlink", "link", "externallinks", "code"]
        let links = (components.queryItems ?? []).compactMap { item -> String? in
            guard names.contains(item.name.lowercased()), let raw = item.value?.nilIfBlank else { return nil }
            return linkID(raw).nilIfBlank
        }
        if !links.isEmpty { return links }
        if let segment = components.path.split(separator: "/").last { return [String(segment)] }
        return components.host?.nilIfBlank.map { [$0] } ?? []
    }

}

struct LandingResource: Decodable {
    let fields: [String: LandingValue]
    init(from decoder: Decoder) throws { fields = try decoder.singleValueContainer().decode([String: LandingValue].self) }

    var coverURL: URL? {
        for source in [fields["netDiskInfo"]?.object, fields, fields["extraInfo"]?.object, fields["advertisementInfo"]?.object] {
            guard let source else { continue }
            for key in ["coverURL", "coverUrl", "coverImage", "shortCover", "videoCover", "cover", "thumbnailUrl"] {
                if let url = WebAddress.cover(source[key]?.text) { return url }
            }
        }
        return nil
    }

    var shortLinkAliases: [String] {
        let disk = fields["netDiskInfo"]?.object ?? fields
        let advertisement = fields["advertisementInfo"]?.object ?? [:]
        var seen = Set<String>()
        let names = ["landingPage", "shortLink", "shortlink", "externalLinks", "flow_virtual_net_disk"]
        var explicit: [String] = []
        for name in names {
            for source in [disk, fields, advertisement] {
                if let raw = source[name]?.text, let value = DriveCollection.linkID(raw).nilIfBlank,
                   seen.insert(value).inserted { explicit.append(value) }
            }
        }
        if !explicit.isEmpty { return explicit }

        let extra = fields["extraInfo"]?.object ?? [:]
        guard disk["isFolder"]?.flag == true, let raw = extra["externalLinks"]?.text,
              let link = DriveCollection.linkID(raw).nilIfBlank else { return [] }
        return [link]
    }

    private var bindingLinks: (source: String?, landing: String?) {
        let disk = fields["netDiskInfo"]?.object ?? fields
        let virtual = disk["flow_virtual_net_disk"]?.text.nilIfBlank ?? fields["flow_virtual_net_disk"]?.text.nilIfBlank
        let landing = disk["landingPage"]?.text.nilIfBlank ?? fields["landingPage"]?.text.nilIfBlank
        return ((virtual ?? landing).map(DriveCollection.linkID)?.nilIfBlank, landing.map(DriveCollection.linkID)?.nilIfBlank)
    }

    private var listedBytes: Int64? {
        let nested = fields["netDiskInfo"]?.object["fileSize"]?.text.cloudFileBytes
        if let nested, nested > 0 { return nested }
        return fields["fileSize"]?.text.cloudFileBytes ?? nested
    }

    struct StorageFile {
        let sourceID: String?
        let link: String?
        let bytes: Int64?
    }

    var storageFile: StorageFile? {
        let disk = fields["netDiskInfo"]?.object ?? fields
        guard (disk["isFolder"]?.flag ?? fields["isFolder"]?.flag) == false else { return nil }
        let id = disk["id"]?.text.nilIfBlank
        return StorageFile(sourceID: id == "0" ? nil : id, link: bindingLinks.source ?? shortLinkAliases.first,
                           bytes: listedBytes.flatMap { $0 > 0 ? $0 : nil })
    }

    var listedFile: (link: String, bytes: Int64)? {
        guard let file = storageFile, let link = file.link, let bytes = file.bytes else { return nil }
        return (link, bytes)
    }

    func collection(id requestedID: String? = nil, inheritedSort: String? = nil,
                    inheritedChannel: String? = nil, searchHit: Bool = false) -> DriveCollection? {
        let disk = fields["netDiskInfo"]?.object ?? fields
        let extra = fields["extraInfo"]?.object ?? [:]
        guard let folder = disk["isFolder"]?.flag ?? fields["isFolder"]?.flag ?? (searchHit ? false : nil) else { return nil }
        let link = shortLinkAliases.first ?? ""
        let rawID = disk["id"]?.text.nilIfBlank ?? disk["videoId"]?.text.nilIfBlank ?? link
        let id = requestedID ?? ((fields["netDiskInfo"] != nil || folder) && !link.isEmpty ? link : rawID)
        guard !id.isEmpty else { return nil }
        let resourceName = disk["name"]?.text.nilIfBlank ?? disk["videoName"]?.text.nilIfBlank
        let sharedName = fields["folderName"]?.text.nilIfBlank ?? extra["channelName"]?.text.nilIfBlank
        let name = (folder && resourceName == "ROOT" ? sharedName ?? resourceName : resourceName ?? sharedName)
            ?? L10n.text("Untitled clip")
        let cover = coverURL
        let links = bindingLinks
        let sourceLink = links.source ?? link.nilIfBlank ?? requestedID?.nilIfBlank
        let openingLink = links.landing ?? link.nilIfBlank ?? requestedID
        let outerFile = WebAddress.media(fields["fileUrl"]?.text)
        let outerOriginal = WebAddress.media(fields["originUrl"]?.text)
        let file = WebAddress.media(disk["fileUrl"]?.text) ?? outerFile
        let original = WebAddress.media(disk["originUrl"]?.text) ?? outerOriginal
        let originals = WebAddress.originalFiles([original, file, outerOriginal, outerFile])
        let stream = WebAddress.media(disk["m3u8Url"]?.text) ?? WebAddress.media(fields["m3u8Url"]?.text)
        let playlist = WebAddress.downloadPlaylist([original, file, outerOriginal, outerFile, stream])
        let preview = WebAddress.media(disk["previewUrl"]?.text)
        let bytes = listedBytes
        let movie = ["1", "2", "4"].contains(disk["videoType"]?.text ?? "") || disk["videoId"] != nil
        let kind = Self.mediaKind(mime: disk["mimeType"]?.text ?? fields["mimeType"]?.text, name: name,
                                  file: file ?? original, stream: stream ?? playlist, preview: preview) ?? (movie ? .video : nil)
        let thumbnail = cover ?? WebAddress.cover(disk["previewUrl"]?.text) ?? (kind == .image ? file ?? original : nil)
        let channel = extra["externalLinks"]?.text.nilIfBlank
            ?? fields["advertisementInfo"]?.object["externalLinks"]?.text.nilIfBlank
            ?? inheritedChannel
        var clip: LessonClip?
        if !folder, kind == .video, let source = stream ?? file ?? original ?? preview {
            clip = LessonClip(id: id, title: name, playbackURL: source, coverURL: thumbnail,
                              shortLink: sourceLink, channel: channel ?? "",
                              duration: Self.duration(disk["length"]?.text), originalURL: original ?? file,
                              byteCount: bytes)
        }
        return DriveCollection(id: id, title: name, coverURL: thumbnail, isFolder: folder, clip: clip,
                               sort: inheritedSort ?? extra["sortOrder"]?.text.nilIfBlank ?? "1",
                               addedAt: Self.creationDate(disk["createTime"]?.text),
                               externalLinks: sourceLink, mediaKind: kind,
                               previewImageURL: kind == .image ? preview ?? file ?? original : nil,
                               fileURL: originals.first, alternateFileURL: originals.dropFirst().first,
                               downloadPlaylist: folder ? nil : playlist,
                               byteCount: bytes, openingLink: openingLink, previewFileURL: preview, shareChannel: channel,
                               sharer: fields["shareUserName"]?.text.nilIfBlank ?? fields["sharerName"]?.text.nilIfBlank ?? extra["channelName"]?.text.nilIfBlank)
    }

    private static func mediaKind(mime: String?, name: String, file: URL?, stream: URL?, preview: URL?) -> DriveCollection.MediaKind? {
        let mime = mime?.lowercased().components(separatedBy: ";").first ?? ""
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("audio/") { return .audio }
        if mime.hasPrefix("video/") || mime.contains("mpegurl") { return .video }
        guard mime.isEmpty || mime == "application/octet-stream" else { return nil }
        if stream != nil { return .video }
        for ext in [(name as NSString).pathExtension, file?.pathExtension, preview?.pathExtension] {
            guard let ext = ext?.nilIfBlank, let type = UTType(filenameExtension: ext), !type.isDynamic else { continue }
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .audio) { return .audio }
            if type.conforms(to: .movie) { return .video }
            return nil
        }
        return nil
    }

    static func duration(_ value: String?) -> Double? {
        guard let value else { return nil }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for (index, part) in parts.enumerated() {
            guard let amount = Double(part), amount.isFinite, amount >= 0,
                  index == 0 || amount < 60 else { return nil }
            seconds = seconds * 60 + amount
        }
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    static func creationDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        if let value = Double(raw), value.isFinite, value > 0 {
            return Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1000 : value)
        }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let date = iso.date(from: raw) { return date }
        let wallTime = raw.replacingOccurrences(of: " ", with: "T") + "+08:00"
        if let date = iso.date(from: wallTime) { return date }
        iso.formatOptions.remove(.withFractionalSeconds)
        return iso.date(from: wallTime)
    }
}

struct LandingResourcePage: Decodable {
    static let pageSize = 100
    let list: [LandingResource]
    let total: ServiceID?

    func hasMore(after page: Int) -> Bool {
        guard !list.isEmpty else { return false }
        guard let count = total.flatMap({ Int($0.value) }) else { return list.count >= Self.pageSize }
        return page * Self.pageSize < count
    }
}

private enum FolderSizeWork: Sendable {
    case folder(link: String, ancestors: Set<String>)
    case files(links: [String])
}

private struct FolderSizePart: Sendable {
    let bytes: Int64
    let children: [FolderSizeWork]
}

extension APIClient {
    func folderBytes(link: String, owner: ServiceID) async throws -> Int64 {
        try await withThrowingTaskGroup(of: FolderSizePart.self) { group in
            var pending: [FolderSizeWork] = [.folder(link: link, ancestors: [])]
            var running = 0
            var total: Int64 = 0
            while true {
                try Task.checkCancellation()
                while running < 2, let work = pending.popLast() {
                    group.addTask { try await self.measureFolderPart(work, owner: owner) }
                    running += 1
                }
                guard let result = try await group.next() else { return total }
                running -= 1
                let (updatedTotal, overflow) = total.addingReportingOverflow(result.bytes)
                guard !overflow else { throw CloudSpaceError.unavailable }
                total = updatedTotal
                pending.append(contentsOf: result.children)
            }
        }
    }

    private func measureFolderPart(_ work: FolderSizeWork, owner: ServiceID) async throws -> FolderSizePart {
        switch work {
        case .folder(let link, let ancestors):
            return try await measureFolderContents(link: link, owner: owner, ancestors: ancestors)
        case .files(let links):
            let details = try await cloudResourceDetails(links: links, owner: owner)
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            var size: Int64 = 0
            for link in links {
                guard let file = details[link], !file.isFolder, let bytes = file.byteCount, bytes > 0 else {
                    throw CloudSpaceError.unavailable
                }
                let (newSize, overflow) = size.addingReportingOverflow(bytes)
                guard !overflow else { throw CloudSpaceError.unavailable }
                size = newSize
            }
            return FolderSizePart(bytes: size, children: [])
        }
    }

    private func measureFolderContents(link: String, owner: ServiceID, ancestors: Set<String>) async throws -> FolderSizePart {
        guard !ancestors.contains(link) else { throw CloudSpaceError.unavailable }
        let path = ancestors.union([link])
        var size: Int64 = 0
        var children: [FolderSizeWork] = []
        var seen = Set<String>()
        var page = 1
        var expected: Int?
        while true {
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            let result = try await collectionPage(link: link, page: page)
            var fileLinks: [String] = []
            for entry in result.list {
                guard let child = entry.collection(), seen.insert(child.id).inserted else {
                    throw CloudSpaceError.unavailable
                }
                if let known = child.byteCount, known > 0 {
                    let (newSize, overflow) = size.addingReportingOverflow(known)
                    guard !overflow else { throw CloudSpaceError.unavailable }
                    size = newSize
                } else if let childLink = child.externalLinks {
                    if child.isFolder { children.append(.folder(link: child.listingLink, ancestors: path)) }
                    else { fileLinks.append(childLink) }
                } else { throw CloudSpaceError.unavailable }
            }
            if !fileLinks.isEmpty { children.append(.files(links: fileLinks)) }
            if let total = result.total {
                guard let reported = Int(total.value), reported >= 0,
                      expected == nil || expected == reported else { throw CloudSpaceError.unavailable }
                expected = reported
            }
            if let expected {
                if seen.count == expected { break }
                guard seen.count < expected, !result.list.isEmpty else { throw CloudSpaceError.unavailable }
            } else if result.list.isEmpty { break }
            page += 1
        }
        return FolderSizePart(bytes: size, children: children)
    }
}

@MainActor
extension CloudSpaceStore {
    func requireUnlocked(_ node: CloudDriveNode) throws {
        switch isLocked(node) {
        case .some(false): return
        case .some(true): throw GlamoError.service("This item is locked. Free up cloud space to unlock it.")
        case nil: throw CloudSpaceError.unavailable
        }
    }

    func accessibleSharedNode(link: String, owner: ServiceID, api: APIClient) async throws -> CloudDriveNode? {
        let preferred = try await resolveNode(forLink: link, api: api, owner: owner)
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        let preferredID = preferred?.id
        var current = try await api.findCloudNode(link: link, id: preferredID, owner: owner)
        if current == nil, preferredID != nil {
            current = try await api.findCloudNode(link: link, owner: owner)
        }
        guard let node = current else { return nil }
        if isLocked(node) == nil { try await refresh(api: api, owner: owner, force: true) }
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        try requireUnlocked(node)
        return node
    }
}

@MainActor
final class DriveCollectionStore: ObservableObject {
    @Published private(set) var items: [DriveCollection] = []
    @Published private(set) var loading = false
    @Published private(set) var hasMore = true
    @Published var error: String?
    private(set) var page = 1
    private var generation = UUID()
    func load(_ collection: DriveCollection, api: APIClient, refresh: Bool = false) async {
        if refresh { generation = UUID(); page = 1; hasMore = true; loading = false }
        guard hasMore, !loading else { return }
        let token = generation
        let requestedPage = page
        loading = true; error = nil
        defer { if token == generation { loading = false } }
        do {
            let response = try await api.collectionPage(link: collection.listingLink, page: requestedPage, sort: collection.sort)
            try Task.checkCancellation()
            guard token == generation else { return }
            var seen = Set(requestedPage == 1 ? [] : items.map(\.id))
            let parsed = response.list.compactMap {
                $0.collection(inheritedSort: collection.sort, inheritedChannel: collection.shareChannel ?? collection.listingLink)
            }
                .filter { seen.insert($0.id).inserted }
            if requestedPage == 1 {
                items = parsed.sorted { a, b in
                    if a.isFolder != b.isFolder { return a.isFolder }
                    if collection.sort == "2" { return (a.addedAt ?? .distantPast) > (b.addedAt ?? .distantPast) }
                    if collection.sort == "3" { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
                    return false
                }
            } else {
                items += parsed
            }
            hasMore = response.hasMore(after: requestedPage)
            page += 1
        } catch is CancellationError { }
        catch { if token == generation { self.error = error.localizedDescription } }
    }
}

@MainActor
extension LibraryStore {
    func refreshPackageCollections(_ links: [String], api: APIClient) async {
        let request = UUID()
        packageCollectionRequest = request
        let owner = api.session?.userId.value
        do {
            let items = try await api.packageCollections(links: links)
            try Task.checkCancellation()
            guard api.session?.userId.value == owner, packageCollectionRequest == request else { return }
            try updateLibrary { $0.packageCollections = items }
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }
}
