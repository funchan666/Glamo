import Foundation
import Combine
import Security
import UIKit
import OSLog

private struct CloudResponseStatus: Decodable {
    let code: Int
    let msg: String?
    let reason: String?
}

private enum CloudRequestScope {
    case upload(ServiceID)
    case drive(ServiceID)

    var owner: ServiceID {
        switch self {
        case .upload(let owner), .drive(let owner): return owner
        }
    }
}

struct GlamoConfiguration {
    let apiBaseURL: URL?
    var uploadBaseURL: URL? = nil
    let bundleID: String
    let servicePackageName: String
    let version: String
    let privacyURL: URL?
    let termsURL: URL?
    let websiteURL: URL?
    // getV2 `name`: the registered application name, case preserved.
    static let applicationName = "Ecloud"
    static let appNamespace = Bundle.main.bundleIdentifier ?? applicationName
    static var current: Self {
        let bundle = Bundle.main
        let host = (bundle.object(forInfoDictionaryKey: "GlamoAPIHost") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = host.isEmpty || host.contains("$(") ? nil : URL(string: "https://" + host)
        let uploadHost = (bundle.object(forInfoDictionaryKey: "GlamoUploadHost") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let upload = uploadHost.isEmpty || uploadHost.contains("$(") ? base : URL(string: "https://" + uploadHost)
        return Self(apiBaseURL: base, uploadBaseURL: upload, bundleID: bundle.bundleIdentifier ?? "",
                    servicePackageName: (bundle.object(forInfoDictionaryKey: "GlamoServicePackageName") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.0",
                    privacyURL: WebAddress.media(bundle.object(forInfoDictionaryKey: "GlamoPrivacyURL") as? String),
                    termsURL: WebAddress.media(bundle.object(forInfoDictionaryKey: "GlamoTermsURL") as? String),
                    websiteURL: WebAddress.media(bundle.object(forInfoDictionaryKey: "GlamoWebsiteURL") as? String))
    }
    var isReady: Bool {
        apiBaseURL?.host != nil && !bundleID.isEmpty && !bundleID.contains("unconfigured")
            && !servicePackageName.isEmpty && !servicePackageName.contains("$(")
    }
}


enum SecureStorage {
    private static let service = "Glamo.Session"
    static func read(_ key: String) throws -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw GlamoError.storage }
        return data
    }
    static func write(_ data: Data, key: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw GlamoError.storage }
        } else if status != errSecSuccess { throw GlamoError.storage }
        guard try read(key) == data else { throw GlamoError.storage }
    }
    static func remove(_ key: String) throws {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GlamoError.storage }
    }
}

enum InstallationIdentity {
    static func prepare() throws {
        let files = FileManager.default
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        var marker = support.appendingPathComponent("GlamoInstallation")
        let existing = try? String(contentsOf: marker, encoding: .utf8)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "Ecloud.introComplete") == nil {
            let legacy = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("GlamoMedia")
            defaults.set(existing == "ready" || files.fileExists(atPath: legacy.path), forKey: "Ecloud.introComplete")
        }
        if existing == "ready" { return }
        // Older versions always created this sandbox directory. Preserve their UUID on
        // upgrade; an uninstall removes it. Keychain alone is not evidence of an install.
        let legacyLibrary = files.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlamoMedia", isDirectory: true)
        if existing == "reset" || !files.fileExists(atPath: legacyLibrary.path) {
            // Persist reset intent before touching Keychain so an interrupted reset
            // cannot be mistaken for a legacy upgrade on the next launch.
            try Data("reset".utf8).write(to: marker, options: .atomic)
            try SecureStorage.remove("visitor")
            try SecureStorage.remove("installation")
        }
        // Purchase ledgers deliberately survive: unpaid/undelivered orders retain owners.
        try Data("ready".utf8).write(to: marker, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try marker.setResourceValues(values)
    }
}

@MainActor
final class APIClient: ObservableObject {
    private let diagnostics = Logger(subsystem: GlamoConfiguration.appNamespace, category: "API")
    let emailAccount = EmailAccount()
    let uploadSizes = ConfirmedUploadSizes()
    @Published private(set) var session: VisitorSession? {
        didSet { emailAccount.configure(owner: session?.userId) }
    }
    @Published private(set) var cloudDriveRevision: UInt = 0
    let configuration: GlamoConfiguration
    private let transport: URLSession
    private var loginTask: Task<VisitorSession, Error>?
    private var sessionGeneration = UUID()
    private var storageFailure: Error?
    private struct CloudDetailKey: Hashable {
        let owner: ServiceID
        let link: String
    }
    private struct CloudSizeKey: Hashable {
        let resource: CloudDetailKey
        let isFolder: Bool
    }
    private var cloudDetails: [CloudDetailKey: (item: DriveCollection, expires: ContinuousClock.Instant)] = [:]
    private var cloudBatchDetails: [CloudDetailKey: (item: DriveCollection, expires: ContinuousClock.Instant)] = [:]
    private var cloudDetailRequests: [CloudDetailKey: Task<DriveCollection, Error>] = [:]
    private var cloudSizes: [CloudSizeKey: (bytes: Int64, expires: ContinuousClock.Instant)] = [:]
    private var cloudSizeRequests: [CloudSizeKey: Task<Int64, Error>] = [:]

    init(configuration: GlamoConfiguration = .current) {
        self.configuration = configuration
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        transport = URLSession(configuration: config)
        do {
            try InstallationIdentity.prepare()
            // A persisted token is not a completed login for this process. Every cold
            // start authenticates again with the existing installation UUID. Keep the
            // stored credentials and purchase ledger intact for recovery ownership.
        } catch {
            session = nil
            storageFailure = error
        }
    }

    // Once per process after success; concurrent startup/retry callers share loginTask.
    // Background returns and view/layout changes reuse this process's live session.
    func prepareVisitor() async throws {
        guard session == nil else { return }
        _ = try await signIn()
    }

    @discardableResult func signIn() async throws -> VisitorSession {
        guard configuration.isReady else { throw GlamoError.configuration }
        if let storageFailure { throw storageFailure }
        if let loginTask { return try await loginTask.value }
        let generation = sessionGeneration
        let task = Task<VisitorSession, Error> { [self] in
            let device: String
            if let stored = try SecureStorage.read("installation"), let saved = String(data: stored, encoding: .utf8), !saved.isEmpty {
                device = saved
            } else {
                device = UUID().uuidString
                try SecureStorage.write(Data(device.utf8), key: "installation")
            }
            let publicIPv4 = try await loginPublicIPv4()
            try Task.checkCancellation()
            let body = try JSONSerialization.data(withJSONObject: ["deviceCode": device, "source": configuration.servicePackageName, "uniqueId": publicIPv4])
            // Diagnose the wire payload without logging the IP, UUID or credentials.
            diagnostics.debug("Guest login payload: uniqueId IPv4 present \(!publicIPv4.isEmpty)")
            let result: VisitorSession = try await perform("/app-api/member/auth/app_tourist_login", method: "POST", body: body, authenticated: false)
            guard !result.accessToken.isEmpty, !result.userId.value.isEmpty else { throw GlamoError.invalidResponse }
            try Task.checkCancellation()
            guard generation == sessionGeneration else { throw CancellationError() }
            try SecureStorage.write(JSONEncoder().encode(result), key: "visitor")
            session = result
            return result
        }
        loginTask = task
        defer { if generation == sessionGeneration { loginTask = nil } }
        return try await task.value
    }

    // Only a server-confirmed recovery may replace a visitor. Preserve the old
    // session until the replacement credential is safely stored.
    func restoreVisitor(_ recovered: VisitorSession, replacing owner: ServiceID) throws {
        guard session?.userId == owner, recovered.userId.value.nilIfBlank != nil,
              recovered.accessToken.nilIfBlank != nil else { throw GlamoError.unauthorized }
        try SecureStorage.write(JSONEncoder().encode(recovered), key: "visitor")
        sessionGeneration = UUID()
        loginTask?.cancel()
        loginTask = nil
        cloudDetailRequests.values.forEach { $0.cancel() }
        cloudSizeRequests.values.forEach { $0.cancel() }
        cloudDetailRequests.removeAll()
        cloudSizeRequests.removeAll()
        cloudDetails.removeAll()
        cloudBatchDetails.removeAll()
        cloudSizes.removeAll()
        session = recovered
        cloudDriveRevision &+= 1
    }

    private func loginPublicIPv4() async throws -> String {
        // These public services receive no account credentials or installation ID.
        // A fresh, uncached lookup follows the current connection on each login.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 2
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let lookup = URLSession(configuration: config)
        defer { lookup.invalidateAndCancel() }
        // Race independent providers: a slow primary must not add its timeout
        // to the fallback. Only a valid response wins; cancel the other request.
        return try await withThrowingTaskGroup(of: String.self) { group in
            for address in ["https://ipv4.icanhazip.com", "https://api.ipify.org/"] {
                group.addTask { try await Self.readPublicIPv4(address, using: lookup) }
            }
            for try await candidate in group where !candidate.isEmpty {
                group.cancelAll()
                return candidate
            }
            try Task.checkCancellation()
            return "" // Both failed; the login contract permits an empty value.
        }
    }

    private nonisolated static func readPublicIPv4(_ address: String, using lookup: URLSession) async throws -> String {
        guard let url = URL(string: address) else { return "" }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "GET"
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await lookup.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= 64, let text = String(data: data, encoding: .utf8) else { return "" }
            let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let octets = candidate.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4, octets.allSatisfy({ octet in
                !octet.isEmpty && octet.utf8.allSatisfy { (48...57).contains($0) } && UInt8(octet) != nil
            }) else { return "" }
            return candidate
        } catch {
            try Task.checkCancellation()
            return ""
        }
    }

    func releaseConfiguration() async throws -> ReleaseConfiguration {
        guard let session else { throw GlamoError.unauthorized }
        return try await perform("/app-api/ecloud/release-package/getV2", query: [
            "platform": "IOS", "name": GlamoConfiguration.applicationName, "version": configuration.version,
            "lang": AppLanguage.current.rawValue, "userId": session.userId.value,
            "time": TimeZone.current.identifier
        ], scope: .drive(session.userId))
    }
    func feed(query: String, feedID: String?, cursor: String?) async throws -> LessonFeedPage {
        guard let session else { throw GlamoError.unauthorized }
        var queryItems = ["userId": session.userId.value, "packageName": configuration.servicePackageName, "pageSize": "10"]
        if let feedID = feedID?.nilIfBlank { queryItems["feedId"] = feedID }
        if let cursor = cursor?.nilIfBlank { queryItems["cursor"] = cursor }
        queryItems["query"] = query
        return try await perform("/app-api/ecloud/search-check", query: queryItems,
                                 emptyDataValue: LessonFeedPage.empty, scope: .drive(session.userId))
    }

    func packageCollections(links raw: [String]) async throws -> [DriveCollection] {
        var seen = Set<String>()
        let links = raw.map(DriveCollection.linkID).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !links.isEmpty else { return [] }
        let entries = try await landingResources(links: links)
        let byID = Dictionary(entries.compactMap { entry -> (String, DriveCollection)? in
            guard let item = entry.collection(), seen.contains(item.id) else { return nil }
            return (item.id, item)
        }, uniquingKeysWith: { first, _ in first })
        return links.compactMap { byID[$0] }
    }

    private func landingResources(links: [String], owner: ServiceID? = nil) async throws -> [LandingResource] {
        let body = try JSONSerialization.data(withJSONObject: links.map {
            ["externalLinks": $0, "packageName": configuration.servicePackageName]
        })
        return try await perform("/app-api/ecloud/land-page/info_by_links_list", method: "POST", body: body,
                                 scope: owner.map(CloudRequestScope.drive))
    }

    func cloudResourceDetails(links: [String], owner: ServiceID) async throws -> [String: DriveCollection] {
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        var keys: [String: CloudDetailKey] = [:]
        for input in links {
            guard let link = DriveCollection.linkID(input).nilIfBlank else { continue }
            keys[input] = CloudDetailKey(owner: owner, link: link)
        }
        guard !keys.isEmpty else { return [:] }

        let now = ContinuousClock.now
        // Batch details can omit fields needed by explicit play or download requests.
        cloudBatchDetails = cloudBatchDetails.filter { $0.key.owner == owner && $0.value.expires > now }
        let missing = Set(keys.values).filter { cloudBatchDetails[$0] == nil }.map(\.link).sorted()
        let batchSize = 40
        for offset in stride(from: 0, to: missing.count, by: batchSize) {
            let batch = Array(missing[offset..<min(offset + batchSize, missing.count)])
            let requested = Set(batch)
            let entries: [LandingResource]
            do {
                entries = try await landingResources(links: batch, owner: owner)
            } catch is CancellationError {
                throw CancellationError()
            } catch GlamoError.unauthorized {
                throw GlamoError.unauthorized
            } catch {
                try Task.checkCancellation()
                // Preserve usable chunks without retrying each missing link separately.
                continue
            }
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }

            var matched: [String: DriveCollection] = [:]
            var ambiguous: Set<String> = []
            for entry in entries {
                for link in entry.shortLinkAliases where requested.contains(link) && !ambiguous.contains(link) {
                    guard let item = entry.collection(id: link) else { continue }
                    if let first = matched[link], first != item {
                        matched.removeValue(forKey: link)
                        ambiguous.insert(link)
                    } else {
                        matched[link] = item
                    }
                }
            }
            let expires = ContinuousClock.now.advanced(by: .seconds(60))
            for (link, item) in matched {
                cloudBatchDetails[CloudDetailKey(owner: owner, link: link)] = (item, expires)
            }
        }
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        return keys.compactMapValues { cloudBatchDetails[$0]?.item }
    }
    func collectionPage(link: String, page: Int, pageSize: Int = 10, sort: String? = nil) async throws -> LandingResourcePage {
        guard let owner = session?.userId else { throw GlamoError.unauthorized }
        var query = ["externalLinks": link, "pageNo": String(page), "pageSize": String(pageSize),
                     "packageName": configuration.servicePackageName]
        if let sort = sort?.nilIfBlank { query["sortOrder"] = sort }
        return try await perform("/app-api/ecloud/land-page/list_by_links_page", query: query, scope: .drive(owner))
    }
    func resolveSavedVideo(_ clip: LessonClip) async throws -> LessonClip {
        let link = DriveCollection.linkID(clip.shortLink ?? clip.id)
        let info: LandingResource = try await perform("/app-api/ecloud/land-page/info_by_links", query: [
            "externalLinks": link, "packageName": configuration.servicePackageName
        ])
        guard var updated = info.collection(id: clip.id)?.clip else { throw GlamoError.invalidResponse }
        updated.title = clip.title
        return updated
    }
    func sharedResource(link: String, owner: ServiceID? = nil) async throws -> DriveCollection {
        let info: LandingResource = try await perform("/app-api/ecloud/land-page/info_by_links", query: [
            "externalLinks": link, "packageName": configuration.servicePackageName
        ], scope: owner.map(CloudRequestScope.drive))
        guard let item = info.collection(id: link) else { throw GlamoError.invalidResponse }
        return item
    }

    func cloudResourceDetail(link: String, owner: ServiceID) async throws -> DriveCollection {
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        let key = CloudDetailKey(owner: owner, link: link)
        let now = ContinuousClock.now
        if let entry = cloudDetails[key], entry.expires > now { return entry.item }
        if let task = cloudDetailRequests[key] {
            let item = try await task.value
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            return item
        }
        cloudDetails = cloudDetails.filter { $0.value.expires > now && $0.key.owner == owner }
        let task = Task { try await sharedResource(link: link, owner: owner) }
        cloudDetailRequests[key] = task
        defer { cloudDetailRequests[key] = nil }
        let item = try await task.value
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        cloudDetails[key] = (item, ContinuousClock.now.advanced(by: .seconds(60)))
        try Task.checkCancellation()
        return item
    }

    func bytesToSave(link: String, knownBytes: Int64?, isFolder: Bool, owner: ServiceID,
                     detail: DriveCollection? = nil) async throws -> Int64 {
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        if let detail, detail.isFolder != isFolder { throw CloudSpaceError.unavailable }
        if let knownBytes, knownBytes > 0 || (!isFolder && knownBytes == 0) { return knownBytes }

        let key = CloudSizeKey(resource: CloudDetailKey(owner: owner, link: link), isFolder: isFolder)
        let now = ContinuousClock.now
        if let cached = cloudSizes[key], cached.expires > now { return cached.bytes }
        if let measuring = cloudSizeRequests[key] {
            let bytes = try await measuring.value
            try Task.checkCancellation()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            return bytes
        }

        cloudSizes = cloudSizes.filter { $0.key.resource.owner == owner && $0.value.expires > now }
        let measuring = Task {
            let resource: DriveCollection
            if let detail { resource = detail }
            else { resource = try await cloudResourceDetail(link: link, owner: owner) }
            guard resource.isFolder == isFolder else { throw CloudSpaceError.unavailable }
            if let bytes = resource.byteCount, bytes > 0 || (!isFolder && bytes == 0) { return bytes }
            guard isFolder else { throw CloudSpaceError.unavailable }
            return try await folderBytes(link: resource.listingLink, owner: owner)
        }
        cloudSizeRequests[key] = measuring
        defer { cloudSizeRequests[key] = nil }
        let bytes = try await measuring.value
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        cloudSizes[key] = (bytes, ContinuousClock.now.advanced(by: .seconds(20)))
        try Task.checkCancellation()
        return bytes
    }

    func rights() async throws -> UserRights {
        guard let owner = session?.userId else { throw GlamoError.unauthorized }
        // One account-scoped profile read supplies both rights and the email badge.
        let lookup = emailAccount.beginLookup(owner: owner)
        do {
            let profile: UserRights = try await perform("/app-api/ecloud/user/get", query: ["userId": owner.value], scope: .drive(owner))
            if let returned = profile.userId ?? profile.id, returned != owner { throw GlamoError.unauthorized }
            emailAccount.finishLookup(lookup, profile: profile)
            return profile
        } catch {
            emailAccount.finishLookup(lookup, profile: nil)
            throw error
        }
    }

    func sendEmailCode(to address: String, owner: ServiceID) async throws {
        let body = try JSONEncoder().encode(["email": address])
        let sent: Bool = try await perform("/app-api/ecloud/auth/send-email-code", method: "POST",
                                           body: body, retry: false, scope: .drive(owner))
        guard sent else { throw GlamoError.invalidResponse }
    }

    func bindEmail(_ address: String, code: String, owner: ServiceID) async throws {
        let body = try JSONEncoder().encode(["email": address, "code": code])
        let bound: Bool = try await perform("/app-api/ecloud/auth/bind-email", method: "POST",
                                            body: body, retry: false, scope: .drive(owner))
        guard bound else { throw GlamoError.invalidResponse }
    }

    private static let cloudResourcePath = "/app-api/ecloud/resource"

    // Only active, unexpired cloud links count. The paginated feed also includes other sources.
    private func activeShareCount(owner: ServiceID) async throws -> Int {
        var page = 1
        var seen = Set<String>()
        var active = 0
        let now = Date()
        while true {
            let data: LandingResourcePage = try await perform("/app-api/ecloud/advertisement/page",
                query: ["type": "6", "pageNo": String(page), "pageSize": "100"], scope: .drive(owner))
            guard let total = data.total.flatMap({ Int($0.value) }), total >= 0 else { throw GlamoError.invalidResponse }
            let prior = seen.count
            for row in data.list {
                let fields = row.fields
                guard let id = fields["id"]?.text.nilIfBlank else { throw GlamoError.invalidResponse }
                guard seen.insert(id).inserted, fields["type"]?.text == "6",
                      fields["sourceType"]?.text == "5" else { continue }
                guard let status = fields["status"].flatMap({ Int($0.text) }) else { throw GlamoError.invalidResponse }
                guard status == 1 else { continue }
                if let expiry = fields["expireTime"] {
                    if case .null = expiry { /* No expiry. */ }
                    else {
                        guard let end = LandingResource.creationDate(expiry.text) else { throw GlamoError.invalidResponse }
                        if end <= now { continue }
                    }
                }
                active += 1
            }
            if seen.count >= total { return active }
            guard seen.count > prior else { throw GlamoError.invalidResponse }
            page += 1
        }
    }

    func createShare(node: CloudDriveNode, owner: ServiceID, freeLimit: Int?) async throws -> URL {
        guard node.id > 0 else { throw GlamoError.invalidResponse }
        if let freeLimit {
            guard try await activeShareCount(owner: owner) < freeLimit else { throw TransferRestriction.sharing }
        }
        let payload: [String: Any] = ["ecloudIds": [node.id], "packageName": configuration.servicePackageName]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let address: String = try await perform(Self.cloudResourcePath + "/share", method: "POST",
                                                 body: body, retry: false, scope: .drive(owner))
        guard let url = WebAddress.media(address), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil else { throw GlamoError.invalidResponse }
        return url
    }

    func cloudDrivePage(parentID: Int64?, keyword: String?, page: Int, owner: ServiceID,
                        pageSize: Int = CloudDrivePage.pageSize) async throws -> CloudDrivePage {
        var query = ["pageNo": String(page), "pageSize": String(pageSize),
                     "packageName": configuration.servicePackageName]
        if let parentID { query["parentId"] = String(parentID) }
        if let keyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank {
            query["keyword"] = keyword
        }
        var result: CloudDrivePage = try await perform(Self.cloudResourcePath + "/tree/page", query: query, scope: .drive(owner))
        result.applyConfirmedSizes(uploadSizes, owner: owner)
        return result
    }

    func previewBinding(link: String, owner: ServiceID) async throws -> Int64 {
        struct Preview: Decodable {
            let fileCount: ServiceID
            let selectedBytes: ServiceID
        }
        let body = try JSONSerialization.data(withJSONObject: ["externalLinks": link])
        let preview: Preview = try await perform(Self.cloudResourcePath + "/bind/preview", method: "POST",
                                                 body: body, scope: .drive(owner))
        guard let count = Int64(preview.fileCount.value), count >= 0,
              let size = Int64(preview.selectedBytes.value), size >= 0 else { throw GlamoError.invalidResponse }
        return size
    }

    func bindCloudLinks(_ links: [String], parentID: Int64, owner: ServiceID) async throws -> [CloudDriveNode] {
        guard (1...100).contains(links.count), Set(links).count == links.count else { throw GlamoError.invalidResponse }
        let payload: [String: Any] = ["externalLinks": links, "parentId": parentID]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await perform(Self.cloudResourcePath + "/bind/batch", method: "POST",
                                 body: body, retry: false, scope: .drive(owner))
    }

    func createCloudFolder(name: String, parentID: Int64, owner: ServiceID) async throws -> CloudDriveNode {
        try await cloudNodeMutation("folder", payload: ["name": name, "parentId": parentID], owner: owner)
    }

    func renameCloudNode(id: Int64, name: String?, owner: ServiceID) async throws -> CloudDriveNode {
        let payload: [String: Any] = ["id": id, "name": name.map { $0 as Any } ?? NSNull()]
        return try await cloudNodeMutation("rename", payload: payload, owner: owner)
    }

    private func cloudNodeMutation(_ action: String, payload: [String: Any], owner: ServiceID) async throws -> CloudDriveNode {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let node: CloudDriveNode = try await perform(Self.cloudResourcePath + "/" + action, method: "POST",
                                                     body: body, retry: false, scope: .drive(owner))
        try confirmCloudDriveChange(owner: owner)
        return node
    }

    func moveCloudNode(id: Int64, parentID: Int64, owner: ServiceID) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "parentId": parentID])
        let moved: Bool = try await perform(Self.cloudResourcePath + "/move", method: "POST",
                                            body: body, retry: false, scope: .drive(owner))
        guard moved else { throw GlamoError.invalidResponse }
        try confirmCloudDriveChange(owner: owner)
    }

    func deleteCloudNode(id: Int64, owner: ServiceID) async throws {
        let deleted: Bool = try await perform(Self.cloudResourcePath, method: "DELETE", query: ["id": String(id)],
                                              retry: false, scope: .drive(owner))
        guard deleted else { throw GlamoError.invalidResponse }
        uploadSizes.remove(owner: owner, id: id)
        try confirmCloudDriveChange(owner: owner)
    }

    func confirmCloudDriveChange(owner: ServiceID) throws {
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        cloudDriveRevision &+= 1
    }

    func cloudUploadRequest<Value: Decodable>(_ path: String, owner: ServiceID, method: String = "GET",
                                              query: [String: String] = [:], body: Data? = nil) async throws -> Value {
        let presigning = path.hasPrefix("/s3/multipart/")
        return try await perform("/app-api/ecloud" + path, method: method, query: query, body: body,
                                 authenticated: !presigning, retry: false, scope: .upload(owner))
    }

    // Payment requests use the immutable order owner. They never silently rebind to a renewed guest.
    private static let purchaseConfirmationPath = "/app-api/flow/rights-order/buySuccess"

    func paymentRequest(path: String, body: [String: Any], owner: VisitorSession) async throws -> Data {
        guard configuration.isReady, let base = configuration.apiBaseURL else { throw GlamoError.configuration }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(owner.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw GlamoError.invalidResponse }
        struct Status: Decodable { let code: Int; let msg: String? }
        let status = try? JSONDecoder().decode(Status.self, from: data)
        if path == Self.purchaseConfirmationPath {
            let businessCode = status.map { String($0.code) } ?? "unreadable"
            let sandboxFlag = (body["sandBoxTest"] as? Bool).map { $0 ? "true" : "false" } ?? "missing"
            let sandboxNull = status?.msg?.contains("sandBoxTest") == true && status?.msg?.contains("null") == true
            diagnostics.notice("Purchase confirmation HTTP \(http.statusCode, privacy: .public), business \(businessCode, privacy: .public), sent sandbox flag \(sandboxFlag, privacy: .public), server sandbox null \(sandboxNull, privacy: .public)")
        }
        if http.statusCode == 401 { throw GlamoError.unauthorized }
        guard (200..<300).contains(http.statusCode) else { throw GlamoError.service("Purchase service is unavailable (\(http.statusCode)).") }
        guard let status else { throw GlamoError.invalidResponse }
        guard status.code == 0 else { throw GlamoError.service(status.msg ?? "Purchase confirmation failed.") }
        return data
    }

    func confirmPurchaseStatus(body: [String: Any], owner: VisitorSession) async throws {
        let data = try await paymentRequest(path: Self.purchaseConfirmationPath, body: body, owner: owner)
        guard let result = try? JSONDecoder().decode(APIEnvelope<Bool>.self, from: data) else {
            diagnostics.error("Purchase confirmation response did not contain a readable result.")
            throw GlamoError.invalidResponse
        }
        diagnostics.notice("Purchase confirmation accepted \(result.data == true, privacy: .public)")
        guard result.data == true else { throw GlamoError.service(result.msg?.nilIfBlank ?? "Purchase confirmation failed.") }
    }

    private func perform<Value: Decodable>(_ path: String, method: String = "GET", query: [String: String] = [:],
                                           body: Data? = nil, authenticated: Bool = true, retry: Bool = true,
                                           missingDataMessage: String? = nil, emptyDataValue: Value? = nil,
                                           scope: CloudRequestScope? = nil) async throws -> Value {
        let host: URL?
        if case .upload = scope { host = configuration.uploadBaseURL ?? configuration.apiBaseURL }
        else { host = configuration.apiBaseURL }
        guard configuration.isReady, let base = host,
              var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { throw GlamoError.configuration }
        if let scope, session?.userId != scope.owner { throw GlamoError.unauthorized }
        var effectiveQuery = query
        // A renewed visitor can have a different user ID.
        if authenticated, effectiveQuery["userId"] != nil { effectiveQuery["userId"] = session?.userId.value }
        components.queryItems = effectiveQuery.isEmpty ? nil : effectiveQuery.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Form-style server parsers otherwise turn a literal '+' into a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw GlamoError.configuration }
        #if DEBUG
        // Targeted request diagnostics: never emit credentials or the entered search text.
        if path == "/app-api/ecloud/release-package/getV2" {
            diagnostics.debug("Release configuration name: \(effectiveQuery["name"] ?? "", privacy: .public)")
        } else if path == "/app-api/ecloud/search-check" {
            diagnostics.debug("Search request: query UTF-8 bytes \(effectiveQuery["query"]?.utf8.count ?? 0), paginated \(effectiveQuery["cursor"] != nil)")
        }
        #endif
        var request = URLRequest(url: url)
        if case .drive = scope { request.cachePolicy = .reloadIgnoringLocalCacheData }
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let usedToken = session?.accessToken
        if authenticated {
            guard let usedToken else { throw GlamoError.unauthorized }
            request.setValue("Bearer \(usedToken)", forHTTPHeaderField: "Authorization")
        }
        let generation = sessionGeneration
        let (data, response) = try await send(request, delegate: scope == nil ? nil : RejectCloudUploadRedirects())
        try Task.checkCancellation()
        if authenticated, generation != sessionGeneration { throw CancellationError() }
        if let scope, session?.userId != scope.owner { throw GlamoError.unauthorized }
        guard let response = response as? HTTPURLResponse else { throw GlamoError.invalidResponse }
        #if DEBUG
        // Never log tokens, passwords, query values, user IDs or response bodies.
        diagnostics.debug("\(method, privacy: .public) \(path, privacy: .public) HTTP \(response.statusCode)")
        #endif
        let status = scope == nil ? nil : try? JSONDecoder().decode(CloudResponseStatus.self, from: data)
        let httpSuccess = (200..<300).contains(response.statusCode)
        if authenticated, response.statusCode == 401 || (httpSuccess && status?.code == 401) {
            guard retry else {
                // Renew on an explicit rejection, but never automatically replay a drive mutation.
                if case .drive = scope, method != "GET", session?.accessToken == usedToken { try await signIn() }
                throw GlamoError.unauthorized
            }
            if session?.accessToken == usedToken { try await signIn() }
            return try await perform(path, method: method, query: query, body: body, authenticated: true, retry: false,
                                     missingDataMessage: missingDataMessage, emptyDataValue: emptyDataValue,
                                     scope: scope)
        }
        if scope != nil {
            if status?.reason == "SHARE_LIMIT" { throw TransferRestriction.sharing }
            if status?.reason == "UPLOAD_LIMIT" { throw TransferRestriction.upload }
        }
        if case .drive = scope {
            if let status, status.code != 0 { throw CloudDriveServiceError(code: status.code, message: status.msg) }
            if !httpSuccess { throw CloudDriveServiceError(code: response.statusCode, message: status?.msg) }
        }
        guard httpSuccess else {
            throw GlamoError.service("The service is unavailable (\(response.statusCode)). Please try again.")
        }
        if case .upload = scope, method == "POST", let status, status.code != 0 {
            throw CloudVideoUploadError.recordRejected(status.msg?.nilIfBlank)
        }
        let result: APIEnvelope<Value>
        do { result = try JSONDecoder().decode(APIEnvelope<Value>.self, from: data) }
        catch {
            #if DEBUG
            diagnostics.error("\(path, privacy: .public): response decoding failed")
            #endif
            throw GlamoError.invalidResponse
        }
        #if DEBUG
        diagnostics.debug("\(path, privacy: .public): business code \(result.code), data present \(result.data != nil)")
        #endif
        guard result.code == 0 else { throw GlamoError.service(result.msg?.nilIfBlank ?? "The request could not be completed.") }
        guard let value = result.data ?? emptyDataValue else {
            if let missingDataMessage { throw GlamoError.service(missingDataMessage) }
            throw GlamoError.invalidResponse
        }
        return value
    }

    private func send(_ request: URLRequest, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) {
        do { return try await transport.data(for: request, delegate: delegate) }
        catch {
            #if DEBUG
            let code = (error as NSError).code
            diagnostics.error("\(request.url?.path ?? "", privacy: .public): transport failed (\(code))")
            #endif
            throw GlamoError.connectionFailure(error)
        }
    }
}
