import Foundation

struct APIEnvelope<Value: Decodable>: Decodable {
    let code: Int
    let msg: String?
    let data: Value?
}

struct ServiceID: Codable, Hashable {
    let value: String
    init(_ value: String) { self.value = value }
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if let string = try? box.decode(String.self) { value = string }
        else { value = String(try box.decode(Int64.self)) }
    }
    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        try box.encode(value)
    }
}

struct VisitorSession: Codable {
    let accessToken: String
    let userId: ServiceID
    let domainId: ServiceID?
    let shortLink: String?
}

struct ReleaseConfiguration: Decodable {
    struct LandingLinks: Decodable { let us: [String]? }
    var NB01: Bool?
    var ios: IOSBillingConfiguration?
    var cloudStoragePolicy: CloudStoragePolicy?
    var adList: [AdConfiguration]?
    var lcList: LandingLinks?

    private enum CodingKeys: String, CodingKey {
        case NB01, ios, adList, lcList
        case cloudStoragePolicy = "quotaConfig"
    }
}
private struct ReleaseField<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            value = try? JSONDecoder().decode(Value.self, from: Data(text.utf8))
        } else {
            value = try? Value(from: decoder)
        }
    }
}

extension ReleaseConfiguration {
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        do {
            NB01 = try box.decodeIfPresent(Bool.self, forKey: .NB01)
            ios = try box.decodeIfPresent(IOSBillingConfiguration.self, forKey: .ios)
        } catch {
            NB01 = true
            ios = nil
        }
        cloudStoragePolicy = try box.decodeIfPresent(ReleaseField<CloudStoragePolicy>.self, forKey: .cloudStoragePolicy)?.value
            ?? .standard
        let ads = try box.decodeIfPresent(ReleaseField<[ReleaseField<AdConfiguration>]>.self, forKey: .adList)
        adList = ads?.value?.compactMap(\.value)
        lcList = try? box.decodeIfPresent(LandingLinks.self, forKey: .lcList)
    }
}

struct LessonFeedPage: Decodable {
    let feedId: String?
    let nextCursor: String?
    let hasMore: Bool
    let list: [RecommendedLesson]
    static let empty = LessonFeedPage(feedId: nil, nextCursor: nil, hasMore: false, list: [])

    func resolvingShares(_ matches: [String: DriveCollection]) -> Self {
        let resolved = list.map { hit -> RecommendedLesson in
            guard var file = hit.resource, let link = file.externalLinks, let detail = matches[link] else { return hit }
            if detail.isFolder { return RecommendedLesson(resource: detail) }
            guard !file.isFolder, let bytes = detail.byteCount, bytes > 0 else { return hit }
            file.byteCount = bytes
            file.shareChannel = file.shareChannel ?? detail.shareChannel
            return RecommendedLesson(resource: file)
        }
        return Self(feedId: feedId, nextCursor: nextCursor, hasMore: hasMore, list: resolved)
    }
}
struct RecommendedLesson: Decodable {
    let resource: DriveCollection?
    var clip: LessonClip? { resource?.clip }

    init(resource: DriveCollection) { self.resource = resource }

    init(from decoder: Decoder) throws {
        let entry = try LandingResource(from: decoder)
        resource = entry.collection(searchHit: true)
    }
}
struct LessonClip: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    let playbackURL: URL
    let coverURL: URL?
    let shortLink: String?
    let channel: String
    let duration: Double?
    var isDirect: Bool? = nil
    var originalURL: URL? = nil
    var byteCount: Int64? = nil
}
struct LessonLinkVisit: Codable, Identifiable {
    let id: UUID
    let link: String
    let title: String
    let date: Date
}
struct PracticeRecording: Codable, Identifiable, Hashable {
    let id: UUID
    let filename: String
    var title: String
    let date: Date
    let isExport: Bool
    var folderID: UUID? = nil
    var byteCount: Int64? = nil
    var duration: Double? = nil
    var viewing: FileViewingPosition? = nil
    var lastSharedAt: Date? = nil
    var isFavorite: Bool? = nil
    var fileExtension: String { (filename as NSString).pathExtension.lowercased() }
    var isAudio: Bool { fileExtension == "m4a" }
    var displayName: String {
        guard !fileExtension.isEmpty, (title as NSString).pathExtension.lowercased() != fileExtension else { return title }
        return title + "." + fileExtension
    }
}
struct VideoFolder: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var parentID: UUID?
}
struct FileViewingPosition: Codable, Hashable {
    let date: Date
    let seconds: Double
    let duration: Double
}
struct LessonLibrarySnapshot: Codable {
    var favorites: [LessonClip] = []
    var history: [LessonLinkVisit] = []
    var movies: [PracticeRecording] = []
    var folders: [VideoFolder]? = nil
    var savedVideos: [SavedVideo]? = nil
    var remotePlayback: [RemotePlaybackRecord]? = nil
    var packageCollections: [DriveCollection]? = nil
    var playbackHistoryClearedAt: Date? = nil
    var hiddenTransfers: Set<String>? = nil
}
struct PlaybackQueueEntry: Identifiable, Equatable {
    let id: String
    let clip: LessonClip
}
enum WebAddress {
    static func cover(_ raw: String?) -> URL? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        if value.hasPrefix("/") {
            return GlamoConfiguration.current.apiBaseURL.flatMap { URL(string: value, relativeTo: $0)?.absoluteURL }
        }
        if value.lowercased().hasPrefix("http://") { value = "https://" + String(value.dropFirst(7)) }
        return media(value)
    }

    static func media(_ raw: String?) -> URL? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        guard let url = URL(string: value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    static func originalFiles(_ candidates: [URL?]) -> [URL] {
        var seen = Set<URL>()
        return candidates.compactMap { $0 }.filter {
            $0.user == nil && $0.password == nil && !["m3u8", "m3u"].contains($0.pathExtension.lowercased())
                && seen.insert($0).inserted
        }
    }

    static func downloadPlaylist(_ candidates: [URL?]) -> URL? {
        candidates.compactMap { $0 }.first {
            $0.user == nil && $0.password == nil && $0.pathExtension.lowercased() == "m3u8"
        }
    }
}
extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

struct IOSBillingConfiguration: Codable {
    let iosVerifyShareKey: String?
    let sandBoxTest: Bool?
    static let empty = IOSBillingConfiguration(iosVerifyShareKey: nil, sandBoxTest: nil)

    var verificationFields: [String: Any] {
        var fields: [String: Any] = ["sandBoxTest": sandBoxTest ?? false]
        if let key = iosVerifyShareKey?.nilIfBlank { fields["iosVerifyShareKey"] = key }
        return fields
    }
}

struct PurchaseFailure: Codable {
    let status: String
    let transactionID: String
    let receipt: String
}

struct PurchaseRecord: Codable {
    let id: String
    let orderID: String
    let productID: String
    let owner: VisitorSession?
    let apiHost: String
    let billing: IOSBillingConfiguration
    var originalTransactionID: String?
    var transactionIDs: Set<String> = []
    var confirmedIDs: Set<String> = []
    var abandoned = false
    var failure: PurchaseFailure?

    var pending: PendingPurchase? {
        let outstanding = transactionIDs.subtracting(confirmedIDs)
        guard !outstanding.isEmpty || (!abandoned && transactionIDs.isEmpty && confirmedIDs.isEmpty) else { return nil }
        return PendingPurchase(recordID: id, transactionIDs: outstanding)
    }

    func afterDeleting(ownerID: String) -> Self? {
        guard owner?.userId.value == ownerID else { return self }
        guard let pending else { return nil }
        return Self(id: id, orderID: orderID, productID: productID, owner: nil, apiHost: apiHost,
                    billing: .empty, originalTransactionID: originalTransactionID, transactionIDs: pending.transactionIDs)
    }

    func afterRestoring(transactionID: String) -> Self? {
        guard owner == nil else { return self }
        var remaining = self
        remaining.transactionIDs.remove(transactionID)
        return remaining.transactionIDs.isEmpty ? nil : remaining
    }
}

struct PendingPurchase: Hashable {
    let recordID: String
    let transactionIDs: Set<String>
}

enum CloudStorageAccess: Equatable {
    case unknown
    case free
    case plus(until: Date)

    func isPlus(at now: Date) -> Bool? {
        switch self {
        case .unknown: return nil
        case .free: return false
        case .plus(let expiry): return now < expiry
        }
    }
}

struct CloudStoragePolicy: Decodable, Equatable {
    private static let gb: Int64 = 1_000_000_000
    private static let maximumGB = Int(Int64.max / gb)
    static let standard = CloudStoragePolicy()

    let baseGB: Int?
    let rewardGB: Int
    let dailyRewardLimit: Int
    let uploadBytesPerSecond: Int?
    let uploadMaxBytes: Int?
    let maxActiveShareLinks: Int?

    private init() {
        baseGB = 5
        rewardGB = 2
        dailyRewardLimit = 3
        uploadBytesPerSecond = nil
        uploadMaxBytes = nil
        maxActiveShareLinks = nil
    }

    private enum CodingKeys: String, CodingKey {
        case baseGB = "favoriteBaseLimit"
        case legacyBaseGB = "unlimitedAfterAdCount"
        case rewardGB = "firstAdRewardWatchCount"
        case dailyRewardLimit = "dailyWatchLimit"
        case uploadBytesPerSecond, uploadMaxBytes
        case maxActiveShareLinks = "activeLinkLimit"
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        func field(_ key: CodingKeys, fallback: Int?, maximum: Int = .max) -> Int? {
            if !box.contains(key) || (try? box.decodeNil(forKey: key)) == true { return fallback }
            guard let raw = try? box.decode(ServiceID.self, forKey: key),
                  let value = raw.value.cloudFileBytes.flatMap({ Int(exactly: $0) }), value <= maximum else { return nil }
            return value
        }
        let legacy = field(.legacyBaseGB, fallback: Self.standard.baseGB, maximum: Self.maximumGB)
        baseGB = field(.baseGB, fallback: legacy, maximum: Self.maximumGB)
        dailyRewardLimit = field(.dailyRewardLimit, fallback: Self.standard.dailyRewardLimit) ?? 0
        rewardGB = field(.rewardGB, fallback: Self.standard.rewardGB, maximum: Self.maximumGB) ?? 0
        uploadBytesPerSecond = try? box.decodeQuotaCount(forKey: .uploadBytesPerSecond)
        uploadMaxBytes = try? box.decodeQuotaCount(forKey: .uploadMaxBytes)
        maxActiveShareLinks = try? box.decodeQuotaCount(forKey: .maxActiveShareLinks)
    }

    func capacityBytes(isPlus: Bool?, rewardCount: Int) -> Int64? {
        guard let isPlus else { return nil }
        if isPlus { return 10_000 * Self.gb }
        guard let baseGB, rewardCount >= 0,
              rewardGB == 0 || rewardCount <= (Self.maximumGB - baseGB) / rewardGB else { return nil }
        return Int64(baseGB + rewardCount * rewardGB) * Self.gb
    }
}

struct QuotaConfiguration: Decodable {
    let dailyWatchLimit: Int?
    let firstAdRewardWatchCount: Int?
    let secondAdRewardWatchCount: Int?
    let thirdAdRewardWatchCount: Int?
    let favoriteBaseLimit: Int?
    let unlimitedAfterAdCount: Int?

    private enum CodingKeys: String, CodingKey {
        case dailyWatchLimit, firstAdRewardWatchCount, secondAdRewardWatchCount, thirdAdRewardWatchCount
        case favoriteBaseLimit, unlimitedAfterAdCount
    }
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        dailyWatchLimit = try box.decodeQuotaCount(forKey: .dailyWatchLimit)
        firstAdRewardWatchCount = try box.decodeQuotaCount(forKey: .firstAdRewardWatchCount)
        secondAdRewardWatchCount = try box.decodeQuotaCount(forKey: .secondAdRewardWatchCount)
        thirdAdRewardWatchCount = try box.decodeQuotaCount(forKey: .thirdAdRewardWatchCount)
        favoriteBaseLimit = try box.decodeQuotaCount(forKey: .favoriteBaseLimit)
        unlimitedAfterAdCount = try box.decodeQuotaCount(forKey: .unlimitedAfterAdCount)
    }
}
struct AdConfiguration: Decodable {
    let adType: Int
    let advertiser: String?
    let config: AdUnitConfiguration
    let displayInterval: TimeInterval?
    let maxHourlyImps: Int?

    private enum CodingKeys: String, CodingKey { case adType, advertiser, config, displayInterval, maxHourlyImps }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let type = try values.decodeQuotaCount(forKey: .adType) else {
            throw DecodingError.dataCorruptedError(forKey: .adType, in: values, debugDescription: "Missing ad type.")
        }
        adType = type
        advertiser = try values.decodeIfPresent(String.self, forKey: .advertiser)?.trimmingCharacters(in: .whitespacesAndNewlines)
        config = try values.decodeIfPresent(ReleaseField<AdUnitConfiguration>.self, forKey: .config)?.value
            ?? AdUnitConfiguration(appId: nil, adUnitId: nil)
        maxHourlyImps = try? values.decodeQuotaCount(forKey: .maxHourlyImps)
        displayInterval = try? values.decodeMediaNumber(forKey: .displayInterval)
    }
}

private extension KeyedDecodingContainer {
    func decodeQuotaCount(forKey key: Key) throws -> Int? {
        guard let value = try decodeMediaNumber(forKey: key) else { return nil }
        guard value >= 0, value < Double(Int.max), value.rounded(.towardZero) == value else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Expected a nonnegative quota.")
        }
        return Int(value)
    }

    func decodeMediaNumber(forKey key: Key) throws -> Double? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) { return nil }
        if let value = try? decode(Double.self, forKey: key), value.isFinite { return value }
        let text = try decode(String.self, forKey: key).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(text), value.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Expected a finite media number.")
        }
        return value
    }
}

enum AdDisplayTiming {
    static func isDue(intervalSeconds: TimeInterval?, lastShown: Date?, now: Date = Date()) -> Bool {
        guard let seconds = intervalSeconds, seconds.isFinite, seconds >= 0 else { return false }
        guard seconds > 0, let lastShown else { return true }
        return now.timeIntervalSince(lastShown) >= seconds
    }
}

struct AdImpressionHistory {
    private let key: String
    private let defaults: UserDefaults

    init(key: String, defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
    }

    private var lastShown: Date? { defaults.object(forKey: key) as? Date }
    private var hourlyKey: String { key + ".hourly" }

    private func recentImpressions(at now: Date) -> [Date] {
        let dates = defaults.array(forKey: hourlyKey) as? [Date] ?? lastShown.map { [$0] } ?? []
        return dates.filter { now.timeIntervalSince($0) < 3_600 }
    }

    func isDue(intervalSeconds: TimeInterval?, maxHourlyImps: Int?, now: Date = Date()) -> Bool {
        guard AdDisplayTiming.isDue(intervalSeconds: intervalSeconds, lastShown: lastShown, now: now) else { return false }
        guard let limit = maxHourlyImps, limit > 0 else { return true }
        return recentImpressions(at: now).count < limit
    }

    func recordInterstitial(owner: String, at now: Date = Date()) {
        record(at: now)
        let prefix = key + ".daily." + owner
        let day = Calendar.current.startOfDay(for: now)
        let count = (defaults.object(forKey: prefix) as? Date) == day ? defaults.integer(forKey: prefix + ".count") : 0
        defaults.set(day, forKey: prefix)
        defaults.set(count + 1, forKey: prefix + ".count")
    }

    func claimSecondGuide(owner: String, at now: Date = Date()) -> Bool {
        let prefix = key + ".daily." + owner
        let day = Calendar.current.startOfDay(for: now)
        guard (defaults.object(forKey: prefix) as? Date) == day,
              defaults.integer(forKey: prefix + ".count") == 1,
              (defaults.object(forKey: prefix + ".guide") as? Date) != day else { return false }
        defaults.set(day, forKey: prefix + ".guide")
        return true
    }

    func record(at now: Date = Date()) {
        defaults.set(recentImpressions(at: now) + [now], forKey: hourlyKey)
        defaults.set(now, forKey: key)
    }
}

struct AdUnitConfiguration: Decodable { let appId: String?; let adUnitId: String? }

struct GoogleAdPlacement {
    let appID: String
    let unitID: String
    let isOfficialDemo: Bool

    static func resolve(for type: Int, packagedAppID: String?, release: ReleaseConfiguration?) -> GoogleAdPlacement? {
        if GoogleDemoAds.isRequested {
            guard let unitID = GoogleDemoAds.unit(for: type) else { return nil }
            return GoogleDemoAds.placement(unitID: unitID, packagedAppID: packagedAppID)
        }
        guard packagedAppID != GoogleDemoAds.appID else { return nil }
        return release?.googlePlacement(for: type, packagedAppID: packagedAppID)
    }
}
enum GoogleDemoAds {
    static let appID = "ca-app-pub-3940256099942544~1458002511"
    static let appOpenUnit = "ca-app-pub-3940256099942544/5575463023"
    static let rewardedUnit = "ca-app-pub-3940256099942544/1712485313"
    static let interstitialUnit = "ca-app-pub-3940256099942544/4411468910"
    static var isRequested: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "GlamoAdsTestMode") as? String) == "YES"
    }
    static func placement(unitID: String, packagedAppID: String?) -> GoogleAdPlacement? {
        guard isRequested, packagedAppID == appID else { return nil }
        return GoogleAdPlacement(appID: appID, unitID: unitID, isOfficialDemo: true)
    }
    static func unit(for type: Int) -> String? {
        switch type {
        case 1: appOpenUnit
        case 3: interstitialUnit
        case 5: rewardedUnit
        default: nil
        }
    }
}
private extension ReleaseConfiguration {
    func googlePlacement(for type: Int, packagedAppID: String?) -> GoogleAdPlacement? {
        let matches = (adList ?? []).filter {
            $0.adType == type && $0.advertiser?.lowercased() == "google"
        }
        guard matches.count == 1, let unit = matches.first,
              let appID = unit.config.appId?.nilIfBlank,
              let unitID = unit.config.adUnitId?.nilIfBlank,
              appID == packagedAppID,
              appID.range(of: #"^ca-app-pub-[0-9]{16}~[0-9]{10}$"#, options: .regularExpression) != nil,
              unitID.range(of: #"^ca-app-pub-[0-9]{16}/[0-9]{10}$"#, options: .regularExpression) != nil,
              appID.split(separator: "~").first == unitID.split(separator: "/").first else { return nil }
        return GoogleAdPlacement(appID: appID, unitID: unitID, isOfficialDemo: false)
    }
}
extension ReleaseConfiguration {
    var appOpenConfiguration: AdConfiguration? {
        adList?.first { $0.adType == 1 && $0.advertiser?.lowercased() == "google" }
    }

    var interstitialConfiguration: AdConfiguration? {
        let matches = (adList ?? []).filter { $0.adType == 3 && $0.advertiser?.lowercased() == "google" }
        return matches.count == 1 ? matches.first : nil
    }
}

struct UserRights: Decodable {
    let userId: ServiceID?
    let id: ServiceID?
    let email: String?
    let rightExpireTime: ServiceID?
    var expiration: Date? {
        guard let raw = rightExpireTime?.value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else { return nil }
        if let number = Double(raw), number.isFinite {
            return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1000 : number)
        }
        if raw.dropFirst(10).contains(where: { "Zz+-".contains($0) }) {
            let formatter = ISO8601DateFormatter()
            if let value = formatter.date(from: raw) { return value }
            formatter.formatOptions.insert(.withFractionalSeconds)
            return formatter.date(from: raw)
        }
        let localFormat = DateFormatter()
        localFormat.locale = Locale(identifier: "en_US_POSIX")
        localFormat.timeZone = .current
        let wallClock = raw.replacingOccurrences(of: "T", with: " ")
        localFormat.dateFormat = wallClock.contains(".") ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
        return localFormat.date(from: wallClock)
    }
}
struct CommerceConfiguration: Decodable {
    struct Product: Decodable, Identifiable {
        enum BillingPeriod: String, Decodable { case week, month, year }
        let id: String
        let usdPrice: String
        let label: String
        let displayPriceUSD: String
        let period: BillingPeriod
    }
    let products: [Product]
    let rewardedAdType: Int
    let unlimitedAfterCompletedAds: Int
    let dailyWatchLimit: Int
    let watchRewards: [Int]
    static func load() throws -> Self {
        guard let url = Bundle.main.url(forResource: "Commerce", withExtension: "json") else { throw GlamoError.configuration }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

enum GlamoError: LocalizedError {
    case configuration, invalidResponse, unauthorized, service(String), storage, unsupportedMedia
    var errorDescription: String? {
        switch self {
        case .configuration: return "Ecloud’s online service is not configured yet. Local editing is available."
        case .invalidResponse: return "The service returned an unreadable response. Please try again."
        case .unauthorized: return "Your connection to Ecloud expired. Try again."
        case .service(let message): return message
        case .storage: return "Your changes could not be saved on this device. Please try again."
        case .unsupportedMedia: return "This video cannot be edited. Import a local video file to continue."
        }
    }
    static func connectionFailure(_ error: Error) -> Error {
        guard let error = error as? URLError else { return error }
        switch error.code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return GlamoError.service("A secure connection to Ecloud could not be established. Check your network or VPN, then try again. If it continues, the service may be temporarily unavailable.")
        case .notConnectedToInternet, .networkConnectionLost:
            return GlamoError.service("Your internet connection was interrupted. Reconnect and try again.")
        case .timedOut:
            return GlamoError.service("The service took too long to respond. Please try again.")
        default: return error
        }
    }
}
