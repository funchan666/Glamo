import Combine
import Foundation
import OSLog

enum CloudSpaceError: LocalizedError {
    case insufficientSpace, unavailable, copyNotCreated

    var errorDescription: String? {
        switch self {
        case .insufficientSpace: return L10n.text("Not enough cloud space")
        case .unavailable: return L10n.text("Cloud space could not be calculated.")
        case .copyNotCreated: return L10n.text("Another copy could not be saved to Ecloud.")
        }
    }
}

@MainActor
final class CloudSpaceStore: ObservableObject {
    #if DEBUG
    private static let diagnostics = Logger(subsystem: "com.glamo.video", category: "CloudSave")
    #endif
    private static let gb: Int64 = 1_000_000_000
    private static let maximumGB = Int64.max / gb
    private static let defaultBaseGB = 5
    private static let defaultRewardGB = 2
    private static let defaultDailyRewardLimit = 1

    private struct DailyRewards: Equatable {
        var count = 0
        var addedGB: Int64 = 0
    }

    @Published private(set) var owner: ServiceID?
    @Published private var plus = false
    @Published private var policy: CloudStoragePolicy?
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
    private var saving: (id: UUID, task: Task<CloudDriveNode, Error>)?
    private var pendingSaves = 0
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var rewardGB: Int { policy?.rewardGB ?? Self.defaultRewardGB }
    private var dailyRewardLimit: Int { policy?.dailyRewardLimit ?? Self.defaultDailyRewardLimit }
    private var freeCapacityGB: Int64 {
        let baseGB = min(Self.maximumGB, Int64(policy?.baseGB ?? Self.defaultBaseGB))
        return baseGB + min(dailyRewards.addedGB, Self.maximumGB - baseGB)
    }
    var capacityBytes: Int64 { (plus ? 10_000 : freeCapacityGB) * Self.gb }
    var usedBytes: Int64? { currentInventory?.totalBytes }
    var remainingBytes: Int64? { usedBytes.map { max(0, capacityBytes - $0) } }
    var canClaimReward: Bool { canClaimReward(grantedGB: rewardGB) }
    var isSaving: Bool { pendingSaves > 0 }

    private func canClaimReward(grantedGB: Int) -> Bool {
        owner != nil && !plus && rewardGB > 0 && dailyRewards.count < dailyRewardLimit
            && grantedGB > 0 && Int64(grantedGB) <= Self.maximumGB - freeCapacityGB
    }

    private var currentInventory: CloudSpaceInventory? {
        guard let owner, let source, source.session?.userId == owner,
              loadedRevision == source.cloudDriveRevision else { return nil }
        return inventory
    }

    func configure(owner: ServiceID?, isPlus: Bool, policy: CloudStoragePolicy?) {
        let ownerChanged = self.owner != owner
        let previousCapacity = capacityBytes
        if ownerChanged {
            generation = UUID()
            loading?.task.cancel()
            loading = nil
            isRefreshing = false
            self.owner = owner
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
    private static func period(_ now: Date) -> Int {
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
               let count = saved["count"] as? Int, count > 0,
               let addedGB = saved["addedGB"] as? Int, addedGB > 0, Int64(addedGB) <= Self.maximumGB {
                recorded = DailyRewards(count: count, addedGB: Int64(addedGB))
            } else if defaults.object(forKey: key) as? Int == day {
                // Earlier releases stored just the day for a single fixed 2 GB grant.
                recorded = DailyRewards(count: 1, addedGB: Int64(Self.defaultRewardGB))
            }
        }
        if dailyRewards != recorded { dailyRewards = recorded }
    }

    @discardableResult
    func claimReward(owner: ServiceID, grantedGB: Int) -> Bool {
        let now = Date()
        updateDay(at: now)
        guard self.owner == owner, canClaimReward(grantedGB: grantedGB) else { return false }
        if let source, source.session?.userId != owner { return false }
        let rewards = DailyRewards(count: dailyRewards.count + 1, addedGB: dailyRewards.addedGB + Int64(grantedGB))
        defaults.set(["day": Self.period(now), "count": rewards.count, "addedGB": Int(rewards.addedGB)],
                     forKey: claimKey(owner))
        dailyRewards = rewards
        recalculateLocks()
        return true
    }

    private func recalculateLocks() {
        let result = inventory?.allocation(capacity: capacityBytes)
        lockedIDs = result?.locked ?? []
        unknownIDs = result?.unknown ?? []
        restrictedMoveIDs = result?.restrictedMoves ?? []
    }

    func isLocked(id: Int64) -> Bool? {
        if id == 0 { return false }
        guard let currentInventory, currentInventory.nodes[id] != nil,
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

    func save(link: String, knownBytes: Int64?, isFolder: Bool, api: APIClient, owner: ServiceID) async throws -> CloudDriveNode {
        pendingSaves += 1
        defer { pendingSaves -= 1 }
        // Admission and the bind must not interleave with another local save.
        while let previous = saving {
            _ = await previous.task.result
            try Task.checkCancellation()
        }
        let ticket = UUID()
        let task = Task<CloudDriveNode, Error> { @MainActor in
            defer { if self.saving?.id == ticket { self.saving = nil } }
            guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
            #if DEBUG
            let preflightStarted = ContinuousClock.now
            #endif
            let cachedBytes = self.source === api ? self.currentInventory?.cachedSizeForShare(link: link, isFolder: isFolder) : nil
            async let readyInventory: Void = self.prepareSaveInventory(api: api, owner: owner)
            let bytes: Int64
            if let knownBytes, knownBytes > 0 {
                bytes = knownBytes
            } else if let cachedBytes {
                bytes = cachedBytes
            } else {
                bytes = try await api.bytesToSave(link: link, knownBytes: knownBytes, isFolder: isFolder, owner: owner)
            }
            try await readyInventory
            if self.currentInventory == nil { try await self.refresh(api: api, owner: owner) }
            #if DEBUG
            Self.diagnostics.debug("Checked inventory and size in \(String(describing: preflightStarted.duration(to: .now)), privacy: .public)")
            #endif
            self.updateDay()
            guard self.owner == owner, api.session?.userId == owner else { throw GlamoError.unauthorized }
            guard let baseline = self.currentInventory, let used = baseline.totalBytes, bytes >= 0 else {
                throw CloudSpaceError.unavailable
            }
            let capacity = self.capacityBytes
            guard used <= capacity, bytes <= capacity - used else { throw CloudSpaceError.insufficientSpace }
            let revision = api.cloudDriveRevision
            let node: CloudDriveNode
            do {
                #if DEBUG
                let bindStarted = ContinuousClock.now
                defer { Self.diagnostics.debug("Bind finished in \(String(describing: bindStarted.duration(to: .now)), privacy: .public)") }
                #endif
                node = try await api.bindCloudLink(link, parentID: 0, owner: owner)
            }
            guard baseline.nodes[node.id] == nil else { throw CloudSpaceError.copyNotCreated }
            guard node.id > 0, node.parentId == 0, node.externalLinks == link, node.isFolder == isFolder else {
                throw GlamoError.invalidResponse
            }
            // Apply the confirmed insertion locally unless another mutation or reload intervened.
            if api.cloudDriveRevision == revision &+ 1, self.loadedRevision == revision,
               self.owner == owner, self.loading == nil,
               !node.isFolder || node.childrenSyncStatus != 2,
               let updated = try? baseline.adding(node, knownBytes: bytes) {
                self.loadedRevision = api.cloudDriveRevision
                self.inventory = updated
                self.recalculateLocks()
            }
            return node
        }
        saving = (ticket, task)
        return try await task.value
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
    private let hasUnexpandedFolders: Bool
    private let groups: [(id: Int64, bytes: Int64?)]
    private let recoveredSizes: [Int64: Int64]
    private let shareSizes: [SizeSource: RecoveredSize]

    func needsLookup(_ link: String?) -> Bool {
        guard let link else { return false }
        return idsByLink[link] == nil && hasUnexpandedFolders
    }

    func cachedSizeForShare(link: String, isFolder: Bool) -> Int64? {
        guard let size = shareSizes[SizeSource(link: link, isFolder: isFolder)],
              size.expires > .now else { return nil }
        return size.bytes
    }

    func adding(_ node: CloudDriveNode, knownBytes: Int64) throws -> Self {
        var nodes = self.nodes
        nodes[node.id] = node
        var recoveredSizes = self.recoveredSizes
        recoveredSizes[node.id] = knownBytes
        var shareSizes = self.shareSizes
        if let link = node.externalLinks {
            let source = SizeSource(link: link, isFolder: node.isFolder)
            let now = ContinuousClock.now
            if (shareSizes[source]?.expires ?? now) <= now {
                shareSizes[source] = RecoveredSize(bytes: knownBytes, expires: now.advanced(by: .seconds(60)))
            }
        }
        return try Self(nodes: nodes, recoveredSizes: recoveredSizes, shareSizes: shareSizes)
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
        self.recoveredSizes = recoveredSizes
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
                let minimumSize: Int64 = node.externalLinks?.nilIfBlank == nil ? 0 : 1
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
