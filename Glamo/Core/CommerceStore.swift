import Foundation
import Combine
import StoreKit

private struct PurchaseFailure: Codable {
    let status: String
    let transactionID: String
    let receipt: String
}

private struct PurchaseRecord: Codable {
    let id: String
    let orderID: String
    let productID: String
    let owner: VisitorSession
    let apiHost: String
    let billing: IOSBillingConfiguration
    var originalTransactionID: String?
    var transactionIDs: Set<String> = []
    var confirmedIDs: Set<String> = []
    var abandoned = false
    var failure: PurchaseFailure?
}

@MainActor
final class CommerceStore: NSObject, ObservableObject {
    @Published private(set) var products: [SKProduct] = []
    @Published private(set) var release: ReleaseConfiguration?
    @Published private(set) var rightsVerified = false
    @Published private var serverExpiration: Date?
    @Published private var restoredAccess: RestoredAccess?
    private struct RestoredAccess {
        let owner: String
        let originalID: String
        let productID: String
        let autoRenews: Bool?
        let expires: Date
    }
    private var restoreOwner: String?
    private var accessCheck = UUID()
    private var entitlementObserver: Task<Void, Never>?
    @Published private var storageProfileOwner: String?
    @Published private var emailBonus: EmailBonus?
    @Published private(set) var canOfferEmailBonus = false

    private struct EmailBonus: Codable {
        static let key = "Ecloud.emailBonus.v1"
        let owner: String
        let expires: Date
        var remaining: TimeInterval? = nil
        var starts: Date { expires.addingTimeInterval(-86_400) }

        var isActive: Bool {
            let now = Date()
            return remaining == nil && starts <= now && now < expires
        }

        static func load() throws -> Self? {
            guard let data = try SecureStorage.read(key) else { return nil }
            return try JSONDecoder().decode(Self.self, from: data)
        }
    }
    @Published private(set) var busy = false
    @Published private(set) var loadingProducts = false
    @Published private(set) var preparingPurchase = false
    @Published var message: String?
    @Published var error: String?
    private(set) var policy: CommerceConfiguration?
    let api: APIClient
    let quota: QuotaStore
    private var records: [PurchaseRecord] = []
    private var ledgerAvailable = true
    private var releaseConfigurationError: String?
    private var productsRequest: SKProductsRequest?
    private var productContinuation: CheckedContinuation<SKProduct, Error>?
    private var productTimeout: Task<Void, Never>?
    private var requestedProductID: String?
    private var receiptRequest: SKReceiptRefreshRequest?
    private var receiptContinuation: CheckedContinuation<Void, Error>?
    private var processing: Set<String> = []
    private var processingFailures: Set<String> = []
    private var restoring = false
    private var ownerID: String?
    private var refreshID = UUID()
    private var refreshTask: Task<Void, Never>?
    private var refreshingOwner: String?
    private var accountBonus: EmailBonus? {
        guard let emailBonus, emailBonus.owner == api.session?.userId.value else { return nil }
        return emailBonus
    }
    var hasReservedBonus: Bool { accountBonus?.remaining != nil }
    var nextAccessChange: Date? { expiration }
    private var accountExpiration: Date? {
        guard let current = api.session?.userId.value else { return nil }
        return [ownerID == current ? serverExpiration : nil, restoredExpiration].compactMap { $0 }.max()
    }
    private var restoredExpiration: Date? {
        guard let restoredAccess, restoredAccess.owner == api.session?.userId.value,
              restoredAccess.expires > Date() else { return nil }
        return restoredAccess.expires
    }
    var expiration: Date? {
        if let paid = accountExpiration, paid > Date() { return paid }
        return accountBonus?.isActive == true ? accountBonus?.expires : nil
    }
    var subscriptionDetails: (annual: Bool, renewal: Bool?, date: Date)? {
        guard let access = restoredAccess, restoredExpiration != nil,
              let product = policy?.products.first(where: { $0.id == access.productID }),
              product.period == .month || product.period == .year else { return nil }
        return (product.period == .year, access.autoRenews, access.expires)
    }

    var hasPaidAccess: Bool { accountExpiration.map { $0 > Date() } ?? false }
    var premium: Bool { expiration.map { $0 > Date() } ?? false }

    func reloadEmailBonus() {
        do {
            let saved = try EmailBonus.load()
            if emailBonus?.expires != saved?.expires || emailBonus?.owner != saved?.owner
                || emailBonus?.remaining != saved?.remaining { emailBonus = saved }
            if canOfferEmailBonus != (saved == nil) { canOfferEmailBonus = saved == nil }
        } catch {
            canOfferEmailBonus = false
        }
    }

    @discardableResult
    func grantEmailBonus(owner: ServiceID) throws -> Bool {
        guard owner == api.session?.userId else { throw GlamoError.unauthorized }
        if let saved = try EmailBonus.load() {
            emailBonus = saved
            canOfferEmailBonus = false
            return false
        }
        let deferReward = hasPaidAccess || !rightsVerified || ownerID != owner.value || restoring
        try saveBonus(EmailBonus(owner: owner.value, expires: deferReward ? .distantPast : Date().addingTimeInterval(86_400),
                                 remaining: deferReward ? 86_400 : nil))
        return true
    }

    private func saveBonus(_ grant: EmailBonus) throws {
        try SecureStorage.write(JSONEncoder().encode(grant), key: EmailBonus.key)
        emailBonus = grant
        canOfferEmailBonus = false
    }

    private func reconcileBonus(canResume: Bool) {
        guard let bonus = accountBonus else { return }
        let now = Date()
        do {
            if hasPaidAccess {
                guard bonus.remaining == nil, bonus.expires > now else { return }
                let remaining = min(86_400, bonus.expires.timeIntervalSince(now))
                try saveBonus(EmailBonus(owner: bonus.owner, expires: .distantPast, remaining: remaining))
            } else if canResume, rightsVerified, ownerID == bonus.owner {
                let remaining = bonus.remaining ?? (bonus.starts > now ? 86_400 : 0)
                guard remaining > 0 else { return }
                try saveBonus(EmailBonus(owner: bonus.owner, expires: now.addingTimeInterval(min(86_400, remaining))))
            }
        } catch {
            self.error = "Couldn’t update your Plus reward. Please try again."
        }
    }

    private func applyRights(_ rights: UserRights) throws {
        let expiration = rights.expiration
        if rights.rightExpireTime?.value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank != nil,
           expiration == nil {
            throw GlamoError.invalidResponse
        }
        serverExpiration = expiration
        storageProfileOwner = ownerID
        rightsVerified = true
    }

    var hasVerifiedRightsForCurrentAccount: Bool {
        (rightsVerified && ownerID != nil && ownerID == api.session?.userId.value)
            || accountBonus?.isActive == true || restoredExpiration != nil
    }
    var hasVerifiedMembership: Bool { hasVerifiedRightsForCurrentAccount && premium }

    var storageMembership: Bool? {
        guard let owner = api.session?.userId.value,
              hasVerifiedRightsForCurrentAccount || storageProfileOwner == owner else { return nil }
        return premium
    }
    var canExportMedia: Bool { hasVerifiedMembership }
    func requireMediaExport() throws {
        guard hasVerifiedRightsForCurrentAccount else {
            throw GlamoError.service("Connect to verify your Plus membership before exporting.")
        }
        guard premium else { throw GlamoError.service("Export is included with Plus.") }
    }

    init(api: APIClient, quota: QuotaStore) {
        self.api = api
        self.quota = quota
        super.init()
        reloadEmailBonus()
        do {
            policy = try CommerceConfiguration.load()
            if let data = try SecureStorage.read("purchase-ledger") { records = try JSONDecoder().decode([PurchaseRecord].self, from: data) }
        } catch {
            ledgerAvailable = false
            self.error = "Purchase recovery storage is unavailable. Purchases are paused to protect existing orders."
        }
        SKPaymentQueue.default().add(self)
        entitlementObserver = Task { [weak self] in
            for await _ in StoreKit.Transaction.updates {
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
            }
        }
    }
    deinit { entitlementObserver?.cancel() }

    private func accessKey(_ owner: String) -> String { "Ecloud.restoredSubscription.v1." + owner }

    func refreshAccessOnReturn() async {
        guard let owner = api.session?.userId.value, !restoring else { return }
        if hasReservedBonus || (accountBonus?.starts ?? .distantPast) > Date()
            || serverExpiration != nil || UserDefaults.standard.string(forKey: accessKey(owner)) != nil {
            await refresh()
        }
    }

    private func recheckRestoredAccess() async -> Bool {
        guard let owner = api.session?.userId.value, !restoring else { return false }
        var ids = Set(records.compactMap { record -> String? in
            guard record.owner.userId.value == owner, !record.confirmedIDs.isEmpty else { return nil }
            return record.originalTransactionID
        })
        if let restored = UserDefaults.standard.string(forKey: accessKey(owner)) { ids.insert(restored) }
        guard !ids.isEmpty else { return true }
        return await checkAppleSubscription(owner: owner, originalIDs: ids)
    }

    @discardableResult
    private func checkAppleSubscription(owner: String, originalIDs: Set<String>?) async -> Bool {
        let check = UUID()
        accessCheck = check
        let plans = Set(policy?.products.map(\.id) ?? [])
        guard !plans.isEmpty else { return false }
        var best: RestoredAccess?
        var unverified = false
        for await result in StoreKit.Transaction.currentEntitlements {
            guard !Task.isCancelled, accessCheck == check, owner == api.session?.userId.value else { return false }
            guard case .verified(let transaction) = result else { unverified = true; continue }
            guard transaction.appBundleID == api.configuration.bundleID,
                  transaction.productType == .autoRenewable, plans.contains(transaction.productID),
                  transaction.revocationDate == nil, !transaction.isUpgraded,
                  originalIDs?.contains(String(transaction.originalID)) ?? true,
                  var expires = transaction.expirationDate else { continue }
            var renews: Bool?
            let subscription = await transaction.subscriptionStatus
            if let status = subscription, status.state == .subscribed,
               case .verified(let current) = status.transaction, current.id == transaction.id,
               case .verified(let renewal) = status.renewalInfo, renewal.originalTransactionID == transaction.originalID {
                renews = renewal.willAutoRenew
            }
            if expires <= Date() {
                guard let status = subscription,
                      case .verified(let current) = status.transaction, current.id == transaction.id,
                      case .verified(let renewal) = status.renewalInfo,
                      renewal.originalTransactionID == transaction.originalID else {
                    unverified = true
                    continue
                }
                guard status.state == .inGracePeriod, let graceEnd = renewal.gracePeriodExpirationDate,
                      graceEnd > Date() else { continue }
                expires = graceEnd
            }
            guard expires > (best?.expires ?? .distantPast) else { continue }
            best = RestoredAccess(owner: owner, originalID: String(transaction.originalID),
                                  productID: transaction.productID, autoRenews: renews, expires: expires)
        }
        guard !Task.isCancelled, accessCheck == check, owner == api.session?.userId.value else { return false }
        if best != nil || !unverified { restoredAccess = best }
        if let best {
            UserDefaults.standard.set(best.originalID, forKey: accessKey(owner))
        }
        return !unverified
    }

    func deleteAccount(owner: ServiceID, library: LibraryStore) async throws {
        guard !busy, !preparingPurchase, !restoring, processing.isEmpty, owner == api.session?.userId else {
            throw GlamoError.service("A previous purchase is still pending. Wait for it to finish.")
        }
        try await api.deleteAccount(owner: owner)
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        refreshingOwner = nil
        accessCheck = UUID()
        restoredAccess = nil
        emailBonus = nil
        rightsVerified = false
        serverExpiration = nil
        storageProfileOwner = nil
        ownerID = nil
        release = nil
        message = nil
        error = nil
        quota.configure(userID: nil, policy: policy, remote: nil)
        try finishDeletionCleanup(library: library)
    }

    func finishDeletionCleanup(library: LibraryStore) throws {
        guard let owner = api.cleanupOwner, api.session == nil else { return }
        UserDefaults.standard.removeObject(forKey: accessKey(owner))
        try SecureStorage.remove("visitor")
        try SecureStorage.remove("installation")
        try SecureStorage.remove("quota." + owner)
        try SecureStorage.remove("emailInvite." + owner)
        if let grant = try EmailBonus.load(), grant.owner == owner {
            let used = EmailBonus(owner: "", expires: .distantPast)
            try SecureStorage.write(JSONEncoder().encode(used), key: EmailBonus.key)
        }
        if records.contains(where: { $0.owner.userId.value == owner }) {
            try save(records.filter { $0.owner.userId.value != owner })
        }
        try library.updateLibrary {
            $0.history.removeAll()
            $0.remotePlayback?.removeAll { $0.owner == owner }
            $0.packageCollections = nil
        }
        UserDefaults.standard.removeObject(forKey: "Ecloud.deletionCleanup")
    }
    func refresh(afterEntitlementChange: Bool = false) async {
        let owner = api.session?.userId.value
        if !afterEntitlementChange, let refreshTask, refreshingOwner == owner {
            await refreshTask.value
            return
        }
        refreshTask?.cancel()
        refreshingOwner = owner
        let id = UUID()
        refreshID = id
        let task = Task { await self.refreshRightsAndConfiguration(id: id) }
        refreshTask = task
        await task.value
        if refreshID == id { refreshTask = nil; refreshingOwner = nil }
    }
    func refreshCloudPolicy() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        guard let owner = api.session?.userId.value else { return }
        guard ownerID == owner, release != nil else { await refresh(); return }
        let ticket = refreshID
        guard let configuration = try? await api.releaseConfiguration(), !Task.isCancelled,
              ticket == refreshID, owner == api.session?.userId.value,
              let policy = configuration.cloudStoragePolicy, policy != release?.cloudStoragePolicy else { return }
        release?.cloudStoragePolicy = policy
    }

    private func refreshRightsAndConfiguration(id: UUID) async {
        guard refreshID == id, !Task.isCancelled else { return }
        rightsVerified = false
        let userID = api.session?.userId.value
        if ownerID != userID {
            storageProfileOwner = nil
            serverExpiration = nil
            release = nil
            releaseConfigurationError = nil
            ownerID = userID
        }
        quota.configure(userID: userID, policy: policy, remote: nil)
        guard userID != nil else { return }
        let appleVerified = await recheckRestoredAccess()
        guard refreshID == id, !Task.isCancelled, api.session?.userId.value == userID else { return }
        error = nil
        async let configurationRequest = api.releaseConfiguration()
        async let rightsRequest = api.rights()
        do {
            let configuration = try await configurationRequest
            guard refreshID == id, api.session?.userId.value == userID else { return }
            release = configuration
            releaseConfigurationError = nil
        } catch {
            if refreshID == id, api.session?.userId.value == userID {
                releaseConfigurationError = error.localizedDescription
                self.error = error.localizedDescription
            }
        }
        guard refreshID == id, api.session?.userId.value == userID else { return }
        do {
            let rights = try await rightsRequest
            guard refreshID == id, api.session?.userId.value == userID else { return }
            try applyRights(rights)
        } catch {
            guard refreshID == id, api.session?.userId.value == userID else { return }
            storageProfileOwner = nil
            if self.error == nil { self.error = error.localizedDescription }
        }
        reconcileBonus(canResume: appleVerified)
        retryPending()
    }
    func loadSubscriptionPrices() async {
        guard !busy, !preparingPurchase, !loadingProducts, let plans = policy?.products else { return }
        products.removeAll()
        for plan in plans {
            guard !Task.isCancelled, !hasPaidAccess, !preparingPurchase, !busy else { return }
            guard let product = try? await requestProduct(plan.id), !Task.isCancelled,
                  let period = product.subscriptionPeriod, matches(period, plan.period) else { continue }
            products.append(product)
        }
    }

    func purchase(planID: String) async {
        guard !busy, !preparingPurchase, !api.deletingAccount else { return }
        error = nil
        message = nil
        guard let owner = api.session else { error = "Your connection is not ready. Please try again shortly."; return }
        guard ledgerAvailable, let plan = policy?.products.first(where: { $0.id == planID }) else {
            error = "Purchases are temporarily unavailable. Please try again later."; return
        }
        guard SKPaymentQueue.canMakePayments() else { error = "Purchases are not allowed on this device."; return }
        let displayedProduct = products.first { $0.productIdentifier == planID }
        preparingPurchase = true
        defer { preparingPurchase = false }
        do {
            let product = try await requestProduct(planID)
            try Task.checkCancellation()
            guard api.session?.userId.value == owner.userId.value else { throw GlamoError.unauthorized }
            products.removeAll { $0.productIdentifier == planID }
            guard let period = product.subscriptionPeriod, matches(period, plan.period) else {
                throw GlamoError.service("This plan isn’t available from Apple yet. Please try again later.")
            }
            products.append(product)
            guard let displayedProduct, displayedProduct.price == product.price,
                  displayedProduct.priceLocale == product.priceLocale else {
                message = "Apple updated this plan. Review the price and billing period, then continue."
                return
            }
            await refresh()
            try Task.checkCancellation()
            guard api.session?.userId.value == owner.userId.value else { throw GlamoError.unauthorized }
            guard !hasPaidAccess else { message = "Plus is already active."; return }
            await buy(product)
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }
    private func matches(_ period: SKProductSubscriptionPeriod, _ expected: CommerceConfiguration.Product.BillingPeriod) -> Bool {
        switch expected {
        case .week:
            return (period.unit == .week && period.numberOfUnits == 1)
                || (period.unit == .day && period.numberOfUnits == 7)
        case .month: return period.unit == .month && period.numberOfUnits == 1
        case .year: return period.unit == .year && period.numberOfUnits == 1
        }
    }

    private func requestProduct(_ id: String) async throws -> SKProduct {
        guard productsRequest == nil else { throw GlamoError.service("An Apple request is already in progress.") }
        let request = SKProductsRequest(productIdentifiers: [id])
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                productsRequest = request
                requestedProductID = id
                productContinuation = continuation
                loadingProducts = true
                request.delegate = self
                request.start()
                productTimeout = Task { @MainActor [weak self, weak request] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    guard let request else { return }
                    self?.finishProductRequest(request, result: .failure(GlamoError.service("Apple is taking too long to respond. Please try again.")))
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.finishProductRequest(request, result: .failure(CancellationError()))
            }
        })
    }
    private func finishProductRequest(_ request: SKRequest, result: Result<SKProduct, Error>) {
        guard request === productsRequest else { return }
        productTimeout?.cancel()
        productTimeout = nil
        request.delegate = nil
        request.cancel()
        productsRequest = nil
        requestedProductID = nil
        loadingProducts = false
        let continuation = productContinuation
        productContinuation = nil
        continuation?.resume(with: result)
    }
    func price(_ product: SKProduct) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = product.priceLocale
        return formatter.string(from: product.price) ?? product.price.stringValue
    }
    private func buy(_ product: SKProduct) async {
        guard !busy else { return }
        guard let owner = api.session, ownerID == owner.userId.value else {
            error = "Your connection is not ready. Please try again shortly."; return
        }
        guard api.configuration.isReady else { error = GlamoError.configuration.localizedDescription; return }
        guard ledgerAvailable else {
            error = "Purchase recovery storage is unavailable. Purchases are paused to protect existing orders."; return
        }
        if let releaseConfigurationError { error = releaseConfigurationError; return }
        guard let release else {
            error = "Purchase configuration could not be loaded. Please try again."; return
        }
        guard release.NB01 != true else {
            error = "Purchases are currently paused. Please try again later."; return
        }
        let billing = release.ios ?? .empty
        guard let entry = policy?.products.first(where: { $0.id == product.productIdentifier }) else {
            error = "This plan isn’t available from Apple yet. Please try again later."; return
        }
        guard rightsVerified else {
            if error == nil { error = "Your connection is not ready. Please try again shortly." }
            return
        }
        guard api.configuration.privacyURL != nil, api.configuration.termsURL != nil else {
            error = "Subscription information is being prepared. Please try again later."; return
        }
        guard SKPaymentQueue.canMakePayments() else { error = "Purchases are not allowed on this device."; return }
        let transactions = SKPaymentQueue.default().transactions
        if transactions.contains(where: { $0.transactionState == .restored }) {
            error = "Purchase is awaiting confirmation. Use Restore purchases to try again."; return
        }
        guard !transactions.contains(where: { $0.transactionState != .failed }) else {
            error = "A previous purchase is still pending. Wait for it to finish."; return
        }
        busy = true
        error = nil
        message = nil
        do {
            let payload: [String: Any] = ["rightsName": product.productIdentifier, "price": product.price.stringValue,
                "usdPrice": entry.usdPrice, "packageName": api.configuration.servicePackageName,
                "versionCode": api.configuration.version, "payType": "1", "source": "ios"]
            let data = try await api.paymentRequest(path: "/app-api/flow/rights-order/buy", body: payload, owner: owner)
            let response = try JSONDecoder().decode(APIEnvelope<ServiceID>.self, from: data)
            guard let order = response.data?.value, !order.isEmpty else { throw GlamoError.invalidResponse }
            let record = PurchaseRecord(id: UUID().uuidString, orderID: order, productID: product.productIdentifier,
                owner: owner, apiHost: api.configuration.apiBaseURL?.absoluteString ?? "", billing: billing)
            var next = records
            next.append(record)
            try save(next)
            guard api.session?.userId.value == owner.userId.value else { throw GlamoError.unauthorized }
            let payment = SKMutablePayment(product: product)
            payment.applicationUsername = record.id
            SKPaymentQueue.default().add(payment)
        } catch { self.error = error.localizedDescription; busy = false }
    }
    func restore() {
        guard !busy, !preparingPurchase, !api.deletingAccount else { return }
        guard let owner = api.session?.userId, policy != nil else { error = "Your connection or purchase records are not ready. Please try again shortly."; return }
        let queue = SKPaymentQueue.default()
        let pending = queue.transactions.filter { transaction in
            guard transaction.transactionState == .purchased,
                  let transactionID = transaction.transactionIdentifier,
                  let index = purchaseRecordIndex(for: transaction, transactionID: transactionID) else { return false }
            return records[index].owner.userId == owner
        }
        restoring = true
        restoreOwner = owner.value
        busy = true
        error = nil
        message = "Restoring purchases…"
        Task {
            for transaction in pending { await confirm(transaction) }
            guard api.session?.userId == owner else { finishRestore(); return }
            queue.restoreCompletedTransactions()
        }
    }
    private func finishRestore() {
        restoring = false
        restoreOwner = nil
        if processing.isEmpty { busy = false }
    }
    func retryPending() {
        guard ledgerAvailable, !api.deletingAccount, !api.needsNewVisitor else { return }
        for record in records where record.failure != nil {
            Task { await reportFailure(recordID: record.id) }
        }
        for transaction in SKPaymentQueue.default().transactions where transaction.transactionState == .purchased {
            Task { await confirm(transaction) }
        }
    }
    private func reportFailure(recordID: String) async {
        guard !api.deletingAccount, !api.needsNewVisitor, !processingFailures.contains(recordID),
              let record = records.first(where: { $0.id == recordID }),
              let failure = record.failure else { return }
        processingFailures.insert(recordID)
        defer { processingFailures.remove(recordID) }
        do {
            guard record.apiHost == api.configuration.apiBaseURL?.absoluteString else { throw GlamoError.configuration }
            let owner = api.session?.userId.value == record.owner.userId.value ? (api.session ?? record.owner) : record.owner
            let body: [String: Any] = [
                "verificationData": failure.receipt, "purchaseID": record.orderID,
                "status": failure.status, "transactionId": failure.transactionID
            ].merging(record.billing.verificationFields) { _, value in value }
            try await api.confirmPurchaseStatus(body: body, owner: owner)
            guard let index = records.firstIndex(where: { $0.id == recordID }) else { return }
            var next = records
            next[index].failure = nil
            try save(next)
        } catch {
            self.error = "Purchase status is waiting to sync. Please try again when connected."
        }
    }
    private func purchaseRecordIndex(for transaction: SKPaymentTransaction, transactionID: String) -> Int? {
        let productID = transaction.payment.productIdentifier
        let binding = transaction.payment.applicationUsername ?? transaction.original?.payment.applicationUsername
        if let index = records.firstIndex(where: { $0.id == binding }) {
            return records[index].productID == productID ? index : nil
        }
        if let index = records.firstIndex(where: { $0.transactionIDs.contains(transactionID) }) {
            return records[index].productID == productID ? index : nil
        }
        let original = transaction.original?.transactionIdentifier ?? transactionID
        let candidates = records.indices.filter {
            records[$0].productID == productID && records[$0].originalTransactionID == original
        }
        return candidates.count == 1 ? candidates.first : nil
    }
    private func confirm(_ transaction: SKPaymentTransaction) async {
        guard ledgerAvailable, !api.deletingAccount, !api.needsNewVisitor,
              let transactionID = transaction.transactionIdentifier, processing.insert(transactionID).inserted else { return }
        busy = true
        defer {
            processing.remove(transactionID)
            if processing.isEmpty && !restoring { busy = false }
        }
        guard let index = purchaseRecordIndex(for: transaction, transactionID: transactionID) else {
            message = nil
            error = "An Apple purchase is awaiting account reconciliation. Its original order could not be identified; it has not been discarded."
            return
        }
        let record = records[index]
        if !record.confirmedIDs.contains(transactionID) {
            do {
                guard record.apiHost == api.configuration.apiBaseURL?.absoluteString else { throw GlamoError.configuration }
                var next = records
                next[index].originalTransactionID = transaction.original?.transactionIdentifier ?? transactionID
                next[index].transactionIDs.insert(transactionID)
                try save(next)
                if Bundle.main.appStoreReceiptURL.flatMap({ try? Data(contentsOf: $0) })?.isEmpty != false {
                    try await refreshReceipt()
                }
                guard let receiptURL = Bundle.main.appStoreReceiptURL, let receipt = try? Data(contentsOf: receiptURL), !receipt.isEmpty else {
                    throw GlamoError.service("Apple’s receipt is unavailable. Retry confirmation when connected.")
                }
                let owner = api.session?.userId == record.owner.userId ? (api.session ?? record.owner) : record.owner
                let body: [String: Any] = ["verificationData": receipt.base64EncodedString(), "purchaseID": record.orderID,
                    "status": "purchased", "transactionId": transactionID]
                    .merging(record.billing.verificationFields) { _, value in value }
                try await api.confirmPurchaseStatus(body: body, owner: owner)
                guard let currentIndex = records.firstIndex(where: { $0.id == record.id }) else { return }
                var confirmed = records
                confirmed[currentIndex].confirmedIDs.insert(transactionID)
                try save(confirmed)
            } catch {
                message = nil
                self.error = "Purchase is awaiting confirmation. Use Restore purchases to try again."
                return
            }
        }
        SKPaymentQueue.default().finishTransaction(transaction)
        let owner = record.owner.userId
        guard api.session?.userId == owner else { return }
        if let refreshTask { await refreshTask.value }
        guard api.session?.userId == owner, ownerID == owner.value else { return }
        let appleVerified = await recheckRestoredAccess()
        guard api.session?.userId == owner, ownerID == owner.value else { return }
        do {
            let rights = try await api.rights()
            guard api.session?.userId == owner, ownerID == owner.value else { return }
            try applyRights(rights)
            error = nil
            message = hasPaidAccess ? "Purchase confirmed." : "Purchase confirmed. Plus access has not updated yet."
            reconcileBonus(canResume: appleVerified)
        } catch {
            guard api.session?.userId == owner else { return }
            self.error = nil
            message = hasPaidAccess ? "Purchase confirmed." : "Purchase confirmed. Plus access has not updated yet."
            reconcileBonus(canResume: false)
        }
    }
    private func refreshReceipt() async throws {
        guard receiptRequest == nil else { throw GlamoError.service("Receipt refresh is already in progress. Please retry shortly.") }
        try await withCheckedThrowingContinuation { continuation in
            receiptContinuation = continuation
            let request = SKReceiptRefreshRequest(receiptProperties: nil)
            receiptRequest = request
            request.delegate = self
            request.start()
        }
    }
    private func save(_ next: [PurchaseRecord]) throws {
        guard ledgerAvailable else { throw GlamoError.storage }
        try SecureStorage.write(JSONEncoder().encode(next), key: "purchase-ledger")
        records = next
    }
}

extension CommerceStore: SKProductsRequestDelegate, SKRequestDelegate, SKPaymentTransactionObserver {
    nonisolated func productsRequest(_ request: SKProductsRequest, didReceive response: SKProductsResponse) {
        Task { @MainActor in
            guard request === productsRequest else { return }
            guard let product = response.products.first(where: { $0.productIdentifier == requestedProductID }), product.subscriptionPeriod.map({ $0.numberOfUnits > 0 }) == true else {
                finishProductRequest(request, result: .failure(GlamoError.service("This plan isn’t available from Apple yet. Please try again later.")))
                return
            }
            finishProductRequest(request, result: .success(product))
        }
    }
    nonisolated func request(_ request: SKRequest, didFailWithError error: Error) {
        Task { @MainActor in
            if request === receiptRequest {
                receiptRequest = nil
                receiptContinuation?.resume(throwing: error)
                receiptContinuation = nil
            } else if request === productsRequest {
                finishProductRequest(request, result: .failure(error))
            }
        }
    }
    nonisolated func requestDidFinish(_ request: SKRequest) {
        Task { @MainActor in
            if request === receiptRequest {
                receiptRequest = nil
                receiptContinuation?.resume()
                receiptContinuation = nil
            }
        }
    }
    nonisolated func paymentQueue(_ queue: SKPaymentQueue, updatedTransactions transactions: [SKPaymentTransaction]) {
        Task { @MainActor in
            for transaction in transactions {
                switch transaction.transactionState {
                case .purchased: await confirm(transaction)
                case .restored: break
                case .failed:
                    if processing.isEmpty && !restoring { busy = false }
                    guard let index = records.firstIndex(where: { $0.id == transaction.payment.applicationUsername }) else {
                        self.error = "An Apple purchase is awaiting account reconciliation. Its original order could not be identified; it has not been discarded."
                        continue
                    }
                    let cancelled = (transaction.error as? SKError)?.code == .paymentCancelled
                    var next = records
                    next[index].abandoned = true
                    next[index].failure = PurchaseFailure(
                        status: cancelled ? "canceled" : "error",
                        transactionID: transaction.transactionIdentifier ?? "",
                        receipt: Bundle.main.appStoreReceiptURL.flatMap { try? Data(contentsOf: $0) }?.base64EncodedString() ?? "")
                    do { try save(next) } catch { self.error = error.localizedDescription; continue }
                    if cancelled { message = "Purchase cancelled." }
                    else { error = transaction.error?.localizedDescription ?? "Purchase could not be completed." }
                    queue.finishTransaction(transaction)
                    let recordID = next[index].id
                    Task { await reportFailure(recordID: recordID) }
                case .deferred:
                    if processing.isEmpty && !restoring { busy = false }
                    message = "Your purchase is waiting for approval."
                case .purchasing: busy = true
                @unknown default: break
                }
            }
        }
    }
    nonisolated func paymentQueueRestoreCompletedTransactionsFinished(_ queue: SKPaymentQueue) {
        Task { @MainActor in
            guard restoring, let owner = restoreOwner else { return }
            defer { finishRestore() }
            guard api.session?.userId.value == owner else { return }
            let verified = await checkAppleSubscription(owner: owner, originalIDs: nil)
            guard api.session?.userId.value == owner else { return }
            if verified {
                for transaction in queue.transactions where transaction.transactionState == .restored {
                    if policy?.products.contains(where: { $0.id == transaction.payment.productIdentifier }) == true {
                        queue.finishTransaction(transaction)
                    }
                }
            }
            await refresh(afterEntitlementChange: true)
            guard api.session?.userId.value == owner else { return }
            reconcileBonus(canResume: verified)
            message = nil
            if hasPaidAccess {
                error = nil
                message = "Your Plus subscription is active."
            } else if verified && rightsVerified {
                error = nil
                message = "No active Plus subscription was found for this Apple Account."
            } else {
                error = "Apple couldn’t restore purchases. Sign in to your Apple account and try again."
            }
        }
    }
    nonisolated func paymentQueue(_ queue: SKPaymentQueue, restoreCompletedTransactionsFailedWithError error: Error) {
        Task { @MainActor in
            defer { finishRestore() }
            message = nil
            if (error as? SKError)?.code == .paymentCancelled {
                self.error = nil
                message = "Restore cancelled."
            } else {
                self.error = "Apple couldn’t restore purchases. Sign in to your Apple account and try again."
            }
        }
    }
}
