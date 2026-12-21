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
    @Published private var storageProfileOwner: String?
    @Published private var emailBonus: EmailBonus?
    @Published private(set) var canOfferEmailBonus = false

    // A single, device-only Keychain entry is also the permanent redemption marker.
    // Never use it as proof of purchase or send it through receipt verification.
    private struct EmailBonus: Codable {
        static let key = "Ecloud.emailBonus.v1"
        let owner: String
        let expires: Date
        var starts: Date { expires.addingTimeInterval(-86_400) }

        var isActive: Bool {
            let now = Date()
            return starts <= now && now < expires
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
    private var bonusExpiration: Date? {
        guard let bonus = accountBonus else { return nil }
        // A gift queued after paid access must not replace a revoked subscription.
        guard bonus.isActive || (accountExpiration ?? .distantPast) >= bonus.starts else { return nil }
        return bonus.expires
    }
    var nextAccessChange: Date? {
        let now = Date()
        return [accountExpiration, accountBonus?.starts, accountBonus?.expires].compactMap { $0 }.filter { $0 > now }.min()
    }
    private var accountExpiration: Date? {
        guard let ownerID, ownerID == api.session?.userId.value else { return nil }
        return serverExpiration
    }
    var expiration: Date? { [accountExpiration, bonusExpiration].compactMap { $0 }.max() }
    var hasPaidAccess: Bool { accountExpiration.map { $0 > Date() } ?? false }
    var premium: Bool { expiration.map { $0 > Date() } ?? false }

    func reloadEmailBonus() {
        do {
            let saved = try EmailBonus.load()
            if emailBonus?.expires != saved?.expires || emailBonus?.owner != saved?.owner { emailBonus = saved }
            if canOfferEmailBonus != (saved == nil) { canOfferEmailBonus = saved == nil }
        } catch {
            // A locked Keychain does not mean the reward is unclaimed.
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
        let start = max(Date(), accountExpiration ?? .distantPast)
        let grant = EmailBonus(owner: owner.value, expires: start.addingTimeInterval(86_400))
        try SecureStorage.write(JSONEncoder().encode(grant), key: EmailBonus.key)
        emailBonus = grant
        canOfferEmailBonus = false
        return true
    }
    var hasVerifiedRightsForCurrentAccount: Bool {
        (rightsVerified && ownerID != nil && ownerID == api.session?.userId.value)
            || accountBonus?.isActive == true
    }
    var hasVerifiedMembership: Bool { hasVerifiedRightsForCurrentAccount && premium }

    // Keep this owner's known plan while a refresh is in flight. An unresolved
    // profile must not silently turn a Plus drive into a free one.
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
    // Reopening Cloud storage picks up changes without invalidating membership
    // or replacing billing settings in the middle of another operation.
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
        error = nil
        // Independent requests share the authenticated session, not each other's latency.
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
        // Account rights remain independently refreshable if package configuration fails.
        do {
            let rights = try await rightsRequest
            guard refreshID == id, api.session?.userId.value == userID else { return }
            serverExpiration = rights.expiration
            storageProfileOwner = ownerID
            rightsVerified = true
        } catch {
            guard refreshID == id, api.session?.userId.value == userID else { return }
            storageProfileOwner = nil
            if self.error == nil { self.error = error.localizedDescription }
        }
        retryPending()
    }
    func purchase(planID: String) async {
        guard !busy, !preparingPurchase else { return }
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
            if let displayedProduct {
                guard displayedProduct.price == product.price,
                      displayedProduct.priceLocale == product.priceLocale else {
                    message = "Apple updated this plan. Review the price and billing period, then continue."
                    return
                }
            } else {
                // A new storefront or changed price needs a fresh tap with Apple's terms visible.
                let reference = Decimal(string: plan.displayPriceUSD, locale: Locale(identifier: "en_US_POSIX"))
                guard let reference, product.priceLocale.currencyCode == "USD",
                      product.price.decimalValue == reference else {
                    message = "Review the price from Apple, then tap Upgrade Now to continue."
                    return
                }
            }
            await refresh()
            try Task.checkCancellation()
            guard api.session?.userId.value == owner.userId.value else { throw GlamoError.unauthorized }
            guard !premium else { message = "Plus is already active."; return }
            await buy(product)
        } catch is CancellationError {
            // No order or payment is created when preparation is cancelled.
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
        // Preserve a failed getV2 response instead of hiding it behind a generic purchase error.
        // A previous configuration cannot authorize a new charge after refresh failed.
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
        guard !SKPaymentQueue.default().transactions.contains(where: { $0.transactionState != .failed }) else {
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
        guard !busy, !preparingPurchase else { return }
        guard let owner = api.session?.userId, ledgerAvailable else { error = "Your connection or purchase records are not ready. Please try again shortly."; return }
        let queue = SKPaymentQueue.default()
        let pending = queue.transactions.filter { transaction in
            guard transaction.transactionState == .purchased || transaction.transactionState == .restored,
                  let transactionID = transaction.transactionIdentifier,
                  let index = purchaseRecordIndex(for: transaction, transactionID: transactionID) else { return false }
            return records[index].owner.userId == owner
        }
        restoring = true
        busy = true
        error = nil
        message = "Restoring purchases…"
        if pending.isEmpty {
            queue.restoreCompletedTransactions()
            return
        }
        Task {
            defer { finishRestore() }
            for transaction in pending { await confirm(transaction) }
            if message == "Restoring purchases…" { message = nil }
        }
    }
    private func finishRestore() {
        restoring = false
        if processing.isEmpty { busy = false }
    }
    func retryPending() {
        guard ledgerAvailable else { return }
        for record in records where record.failure != nil {
            Task { await reportFailure(recordID: record.id) }
        }
        for transaction in SKPaymentQueue.default().transactions where transaction.transactionState == .purchased || transaction.transactionState == .restored {
            Task { await confirm(transaction) }
        }
    }
    // A durable outbox allows cancellation/error reporting to retry after network loss
    // or a relaunch, without retaining a failed StoreKit transaction in the queue.
    private func reportFailure(recordID: String) async {
        guard !processingFailures.contains(recordID),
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
            // Keep the original status/owner and retry on refresh. Never report success.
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
        guard ledgerAvailable, let transactionID = transaction.transactionIdentifier, processing.insert(transactionID).inserted else { return }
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
                // A refreshed credential is accepted only for the same original user.
                let owner = api.session?.userId == record.owner.userId ? (api.session ?? record.owner) : record.owner
                let body: [String: Any] = ["verificationData": receipt.base64EncodedString(), "purchaseID": record.orderID,
                    "status": "purchased", "transactionId": transactionID]
                    .merging(record.billing.verificationFields) { _, value in value }
                try await api.confirmPurchaseStatus(body: body, owner: owner)
                var confirmed = records
                confirmed[index].confirmedIDs.insert(transactionID)
                try save(confirmed) // Persist server acknowledgment before finishing the transaction.
            } catch {
                message = nil
                self.error = "Purchase is awaiting confirmation. Use Restore purchases to try again."
                return
            }
        }
        SKPaymentQueue.default().finishTransaction(transaction)
        let owner = record.owner.userId
        guard api.session?.userId == owner else { return }
        // Let an account refresh that started before confirmation finish before reading fresh rights.
        if let refreshTask { await refreshTask.value }
        guard api.session?.userId == owner, ownerID == owner.value else { return }
        do {
            let rights = try await api.rights()
            guard api.session?.userId == owner, ownerID == owner.value else { return }
            serverExpiration = rights.expiration
            storageProfileOwner = ownerID
            rightsVerified = true
            error = nil
            message = hasPaidAccess ? "Purchase confirmed." : "Purchase confirmed. Plus access has not updated yet."
        } catch {
            guard api.session?.userId == owner else { return }
            self.error = nil
            message = "Purchase confirmed. Plus access has not updated yet."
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
                case .purchased, .restored: await confirm(transaction)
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
            defer { finishRestore() }
            if queue.transactions.isEmpty { message = "Apple finished checking for purchases." }
            else if message == "Restoring purchases…" { message = nil }
            await refresh()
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
