import Combine
import Foundation

private typealias CloudFileLocks = (locked: Set<Int64>, unknown: Set<Int64>, restrictedMoves: Set<Int64>)

enum CloudSpaceError: LocalizedError {
    case insufficientSpace, unavailable, incompleteListing, missingPlan
    case missingSize(String)

    var errorDescription: String? {
        switch self {
        case .insufficientSpace: return L10n.text("Not enough cloud space")
        case .unavailable: return L10n.text("Cloud space could not be calculated.")
        case .incompleteListing: return L10n.text("Your cloud drive hasn’t finished syncing. Try again shortly.")
        case .missingPlan: return L10n.text("Couldn’t verify your storage limit. Check your connection and try again.")
        case .missingSize(let name): return L10n.format("The size of “%@” in your cloud drive is unavailable. Try again shortly.", [name])
        }
    }
}

@MainActor
final class CloudSpaceStore: ObservableObject {
    private struct DailyRewards: Equatable {
        var count = 0
        var ids = Set<String>()
    }

    @Published private(set) var owner: ServiceID?
    @Published private var access: CloudStorageAccess = .unknown
    private var plus: Bool? { access.isPlus(at: Date()) }
    @Published private var policy = CloudStoragePolicy.standard
    @Published private var dailyRewards = DailyRewards()
    @Published private(set) var nextReset = CloudSpaceStore.reset(after: Date())
    @Published private var inventory: CloudSpaceInventory? {
        didSet { cachedLocks = nil }
    }
    @Published private var lastKnownUsage: Int64?
    private var cachedLocks: (limit: Int64, files: CloudFileLocks)?
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshError: String?

    private weak var source: APIClient?
    private var loadedRevision: UInt?
    private var loading: (revision: UInt, task: Task<Void, Error>)?
    private var generation = UUID()
    @Published private var pendingSaves = 0
    private let defaults: UserDefaults
    private var previews: [String: (bytes: Int64, expires: ContinuousClock.Instant)] = [:]
    @Published private var confirmedCopies: (revision: UInt, parentID: Int64, foldersByLink: [String: Bool])?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var baseGB: Int? { policy.baseGB }
    var rewardGB: Int { policy.rewardGB }
    var capacityBytes: Int64? { policy.capacityBytes(isPlus: plus, rewardCount: dailyRewards.count) }
    var baseCapacityBytes: Int64? { policy.capacityBytes(isPlus: plus, rewardCount: 0) }
    var usageFiles: [(CloudDriveNode, Int64)] {
        guard let inventory = currentInventory else { return [] }
        return inventory.nodes.values.compactMap { node -> (CloudDriveNode, Int64)? in
            guard !node.isFolder, let bytes = inventory.subtreeBytes[node.id], bytes > 0 else { return nil }
            return (node, bytes)
        }
    }
    func location(of node: CloudDriveNode) -> [String] {
        var current = node.parentId, names = [String](), seen = Set<Int64>()
        while current != 0, seen.insert(current).inserted, let parent = currentInventory?.nodes[current] {
            names.insert(parent.name, at: 0)
            current = parent.parentId
        }
        return names
    }
    func folderItemCount(_ node: CloudDriveNode) -> Int? {
        guard node.isFolder, let inventory = currentInventory, inventory.expanded.contains(node.id) else { return nil }
        return inventory.childCounts[node.id] ?? 0
    }
    func storedSize(_ node: CloudDriveNode) -> Int64? {
        currentInventory?.subtreeBytes[node.id] ?? node.displayFileSize
    }
    var hasCurrentInventory: Bool { currentInventory != nil }
    var usedBytes: Int64? { currentInventory?.totalBytes }
    var displayedUsage: Int64? {
        guard let owner, source == nil || source?.session?.userId == owner else { return nil }
        return usedBytes ?? lastKnownUsage
    }
    var remainingBytes: Int64? {
        guard let capacityBytes, let usedBytes else { return nil }
        return max(0, capacityBytes - usedBytes)
    }
    var remainingRewards: Int {
        guard plus == false, rewardGB > 0 else { return 0 }
        return max(0, policy.dailyRewardLimit - dailyRewards.count)
    }
    var canClaimReward: Bool {
        owner != nil && remainingRewards > 0
            && policy.capacityBytes(isPlus: plus, rewardCount: dailyRewards.count + 1) != nil
    }
    var rewardsExhausted: Bool {
        plus == false && policy.dailyRewardLimit > 0 && dailyRewards.count >= policy.dailyRewardLimit
    }
    var isSaving: Bool { pendingSaves > 0 }

    private var currentInventory: CloudSpaceInventory? {
        guard let owner, let source, source.session?.userId == owner,
              loadedRevision == source.cloudDriveRevision else { return nil }
        return inventory
    }

    private func usageKey(_ owner: ServiceID) -> String { "Ecloud.cloudUsedBytes.v1." + owner.value }

    func configure(owner: ServiceID?, access: CloudStorageAccess, policy: CloudStoragePolicy?) {
        let policy = policy ?? .standard
        let ownerChanged = self.owner != owner
        if ownerChanged {
            generation = UUID()
            loading?.task.cancel()
            loading = nil
            isRefreshing = false
            self.owner = owner
            previews.removeAll()
            confirmedCopies = nil
            loadedRevision = nil
            inventory = nil
            source = nil
            lastKnownUsage = owner.flatMap { defaults.object(forKey: usageKey($0)) as? Int64 }
            refreshError = nil
        }
        if self.policy != policy { self.policy = policy }
        if self.access != access { self.access = access }
        updateDay()
    }

    static func period(_ now: Date = Date()) -> Int {
        Int(floor((now.timeIntervalSince1970 - 4 * 3600) / 86_400))
    }

    private static func reset(after now: Date) -> Date {
        Date(timeIntervalSince1970: TimeInterval(period(now) + 1) * 86_400 + 4 * 3600)
    }

    private func claimKey(_ owner: ServiceID) -> String { "Ecloud.CloudSpaceReward.v1." + owner.value }

    func updateDay(at now: Date = Date()) {
        let deadline = Self.reset(after: now)
        if nextReset != deadline { nextReset = deadline }
        var recorded = DailyRewards()
        if let owner {
            let day = Self.period(now)
            let key = claimKey(owner)
            if let saved = defaults.dictionary(forKey: key), saved["day"] as? Int == day,
               let count = saved["count"] as? Int, count >= 0 {
                let ids = Set(saved["ids"] as? [String] ?? [])
                recorded = DailyRewards(count: max(count, ids.count), ids: ids)
            } else if defaults.object(forKey: key) as? Int == day {
                recorded = DailyRewards(count: 1)
            }
        }
        if dailyRewards != recorded { dailyRewards = recorded }
    }

    func claimReward(owner: ServiceID, id: UUID, day: Int) -> Int? {
        let now = Date()
        updateDay(at: now)
        guard self.owner == owner, day == Self.period(now), canClaimReward else { return nil }
        if let source, source.session?.userId != owner { return nil }
        var rewards = dailyRewards
        guard rewards.ids.insert(id.uuidString).inserted else { return nil }
        rewards.count += 1
        let stored: [String: Any] = ["day": day, "count": rewards.count, "ids": Array(rewards.ids)]
        defaults.set(stored, forKey: claimKey(owner))
        dailyRewards = rewards
        return rewardGB
    }

    private var currentLocks: CloudFileLocks? {
        guard let limit = capacityBytes, let currentInventory else { return nil }
        if let cachedLocks, cachedLocks.limit == limit { return cachedLocks.files }
        let files = currentInventory.allocation(capacity: limit)
        cachedLocks = (limit, files)
        return files
    }

    func isLocked(id: Int64) -> Bool? {
        if id == 0 { return false }
        guard currentInventory?.nodes[id] != nil, let locks = currentLocks,
              !locks.unknown.contains(id) else { return nil }
        return locks.locked.contains(id)
    }

    func isLocked(_ node: CloudDriveNode) -> Bool? {
        if let currentInventory, currentInventory.nodes[node.id] == nil,
           currentInventory.groupForNode[node.parentId] != nil {
            return isLocked(id: node.parentId)
        }
        return isLocked(id: node.id)
    }

    func canMove(_ node: CloudDriveNode) -> Bool {
        isLocked(node) == false && currentLocks?.restrictedMoves.contains(node.id) == false
    }

    func downloadNode(_ node: CloudDriveNode, api: APIClient, owner: ServiceID, refreshAddress: Bool) async throws -> CloudDriveNode {
        guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
        if isLocked(node) == nil {
            try await refresh(api: api, owner: owner, force: true)
            if isLocked(node) == nil, let inventory = currentInventory, inventory.totalBytes == nil {
                throw inventory.usageError
            }
        }
        try Task.checkCancellation()
        try requireUnlocked(node)
        if !refreshAddress, let listed = currentInventory?.nodes[node.id], !listed.isFolder,
           listed.parentId == node.parentId, listed.matchesStorageFile(node),
           listed.externalLinks?.nilIfBlank == node.externalLinks?.nilIfBlank {
            if !node.treeFileURLs.isEmpty || (node.treePlaylist != nil && listed.treeFileURLs.isEmpty) { return node }
            if !listed.needsDownloadRefresh { return listed.withFlowDetail(node.flowDetail) }
        }
        func fetch() async throws -> CloudDriveNode {
            let current = try await api.ownedCloudNode(node, owner: owner, checkParent: true)
            try Task.checkCancellation()
            guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
            guard current.matchesStorageFile(node) else {
                throw GlamoError.service("This file is no longer in your cloud drive.")
            }
            try requireUnlocked(current)
            return current
        }
        var current = try await fetch()
        for delay in [500, 1_000] {
            guard current.needsDownloadRefresh else { break }
            try await Task.sleep(for: .milliseconds(delay))
            current = try await fetch()
        }
        return refreshAddress ? current : current.withFlowDetail(node.flowDetail)
    }

    func requireShareable(_ node: CloudDriveNode, owner: ServiceID) throws {
        guard self.owner == owner, let current = currentInventory?.nodes[node.id],
              current.parentId == node.parentId, current.isFolder == node.isFolder else {
            throw GlamoError.service("This file is no longer in your cloud drive.")
        }
        try requireUnlocked(current)
        guard let safety = source?.shareSafety, let inventory = currentInventory else { throw CloudSpaceError.unavailable }
        let children = current.isFolder ? Dictionary(grouping: inventory.nodes.values, by: \.parentId) : [:]
        var pending = [current]
        var visited = Set<Int64>()
        while let item = pending.popLast() {
            guard visited.insert(item.id).inserted else { throw CloudSpaceError.unavailable }
            if item.isFolder, item.childrenSyncStatus == 2, !inventory.expanded.contains(item.id) {
                throw CloudSpaceError.unavailable
            }
            guard ShareSafety.allowsName(item.name), !safety.isBlocked(item.externalLinks) else {
                throw GlamoError.service("This item can’t be shared under the content rules.")
            }
            if let nested = children[item.id] { pending.append(contentsOf: nested) }
        }
        guard currentLocks?.restrictedMoves.contains(node.id) == false else {
            throw GlamoError.service("This item is locked. Free up cloud space to unlock it.")
        }
    }

    func node(forLink link: String, owner: ServiceID) -> CloudDriveNode? {
        guard self.owner == owner, let currentInventory,
              let ids = currentInventory.idsByLink[link] else { return nil }
        let id = ids.first(where: { isLocked(id: $0) == false }) ?? ids.first
        return id.flatMap { currentInventory.nodes[$0] }
    }

    func resolveNode(forLink link: String, api: APIClient, owner: ServiceID) async throws -> CloudDriveNode? {
        try await refresh(api: api, owner: owner, resolving: link)
        guard currentInventory != nil else { throw CloudSpaceError.unavailable }
        return node(forLink: link, owner: owner)
    }

    func ensurePlan(commerce: CommerceStore, owner: ServiceID) async throws {
        let api = commerce.api
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        let invalidPolicy = commerce.release?.cloudStoragePolicy.map { $0.baseGB == nil } ?? false
        if commerce.storageAccess == .unknown || commerce.release == nil || (invalidPolicy && !commerce.hasVerifiedMembership) {
            await commerce.refresh()
        }
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        configure(owner: owner, access: commerce.storageAccess, policy: commerce.release?.cloudStoragePolicy)
        guard capacityBytes != nil, commerce.release != nil || commerce.hasVerifiedMembership else {
            throw CloudSpaceError.missingPlan
        }
    }

    func refreshPlanAndUsage(commerce: CommerceStore, owner: ServiceID) async throws {
        let api = commerce.api
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        await commerce.refresh()
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        configure(owner: owner, access: commerce.storageAccess, policy: commerce.release?.cloudStoragePolicy)
        try await refresh(api: api, owner: owner, force: true)
    }

    func refresh(api: APIClient, owner: ServiceID, force: Bool = false, resolving link: String? = nil) async throws {
        guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
        updateDay()
        source = api
        let revision = api.cloudDriveRevision
        if let loading, loading.revision == revision {
            try await loading.task.value
            try Task.checkCancellation()
            guard self.owner == owner, api.session?.userId == owner,
                  api.cloudDriveRevision == revision else { throw CancellationError() }
            if let link, let inventory = currentInventory, inventory.needsLookup(link) {
                try await refresh(api: api, owner: owner, resolving: link)
            }
            return
        }
        let reloadNodes = force || usedBytes == nil
        if !reloadNodes, let inventory = currentInventory, !inventory.needsLookup(link) { return }
        let previous = inventory
        loading?.task.cancel()
        let ticket = UUID()
        generation = ticket
        refreshError = nil
        isRefreshing = true
        let task = Task { @MainActor in
            defer {
                if self.generation == ticket {
                    self.isRefreshing = false
                    self.loading = nil
                }
            }
            do {
                let updated = try await CloudSpaceInventory.load(api: api, owner: owner, resolving: link,
                                                                previous: previous, reloadNodes: reloadNodes)
                try Task.checkCancellation()
                guard self.generation == ticket, self.owner == owner, api.session?.userId == owner,
                      api.cloudDriveRevision == revision else { throw CancellationError() }
                self.inventory = updated
                self.loadedRevision = revision
                api.confirmedCloudSizes.confirmListing(owner: owner, listed: Set(updated.nodes.keys))
                api.confirmedCloudSizes.rememberFiles(updated.recoveredFiles, owner: owner)
                if let bytes = updated.totalBytes {
                    if self.lastKnownUsage != bytes {
                        self.lastKnownUsage = bytes
                        self.defaults.set(bytes, forKey: self.usageKey(owner))
                    }
                } else {
                    self.refreshError = updated.usageError.localizedDescription
                }
                self.confirmedCopies = nil
            } catch {
                if self.generation == ticket, api.cloudDriveRevision == revision, !(error is CancellationError) {
                    self.loadedRevision = nil
                    self.refreshError = error.localizedDescription
                }
                throw error
            }
        }
        loading = (revision, task)
        try await task.value
        try Task.checkCancellation()
    }

    private func completeCopySize(link: String, isFolder: Bool, expected: Int64?, parentID: Int64) -> Int64? {
        guard let currentInventory, let ids = currentInventory.idsByLink[link] else { return nil }
        for id in ids {
            guard let node = currentInventory.nodes[id], node.parentId == parentID, node.isFolder == isFolder,
                  let bytes = currentInventory.subtreeBytes[id] else { continue }
            guard expected.map({ $0 == bytes }) ?? (!isFolder && bytes > 0) else { continue }
            if isFolder, let original = node.displayFileSize, original != bytes { continue }
            return bytes
        }
        return nil
    }

    func hasSavedCopy(_ item: DriveCollection, owner: ServiceID, parentID: Int64 = 0) -> Bool {
        guard self.owner == owner, let source, source.session?.userId == owner,
              let link = item.externalLinks?.nilIfBlank else { return false }
        if let confirmedCopies, confirmedCopies.parentID == parentID, confirmedCopies.revision == source.cloudDriveRevision,
           confirmedCopies.foldersByLink[link] == item.isFolder { return true }
        let bytes = previews[link]?.bytes ?? item.byteCount.flatMap { $0 > 0 ? $0 : nil }
        return completeCopySize(link: link, isFolder: item.isFolder, expected: bytes, parentID: parentID) != nil
    }

    func historyNode(_ id: Int64, owner: ServiceID) -> CloudDriveNode? {
        guard self.owner == owner else { return nil }
        return currentInventory?.nodes[id]
    }

    func cachedFolderCover(_ folder: CloudDriveNode, owner: ServiceID) -> URL? {
        guard self.owner == owner, folder.isFolder, let inventory = currentInventory,
              let safety = source?.shareSafety, !safety.isBlocked(folder.externalLinks),
              isLocked(folder) == false, let files = inventory.fileIDsByFolder[folder.id] else { return nil }
        for id in files {
            guard let file = inventory.nodes[id], let cover = file.coverURL,
                  isLocked(id: id) == false, !safety.isBlocked(file.externalLinks),
                  ShareSafety.allowsName(file.name) else { continue }
            return cover
        }
        return nil
    }

    var recentSaves: [CloudDriveNode] {
        currentInventory?.recentSaves ?? []
    }

    func matchingFiles(_ text: String, owner: ServiceID) -> [CloudDriveNode] {
        guard self.owner == owner, !text.isEmpty, let inventory = currentInventory else { return [] }
        return inventory.nodes.values.filter { $0.name.localizedStandardContains(text) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    struct Selection {
        let files: [DriveCollection]
        let sizes: [String: Int64]
        let bytes: Int64
        let revision: UInt
    }

    func measure(_ items: [DriveCollection], api: APIClient, owner: ServiceID, parentID: Int64 = 0, repeatSaved: Bool = false) async throws -> Selection {
        try await prepareForWrite(api: api, owner: owner)
        if parentID != 0 {
            guard let folder = currentInventory?.nodes[parentID], folder.isFolder else { throw CloudSpaceError.unavailable }
            try requireUnlocked(folder)
        }
        let revision = api.cloudDriveRevision
        guard !items.isEmpty else { throw CloudSpaceError.unavailable }
        var seen = Set<String>()
        var links: [String] = []
        var files: [DriveCollection] = []
        for item in items {
            guard api.shareSafety.allows(item) else { throw GlamoError.service("This share is hidden.") }
            guard let link = item.externalLinks?.nilIfBlank else { throw GlamoError.invalidResponse }
            if seen.insert(link).inserted { links.append(link); files.append(item) }
        }

        let now = ContinuousClock.now
        previews = previews.filter { $0.value.expires > now || currentInventory?.idsByLink[$0.key] != nil }
        var sizes: [String: Int64] = [:]
        for (link, file) in zip(links, files) {
            if let preview = previews[link], preview.expires > now {
                sizes[link] = preview.bytes
            } else if !file.isFolder, let bytes = completeCopySize(link: link, isFolder: false, expected: file.byteCount, parentID: parentID) {
                sizes[link] = bytes
            }
        }
        let missing = zip(links, files).filter { sizes[$0.0] == nil }
        try await withThrowingTaskGroup(of: (String, Int64).self) { group in
            var queue = missing.makeIterator()
            var running = 0
            while true {
                try Task.checkCancellation()
                while running < 4, let (link, file) = queue.next() {
                    running += 1
                    group.addTask {
                        let size = try await api.bindingSize(link: link, file: file, owner: owner)
                        return (link, size)
                    }
                }
                guard let (link, size) = try await group.next() else { break }
                running -= 1
                sizes[link] = size
                if self.owner == owner, api.session?.userId == owner {
                    previews[link] = (size, ContinuousClock.now.advanced(by: .seconds(20)))
                }
            }
        }
        guard api.cloudDriveRevision == revision, self.owner == owner, api.session?.userId == owner else {
            throw CloudSpaceError.unavailable
        }
        var sum: Int64 = 0
        var additions: [DriveCollection] = []
        for (link, file) in zip(links, files) {
            guard let bytes = sizes[link], bytes >= 0 else { throw CloudSpaceError.unavailable }
            if !repeatSaved, completeCopySize(link: link, isFolder: file.isFolder, expected: bytes, parentID: parentID) != nil { continue }
            guard bytes <= Int64.max - sum else { throw CloudSpaceError.unavailable }
            sum += bytes
            additions.append(file)
        }
        return Selection(files: additions, sizes: sizes, bytes: sum, revision: revision)
    }

    struct BatchResult {
        var confirmed = Set<String>()
        var failure: Error?
        var newlySaved = Set<String>()
        var savedVideo = false
    }

    func saveSelection(_ items: [DriveCollection], api: APIClient, owner: ServiceID, parentID: Int64 = 0,
                       repeatSaved: Bool = false, isCurrent: () -> Bool = { true }) async throws -> BatchResult {
        guard !isSaving else { throw CloudSpaceError.unavailable }
        pendingSaves += 1
        defer { pendingSaves -= 1 }
        let plan = try await measure(items, api: api, owner: owner, parentID: parentID, repeatSaved: repeatSaved)
        var result = BatchResult()
        let links = plan.files.compactMap(\.externalLinks)
        result.confirmed = Set(plan.sizes.keys).subtracting(links)
        var outstanding = plan.bytes
        var revision = plan.revision
        for start in stride(from: 0, to: links.count, by: 100) {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            updateDay()
            guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
            guard revision == api.cloudDriveRevision, let remainingBytes else {
                let error: CloudSpaceError = capacityBytes == nil ? .missingPlan : currentInventory?.usageError ?? .incompleteListing
                if start == 0 { throw error }
                result.failure = error
                break
            }
            guard outstanding <= remainingBytes else {
                if start == 0 { throw CloudSpaceError.insufficientSpace }
                result.failure = CloudSpaceError.insufficientSpace
                break
            }
            let end = min(start + 100, links.count)
            let batch = Array(links[start..<end])
            let expected = Dictionary(uniqueKeysWithValues: zip(batch, plan.files[start..<end].map(\.isFolder)))
            var failure: Error?
            do {
                let before = currentInventory
                let nodes = try await api.bindCloudLinks(batch, parentID: parentID, owner: owner)
                var ids = Set<Int64>()
                var valid = Set<String>()
                var added = Set<String>()
                let verified = try nodes.map { node in
                    guard let link = node.externalLinks, let bytes = plan.sizes[link],
                          expected[link] == node.isFolder, node.parentId == parentID,
                          ids.insert(node.id).inserted, valid.insert(link).inserted else { throw GlamoError.invalidResponse }
                    if before?.nodes[node.id] == nil { added.insert(link) }
                    return try node.verifiedBinding(expectedBytes: bytes)
                }
                api.confirmedCloudSizes.recordBindings(verified, owner: owner)
                result.confirmed.formUnion(valid)
                result.newlySaved.formUnion(added)
                if valid.count != batch.count { failure = GlamoError.invalidResponse }
            } catch { failure = error }

            try api.confirmCloudDriveChange(owner: owner)
            revision = api.cloudDriveRevision
            do { try await refresh(api: api, owner: owner) }
            catch {
                if end < links.count || failure != nil { result.failure = failure ?? error }
                break
            }
            for link in batch {
                guard let bytes = plan.sizes[link], let folder = expected[link] else { continue }
                if completeCopySize(link: link, isFolder: folder, expected: bytes, parentID: parentID) != nil { result.confirmed.insert(link) }
                outstanding -= bytes
            }
            if !batch.allSatisfy({ result.confirmed.contains($0) }) {
                result.failure = failure ?? GlamoError.invalidResponse
                break
            }
        }
        try Task.checkCancellation()
        guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
        if revision == api.cloudDriveRevision, !result.confirmed.isEmpty {
            var kinds: [String: Bool] = [:]
            for item in items {
                if let link = item.externalLinks, result.confirmed.contains(link) { kinds[link] = item.isFolder }
            }
            confirmedCopies = (revision, parentID, kinds)
        }
        result.savedVideo = plan.files.contains { item in
            item.isSharedVideo && result.newlySaved.contains(item.externalLinks ?? "")
        }
        return result
    }

    func prepareForWrite(api: APIClient, owner: ServiceID) async throws {
        guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
        try await refresh(api: api, owner: owner)
        guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
        guard let currentInventory else { throw CloudSpaceError.incompleteListing }
        guard currentInventory.totalBytes != nil else { throw currentInventory.usageError }
    }
}

private struct CloudSpaceInventory {
    private struct SizeSource: Hashable, Sendable {
        let link: String
        let isFolder: Bool
    }

    private struct RecoveredSize {
        let bytes: Int64
        let expires: ContinuousClock.Instant
    }

    let nodes: [Int64: CloudDriveNode]
    let fileIDsByFolder: [Int64: [Int64]]
    let groupForNode: [Int64: Int64]
    let idsByLink: [String: [Int64]]
    let totalBytes: Int64?
    let subtreeBytes: [Int64: Int64]
    var usageError: CloudSpaceError {
        let unknown = nodes.values.lazy.filter { node in
            guard !node.isFolder, let group = groupForNode[node.id] else { return false }
            return subtreeBytes[node.id] == nil && subtreeBytes[group] == nil
        }
        guard let node = unknown.min(by: { $0.id < $1.id }) else { return .incompleteListing }
        return .missingSize(String(node.name.prefix(64)))
    }
    var recoveredFiles: [CloudDriveNode] {
        nodes.values.compactMap { node in
            guard !node.isFolder, node.measuredFileBytes == nil, let bytes = subtreeBytes[node.id], bytes > 0 else { return nil }
            return try? node.verifiedBinding(expectedBytes: bytes)
        }
    }
    let expanded: Set<Int64>
    let childCounts: [Int64: Int]
    private let groups: [(id: Int64, bytes: Int64?)]
    var recentSaves: [CloudDriveNode] {
        groups.suffix(10).reversed().compactMap { nodes[$0.id] }
    }
    private let shareSizes: [SizeSource: RecoveredSize]

    func needsLookup(_ link: String?) -> Bool {
        guard let link else { return false }
        return idsByLink[link] == nil && nodes.values.contains { $0.isFolder && !expanded.contains($0.id) }
    }

    @MainActor
    static func load(api: APIClient, owner: ServiceID, resolving link: String?,
                     previous: Self?, reloadNodes: Bool) async throws -> Self {
        let writes = api.confirmedCloudSizes.pendingWrites(owner: owner)
        func readPages(parentID: Int64?, pageSize: Int) async throws -> [CloudDriveNode] {
            var seen: [Int64: CloudDriveNode] = [:]
            var page = 1
            var expected: Int?
            while true {
                try Task.checkCancellation()
                let response = try await api.cloudDrivePage(parentID: parentID, keyword: nil, page: page, owner: owner, pageSize: pageSize)
                guard expected == nil || response.total == expected else { throw CloudSpaceError.incompleteListing }
                expected = response.total
                let previousCount = seen.count
                for node in response.list {
                    guard parentID == nil || parentID == node.parentId else { throw CloudSpaceError.incompleteListing }
                    if let existing = seen[node.id] {
                        guard existing.parentId == node.parentId, existing.isFolder == node.isFolder,
                              existing.childrenSyncStatus == node.childrenSyncStatus, existing.fileSize == node.fileSize,
                              existing.matchesStorageFile(node) else { throw CloudSpaceError.incompleteListing }
                        continue
                    }
                    seen[node.id] = node
                }
                if seen.count == response.total { return Array(seen.values) }
                guard seen.count > previousCount, seen.count < response.total else { throw CloudSpaceError.incompleteListing }
                page += 1
            }
        }

        func allPages(parentID: Int64?) async throws -> [CloudDriveNode] {
            do { return try await readPages(parentID: parentID, pageSize: 100) }
            catch CloudSpaceError.incompleteListing {
                return try await readPages(parentID: parentID, pageSize: CloudDrivePage.pageSize)
            }
        }

        func contents(of parent: Int64) async throws -> [CloudDriveNode] {
            let children = try await allPages(parentID: parent)
            let expected = writes.filter { $0.value == parent }.keys
            guard !expected.isEmpty, !Set(expected).isSubset(of: children.map(\.id)) else { return children }
            try await Task.sleep(for: .milliseconds(250))
            return try await allPages(parentID: parent)
        }

        var nodes: [Int64: CloudDriveNode]
        var expanded: Set<Int64>
        if !reloadNodes, let previous {
            nodes = previous.nodes
            expanded = previous.expanded
        } else {
            nodes = Dictionary(uniqueKeysWithValues: try await contents(of: 0).map { ($0.id, $0) })
            expanded = []
        }
        let locatingLink = link.map { target in !nodes.values.contains { $0.externalLinks == target } } ?? false
        var pending = nodes.values.filter(\.isFolder)
        while let folder = pending.popLast() {
            guard !expanded.contains(folder.id) else { continue }
            let needsChildren = !folder.isBoundFolder || folder.childrenSyncStatus == 2
                || (folder.fileSize ?? 0) <= 0 || locatingLink || writes.values.contains(folder.id)
            guard needsChildren else { continue }
            let children: [CloudDriveNode]
            do {
                children = try await contents(of: folder.id)
            } catch is CancellationError {
                throw CancellationError()
            } catch GlamoError.unauthorized {
                throw GlamoError.unauthorized
            } catch {
                try Task.checkCancellation()
                let hasTotal = (folder.fileSize ?? 0) > 0
                let canMeasure = folder.childrenSyncStatus != 2 && folder.externalLinks?.nilIfBlank != nil
                guard folder.isBoundFolder, !locatingLink, !writes.values.contains(folder.id),
                      hasTotal || canMeasure else { throw error }
                continue
            }
            expanded.insert(folder.id)
            for child in children {
                guard nodes[child.id] == nil else { throw CloudSpaceError.incompleteListing }
                nodes[child.id] = child
                if child.isFolder { pending.append(child) }
            }
        }
        try Task.checkCancellation()
        guard writes.keys.allSatisfy({ nodes[$0] != nil }) else { throw CloudSpaceError.incompleteListing }
        var recoveredSizes: [Int64: Int64] = [:]
        if let previous {
            for node in nodes.values where !node.isFolder && (node.fileSize ?? 0) <= 0 {
                guard let old = previous.nodes[node.id], !old.isFolder,
                      old.storageSourceID == node.storageSourceID, old.externalLinks == node.externalLinks,
                      node.storageSourceID != nil || (node.createTime != nil && old.createTime == node.createTime),
                      let bytes = previous.subtreeBytes[node.id], bytes > 0 else { continue }
                recoveredSizes[node.id] = bytes
            }
        }
        var shareSizes: [SizeSource: RecoveredSize] = [:]
        var missingSizes: [SizeSource: [Int64]] = [:]
        func coveredByFolder(_ node: CloudDriveNode) -> Bool {
            var parentID = node.parentId
            while let parent = nodes[parentID] {
                if parent.isBoundFolder, (recoveredSizes[parentID] ?? parent.fileSize ?? 0) > 0 { return true }
                parentID = parent.parentId
            }
            return false
        }
        for node in nodes.values {
            try Task.checkCancellation()
            if node.isFolder {
                guard node.isBoundFolder, node.childrenSyncStatus != 2 else { continue }
            }
            guard let link = node.externalLinks?.nilIfBlank else { continue }
            let source = SizeSource(link: DriveCollection.linkID(link), isFolder: node.isFolder)
            if let bytes = recoveredSizes[node.id] ?? node.fileSize, bytes > 0 {
                if !node.isFolder, shareSizes[source] == nil {
                    shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
                }
            } else if !coveredByFolder(node) {
                missingSizes[source, default: []].append(node.id)
            }
        }
        let unresolved = missingSizes.keys.filter { source in
            guard shareSizes[source] == nil else { return false }
            if !source.isFolder, let recent = api.recentFileSize(link: source.link, owner: owner) {
                shareSizes[source] = RecoveredSize(bytes: recent.bytes, expires: recent.expires)
                return false
            }
            if !source.isFolder, let cached = previous?.shareSizes[source], cached.expires > .now {
                shareSizes[source] = cached
                return false
            }
            return true
        }
        var mediaLinks: [Int64: String] = [:]
        for node in nodes.values where node.needsStorageMediaKind {
            guard let link = node.externalLinks.map(DriveCollection.linkID)?.nilIfBlank else { continue }
            if let old = previous?.nodes[node.id], old.externalLinks == node.externalLinks,
               old.storageSourceID == node.storageSourceID, let kind = old.storageMediaKind {
                nodes[node.id]?.storageMediaKind = kind
            } else {
                mediaLinks[node.id] = link
            }
        }
        let links = Set(unresolved.map(\.link)).union(mediaLinks.values)
        let details = (try? await api.cloudResourceDetails(links: Array(links), owner: owner)) ?? [:]
        for (id, link) in mediaLinks {
            nodes[id]?.storageMediaKind = details[link]?.mediaKind
        }
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        var unmeasured: [(SizeSource, DriveCollection?)] = []
        for source in unresolved {
            let detail = details[source.link]
            if let detail, detail.isFolder == source.isFolder, let bytes = detail.byteCount, bytes > 0 {
                shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
            } else {
                unmeasured.append((source, detail))
            }
        }
        try await withThrowingTaskGroup(of: (SizeSource, Int64?).self) { group in
            var pending = unmeasured.makeIterator()
            var running = 0
            while true {
                try Task.checkCancellation()
                while running < 2, let (source, detail) = pending.next() {
                    group.addTask(priority: .utility) {
                        if let bytes = try? await api.previewBinding(link: source.link, owner: owner), bytes > 0 || source.isFolder {
                            return (source, bytes)
                        }
                        try Task.checkCancellation()
                        let bytes = try? await api.bytesToSave(link: source.link, knownBytes: nil,
                                                              isFolder: source.isFolder, owner: owner, detail: detail)
                        return (source, bytes)
                    }
                    running += 1
                }
                guard let (source, bytes) = try await group.next() else { break }
                running -= 1
                if let bytes, bytes > 0 || source.isFolder {
                    shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
                }
            }
        }
        try Task.checkCancellation()
        for (source, ids) in missingSizes {
            guard let bytes = shareSizes[source]?.bytes else { continue }
            for id in ids { recoveredSizes[id] = bytes }
        }
        func needsSize(_ node: CloudDriveNode) -> Bool {
            !node.isFolder && node.measuredFileBytes == nil && recoveredSizes[node.id] == nil && !coveredByFolder(node)
        }
        var missing = nodes.values.filter(needsSize)
        if !missing.isEmpty {
            var known = CloudFileSizeIndex()
            for node in nodes.values where !node.isFolder {
                known.add(sourceID: node.storageSourceID, link: node.externalLinks, bytes: recoveredSizes[node.id] ?? node.fileSize)
            }
            for node in missing { recoveredSizes[node.id] = known.size(for: node) }
            missing = missing.filter(needsSize)
            if !missing.isEmpty, let listing = try? await allPages(parentID: nil) {
                for file in listing where !file.isFolder {
                    guard let original = nodes[file.id], !original.isFolder, original.parentId == file.parentId,
                          original.matchesStorageFile(file), let bytes = file.fileSize, bytes > 0 else { continue }
                    if needsSize(original) { recoveredSizes[file.id] = bytes }
                    known.add(sourceID: file.storageSourceID, link: file.externalLinks, bytes: bytes)
                }
                for node in missing where needsSize(node) { recoveredSizes[node.id] = known.size(for: node) }
            }
        }
        let parents = Set(missing.filter(needsSize).map(\.parentId))
        if !parents.isEmpty {
            let byParent = Dictionary(grouping: nodes.values, by: \.parentId)
            for id in parents {
                try Task.checkCancellation()
                guard api.session?.userId == owner else { throw GlamoError.unauthorized }
                guard let folder = nodes[id], folder.isBoundFolder,
                      let raw = folder.externalLinks?.nilIfBlank, let children = byParent[id] else { continue }
                let link = DriveCollection.linkID(raw)
                let unknown = children.filter(needsSize)
                let listing: CloudFolderListing?
                do { listing = try await sourceFiles(api: api, link: link, owner: owner) }
                catch is CancellationError { throw CancellationError() }
                catch GlamoError.unauthorized { throw GlamoError.unauthorized }
                catch is CloudSpaceError { continue }
                catch { listing = nil }
                try Task.checkCancellation()
                for node in unknown { recoveredSizes[node.id] = listing?.sizes.size(for: node) }
                let remaining = unknown.filter(needsSize)
                guard !remaining.isEmpty, folder.childrenSyncStatus == 2, children.allSatisfy({ !$0.isFolder }),
                      listing?.matches(children, recovered: recoveredSizes) ?? true else { continue }
                let measured: [Int64] = children.compactMap { recoveredSizes[$0.id] ?? $0.measuredFileBytes }
                guard let known = sum(measured), let preview = try? await api.bindingPreview(link: link, owner: owner),
                      preview.count == Int64(children.count), preview.bytes >= known,
                      preview.bytes - known >= Int64(remaining.count) else { continue }
                recoveredSizes[id] = preview.bytes
            }
        }
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        try Task.checkCancellation()
        return try Self(nodes: nodes, recoveredSizes: recoveredSizes, shareSizes: shareSizes, expanded: expanded)
    }

    @MainActor
    private static func sourceFiles(api: APIClient, link: String, owner: ServiceID) async throws -> CloudFolderListing {
        var listing = CloudFolderListing()
        var page = 1
        var expected: Int?
        var count = 0
        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            guard api.session?.userId == owner else { throw GlamoError.unauthorized }
            let response: LandingResourcePage
            do { response = try await api.collectionPage(link: link, page: page) }
            catch is CancellationError { throw CancellationError() }
            catch GlamoError.unauthorized { throw GlamoError.unauthorized }
            catch where page > 1 { throw CloudSpaceError.incompleteListing }
            if let total = response.total {
                guard let number = Int(total.value), number >= 0, expected == nil || expected == number else {
                    throw CloudSpaceError.unavailable
                }
                expected = number
            }
            let previous = seen.count
            for entry in response.list {
                let file = entry.storageFile
                if let id = file?.sourceID ?? file?.link ?? entry.shortLinkAliases.first { seen.insert(id) }
                listing.add(file)
            }
            count += response.list.count
            if let expected {
                if count == expected { return listing }
                guard !response.list.isEmpty, count < expected else { throw CloudSpaceError.unavailable }
            } else if !response.hasMore(after: page) {
                return listing
            }
            guard seen.count > previous else { throw CloudSpaceError.incompleteListing }
            page += 1
        }
    }

    private init(nodes: [Int64: CloudDriveNode], recoveredSizes: [Int64: Int64],
                 shareSizes: [SizeSource: RecoveredSize], expanded: Set<Int64>) throws {
        self.nodes = nodes
        self.shareSizes = shareSizes
        self.expanded = expanded
        let children = Dictionary(grouping: nodes.values, by: \.parentId)
        childCounts = children.mapValues(\.count)
        var traversal: [(node: CloudDriveNode, group: Int64?)] = []
        var pending = (children[0] ?? []).map { (node: $0, group: Optional<Int64>.none) }
        var groupForNode: [Int64: Int64] = [:]
        var fileIDsByFolder: [Int64: [Int64]] = [:]
        var idsByLink: [String: [Int64]] = [:]
        var groupRoots: [CloudDriveNode] = []
        while let (node, parentGroup) = pending.popLast() {
            let group = parentGroup ?? (node.isBoundFolder || !node.isFolder ? node.id : nil)
            if group == node.id { groupRoots.append(node) }
            groupForNode[node.id] = group
            if !node.isFolder, node.parentId != 0 {
                fileIDsByFolder[node.parentId, default: []].append(node.id)
            }
            if let link = node.externalLinks?.nilIfBlank { idsByLink[link, default: []].append(node.id) }
            traversal.append((node, group))
            if let descendants = children[node.id] {
                guard node.isFolder else { throw CloudSpaceError.unavailable }
                pending.append(contentsOf: descendants.map { (node: $0, group: group) })
            }
        }
        guard traversal.count == nodes.count else { throw CloudSpaceError.unavailable }
        self.groupForNode = groupForNode
        self.fileIDsByFolder = fileIDsByFolder.mapValues { $0.sorted() }
        self.idsByLink = idsByLink.mapValues { $0.sorted() }

        var sizes: [Int64: Int64] = [:]
        for (node, _) in traversal.reversed() {
            if !node.isFolder {
                sizes[node.id] = recoveredSizes[node.id] ?? node.measuredFileBytes
            } else if node.isBoundFolder, let bytes = node.fileSize, bytes > 0 {
                sizes[node.id] = bytes
            } else {
                let parts = (children[node.id] ?? []).map { sizes[$0.id] }
                if node.isBoundFolder, (node.childrenSyncStatus != 2 && parts.isEmpty) || parts.contains(nil) {
                    sizes[node.id] = recoveredSizes[node.id].flatMap { $0 > 0 || parts.isEmpty ? $0 : nil }
                } else {
                    sizes[node.id] = Self.sum(parts)
                }
            }
        }
        let dated = groupRoots.map { (node: $0, date: LandingResource.creationDate($0.createTime)) }
        self.groups = dated.sorted {
            if $0.date != $1.date { return ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
            return $0.node.id < $1.node.id
        }.map { (id: $0.node.id, bytes: sizes[$0.node.id]) }
        self.subtreeBytes = sizes
        self.totalBytes = Self.sum((children[0] ?? []).map { sizes[$0.id] })
    }

    private static func sum(_ sizes: [Int64?]) -> Int64? {
        var sum: Int64 = 0
        for size in sizes {
            guard let size, size <= Int64.max - sum else { return nil }
            sum += size
        }
        return sum
    }

    func allocation(capacity: Int64) -> CloudFileLocks {
        var remaining: Int64? = capacity
        var overflowing = false
        var lockedGroups = Set<Int64>()
        var unknownGroups = Set<Int64>()
        for group in groups {
            if overflowing {
                lockedGroups.insert(group.id)
            } else if let bytes = group.bytes, let available = remaining {
                if bytes > available {
                    overflowing = true
                    lockedGroups.insert(group.id)
                } else {
                    remaining = available - bytes
                }
            } else {
                remaining = nil
                unknownGroups.insert(group.id)
            }
        }
        var locked = Set<Int64>()
        var unknown = Set<Int64>()
        for (id, group) in groupForNode {
            if lockedGroups.contains(group) { locked.insert(id) }
            if unknownGroups.contains(group) { unknown.insert(id) }
        }
        var restrictedMoves = locked.union(unknown)
        var pending = Array(restrictedMoves)
        while let id = pending.popLast() {
            if let parent = nodes[id]?.parentId, parent != 0, restrictedMoves.insert(parent).inserted {
                pending.append(parent)
            }
        }
        return (locked, unknown, restrictedMoves)
    }
}

struct CloudFolderListing {
    private(set) var sizes = CloudFileSizeIndex()
    private var files: [LandingResource.StorageFile] = []
    private var containsOtherItems = false

    mutating func add(_ file: LandingResource.StorageFile?) {
        guard let file else { containsOtherItems = true; return }
        files.append(file)
        sizes.add(sourceID: file.sourceID, link: file.link, bytes: file.bytes)
    }

    func matches(_ children: [CloudDriveNode], recovered: [Int64: Int64]) -> Bool {
        guard !containsOtherItems, !children.isEmpty, children.count == files.count else { return false }
        let useIDs = children.allSatisfy { $0.storageSourceID != nil } && files.allSatisfy { $0.sourceID != nil }
        var unmatched: [String: LandingResource.StorageFile] = [:]
        for file in files {
            guard let key = useIDs ? file.sourceID : file.link, unmatched[key] == nil else { return false }
            unmatched[key] = file
        }
        for node in children {
            let link = node.externalLinks?.nilIfBlank.map(DriveCollection.linkID)
            guard !node.isFolder, let key = useIDs ? node.storageSourceID : link,
                  let file = unmatched.removeValue(forKey: key) else { return false }
            if let id = node.storageSourceID, let source = file.sourceID, id != source { return false }
            if let link, let other = file.link, link != other { return false }
            if let size = recovered[node.id] ?? node.measuredFileBytes, let bytes = file.bytes, bytes != size { return false }
        }
        return unmatched.isEmpty
    }
}

struct CloudFileSizeIndex {
    private var bySource: [String: Int64] = [:]
    private var byLink: [String: Int64] = [:]

    mutating func add(sourceID: String?, link: String?, bytes: Int64?) {
        guard let bytes, bytes > 0 else { return }
        if let id = sourceID?.nilIfBlank, id != "0" {
            bySource[id] = bySource[id].map { $0 == bytes ? bytes : 0 } ?? bytes
        }
        if let raw = link?.nilIfBlank, let key = DriveCollection.linkID(raw).nilIfBlank {
            byLink[key] = byLink[key].map { $0 == bytes ? bytes : 0 } ?? bytes
        }
    }

    func size(for node: CloudDriveNode) -> Int64? {
        guard !node.isFolder else { return nil }
        let source = node.storageSourceID.flatMap { bySource[$0] }
        let link = node.externalLinks.flatMap { byLink[DriveCollection.linkID($0)] }
        if let source, let link, source != link { return nil }
        guard let value = source ?? link, value > 0 else { return nil }
        return value
    }
}

private extension CloudDriveNode {
    func matchesStorageFile(_ other: CloudDriveNode) -> Bool {
        if let a = storageSourceID, let b = other.storageSourceID, a != b { return false }
        if let a = externalLinks?.nilIfBlank, let b = other.externalLinks?.nilIfBlank,
           DriveCollection.linkID(a) != DriveCollection.linkID(b) { return false }
        if let a = createTime, let b = other.createTime, a != b { return false }
        return true
    }

    var measuredFileBytes: Int64? {
        guard let fileSize, fileSize > 0 || (externalLinks?.nilIfBlank == nil && !isUploadedMovie) else { return nil }
        return fileSize
    }

    var isBoundFolder: Bool { isFolder && (storageSourceID != nil || externalLinks?.nilIfBlank != nil) }
}
