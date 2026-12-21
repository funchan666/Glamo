import Combine
import Foundation

enum CloudSpaceError: LocalizedError {
    case insufficientSpace, unavailable

    var errorDescription: String? {
        switch self {
        case .insufficientSpace: return L10n.text("Not enough cloud space")
        case .unavailable: return L10n.text("Cloud space could not be calculated.")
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
    @Published private var plus: Bool?
    @Published private var policy = CloudStoragePolicy.standard
    @Published private var dailyRewards = DailyRewards()
    @Published private(set) var nextReset = CloudSpaceStore.reset(after: Date())
    @Published private var inventory: CloudSpaceInventory?
    @Published private var lockedIDs = Set<Int64>()
    @Published private var unknownIDs = Set<Int64>()
    private var restrictedMoveIDs = Set<Int64>()
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshError: String?

    private weak var source: APIClient?
    private var loadedRevision: UInt?
    private var loading: (revision: UInt, task: Task<Void, Error>)?
    private var generation = UUID()
    @Published private var pendingSaves = 0
    private let defaults: UserDefaults
    private var previews: [String: (bytes: Int64, expires: ContinuousClock.Instant)] = [:]
    // A verified bind response can arrive before the directory reflects the write.
    @Published private var confirmedCopies: (revision: UInt, foldersByLink: [String: Bool])?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var baseGB: Int? { policy.baseGB }
    var rewardGB: Int { policy.rewardGB }
    var capacityBytes: Int64? { policy.capacityBytes(isPlus: plus, rewardCount: dailyRewards.count) }
    var hasCurrentInventory: Bool { currentInventory != nil }
    var usedBytes: Int64? { currentInventory?.totalBytes }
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

    func configure(owner: ServiceID?, isPlus: Bool?, policy: CloudStoragePolicy?) {
        let policy = policy ?? .standard
        let ownerChanged = self.owner != owner
        let previousCapacity = capacityBytes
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
            refreshError = nil
        }
        if self.policy != policy { self.policy = policy }
        if plus != isPlus { plus = isPlus }
        readDailyRewards(at: Date())
        if ownerChanged || capacityBytes != previousCapacity { recalculateLocks() }
    }

    // Absolute UTC intervals keep the same deadline across time zones and DST.
    static func period(_ now: Date = Date()) -> Int {
        Int(floor((now.timeIntervalSince1970 - 4 * 3600) / 86_400))
    }

    private static func reset(after now: Date) -> Date {
        Date(timeIntervalSince1970: TimeInterval(period(now) + 1) * 86_400 + 4 * 3600)
    }

    private func claimKey(_ owner: ServiceID) -> String { "Ecloud.CloudSpaceReward.v1." + owner.value }

    func updateDay(at now: Date = Date()) {
        let previousCapacity = capacityBytes
        readDailyRewards(at: now)
        if capacityBytes != previousCapacity { recalculateLocks() }
    }

    private func readDailyRewards(at now: Date) {
        let deadline = Self.reset(after: now)
        if nextReset != deadline { nextReset = deadline }
        var recorded = DailyRewards()
        if let owner {
            let day = Self.period(now)
            let key = claimKey(owner)
            if let saved = defaults.dictionary(forKey: key), saved["day"] as? Int == day,
               let count = saved["count"] as? Int, count >= 0 {
                // Older ledgers also contain the GB awarded at the time. The
                // current policy now prices every completed reward for this day.
                let ids = Set(saved["ids"] as? [String] ?? [])
                recorded = DailyRewards(count: max(count, ids.count), ids: ids)
            } else if defaults.object(forKey: key) as? Int == day {
                // The first version stored only the day of a single reward.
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
        recalculateLocks()
        return rewardGB
    }

    private func recalculateLocks() {
        let result = capacityBytes.flatMap { inventory?.allocation(capacity: $0) }
        lockedIDs = result?.locked ?? []
        unknownIDs = result?.unknown ?? []
        restrictedMoveIDs = result?.restrictedMoves ?? []
    }

    func isLocked(id: Int64) -> Bool? {
        if id == 0 { return false }
        guard capacityBytes != nil, let currentInventory, currentInventory.nodes[id] != nil,
              !unknownIDs.contains(id) else { return nil }
        return lockedIDs.contains(id)
    }

    func isLocked(_ node: CloudDriveNode) -> Bool? {
        if let currentInventory, currentInventory.nodes[node.id] == nil,
           currentInventory.groupForNode[node.parentId] != nil {
            // Opening a lazily bound directory can materialize a child after the
            // inventory read. Its parent was charged as one saved folder.
            return isLocked(id: node.parentId)
        }
        return isLocked(id: node.id)
    }

    func canMove(_ node: CloudDriveNode) -> Bool {
        isLocked(node) == false && !restrictedMoveIDs.contains(node.id)
    }

    func requireShareable(_ node: CloudDriveNode, owner: ServiceID) throws {
        guard self.owner == owner, let current = currentInventory?.nodes[node.id],
              current.parentId == node.parentId, current.isFolder == node.isFolder else {
            throw GlamoError.service("This file is no longer in your cloud drive.")
        }
        try requireUnlocked(current)
        // A folder may itself be accessible even when it contains locked descendants.
        guard !restrictedMoveIDs.contains(node.id) else {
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

    // An explicit refresh reloads both the plan and the directory that uses it.
    func refreshPlanAndUsage(commerce: CommerceStore, owner: ServiceID) async throws {
        let api = commerce.api
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        await commerce.refresh()
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        configure(owner: owner, isPlus: commerce.storageMembership, policy: commerce.release?.cloudStoragePolicy)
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
            // A badge or capacity request can be in flight before an explicit link lookup.
            if let link, let inventory = currentInventory, inventory.needsLookup(link) {
                try await refresh(api: api, owner: owner, resolving: link)
            }
            return
        }
        if !force, let inventory = currentInventory, !inventory.needsLookup(link) { return }
        let previous = currentInventory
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
                                                                previous: previous, reloadNodes: force)
                try Task.checkCancellation()
                guard self.generation == ticket, self.owner == owner, api.session?.userId == owner,
                      api.cloudDriveRevision == revision else { throw CancellationError() }
                self.loadedRevision = revision
                self.inventory = updated
                self.confirmedCopies = nil
                self.recalculateLocks()
            } catch {
                if self.generation == ticket {
                    self.inventory = nil
                    self.loadedRevision = nil
                    if !(error is CancellationError) { self.refreshError = error.localizedDescription }
                }
                throw error
            }
        }
        loading = (revision, task)
        try await task.value
        try Task.checkCancellation()
    }

    private func completeCopySize(link: String, isFolder: Bool, expected: Int64?) -> Int64? {
        guard let currentInventory, let ids = currentInventory.idsByLink[link] else { return nil }
        for id in ids {
            guard let node = currentInventory.nodes[id], node.parentId == 0, node.isFolder == isFolder,
                  let bytes = currentInventory.subtreeBytes[id] else { continue }
            // Search can omit a video's size. Only an individual file can be identified
            // by an exact binding and a known positive size without a source estimate.
            guard expected.map({ $0 == bytes }) ?? (!isFolder && bytes > 0) else { continue }
            // A synced folder can keep its old source size after a child is removed.
            if isFolder, let original = node.displayFileSize, original != bytes { continue }
            return bytes
        }
        return nil
    }

    func hasSavedCopy(_ item: DriveCollection, owner: ServiceID) -> Bool {
        guard self.owner == owner, let source, source.session?.userId == owner,
              let link = item.externalLinks?.nilIfBlank else { return false }
        if let confirmedCopies, confirmedCopies.revision == source.cloudDriveRevision,
           confirmedCopies.foldersByLink[link] == item.isFolder { return true }
        // A folder's own fileSize can be zero even when it has unsaved descendants.
        let bytes = previews[link]?.bytes ?? (item.isFolder ? nil : item.byteCount)
        return completeCopySize(link: link, isFolder: item.isFolder, expected: bytes) != nil
    }

    func historyNode(_ id: Int64, owner: ServiceID) -> CloudDriveNode? {
        guard self.owner == owner else { return nil }
        return currentInventory?.nodes[id]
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

    func measure(_ items: [DriveCollection], api: APIClient, owner: ServiceID) async throws -> Selection {
        try await prepareSaveInventory(api: api, owner: owner)
        let revision = api.cloudDriveRevision
        guard self.owner == owner, api.session?.userId == owner, usedBytes != nil,
              !items.isEmpty else { throw CloudSpaceError.unavailable }
        var seen = Set<String>()
        var links: [String] = []
        var files: [DriveCollection] = []
        for item in items {
            guard let link = item.externalLinks?.nilIfBlank else { throw GlamoError.invalidResponse }
            if seen.insert(link).inserted { links.append(link); files.append(item) }
        }

        // The preview endpoint measures nested folders without materializing them. Reuse a
        // short-lived quote for the same guest between checkbox updates and confirmation.
        let now = ContinuousClock.now
        // Keep the source size for existing badges, but never reuse an expired
        // estimate to calculate the cost of a new save.
        previews = previews.filter { $0.value.expires > now || currentInventory?.idsByLink[$0.key] != nil }
        var sizes: [String: Int64] = [:]
        for (link, file) in zip(links, files) {
            if let preview = previews[link], preview.expires > now {
                sizes[link] = preview.bytes
            } else if !file.isFolder, let bytes = completeCopySize(link: link, isFolder: false, expected: file.byteCount) {
                sizes[link] = bytes
            }
        }
        let missing = links.filter { sizes[$0] == nil }
        try await withThrowingTaskGroup(of: (String, Int64).self) { group in
            var queue = missing.makeIterator()
            var running = 0
            while true {
                try Task.checkCancellation()
                while running < 4, let link = queue.next() {
                    running += 1
                    group.addTask {
                        let size = try await api.previewBinding(link: link, owner: owner)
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
            if completeCopySize(link: link, isFolder: file.isFolder, expected: bytes) != nil { continue }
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

    func saveSelection(_ items: [DriveCollection], api: APIClient, owner: ServiceID) async throws -> BatchResult {
        guard !isSaving else { throw CloudSpaceError.unavailable }
        pendingSaves += 1
        defer { pendingSaves -= 1 }
        try await refresh(api: api, owner: owner, force: true)
        let plan = try await measure(items, api: api, owner: owner)
        var result = BatchResult()
        let links = plan.files.compactMap(\.externalLinks)
        result.confirmed = Set(plan.sizes.keys).subtracting(links)
        var outstanding = plan.bytes
        var revision = plan.revision
        for start in stride(from: 0, to: links.count, by: 100) {
            try Task.checkCancellation()
            updateDay()
            guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
            guard revision == api.cloudDriveRevision, let remainingBytes else {
                result.failure = CloudSpaceError.unavailable
                break
            }
            guard outstanding <= remainingBytes else {
                result.failure = CloudSpaceError.insufficientSpace
                break
            }
            let end = min(start + 100, links.count)
            let batch = Array(links[start..<end])
            let expected = Dictionary(uniqueKeysWithValues: zip(batch, plan.files[start..<end].map(\.isFolder)))
            var failure: Error?
            do {
                let before = currentInventory
                let nodes = try await api.bindCloudLinks(batch, parentID: 0, owner: owner)
                var ids = Set<Int64>()
                var valid = Set<String>()
                var added = Set<String>()
                for node in nodes {
                    guard let link = node.externalLinks, let bytes = plan.sizes[link],
                          expected[link] == node.isFolder, node.parentId == 0, node.fileSize == bytes,
                          ids.insert(node.id).inserted, valid.insert(link).inserted else { throw GlamoError.invalidResponse }
                    if before?.nodes[node.id] == nil { added.insert(link) }
                }
                result.confirmed.formUnion(valid)
                result.newlySaved.formUnion(added)
                if valid.count != batch.count { failure = GlamoError.invalidResponse }
            } catch { failure = error }

            // Re-read after each write, including timeouts. An unconfirmed mutation is never replayed automatically.
            try api.confirmCloudDriveChange(owner: owner)
            revision = api.cloudDriveRevision
            do { try await refresh(api: api, owner: owner, force: true) }
            catch {
                if end < links.count || failure != nil { result.failure = failure ?? error }
                break
            }
            for link in batch {
                guard let bytes = plan.sizes[link], let folder = expected[link] else { continue }
                if completeCopySize(link: link, isFolder: folder, expected: bytes) != nil { result.confirmed.insert(link) }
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
            confirmedCopies = (revision, kinds)
        }
        result.savedVideo = plan.files.contains { item in
            item.isSharedVideo && result.newlySaved.contains(item.externalLinks ?? "")
        }
        return result
    }

    private func prepareSaveInventory(api: APIClient, owner: ServiceID) async throws {
        if source !== api || usedBytes == nil {
            try await refresh(api: api, owner: owner, force: currentInventory != nil)
        }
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
    let groupForNode: [Int64: Int64]
    let idsByLink: [String: [Int64]]
    let totalBytes: Int64?
    let subtreeBytes: [Int64: Int64]
    private let hasUnexpandedFolders: Bool
    private let groups: [(id: Int64, bytes: Int64?)]
    var recentSaves: [CloudDriveNode] {
        groups.suffix(10).reversed().compactMap { nodes[$0.id] }
    }
    private let shareSizes: [SizeSource: RecoveredSize]

    func needsLookup(_ link: String?) -> Bool {
        guard let link else { return false }
        return idsByLink[link] == nil && hasUnexpandedFolders
    }

    @MainActor
    static func load(api: APIClient, owner: ServiceID, resolving link: String?,
                     previous: Self?, reloadNodes: Bool) async throws -> Self {
        var pageSize = 50
        func allPages(parentID: Int64?) async throws -> [CloudDriveNode] {
            var result: [CloudDriveNode] = []
            var seen = Set<Int64>()
            var page = 1
            var expected: Int?
            while true {
                try Task.checkCancellation()
                let response: CloudDrivePage
                do {
                    response = try await api.cloudDrivePage(parentID: parentID, keyword: nil, page: page,
                                                            owner: owner, pageSize: pageSize)
                } catch let error as CloudDriveServiceError where page == 1 && pageSize != CloudDrivePage.pageSize
                    && (error.code == 400 || error.code == 422) {
                    pageSize = CloudDrivePage.pageSize
                    continue
                }
                guard response.total >= 0, expected == nil || response.total == expected else {
                    throw CloudSpaceError.unavailable
                }
                expected = response.total
                for node in response.list {
                    guard node.id > 0, node.parentId >= 0, parentID == nil || parentID == node.parentId,
                          seen.insert(node.id).inserted else { throw CloudSpaceError.unavailable }
                    result.append(node)
                }
                if result.count == response.total { return result }
                guard !response.list.isEmpty, result.count < response.total else { throw CloudSpaceError.unavailable }
                page += 1
            }
        }

        let initial: [CloudDriveNode]
        if !reloadNodes, let previous { initial = Array(previous.nodes.values) }
        else { initial = try await allPages(parentID: nil) }
        // A global query only returns materialized Ecloud rows. When the selected
        // link is missing, expand lazy folders before treating the link as unsaved.
        let needsOwnership = link.map { requested in !initial.contains { $0.externalLinks == requested } } ?? false
        func needsExpansion(_ node: CloudDriveNode, parentIDs: Set<Int64>) -> Bool {
            node.isBoundFolder && node.childrenSyncStatus != 2 && (needsOwnership || parentIDs.contains(node.id))
        }
        let initialParentIDs = Set(initial.map(\.parentId))
        var pending = initial
        var expanded = Set<Int64>()
        while let folder = pending.popLast() {
            guard needsExpansion(folder, parentIDs: initialParentIDs), expanded.insert(folder.id).inserted else { continue }
            // The parent-specific request asks the service to materialize its children.
            let children = try await allPages(parentID: folder.id)
            pending.append(contentsOf: children)
        }
        var materialized = initial
        if !expanded.isEmpty {
            // The global listing now includes the inserted rows and updated sync flags.
            // An in-progress folder can temporarily return zero children.
            materialized = try await allPages(parentID: nil)
            let parentIDs = Set(materialized.map(\.parentId))
            guard !materialized.contains(where: { needsExpansion($0, parentIDs: parentIDs) }) else {
                throw CloudSpaceError.unavailable
            }
        }
        // Uploads have no short link for a Flow lookup. A folder listing can
        // already have their metadata while the global listing is catching up.
        var positions = Dictionary(uniqueKeysWithValues: materialized.indices.map { (materialized[$0].id, $0) })
        var parents = Set(materialized.compactMap { node -> Int64? in
            guard !node.isFolder, node.externalLinks?.nilIfBlank == nil,
                  node.fileSize == nil || (node.isUploadedMovie && node.fileSize == 0) else { return nil }
            return node.parentId
        })
        let pendingUploads = api.uploadSizes.awaitingGlobalListing(owner: owner, listed: Set(positions.keys))
        if !pendingUploads.isEmpty { parents.insert(0) }
        for parent in parents {
            try Task.checkCancellation()
            guard let children = try? await allPages(parentID: parent) else { continue }
            for child in children where !child.isFolder {
                if let index = positions[child.id] {
                    let original = materialized[index]
                    guard !original.isFolder, original.parentId == parent,
                          original.externalLinks?.nilIfBlank == nil,
                          (original.fileSize ?? 0) <= 0, (child.fileSize ?? 0) > 0 else { continue }
                    materialized[index] = child
                } else if parent == 0, pendingUploads.contains(child.id) {
                    // Only add a node actually returned by this account's root.
                    positions[child.id] = materialized.count
                    materialized.append(child)
                }
            }
        }
        try Task.checkCancellation()
        let nodes = Dictionary(uniqueKeysWithValues: materialized.map { ($0.id, $0) })
        let parentIDs = Set(materialized.map(\.parentId))
        var shareSizes: [SizeSource: RecoveredSize] = [:]
        var missingSizes: [SizeSource: [Int64]] = [:]
        for node in materialized {
            try Task.checkCancellation()
            // A previously unexpanded saved folder represents its whole source
            // directory. Once synced, only its actual Ecloud children contribute.
            if node.isFolder {
                guard node.isBoundFolder, node.childrenSyncStatus != 2, !parentIDs.contains(node.id) else { continue }
            }
            guard let link = node.externalLinks?.nilIfBlank else { continue }
            let source = SizeSource(link: link, isFolder: node.isFolder)
            if let bytes = node.fileSize, bytes > 0 {
                if node.isFolder, shareSizes[source] == nil {
                    shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
                }
            } else {
                missingSizes[source, default: []].append(node.id)
            }
        }
        let unresolved = missingSizes.keys.filter { source in
            guard shareSizes[source] == nil else { return false }
            if let cached = previous?.shareSizes[source], cached.expires > .now {
                shareSizes[source] = cached
                return false
            }
            return true
        }
        let details = (try? await api.cloudResourceDetails(links: unresolved.map(\.link), owner: owner)) ?? [:]
        try Task.checkCancellation()
        guard api.session?.userId == owner else { throw GlamoError.unauthorized }
        var unmeasuredFolders: [(SizeSource, DriveCollection)] = []
        for source in unresolved {
            guard let detail = details[source.link], detail.isFolder == source.isFolder else { continue }
            if let bytes = detail.byteCount, bytes > 0 || (!source.isFolder && bytes == 0) {
                shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
            } else if source.isFolder {
                unmeasuredFolders.append((source, detail))
            }
        }
        try await withThrowingTaskGroup(of: (SizeSource, Int64?).self) { group in
            var pending = unmeasuredFolders.makeIterator()
            var running = 0
            while true {
                try Task.checkCancellation()
                while running < 2, let (source, detail) = pending.next() {
                    group.addTask(priority: .utility) {
                        let bytes = try? await api.bytesToSave(link: source.link, knownBytes: nil,
                                                              isFolder: true, owner: owner, detail: detail)
                        return (source, bytes)
                    }
                    running += 1
                }
                guard let (source, bytes) = try await group.next() else { break }
                running -= 1
                if let bytes {
                    shareSizes[source] = RecoveredSize(bytes: bytes, expires: ContinuousClock.now.advanced(by: .seconds(60)))
                }
            }
        }
        try Task.checkCancellation()
        var recoveredSizes: [Int64: Int64] = [:]
        for (source, ids) in missingSizes {
            guard let bytes = shareSizes[source]?.bytes else { continue }
            for id in ids { recoveredSizes[id] = bytes }
        }
        return try Self(nodes: nodes, recoveredSizes: recoveredSizes, shareSizes: shareSizes)
    }

    private init(nodes: [Int64: CloudDriveNode], recoveredSizes: [Int64: Int64],
                 shareSizes: [SizeSource: RecoveredSize]) throws {
        self.nodes = nodes
        self.shareSizes = shareSizes
        hasUnexpandedFolders = nodes.values.contains { $0.isBoundFolder && $0.childrenSyncStatus != 2 }
        let children = Dictionary(grouping: nodes.values, by: \.parentId)
        var traversal: [(node: CloudDriveNode, group: Int64?)] = []
        var pending = (children[0] ?? []).map { (node: $0, group: Optional<Int64>.none) }
        var groupForNode: [Int64: Int64] = [:]
        var idsByLink: [String: [Int64]] = [:]
        var groupRoots: [CloudDriveNode] = []
        while let (node, parentGroup) = pending.popLast() {
            let group = parentGroup ?? (node.isBoundFolder || !node.isFolder ? node.id : nil)
            if group == node.id { groupRoots.append(node) }
            groupForNode[node.id] = group
            if let link = node.externalLinks?.nilIfBlank { idsByLink[link, default: []].append(node.id) }
            traversal.append((node, group))
            if let descendants = children[node.id] {
                guard node.isFolder else { throw CloudSpaceError.unavailable }
                pending.append(contentsOf: descendants.map { (node: $0, group: group) })
            }
        }
        // An orphan or cycle means these pages cannot describe the full allocation.
        guard traversal.count == nodes.count else { throw CloudSpaceError.unavailable }
        self.groupForNode = groupForNode
        self.idsByLink = idsByLink.mapValues { $0.sorted() }

        var sizes: [Int64: Int64] = [:]
        for (node, _) in traversal.reversed() {
            if !node.isFolder {
                let minimumSize: Int64 = node.externalLinks?.nilIfBlank == nil && !node.isUploadedMovie ? 0 : 1
                sizes[node.id] = node.fileSize.flatMap { $0 >= minimumSize ? $0 : nil } ?? recoveredSizes[node.id]
            } else if node.isBoundFolder, node.childrenSyncStatus != 2 {
                sizes[node.id] = node.fileSize.flatMap { $0 > 0 ? $0 : nil } ?? recoveredSizes[node.id]
            } else {
                sizes[node.id] = Self.sum((children[node.id] ?? []).map { sizes[$0.id] })
            }
        }
        // A bound folder consumes one allocation for all its children. User-created
        // folders merely organize independent saves and never add a second charge.
        let dated = groupRoots.map { (node: $0, date: LandingResource.creationDate($0.createTime)) }
        self.groups = dated.sorted {
            if $0.date != $1.date { return ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
            return $0.node.id < $1.node.id
        }.map { (id: $0.node.id, bytes: sizes[$0.node.id]) }
        self.subtreeBytes = sizes
        self.totalBytes = Self.sum(groups.map { $0.bytes })
    }

    private static func sum(_ sizes: [Int64?]) -> Int64? {
        var sum: Int64 = 0
        for size in sizes {
            guard let size, size <= Int64.max - sum else { return nil }
            sum += size
        }
        return sum
    }

    func allocation(capacity: Int64) -> (locked: Set<Int64>, unknown: Set<Int64>, restrictedMoves: Set<Int64>) {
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
        // A custom folder can contain both accessible and locked saves. It remains
        // browsable, but moving the folder would also move its locked descendants.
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

private extension CloudDriveNode {
    var isBoundFolder: Bool { isFolder && (flowNetDiskId != nil || externalLinks?.nilIfBlank != nil) }
}
