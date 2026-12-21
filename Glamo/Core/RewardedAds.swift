import Foundation
import Combine
import GoogleMobileAds
import PAGAdSDK
import PangleAdapter
import UnityAds
import VungleAdsSDK
import UserMessagingPlatform
import UIKit
import OSLog

@MainActor
final class RewardedAds: NSObject, ObservableObject, FullScreenContentDelegate {
    @Published private(set) var busy = false
    @Published private(set) var isPresenting = false
    @Published private(set) var privacyOptionsRequired = false
    @Published private var isPresentingPrivacyForm = false
    @Published private var consentTask: Task<Void, Never>?
    @Published var error: String?
    @Published var message: String?
    @Published var luckyReward: LuckyRewardNotice?
    @Published private(set) var startupFinished = false
    private var startupStarted = false
    var canPresentGuide: Bool {
        startupFinished && !busy && !isPresenting && !isPreparingAppOpen && !isPresentingPrivacyForm && consentTask == nil
    }
    private static let pendingGuideKey = "Ecloud.interstitial.pending"
    private var interruptedOwner = UserDefaults.standard.string(forKey: RewardedAds.pendingGuideKey)
    @Published private(set) var isPreparingAppOpen = false
    private var appOpenTask: Task<Void, Never>?
    private var appOpenPreloadTask: Task<Void, Error>?
    private var loadingAppOpenKey: AdPreloadKey?
    private var preloadRequestID: UUID?
    private var preparedAppOpen: AppOpenAd?
    private var preparedAppOpenDate: Date?
    private var preparedAppOpenKey: AdPreloadKey?
    private let appOpenLog = Logger(subsystem: GlamoConfiguration.appNamespace, category: "AppOpen")
    private var appOpenStage = "idle"
    private var appOpenDeadline: Task<Void, Never>?
    private var appOpenAttempt: UUID?
    private var pendingAppOpenImpression: AdImpressionHistory?
    private let interstitialLog = Logger(subsystem: GlamoConfiguration.appNamespace, category: "Interstitial")
    private var returnedFromBackground = false
    private var consentInfoUpdated = false
    private var consentSetupFinished = false
    private var appOpenAd: AppOpenAd?
    private var rewarded: RewardedAd?
    private var spaceAd: RewardedAd?
    private var spaceCompletion: CheckedContinuation<Int, Error>?
    private var spaceResult: Result<Int, Error>?
    private var preparedInterstitial: (ad: InterstitialAd, owner: String, unitID: String, expires: ContinuousClock.Instant)?
    private var interstitialPreload: Task<Void, Never>?
    private var presentingInterstitial: InterstitialAd?
    private var pendingInterstitialImpression: AdImpressionHistory?
    private var afterInterstitial: (() -> Void)?
    private var refillInterstitial: (() -> Void)?
    private var unavailableReward: (() -> Void)?
    private var rewardGranted = false
    private var rewardAttempt: UUID?
    private var rewardDismissalTimeout: Task<Void, Never>?
    @Published private(set) var completedReward: UUID?
    private var sdkInitialization: Task<Void, Error>?
    private let mediationLog = Logger(subsystem: GlamoConfiguration.appNamespace, category: "AdMobMediation")

    var canOpenPrivacyOptions: Bool {
        privacyOptionsRequired && consentTask == nil && !isPresentingPrivacyForm
            && !busy && !isPreparingAppOpen && !isPresenting
    }

    private var packagedAppID: String? {
        Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") as? String
    }

    func watch(commerce: CommerceStore, quota: QuotaStore, kind: AllowanceKind) async {
        guard !Task.isCancelled, !busy, !isPresenting, !isPreparingAppOpen, !isPresentingPrivacyForm else { return }
        quota.resetIfNeeded()
        guard quota.canRequestReward(for: kind, premium: commerce.premium) else { return }
        guard commerce.rightsVerified, let policy = commerce.policy, let owner = commerce.api.session?.userId.value else {
            error = "Rewarded ads are not available right now. No views have been deducted."; return
        }
        let attemptID = UUID()
        rewardAttempt = attemptID
        busy = true
        defer {
            if rewardAttempt == attemptID { busy = false; rewardAttempt = nil }
        }
        error = nil
        message = nil
        luckyReward = nil
        rewardGranted = false
        unavailableReward = nil
        guard let placement = GoogleAdPlacement.resolve(for: policy.rewardedAdType, packagedAppID: packagedAppID,
                                                         release: commerce.release) else {
            appOpenLog.error("Rewarded ad configuration missing, invalid or inconsistent with the packaged App ID")
            grantUnavailableReward(attemptID, owner: owner, commerce: commerce, quota: quota, kind: kind)
            return
        }
        var timeout: Task<Void, Never>?
        func armDeadline() {
            timeout?.cancel()
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                guard let self, self.rewardAttempt == attemptID,
                      !self.isPresenting, !self.isPresentingPrivacyForm else { return }
                self.rewardAttempt = nil
                self.busy = false
                self.grantUnavailableReward(attemptID, owner: owner, commerce: commerce, quota: quota, kind: kind)
            }
        }
        armDeadline()
        defer { timeout?.cancel() }
        do {
            beginConsentIfNeeded { [weak self] in
                self?.rewardAttempt == attemptID && !commerce.busy && !commerce.preparingPurchase
            }
            await consentTask?.value
            try Task.checkCancellation()
            guard rewardAttempt == attemptID else { return }
            // Give ad loading its own budget after the user leaves the consent form.
            armDeadline()
            try await prepareSDK()
            guard rewardAttempt == attemptID, commerce.api.session?.userId.value == owner,
                  commerce.hasVerifiedRightsForCurrentAccount, !commerce.premium else { return }
            let ad = try await RewardedAd.load(with: placement.unitID, request: Request())
            try Task.checkCancellation()
            guard rewardAttempt == attemptID, UIApplication.shared.applicationState == .active else { return }
            guard canRequestAds else { throw GlamoError.service("Ads are unavailable with your current privacy choices.") }
            try ad.canPresent(from: nil)
            guard commerce.api.session?.userId.value == owner, !commerce.premium else { throw GlamoError.unauthorized }
            rewarded = ad
            unavailableReward = { [weak self] in
                self?.grantUnavailableReward(attemptID, owner: owner, commerce: commerce, quota: quota, kind: kind)
            }
            ad.fullScreenContentDelegate = self
            let rewardID = UUID()
            isPresenting = true
            ad.present(from: nil) { [weak self, weak ad] in
                guard let self, let ad, self.rewarded === ad, !self.rewardGranted else { return }
                do {
                    guard commerce.api.session?.userId.value == owner, !commerce.premium else { throw GlamoError.unauthorized }
                    try quota.reward(rewardID, owner: owner, kind: kind)
                    self.rewardGranted = true
                    self.message = kind == .watch ? "Your viewing allowance has been updated." : "Your saving allowance has been updated."
                } catch { self.error = "The ad finished, but its reward could not be saved. \(error.localizedDescription)" }
                if self.rewardDismissalTimeout != nil { self.finishDismissedReward(ad) }
            }
        } catch {
            guard rewardAttempt == attemptID else { return }
            isPresenting = false
            let failure = error as NSError
            // Preparation, consent configuration and load failures all mean no ad.
            // Explicit cancellation never earns a gift or bypasses consent.
            if Task.isCancelled || error is CancellationError ||
                (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) { return }
            appOpenLog.error("Rewarded ad unavailable; domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            grantUnavailableReward(attemptID, owner: owner, commerce: commerce, quota: quota, kind: kind)
        }
    }

    /// Only the SDK's earned-reward callback can credit cloud storage. Return to
    /// the caller after dismissal so its confirmation appears over the file list.
    func watchForCloudSpace(commerce: CommerceStore, capacity: CloudSpaceStore) async throws -> Int {
        try Task.checkCancellation()
        capacity.updateDay()
        guard !busy, !isPresenting, !isPreparingAppOpen, !isPresentingPrivacyForm,
              commerce.hasVerifiedRightsForCurrentAccount, !commerce.premium, !commerce.busy,
              !commerce.preparingPurchase, let owner = commerce.api.session?.userId,
              capacity.canClaimReward,
              let placement = GoogleAdPlacement.resolve(for: 5, packagedAppID: packagedAppID,
                                                          release: commerce.release) else {
            throw GlamoError.service("A storage reward is unavailable right now.")
        }
        let offeredGB = capacity.rewardGB
        busy = true
        defer { busy = false }
        beginConsentIfNeeded { !commerce.busy && !commerce.preparingPurchase }
        await consentTask?.value
        try Task.checkCancellation()
        try await prepareSDK()
        guard commerce.hasVerifiedRightsForCurrentAccount, commerce.api.session?.userId == owner,
              !commerce.premium, !commerce.busy, !commerce.preparingPurchase,
              capacity.canClaimReward, capacity.rewardGB == offeredGB else {
            throw GlamoError.service("A storage reward is unavailable right now.")
        }
        let ad: RewardedAd
        do { ad = try await RewardedAd.load(with: placement.unitID, request: Request()) }
        catch { throw GlamoError.service("The ad could not load. Please try again.") }
        try Task.checkCancellation()
        capacity.updateDay()
        guard canRequestAds, commerce.hasVerifiedRightsForCurrentAccount,
              commerce.api.session?.userId == owner, !commerce.premium, !commerce.busy,
              !commerce.preparingPurchase, capacity.canClaimReward, capacity.rewardGB == offeredGB, !isPresenting,
              UIApplication.shared.applicationState == .active else {
            throw GlamoError.service("A storage reward is unavailable right now.")
        }
        try ad.canPresent(from: nil)
        spaceAd = ad
        spaceResult = nil
        ad.fullScreenContentDelegate = self
        isPresenting = true
        return try await withCheckedThrowingContinuation { continuation in
            spaceCompletion = continuation
            ad.present(from: nil) { [weak self, weak ad] in
                guard let self, let ad, self.spaceAd === ad, self.spaceResult == nil else { return }
                if commerce.api.session?.userId == owner, !commerce.premium,
                   capacity.claimReward(owner: owner, grantedGB: offeredGB) {
                    self.spaceResult = .success(offeredGB)
                } else {
                    self.spaceResult = .failure(GlamoError.service("The storage reward could not be added."))
                }
                if self.rewardDismissalTimeout != nil { self.finishDismissedReward(ad) }
            }
        }
    }

    private func finishSpaceAd(_ failureMessage: String) {
        let result = spaceResult ?? .failure(GlamoError.service(failureMessage))
        let completion = spaceCompletion
        spaceAd = nil
        spaceResult = nil
        spaceCompletion = nil
        isPresenting = false
        completion?.resume(with: result)
    }

    enum InterstitialTrigger: String {
        case cloudSave = "cloud-save"
        case folderReturn = "folder-return"
        case playTap = "play-tap"
    }

    struct AdPreloadKey: Equatable {
        fileprivate let owner: String
        fileprivate let unitID: String
    }

    func interstitialPreloadKey(commerce: CommerceStore) -> AdPreloadKey? {
        guard !isPresenting, let configuration = interstitialConfiguration(commerce: commerce) else { return nil }
        return AdPreloadKey(owner: configuration.owner, unitID: configuration.placement.unitID)
    }

    private struct InterstitialConfiguration {
        let placement: GoogleAdPlacement
        let owner: String
        let interval: TimeInterval
        let maxHourlyImps: Int?
        let history: AdImpressionHistory

        var isDue: Bool {
            history.isDue(intervalSeconds: interval, maxHourlyImps: maxHourlyImps)
        }
    }

    private func interstitialConfiguration(commerce: CommerceStore) -> InterstitialConfiguration? {
        guard let owner = commerce.api.session?.userId.value, commerce.hasVerifiedRightsForCurrentAccount,
              !commerce.premium, canRequestAds,
              let placement = GoogleAdPlacement.resolve(for: 3, packagedAppID: packagedAppID, release: commerce.release) else { return nil }
        let config = commerce.release?.interstitialConfiguration
        let seconds = config?.displayInterval.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        guard let interval = seconds ?? (placement.isOfficialDemo ? 2 : nil) else { return nil }
        let key = "glamo.interstitial.last-presentation.\(placement.isOfficialDemo ? "demo" : "production")"
        return InterstitialConfiguration(placement: placement, owner: owner, interval: interval,
                                         maxHourlyImps: config?.maxHourlyImps, history: AdImpressionHistory(key: key))
    }

    func preloadInterstitial(commerce: CommerceStore) {
        guard !isPresenting, interstitialPreload == nil,
              let configuration = interstitialConfiguration(commerce: commerce) else { return }
        let placement = configuration.placement
        let owner = configuration.owner
        if let preparedInterstitial, preparedInterstitial.owner == owner,
           preparedInterstitial.unitID == placement.unitID,
           preparedInterstitial.expires > .now { return }
        preparedInterstitial = nil
        interstitialPreload = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.interstitialPreload = nil } }
            let source = placement.isOfficialDemo ? "google-demo" : "getV2"
            self.interstitialLog.info("Interstitial preload started, source=\(source, privacy: .public), intervalSeconds=\(configuration.interval), maxHourlyImps=\(configuration.maxHourlyImps ?? 0)")
            do {
                try await self.prepareSDK()
                guard self.interstitialPreloadKey(commerce: commerce) == AdPreloadKey(owner: owner, unitID: placement.unitID) else { return }
                let ad = try await InterstitialAd.load(with: placement.unitID, request: Request())
                guard !Task.isCancelled, let current = self.interstitialConfiguration(commerce: commerce),
                      current.owner == owner, current.placement.unitID == placement.unitID else { return }
                let expires = ContinuousClock.now.advanced(by: .seconds(60 * 60))
                self.preparedInterstitial = (ad, owner, placement.unitID, expires)
                self.interstitialLog.info("Interstitial preload ready, source=\(source, privacy: .public)")
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as NSError
                self.interstitialLog.info("Interstitial preload failed, domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            }
        }
    }

    func canOfferStorageReward(commerce: CommerceStore) -> Bool {
        commerce.hasVerifiedRightsForCurrentAccount && !commerce.premium && canRequestAds && !isPreparingAppOpen
            && GoogleAdPlacement.resolve(for: 5, packagedAppID: packagedAppID, release: commerce.release) != nil
    }

    private func eligibleInterstitial(commerce: CommerceStore) -> InterstitialConfiguration? {
        guard canPresentGuide, !commerce.busy, !commerce.preparingPurchase,
              let configuration = interstitialConfiguration(commerce: commerce), configuration.isDue else { return nil }
        return configuration
    }

    func guideDue(commerce: CommerceStore) -> Bool {
        guard let configuration = eligibleInterstitial(commerce: commerce) else { return false }
        guard let ad = preparedInterstitial, ad.owner == configuration.owner,
              ad.unitID == configuration.placement.unitID, ad.expires > .now else {
            preloadInterstitial(commerce: commerce)
            return false
        }
        return true
    }

    func markGuideIfDue(commerce: CommerceStore) {
        guard let configuration = eligibleInterstitial(commerce: commerce) else { return }
        preloadInterstitial(commerce: commerce)
        UserDefaults.standard.set(configuration.owner, forKey: Self.pendingGuideKey)
    }

    func finishGuide(after trigger: InterstitialTrigger, commerce: CommerceStore, owner: String) {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.pendingGuideKey) == owner else { return }
        defaults.removeObject(forKey: Self.pendingGuideKey)
        interruptedOwner = nil
        guard commerce.api.session?.userId.value == owner else { return }
        atContentBreak(trigger, commerce: commerce, owner: owner)
    }

    // A previous process stopped during the invitation. Resume only at a content break.
    func resumeInterruptedGuideAfterPlayback(commerce: CommerceStore, owner: String) -> Bool {
        guard interruptedOwner == owner, commerce.api.session?.userId.value == owner,
              guideDue(commerce: commerce) else { return false }
        finishGuide(after: .folderReturn, commerce: commerce, owner: owner)
        return true
    }

    func discardIneligibleGuide(commerce: CommerceStore) {
        guard let owner = commerce.api.session?.userId.value, commerce.hasVerifiedRightsForCurrentAccount,
              let pending = UserDefaults.standard.string(forKey: Self.pendingGuideKey),
              pending != owner || commerce.hasVerifiedMembership else { return }
        interruptedOwner = nil
        UserDefaults.standard.removeObject(forKey: Self.pendingGuideKey)
    }

    // Only an ad that can present now may defer the user's action. Never wait for a load.
    func atContentBreak(_ trigger: InterstitialTrigger, commerce: CommerceStore, owner: String?,
                        then proceed: @escaping () -> Void = {}) {
        guard commerce.api.session?.userId.value == owner, presentingInterstitial == nil else { return }
        cancelForegroundOpportunity()
        var presenting = false
        defer { if !presenting { proceed() } }
        let event = trigger.rawValue
        guard !commerce.busy, !commerce.preparingPurchase,
              UIApplication.shared.applicationState == .active,
              canPresentGuide else {
            interstitialLog.info("Interstitial skipped, event=\(event, privacy: .public), reason=presentation-busy")
            return
        }
        guard let configuration = interstitialConfiguration(commerce: commerce) else {
            interstitialLog.info("Interstitial skipped, event=\(event, privacy: .public), rightsVerified=\(commerce.hasVerifiedRightsForCurrentAccount), plus=\(commerce.premium), consentAllowsAds=\(self.canRequestAds)")
            return
        }
        guard configuration.isDue else {
            interstitialLog.info("Interstitial skipped, event=\(event, privacy: .public), reason=frequency-limit, intervalSeconds=\(configuration.interval), maxHourlyImps=\(configuration.maxHourlyImps ?? 0)")
            return
        }
        guard let inventory = preparedInterstitial, inventory.owner == configuration.owner,
              inventory.unitID == configuration.placement.unitID, inventory.expires > .now else {
            interstitialLog.info("Interstitial skipped, event=\(event, privacy: .public), reason=inventory-not-ready")
            preloadInterstitial(commerce: commerce)
            return
        }
        preparedInterstitial = nil
        do { try inventory.ad.canPresent(from: nil) }
        catch {
            let failure = error as NSError
            interstitialLog.info("Interstitial cannot present, event=\(event, privacy: .public), domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            preloadInterstitial(commerce: commerce)
            return
        }
        presentingInterstitial = inventory.ad
        pendingInterstitialImpression = configuration.history
        afterInterstitial = {
            guard commerce.api.session?.userId.value == owner else { return }
            proceed()
        }
        refillInterstitial = { [weak self] in self?.preloadInterstitial(commerce: commerce) }
        inventory.ad.fullScreenContentDelegate = self
        isPresenting = true
        presenting = true
        interstitialLog.info("Interstitial presentation requested, event=\(event, privacy: .public)")
        inventory.ad.present(from: nil)
    }

    func cancelPendingNavigation() {
        afterInterstitial = nil
        cancelForegroundOpportunity()
    }

    func cancelForegroundOpportunity() {
        guard startupFinished, isPreparingAppOpen else { return }
        finishAppOpen(reason: "content-interaction")
    }

    private func discardInterstitialInventory() {
        interstitialPreload?.cancel()
        interstitialPreload = nil
        preparedInterstitial = nil
    }

    private func finishInterstitial() {
        presentingInterstitial = nil
        pendingInterstitialImpression = nil
        isPresenting = false
        let refill = refillInterstitial
        refillInterstitial = nil
        refill?()
        // A click-through can dismiss the ad while the app is in the background.
        if UIApplication.shared.applicationState == .active { resumeAfterInterstitial() }
    }

    private func resumeAfterInterstitial() {
        let proceed = afterInterstitial
        afterInterstitial = nil
        proceed?()
    }

    func cancelRewardLoading() {
        guard !isPresenting, rewardAttempt != nil else { return }
        rewardAttempt = nil
        busy = false
    }

    private func grantUnavailableReward(_ attempt: UUID, owner: String, commerce: CommerceStore,
                                        quota: QuotaStore, kind: AllowanceKind) {
        do {
            guard commerce.api.session?.userId.value == owner else { throw GlamoError.unauthorized }
            guard !commerce.premium else { return }
            if let gift = try quota.rewardNoFill(attempt, owner: owner, kind: kind) {
                error = nil
                message = nil
                luckyReward = LuckyRewardNotice(message: gift)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func beginConsentIfNeeded(mayPresent: @escaping () -> Bool) {
        guard let appID = packagedAppID,
              appID.range(of: #"^ca-app-pub-[0-9]{16}~[0-9]{10}$"#, options: .regularExpression) != nil,
              !consentSetupFinished, consentTask == nil, !isPresentingPrivacyForm, !isPresenting else { return }
        discardAppOpenInventory()
        discardInterstitialInventory()
        consentTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
                self.consentTask = nil
            }
            do {
                if !self.consentInfoUpdated {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters()) { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                    self.consentInfoUpdated = true
                    self.privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
                }
                guard UIApplication.shared.applicationState == .active,
                      !self.isPresenting, mayPresent() else { return }
                self.isPresentingPrivacyForm = true
                self.returnedFromBackground = false
                defer { self.isPresentingPrivacyForm = false }
                try await ConsentForm.loadAndPresentIfRequired(from: nil)
                self.consentSetupFinished = true
            } catch {
                let failure = error as NSError
                self.appOpenLog.info("UMP consent setup failed; domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            }
        }
    }

    private var canRequestAds: Bool {
        guard !isPresentingPrivacyForm, consentTask == nil else { return false }
        // UMP owns the consent state, including a prior session after an update error.
        return ConsentInformation.shared.canRequestAds
    }

    private func prepareSDK() async throws {
        try Task.checkCancellation()
        guard canRequestAds else { throw GlamoError.service("Ads are unavailable with your current privacy choices.") }
        // All formats share one initialization, independent of any one presentation deadline.
        if sdkInitialization == nil {
            sdkInitialization = Task { @MainActor [weak self] in
                guard let self, self.canRequestAds else {
                    self?.sdkInitialization = nil
                    throw CancellationError()
                }
                // UMP supplies TCF/Additional Consent. Permission to request an ad
                // does not imply consent to personalization or sale of data.
                GADMediationAdapterPangle.setPAConsent(PAGPAConsentType.noConsent.rawValue)
                VunglePrivacySettings.setCCPAStatus(false)
                UnityAds.setUserOptOut(true)
                UnityAds.setNonBehavioral(true)

                let status = await MobileAds.shared.start()
                for (name, adapter) in status.adapterStatusesByClassName {
                    let ready = adapter.state == .ready
                    self.mediationLog.info("Adapter=\(name, privacy: .public), ready=\(ready), seconds=\(adapter.latency)")
                }
            }
        }
        try await sdkInitialization?.value
        try Task.checkCancellation()
        guard canRequestAds else { throw CancellationError() }
    }

    private func discardAppOpenInventory() {
        appOpenPreloadTask?.cancel()
        appOpenPreloadTask = nil
        loadingAppOpenKey = nil
        preloadRequestID = nil
        preparedAppOpen = nil
        preparedAppOpenDate = nil
        preparedAppOpenKey = nil
    }

    func appOpenPreloadKey(commerce: CommerceStore) -> AdPreloadKey? {
        guard !isPresenting, canRequestAds, commerce.hasVerifiedRightsForCurrentAccount,
              !commerce.premium, let owner = commerce.api.session?.userId.value,
              let placement = GoogleAdPlacement.resolve(for: 1, packagedAppID: packagedAppID,
                                                        release: commerce.release) else { return nil }
        return AdPreloadKey(owner: owner, unitID: placement.unitID)
    }

    // Consent or rights can become available after the splash has ended. In that
    // case prepare for the next foreground only, without presenting over content.
    func prepareNextAppOpen(commerce: CommerceStore) async {
        guard let key = appOpenPreloadKey(commerce: commerce) else { return }
        try? await preloadAppOpen(key: key, commerce: commerce)
    }

    private func preloadAppOpen(key: AdPreloadKey, commerce: CommerceStore) async throws {
        guard canRequestAds else { throw CancellationError() }
        if preparedAppOpenKey == key, preparedAppOpen != nil, let date = preparedAppOpenDate,
           Date().timeIntervalSince(date) >= 0, Date().timeIntervalSince(date) < 4 * 60 * 60 {
            appOpenLog.info("Using preloaded app-open ad")
            return
        }
        if let task = appOpenPreloadTask, loadingAppOpenKey == key {
            try await task.value
            return
        }
        discardAppOpenInventory()
        loadingAppOpenKey = key
        let requestID = UUID()
        preloadRequestID = requestID
        // The shared task signals completion. The ad stays in the main-actor cache.
        let task = Task { @MainActor [weak self] () throws -> Void in
            guard let self else { throw CancellationError() }
            let began = ContinuousClock.now
            do {
                try await self.prepareSDK()
                guard self.preloadRequestID == requestID,
                      self.appOpenPreloadKey(commerce: commerce) == key else { throw CancellationError() }
                let ad = try await AppOpenAd.load(with: key.unitID, request: Request())
                try Task.checkCancellation()
                guard self.preloadRequestID == requestID,
                      self.appOpenPreloadKey(commerce: commerce) == key else { throw CancellationError() }
                self.preparedAppOpen = ad
                self.preparedAppOpenDate = Date()
                self.preparedAppOpenKey = key
                self.appOpenPreloadTask = nil
                self.loadingAppOpenKey = nil
                self.preloadRequestID = nil
                self.appOpenLog.info("App-open inventory ready after \(began.duration(to: .now).description, privacy: .public)")
            } catch {
                if self.preloadRequestID == requestID {
                    self.appOpenPreloadTask = nil
                    self.loadingAppOpenKey = nil
                    self.preloadRequestID = nil
                    let failure = error as NSError
                    self.appOpenLog.error("App-open inventory failed; domain=\(failure.domain, privacy: .public), code=\(failure.code), message=\(failure.localizedDescription, privacy: .public)")
                }
                throw error
            }
        }
        appOpenPreloadTask = task
        try await task.value
    }

    // Cold start includes pre-login guest preparation. Foreground returns use the same gate.
    func beginStartup(commerce: CommerceStore, accountAccess: AccountAccessFlow) {
        resumeConsent(commerce: commerce, accountAccess: accountAccess)
        guard !startupStarted else { return }
        startupStarted = true
        requestAppOpen(commerce: commerce, accountAccess: accountAccess, coldStart: true)
    }

    func didEnterBackground() {
        // An ad or SDK consent browser returning to the app must not recursively trigger an ad.
        returnedFromBackground = !isPresenting && afterInterstitial == nil && !busy && !isPresentingPrivacyForm
        if isPreparingAppOpen { finishAppOpen(reason: "background") }
    }

    func didBecomeActive(commerce: CommerceStore, accountAccess: AccountAccessFlow) {
        if presentingInterstitial == nil, afterInterstitial != nil {
            returnedFromBackground = false
            resumeAfterInterstitial()
            return
        }
        resumeConsent(commerce: commerce, accountAccess: accountAccess)
        guard returnedFromBackground else { return }
        returnedFromBackground = false
        requestAppOpen(commerce: commerce, accountAccess: accountAccess, coldStart: false)
    }

    func resumeConsent(commerce: CommerceStore, accountAccess: AccountAccessFlow) {
        guard !busy else { return }
        beginConsentIfNeeded { [weak self] in
            self?.busy == false && !commerce.busy && !commerce.preparingPurchase && !accountAccess.isBusy
        }
    }

    private func requestAppOpen(commerce: CommerceStore, accountAccess: AccountAccessFlow, coldStart: Bool) {
        guard appOpenAttempt == nil, !busy, !isPresenting, !isPresentingPrivacyForm,
              !commerce.busy, !commerce.preparingPurchase, !accountAccess.isBusy else {
            appOpenLog.info("App-open skipped, coldStart=\(coldStart), reason=presentation-busy")
            if coldStart { startupFinished = true }
            return
        }
        let attempt = UUID()
        appOpenAttempt = attempt
        isPreparingAppOpen = true
        // Bound only this presentation opportunity. A slow network must not keep
        // the home screen locked or discard inventory for the next foreground.
        let waitingBudget = coldStart ? 4.0 : 1.5
        appOpenStage = "authentication"
        appOpenLog.info("App-open opportunity started; coldStart=\(coldStart), budget=\(waitingBudget)")
        scheduleAppOpenDeadline(attempt: attempt, seconds: waitingBudget)
        appOpenTask = Task { [weak self] in
            guard let self else { return }
            let packagedAppID = self.packagedAppID
            do {
                try await commerce.api.prepareVisitor()
                try Task.checkCancellation()
                guard let owner = commerce.api.session?.userId.value else {
                    self.finishAppOpen(attempt: attempt); return
                }
                if self.appOpenAttempt == attempt { self.appOpenStage = "rights-and-configuration" }
                self.appOpenLog.info("App-open guest authentication ready")
                // The root view also refreshes on login. Reuse its verified cold-start
                // result, and recheck purchases when returning from the background.
                if !coldStart || !commerce.hasVerifiedRightsForCurrentAccount || commerce.release == nil {
                    await commerce.refresh()
                }
                try Task.checkCancellation()
                guard commerce.api.session?.userId.value == owner,
                      commerce.hasVerifiedRightsForCurrentAccount, !commerce.premium else {
                    self.finishAppOpen(attempt: attempt, reason: commerce.premium ? "membership" : "rights-unavailable"); return
                }
                guard let placement = GoogleAdPlacement.resolve(for: 1, packagedAppID: packagedAppID,
                                                                 release: commerce.release) else {
                    self.appOpenLog.error("App-open configuration missing, invalid or inconsistent with the packaged App ID")
                    self.finishAppOpen(attempt: attempt, reason: "ad-configuration-unavailable"); return
                }
                let key = "glamo.app-open.last-impression.\(commerce.api.configuration.servicePackageName).\(commerce.api.configuration.apiBaseURL?.host ?? "none").\(placement.isOfficialDemo ? "demo" : "production")"
                let history = AdImpressionHistory(key: key)
                let isDue = {
                    let config = commerce.release?.appOpenConfiguration
                    let interval = config?.displayInterval ?? (placement.isOfficialDemo ? 0 : nil)
                    return history.isDue(intervalSeconds: interval, maxHourlyImps: config?.maxHourlyImps)
                }
                if self.appOpenAttempt == attempt { self.appOpenStage = "consent" }
                // Consent can finish independently of this app-open presentation opportunity.
                await self.consentTask?.value
                try Task.checkCancellation()
                guard isDue() else {
                    let config = commerce.release?.appOpenConfiguration
                    self.appOpenLog.info("App-open skipped; intervalSeconds=\(config?.displayInterval ?? -1), maxHourlyImps=\(config?.maxHourlyImps ?? 0)")
                    self.finishAppOpen(attempt: attempt, reason: "frequency-limit")
                    return
                }
                if self.appOpenAttempt == attempt { self.appOpenStage = "ad-load" }
                let preloadKey = AdPreloadKey(owner: owner, unitID: placement.unitID)
                try await self.preloadAppOpen(key: preloadKey, commerce: commerce)
                try Task.checkCancellation()
                guard self.appOpenAttempt == attempt,
                      self.preparedAppOpenKey == preloadKey, let ad = self.preparedAppOpen,
                      self.appOpenPreloadKey(commerce: commerce) == preloadKey,
                      UIApplication.shared.applicationState == .active,
                      !self.busy, !commerce.busy, !commerce.preparingPurchase,
                      !accountAccess.isBusy, isDue() else {
                    self.finishAppOpen(attempt: attempt, reason: "no-longer-eligible"); return
                }
                do { try ad.canPresent(from: nil) }
                catch { self.discardAppOpenInventory(); throw error }
                self.discardAppOpenInventory()
                self.appOpenStage = "presenting"
                self.appOpenLog.info("App-open ad ready; presenting")
                self.appOpenAd = ad
                self.pendingAppOpenImpression = history
                ad.fullScreenContentDelegate = self
                self.appOpenDeadline?.cancel()
                self.isPreparingAppOpen = false
                self.isPresenting = true
                ad.present(from: nil)
            } catch {
                if self.appOpenAttempt == attempt {
                    let failure = error as NSError
                    self.appOpenLog.info("App-open preparation failed; domain=\(failure.domain, privacy: .public), code=\(failure.code)")
                }
                self.finishAppOpen(attempt: attempt, reason: "preparation-failed")
            }
        }
    }

    private func scheduleAppOpenDeadline(attempt: UUID, seconds: Double) {
        appOpenDeadline?.cancel()
        appOpenDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.appOpenAttempt == attempt, !self.isPresenting else { return }
            self.finishAppOpen(attempt: attempt, reason: "deadline")
        }
    }

    private func finishAppOpen(attempt: UUID? = nil, reason: String = "finished") {
        if let attempt, attempt != appOpenAttempt { return }
        appOpenLog.info("App-open ended; reason=\(reason, privacy: .public), stage=\(self.appOpenStage, privacy: .public)")
        appOpenStage = "idle"
        appOpenAttempt = nil
        appOpenDeadline?.cancel()
        appOpenDeadline = nil
        // The consent, account refresh and inventory tasks have independent lifetimes.
        appOpenTask?.cancel()
        appOpenTask = nil
        appOpenAd = nil
        pendingAppOpenImpression = nil
        isPreparingAppOpen = false
        isPresenting = false
        startupFinished = true
    }

    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        if let appOpen = ad as? AppOpenAd {
            logImpression("app-open", response: appOpen.responseInfo)
        } else if let interstitial = ad as? InterstitialAd {
            logImpression("interstitial", response: interstitial.responseInfo)
        } else if let reward = ad as? RewardedAd {
            logImpression("rewarded", response: reward.responseInfo)
        }
        if let current = appOpenAd, ad === current, let history = pendingAppOpenImpression {
            pendingAppOpenImpression = nil
            history.record()
            appOpenLog.info("App-open impression recorded")
        } else if let current = presentingInterstitial, ad === current, let history = pendingInterstitialImpression {
            pendingInterstitialImpression = nil
            history.record()
            interstitialLog.info("Interstitial impression recorded")
        }
    }

    private func logImpression(_ format: String, response: ResponseInfo) {
        let adapter = response.loadedAdNetworkResponseInfo?.adNetworkClassName ?? "unknown"
        mediationLog.info("Impression format=\(format, privacy: .public), adapter=\(adapter, privacy: .public)")
    }

    func privacyOptions() async {
        guard canOpenPrivacyOptions, UIApplication.shared.applicationState == .active else { return }
        error = nil
        isPresentingPrivacyForm = true
        returnedFromBackground = false
        discardAppOpenInventory()
        discardInterstitialInventory()
        defer {
            privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
            isPresentingPrivacyForm = false
        }
        do { try await ConsentForm.presentPrivacyOptionsForm(from: nil) }
        catch { self.error = error.localizedDescription }
    }
    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        if let current = appOpenAd, ad === current {
            finishAppOpen()
            return
        }
        if let current = presentingInterstitial, ad === current { finishInterstitial(); return }
        guard let reward = ad as? RewardedAd, reward === spaceAd || reward === rewarded else { return }
        let settled = reward === spaceAd ? spaceResult != nil : rewardGranted || error != nil
        // Some mediated SDKs dismiss before reporting a reward. Keep the same
        // ad alive briefly, without granting anything on dismissal or timeout.
        if !settled, reward.responseInfo.loadedAdNetworkResponseInfo?.adNetworkClassName != GADGoogleAdNetworkClassName {
            guard rewardDismissalTimeout == nil else { return }
            rewardDismissalTimeout = Task { [weak self, weak reward] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let reward else { return }
                self?.finishDismissedReward(reward)
            }
            return
        }
        finishDismissedReward(reward)
    }

    private func finishDismissedReward(_ ad: RewardedAd) {
        guard ad === spaceAd || ad === rewarded else { return }
        rewardDismissalTimeout?.cancel()
        rewardDismissalTimeout = nil
        if ad === spaceAd {
            finishSpaceAd("Finish the ad to add temporary storage.")
            return
        }
        rewarded = nil
        unavailableReward = nil
        isPresenting = false
        if rewardGranted { completedReward = UUID() }
        else if error == nil { message = "No reward was received. Finish the ad to receive your reward." }
    }
    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        if let current = appOpenAd, ad === current {
            let failure = error as NSError
            appOpenLog.error("App-open presentation failed, domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            finishAppOpen(reason: "presentation-failed")
            return
        }
        if let current = presentingInterstitial, ad === current {
            let failure = error as NSError
            interstitialLog.info("Interstitial presentation failed, domain=\(failure.domain, privacy: .public), code=\(failure.code)")
            finishInterstitial()
            return
        }
        guard let reward = ad as? RewardedAd, reward === spaceAd || reward === rewarded else { return }
        rewardDismissalTimeout?.cancel()
        rewardDismissalTimeout = nil
        if let current = spaceAd, ad === current {
            finishSpaceAd("The ad could not load. Please try again.")
            return
        }
        rewarded = nil
        isPresenting = false
        let fallback = unavailableReward
        unavailableReward = nil
        if !rewardGranted { fallback?() }
    }
}

struct LuckyRewardNotice: Identifiable {
    let id = UUID()
    let message: String
}
