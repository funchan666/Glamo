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
    private static let gb: Int64 = 1_000_000_000
    let rewardGB = 2
    @Published private(set) var owner: ServiceID?
    @Published private var plus = false
    @Published private var rewardsEnabled = true
    @Published private var rewardClaimed = false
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
    private var saving: (id: UUID, task: Task<(node: CloudDriveNode, inserted: Bool), Error>)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var capacityBytes: Int64 {
        plus ? 10_000 * Self.gb : (5 + (rewardClaimed ? Int64(rewardGB) : 0)) * Self.gb
    }
    var usedBytes: Int64? { currentInventory?.totalBytes }
    var remainingBytes: Int64? { usedBytes.map { max(0, capacityBytes - $0) } }
    var canClaimReward: Bool { owner != nil && !plus && rewardsEnabled && !rewardClaimed }

    private var currentInventory: CloudSpaceInventory? {
        guard let owner, let source, source.session?.userId == owner,
              loadedRevision == source.cloudDriveRevision else { return nil }
        return inventory
    }

    func configure(owner: ServiceID?, isPlus: Bool, policy: CloudStoragePolicy?) {
        if self.owner != owner {
            generation = UUID()
            loading?.task.cancel()
            loading = nil
            isRefreshing = false
            self.owner = owner
            loadedRevision = nil
            inventory = nil
            refreshError = nil
        }
        // The release contract grants at most one 2 GB reward. A package can disable it.
        let enabled = policy?.dailyRewardLimit != 0 && policy?.rewardGB != 0
        if rewardsEnabled != enabled { rewardsEnabled = enabled }
        if plus != isPlus { plus = isPlus; recalculateLocks() }
        updateDay()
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
        let deadline = Self.reset(after: now)
        if nextReset != deadline { nextReset = deadline }
        let day = Self.period(now)
        let claimed = owner.flatMap { defaults.object(forKey: claimKey($0)) as? Int } == day
        if claimed != rewardClaimed {
            rewardClaimed = claimed
            recalculateLocks()
        }
    }

    @discardableResult
    func claimReward(owner: ServiceID) -> Bool {
        let now = Date()
        updateDay(at: now)
        guard self.owner == owner, canClaimReward else { return false }
        if let source, source.session?.userId != owner { return false }
        defaults.set(Self.period(now), forKey: claimKey(owner))
        rewardClaimed = true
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
        let seed = force ? nil : currentInventory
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
                let updated = try await CloudSpaceInventory.load(api: api, owner: owner, resolving: link, seed: seed)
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

    func save(link: String, bytes: Int64, api: APIClient, owner: ServiceID) async throws -> (node: CloudDriveNode, inserted: Bool) {
        // Admission and the bind must not interleave with another local save.
        while let previous = saving {
            _ = await previous.task.result
            try Task.checkCancellation()
        }
        let ticket = UUID()
        let task = Task<(node: CloudDriveNode, inserted: Bool), Error> { @MainActor in
            defer { if self.saving?.id == ticket { self.saving = nil } }
            try await self.refresh(api: api, owner: owner, force: true, resolving: link)
            if let existing = self.node(forLink: link, owner: owner) { return (existing, false) }
            self.updateDay()
            guard let used = self.usedBytes, bytes >= 0 else { throw CloudSpaceError.unavailable }
            let capacity = self.capacityBytes
            guard used <= capacity, bytes <= capacity - used else { throw CloudSpaceError.insufficientSpace }
            let node = try await api.bindCloudLink(link, parentID: 0, owner: owner)
            return (node, true)
        }
        saving = (ticket, task)
        return try await task.value
    }
}

private struct CloudSpaceInventory {
    let nodes: [Int64: CloudDriveNode]
    let groupForNode: [Int64: Int64]
    let idsByLink: [String: [Int64]]
    let totalBytes: Int64?
    private let hasUnexpandedFolders: Bool
    private let groups: [(id: Int64, bytes: Int64?)]

    func needsLookup(_ link: String?) -> Bool {
        guard let link else { return false }
        return idsByLink[link] == nil && hasUnexpandedFolders
    }

    @MainActor
    static func load(api: APIClient, owner: ServiceID, resolving link: String?, seed: Self?) async throws -> Self {
        func allPages(parentID: Int64?) async throws -> [CloudDriveNode] {
            var result: [CloudDriveNode] = []
            var seen = Set<Int64>()
            var page = 1
            var expected: Int?
            while true {
                try Task.checkCancellation()
                let response = try await api.cloudDrivePage(parentID: parentID, keyword: nil, page: page, owner: owner)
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
        if let seed { initial = Array(seed.nodes.values) }
        else { initial = try await allPages(parentID: nil) }
        // A global query only returns materialized Ecloud rows. When the selected
        // link is missing, expand lazy folders before treating the link as unsaved.
        let needsOwnership = link.map { requested in !initial.contains { $0.externalLinks == requested } } ?? false
        func needsExpansion(_ node: CloudDriveNode) -> Bool {
            node.isBoundFolder && node.childrenSyncStatus != 2 && (needsOwnership || (node.fileSize ?? 0) <= 0)
        }
        var pending = initial
        var expanded = Set<Int64>()
        while let folder = pending.popLast() {
            guard needsExpansion(folder), expanded.insert(folder.id).inserted else { continue }
            // The parent-specific request asks the service to materialize its children.
            let children = try await allPages(parentID: folder.id)
            pending.append(contentsOf: children)
        }
        var materialized = initial
        if !expanded.isEmpty {
            // The global listing now includes the inserted rows and updated sync flags.
            // An in-progress folder can temporarily return zero children.
            materialized = try await allPages(parentID: nil)
            guard !materialized.contains(where: needsExpansion) else {
                throw CloudSpaceError.unavailable
            }
        }
        let nodes = Dictionary(uniqueKeysWithValues: materialized.map { ($0.id, $0) })
        var recoveredSizes: [Int64: Int64] = [:]
        for node in nodes.values where !node.isFolder && (node.fileSize ?? -1) < 0 {
            try Task.checkCancellation()
            guard let link = node.externalLinks?.nilIfBlank else { continue }
            if let detail = try? await api.sharedResource(link: link, owner: owner), let size = detail.byteCount, size >= 0 {
                recoveredSizes[node.id] = size
            }
        }
        try Task.checkCancellation()
        return try Self(nodes: nodes, recoveredSizes: recoveredSizes)
    }

    private init(nodes: [Int64: CloudDriveNode], recoveredSizes: [Int64: Int64]) throws {
        self.nodes = nodes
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
                sizes[node.id] = node.fileSize.flatMap { $0 >= 0 ? $0 : nil } ?? recoveredSizes[node.id]
            } else if node.isBoundFolder, node.childrenSyncStatus != 2 {
                sizes[node.id] = node.fileSize.flatMap { $0 > 0 ? $0 : nil }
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
