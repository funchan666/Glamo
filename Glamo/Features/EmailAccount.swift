import SwiftUI

@MainActor
final class EmailAccount: ObservableObject {
    enum Status: Equatable {
        case unavailable, checking, unlinked, linked(String)
    }

    enum Placement { case launch, videoSaved }

    private let firstLaunch = !UserDefaults.standard.bool(forKey: "Ecloud.introComplete")
    private var loadID = UUID()
    private var confirmedAddress: String?
    private var confirmedAt: Date?
    private(set) var currentAddress: String?
    @Published private(set) var nextCodeAt = Date.distantPast
    private var invitedOwners = Set<String>()
    @Published private(set) var owner: ServiceID?
    @Published private(set) var status: Status = .unavailable
    @Published private(set) var saving = false

    func configure(owner: ServiceID?) {
        guard self.owner != owner else { return }
        loadID = UUID()
        self.owner = owner
        confirmedAddress = nil
        currentAddress = nil
        confirmedAt = nil
        nextCodeAt = .distantPast
        saving = false
        status = owner == nil ? .unavailable : .checking
    }

    func beginLookup(owner: ServiceID) -> UUID? {
        guard self.owner == owner, !saving else { return nil }
        loadID = UUID()
        if status == .unavailable { status = .checking }
        return loadID
    }

    func finishLookup(_ lookup: UUID?, profile: UserRights?) {
        guard let lookup, lookup == loadID else { return }
        guard let profile else {
            if status == .checking { status = .unavailable }
            return
        }
        let latest = profile.email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        if let confirmedAddress, let confirmedAt, Date().timeIntervalSince(confirmedAt) < 120,
           latest?.lowercased() != confirmedAddress.lowercased() { return }
        self.confirmedAddress = nil
        currentAddress = latest
        if let email = latest {
            status = .linked(Self.mask(email))
        } else {
            status = .unlinked
        }
    }

    private static func mask(_ address: String) -> String {
        guard let at = address.lastIndex(of: "@"), at > address.startIndex else { return "••••" }
        return String(address.prefix(1)) + "•••" + String(address[at...])
    }

    func canInvite(_ placement: Placement, ownerID: String) -> Bool {
        guard owner?.value == ownerID, status == .unlinked, !saving,
              !invitedOwners.contains(ownerID),
              firstLaunch == (placement == .videoSaved) else { return false }
        do { return try SecureStorage.read("emailInvite.\(ownerID)") == nil }
        catch { return false }
    }

    func markInviteShown(ownerID: String) {
        guard owner?.value == ownerID, status == .unlinked, invitedOwners.insert(ownerID).inserted else { return }
        try? SecureStorage.write(Data([1]), key: "emailInvite.\(ownerID)")
    }

    func request(owner: ServiceID, address: String, code: String?, api: APIClient) async throws {
        guard self.owner == owner, api.session?.userId == owner, !saving,
              status != .checking, status != .unavailable else { throw GlamoError.unauthorized }
        let id = UUID()
        loadID = id
        saving = true
        defer { if loadID == id { saving = false } }
        if let code {
            try await api.bindEmail(address, code: code, owner: owner)
        } else {
            try await api.sendEmailCode(to: address, owner: owner)
        }
        guard loadID == id, api.session?.userId == owner else { throw CancellationError() }
        if code != nil {
            confirmedAddress = address
            confirmedAt = Date()
            currentAddress = address
            status = .linked(Self.mask(address))
        } else {
            nextCodeAt = Date().addingTimeInterval(60)
        }
    }
}

struct EmailInvite: Identifiable {
    let id = UUID()
    let ownerID: String
}

struct EmailAccountSheet: View {
    var invitation: EmailInvite? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var account: EmailAccount
    @EnvironmentObject private var access: AccountAccessFlow
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var api: APIClient
    @State private var editing = false
    @State private var address = ""
    @State private var sentTo: String?
    @State private var code = ""
    @State private var resent = false
    @State private var error: String?
    @State private var result: String?
    @State private var retryBonusFor: ServiceID?
    @State private var submitting = false
    @FocusState private var focus: Field?
    private enum Field { case address, code }

    private var linked: String? {
        guard let owner = api.session?.userId, owner == account.owner,
              case .linked(let address) = account.status else { return nil }
        return address
    }
    private var normalizedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool {
        guard let owner = api.session?.userId, owner == account.owner else { return false }
        return account.status == .unlinked || linked != nil
    }
    private var blocked: Bool {
        submitting || access.isBusy || account.saving || commerce.busy || commerce.preparingPurchase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: invitation != nil && !editing ? "Link email" : "Account email", inset: false) {
                dismiss()
            }.disabled(submitting)
            if let result {
                Glyph(symbol: .check, size: 34, tint: .green).frame(maxWidth: .infinity)
                LocalizedText(result)
                    .font(.glam(.headline))
                    .fixedSize(horizontal: false, vertical: true)
                if let owner = retryBonusFor {
                    ErrorNote(message: "Your email is linked. Try again to activate your free day.")
                    Button { activateBonus(for: owner) } label: { LocalizedText("Try again") }
                        .buttonStyle(DriveDialogButtonStyle())
                }
                if let linked { maskedLabel(linked) }
                Button { dismiss() } label: { LocalizedText("Done") }.buttonStyle(DrivePrimaryButtonStyle())
            } else if invitation != nil && !editing && ready && linked == nil {
                invitationContent
            } else if account.status == .checking {
                AccountLoadingIndicator(title: "Loading…").frame(maxWidth: .infinity)
            } else if ready {
                form
            } else {
                LocalizedText("Couldn’t load your account email.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if api.session != nil {
                    Button { Task { _ = try? await api.rights() } } label: { LocalizedText("Try again") }
                        .buttonStyle(DrivePrimaryButtonStyle())
                }
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .interactiveDismissDisabled(submitting)
        .onAppear {
            commerce.reloadEmailBonus()
            if let invitation {
                guard api.session?.userId.value == invitation.ownerID, ready, linked == nil else {
                    dismiss()
                    return
                }
                account.markInviteShown(ownerID: invitation.ownerID)
            }
        }
        .onChange(of: api.session?.userId) { _, _ in
            clearFields()
            dismiss()
        }
        .onDisappear { clearFields() }
    }

    private func maskedLabel(_ value: String) -> some View {
        Text(verbatim: value).font(.glam(.headline)).privacySensitive()
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var explanation: some View {
        if commerce.canOfferEmailBonus {
            VStack(alignment: .leading, spacing: 6) {
                LocalizedText("Link your email for 1 free day of Ecloud Plus")
                    .font(.glam(.headline)).foregroundStyle(DriveStyle.link)
                    .fixedSize(horizontal: false, vertical: true)
                LocalizedText("Once per device. Changing your email won’t earn another day.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            LocalizedText("Verify your email to link it to this Ecloud account.")
                .font(.glam(.body)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func activateBonus(for owner: ServiceID) {
        guard api.session?.userId == owner else { return }
        do {
            let granted = try commerce.grantEmailBonus(owner: owner)
            result = granted ? "Email linked. 1 free day of Ecloud Plus added." : "Email linked."
            retryBonusFor = nil
        } catch {
            result = "Email linked."
            retryBonusFor = owner
        }
    }

    @ViewBuilder private var invitationContent: some View {
        explanation
        LocalizedText("You can do this later in Profile under Account email.")
            .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Button { editing = true } label: { LocalizedText("Link email") }
            .buttonStyle(DrivePrimaryButtonStyle())
        Button { dismiss() } label: { LocalizedText("Maybe Later") }
            .buttonStyle(DriveDialogButtonStyle())
    }

    @ViewBuilder private var form: some View {
        if let sentTo {
            VStack(alignment: .leading, spacing: 4) {
                if resent {
                    LocalizedText("A new code was sent.")
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(DriveStyle.link)
                }
                LocalizedText("Enter the 4–6 digit code sent to")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                Text(verbatim: sentTo).font(.glam(.body, weight: .semibold)).privacySensitive()
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Verification code", text: $code)
                .textContentType(.oneTimeCode).keyboardType(.numberPad)
                .focused($focus, equals: .code).glamoField().privacySensitive()
                .disabled(submitting)
                .onChange(of: code) { _, value in code = String(value.filter(\.isNumber).prefix(6)); error = nil }
                .accessibilityIdentifier("email.code")
            LocalizedText("If this email is linked to another account, it will be moved here. Files and subscriptions stay with their accounts.")
                .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error { ErrorNote(message: error).privacySensitive() }
            Button { submit(binding: true) } label: {
                LocalizedText(submitting ? "Loading…" : (linked == nil ? "Link email" : "Change email"))
            }
            .buttonStyle(DrivePrimaryButtonStyle()).disabled(blocked || !(4...6).contains(code.count))
            .accessibilityIdentifier("email.bind")
            DriveDialogActions {
                Button {
                    self.sentTo = nil
                    resent = false
                    code = ""
                    error = nil
                    focus = .address
                } label: { LocalizedText("Edit email") }
                sendButton("Resend code")
            }
            .buttonStyle(CompactActionStyle(embedded: true)).disabled(blocked)
        } else {
            if let linked { maskedLabel(linked) } else { explanation }
            TextField(LocalizedStringKey(linked == nil ? "Email address" : "New email address"), text: $address)
                .textContentType(.emailAddress).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focus, equals: .address).submitLabel(.send).onSubmit { submit(binding: false) }
                .glamoField().privacySensitive().disabled(submitting)
                .onChange(of: address) { _, _ in error = nil }
                .accessibilityIdentifier("email.address")
            if let error { ErrorNote(message: error).privacySensitive() }
            sendButton("Send code")
                .buttonStyle(DrivePrimaryButtonStyle()).disabled(blocked || normalizedAddress.isEmpty)
                .accessibilityIdentifier("email.sendCode")
        }
    }

    private func sendButton(_ key: String) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { time in
            let wait = max(0, Int(ceil(account.nextCodeAt.timeIntervalSince(time.date))))
            Button { submit(binding: false) } label: {
                if wait > 0 { Text(verbatim: "\(L10n.text(key)) · \(wait)s").monospacedDigit() }
                else { LocalizedText(submitting ? "Loading…" : key) }
            }.disabled(wait > 0)
        }
    }

    private func clearFields() {
        focus = nil
        address = ""
        code = ""
        sentTo = nil
        resent = false
        error = nil
    }

    private func submit(binding: Bool) {
        guard ready, !blocked, let owner = api.session?.userId else { return }
        guard binding || Date() >= account.nextCodeAt else { return }
        let email = sentTo ?? normalizedAddress
        if account.currentAddress?.lowercased() == email.lowercased() {
            error = "Enter a different email address."
            return
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts.contains(where: { $0.isEmpty }),
              !email.contains(where: \.isWhitespace) else {
            error = "Enter a valid email address."
            focus = .address
            return
        }
        var verification: String?
        if binding {
            let input = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentTo == email, (4...6).contains(input.count),
                  input.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) else {
                error = "Enter a 4–6 digit verification code."
                focus = .code
                return
            }
            verification = input.compactMap(\.wholeNumberValue).map(String.init).joined()
        }
        let changing = linked != nil
        let resending = !binding && sentTo != nil
        resent = false
        focus = nil
        error = nil
        submitting = true
        Task { @MainActor in
            defer { submitting = false }
            do {
                try await access.perform("Loading…") {
                    try await account.request(owner: owner, address: email, code: verification, api: api)
                }
                guard api.session?.userId == owner else { return }
                if binding {
                    if changing { result = "Email changed." }
                    else { activateBonus(for: owner) }
                    clearFields()
                    submitting = false
                    await commerce.refresh(afterEntitlementChange: true)
                } else {
                    sentTo = email
                    resent = resending
                    code = ""
                    focus = .code
                }
            } catch {
                guard api.session?.userId == owner else { return }
                if let service = error as? CloudDriveServiceError, service.code == 423 {
                    self.error = "This email is being updated. Please try again shortly."
                } else {
                    self.error = UserFacingErrorMapper.message(error)
                }
            }
        }
    }
}
