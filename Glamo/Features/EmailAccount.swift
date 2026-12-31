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
    var startEditing = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var account: EmailAccount
    @EnvironmentObject private var access: AccountAccessFlow
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var api: APIClient
    @State private var editing = false
    @State private var recovery = false
    @State private var mailUnavailable = false
    @Environment(\.openURL) private var openURL
    @State private var address = ""
    @State private var sentTo: String?
    @State private var code = ""
    @State private var resent = false
    @State private var confirming = false
    @State private var error: String?
    @State private var result: String?
    @State private var retryBonusFor: ServiceID?
    @State private var submitting = false
    @State private var retryingLookup = false
    @FocusState private var focus: Field?
    private enum Field { case address, code }

    private var linked: String? {
        guard let owner = api.session?.userId, owner == account.owner,
              case .linked(let address) = account.status else { return nil }
        return address
    }
    private var normalizedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validAddress: Bool {
        let parts = normalizedAddress.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts.contains(where: { $0.isEmpty }) && !normalizedAddress.contains(where: \.isWhitespace)
    }
    private var ready: Bool {
        guard let owner = api.session?.userId, owner == account.owner else { return false }
        return account.status == .unlinked || linked != nil
    }
    private var sheetTitle: String {
        if sentTo != nil { return "Verify email" }
        guard ready, linked == nil else { return "Account email" }
        return startEditing || editing ? "Link email" : "Link email (optional)"
    }

    private var blocked: Bool {
        submitting || access.isBusy || account.saving || commerce.busy || commerce.preparingPurchase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if confirming {
                SheetHeading(title: linked == nil ? "Link this email?" : "Change email", inset: false) { dismiss() }
                    .padding(.bottom, 5).disabled(submitting)
            } else if result == nil {
                SheetHeading(title: sheetTitle,
                             inset: false) { dismiss() }.padding(.bottom, 5).disabled(submitting)
            }
            if ready && linked == nil && result == nil && !confirming && sentTo == nil && (startEditing || editing) {
                HStack(spacing: 4) {
                    ForEach([false,true], id: \.self) { value in
                        Button {
                            recovery = value
                            editing = true
                            focus = nil
                        } label: {
                            LocalizedText(value ? "Recover account" : "Link email")
                                .font(.glam(.subheadline, weight: .medium)).frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(recovery == value ? DriveStyle.link : DriveStyle.secondary)
                                .background(recovery == value ? DriveStyle.link.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 14))
                        }.buttonStyle(PressStyle()).disabled(blocked)
                    }
                }.padding(3).background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 16))
            }
            if recovery && ready && linked == nil && result == nil {
                LocalizedText("Recover existing account").font(.glam(.headline))
                LocalizedText("Contact Ecloud support for help with your original account. Do not send passwords or verification codes.")
                if mailUnavailable { ErrorNote(message: "No email app is available. Use the support website.") }
                Button {
                    if let mail = URL(string: "mailto:" + ShareSafety.contact) {
                        openURL(mail) { mailUnavailable = !$0 }
                    }
                } label: { LocalizedText("Contact Ecloud support") }.buttonStyle(DriveDialogButtonStyle(primary: true))
                Button { dismiss() } label: { LocalizedText("Not now") }.buttonStyle(DriveDialogButtonStyle())
            } else if let result {
                SheetHeading(title: result == "Email changed." ? "Email changed" : "Email linked", inset: false) { dismiss() }
                    .padding(.bottom, 5)
                let receipt = retryBonusFor == nil && result != "Email linked." && result != "Email changed." ? L10n.text(result) : nil
                let summary = [linked, receipt].compactMap { $0 }.joined(separator: " · ")
                if !summary.isEmpty { Text(verbatim: summary).privacySensitive().dialogMessageStyle() }
                if retryBonusFor != nil {
                    LocalizedText("Your email is linked. Try again to activate your free day.")
                        .font(.glam(.subheadline))
                }
                if let owner = retryBonusFor {
                    Button { activateBonus(for: owner) } label: { LocalizedText("Try again") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
                Button { dismiss() } label: { LocalizedText("Done") }
                    .buttonStyle(DriveDialogButtonStyle(primary: retryBonusFor == nil))
            } else if !startEditing && !editing && ready && linked == nil {
                invitationContent
            } else if account.status == .checking || retryingLookup {
                AccountLoadingIndicator(title: "Loading…").frame(maxWidth: .infinity)
            } else if confirming, let sentTo {
                Text(verbatim: sentTo).privacySensitive().dialogMessageStyle()
                DriveDialogActions {
                    Button {
                        confirming = false
                        self.sentTo = nil
                        code = ""
                        focus = .address
                    } label: { LocalizedText("Back") }.buttonStyle(DriveDialogButtonStyle())
                    Button { submit(binding: true) } label: { LocalizedText("Confirm") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }.disabled(blocked)
            } else if ready, let linked, !editing && !startEditing {
                LocalizedText("Linked email").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                maskedLabel(linked)
                Button { editing = true } label: { LocalizedText("Change email") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
            } else if ready {
                form
            } else {
                VStack(spacing: 8) {
                    Image("DriveConnectionArtwork").resizable().scaledToFit()
                        .frame(width: 84, height: 72).accessibilityHidden(true)
                    LocalizedText("Couldn’t load your account email.")
                        .font(.glam(.headline))
                    LocalizedText("Check your connection and try again.")
                        .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                }
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                Button {
                    retryingLookup = true
                    Task {
                        defer { retryingLookup = false }
                        do {
                            try await api.prepareVisitor()
                            _ = try await api.rights()
                        } catch { return }
                    }
                } label: { LocalizedText("Try again") }
                .buttonStyle(DrivePrimaryButtonStyle())
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .interactiveDismissDisabled(submitting)
        .preference(key: DriveDialogBottom.self, value: confirming || result != nil ? false : nil)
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
        .onChange(of: api.session?.userId) { old, new in
            if old == nil, new != nil, invitation == nil { return }
            clearFields()
            dismiss()
        }
        .onDisappear { clearFields() }
    }

    private func maskedLabel(_ value: String) -> some View {
        Text(verbatim: value).font(.glam(.headline)).privacySensitive()
            .fixedSize(horizontal: false, vertical: true)
    }

    private func activateBonus(for owner: ServiceID) {
        guard api.session?.userId == owner else { return }
        do {
            let granted = try commerce.grantEmailBonus(owner: owner)
            if granted && commerce.hasReservedBonus {
                result = "Email linked. Your free day is saved."
            } else {
                result = granted ? "Email linked. 1 free day of Ecloud Plus added." : "Email linked."
            }
            retryBonusFor = nil
        } catch {
            result = "Email linked."
            retryBonusFor = owner
        }
    }

    @ViewBuilder private var invitationContent: some View {
        LocalizedText("Verify your email to link it to this Ecloud account.").foregroundStyle(DriveStyle.secondary)
        if commerce.canOfferEmailBonus {
            LocalizedText("Get 1 free day of Plus").font(.glam(.body, weight: .semibold)).foregroundStyle(DriveStyle.link)
            if commerce.hasPaidAccess { LocalizedText("Your free day starts after your paid access ends.") }
        }
        LocalizedText("You can save files, play videos and subscribe to Plus without linking an email.")
            .foregroundStyle(DriveStyle.secondary).fixedSize(horizontal: false, vertical: true)
        Button { editing = true } label: { LocalizedText("Link email") }
            .buttonStyle(DriveDialogButtonStyle(primary: true)).accessibilityIdentifier("email.startLink")
        Button { editing = true; recovery = true } label: { LocalizedText("Recover existing account") }
            .buttonStyle(DriveDialogButtonStyle())
        Button { dismiss() } label: { LocalizedText("Not now") }
            .buttonStyle(DriveDialogButtonStyle()).accessibilityIdentifier("email.skip")
    }

    @ViewBuilder private var form: some View {
        if let sentTo {
            VStack(alignment: .leading, spacing: 4) {
                if resent {
                    LocalizedText("A new code was sent.")
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(DriveStyle.link)
                }
                LocalizedText("Enter the code sent to")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                Text(verbatim: sentTo).font(.glam(.body, weight: .semibold)).privacySensitive()
                    .fixedSize(horizontal: false, vertical: true)
                LocalizedText("If this email is linked to another account, it will be moved here. Files and subscriptions stay with their accounts.")
                    .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("", text: $code)
                .textContentType(.oneTimeCode).keyboardType(.numberPad)
                .focused($focus, equals: .code)
                .driveFieldPrompt("Verification code", isEmpty: code.isEmpty) { focus = .code }
                .glamoField().privacySensitive()
                .disabled(submitting)
                .onChange(of: code) { _, value in
                    let digits = value.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
                        .compactMap { Character(String($0)).wholeNumberValue }.map(String.init).joined()
                    if value != digits { code = digits }
                    error = digits.count > 6 ? "Enter the verification code from your email." : nil
                }
                .overlay { if error != nil { RoundedRectangle(cornerRadius: 14).strokeBorder(GlamoStyle.danger, lineWidth: 1.5).allowsHitTesting(false) } }
                .accessibilityIdentifier("email.code")
            if let error { ErrorNote(message: error).privacySensitive() }
            Button { focus = nil; confirming = true } label: { LocalizedText("Verify") }
                .buttonStyle(DrivePrimaryButtonStyle()).disabled(blocked || !(4...6).contains(code.count))
                .accessibilityIdentifier("email.bind")
            DriveDialogActions {
                Button {
                    self.sentTo = nil
                    resent = false
                    code = ""
                    error = nil
                    focus = .address
                } label: { LocalizedText("Change email").frame(minHeight: 44).padding(.horizontal, 10).contentShape(Rectangle()) }
                sendButton("Resend code")
            }
            .padding(.vertical, -5.5)
            .driveFont(13.76, relativeTo: .footnote, weight: .medium)
            .buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link).disabled(blocked)
        } else {
            if let linked {
                VStack(alignment: .leading, spacing: 5) {
                    LocalizedText("Current email").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                    maskedLabel(linked)
                    LocalizedText("We’ll send a code to your new email address.")
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                if commerce.canOfferEmailBonus {
                    LocalizedText("The first time you link an email on this device, you get 24 hours of Plus. This won’t start a subscription.")
                        .foregroundStyle(DriveStyle.secondary)
                    if commerce.hasPaidAccess { LocalizedText("Your free day starts after your paid access ends.") }
                } else { LocalizedText("Verify your email to link it to this Ecloud account.").foregroundStyle(DriveStyle.secondary) }
            }
            TextField("", text: $address)
                .textContentType(.emailAddress).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focus, equals: .address).submitLabel(.send).onSubmit { submit(binding: false) }
                .driveFieldPrompt(linked == nil ? "Email address" : "New email address",
                                  isEmpty: address.isEmpty) { focus = .address }
                .glamoField().privacySensitive().disabled(submitting)
                .onChange(of: address) { _, _ in error = nil }
                .onChange(of: focus) { old, _ in
                    if old == .address && !normalizedAddress.isEmpty && !validAddress {
                        error = "Enter a valid email address."
                    }
                }
                .overlay { if error != nil { RoundedRectangle(cornerRadius: 14).strokeBorder(GlamoStyle.danger, lineWidth: 1.5).allowsHitTesting(false) } }
                .accessibilityIdentifier("email.address")
            if let error { ErrorNote(message: error).privacySensitive() }
            sendButton("Send code")
                .buttonStyle(DrivePrimaryButtonStyle()).disabled(blocked || !validAddress || normalizedAddress.lowercased() == account.currentAddress?.lowercased())
                .accessibilityIdentifier("email.sendCode")
        }
    }

    private func sendButton(_ key: String) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { time in
            let wait = max(0, Int(ceil(account.nextCodeAt.timeIntervalSince(time.date))))
            Button { submit(binding: false) } label: {
                Group {
                    if wait > 0 { Text(verbatim: "\(L10n.text(key)) · \(wait)s").monospacedDigit() }
                    else { LocalizedText(submitting ? "Loading…" : key) }
                }.frame(minHeight: key == "Resend code" ? 44 : nil).contentShape(Rectangle())
            }.disabled(wait > 0).opacity(wait > 0 && key == "Resend code" ? 0.55 : 1)

        }
    }

    private func clearFields() {
        confirming = false
        focus = nil
        address = ""
        code = ""
        sentTo = nil
        resent = false
        error = nil
    }

    private func submit(binding: Bool) {
        guard ready, !blocked, let owner = api.session?.userId else { return }
        confirming = false
        guard binding || Date() >= account.nextCodeAt else { return }
        let email = sentTo ?? normalizedAddress
        if account.currentAddress?.lowercased() == email.lowercased() {
            error = "Enter a different email address."
            return
        }
        guard validAddress else {
            error = "Enter a valid email address."
            focus = .address
            return
        }
        var verification: String?
        if binding {
            let input = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentTo == email, (4...6).contains(input.count),
                  input.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) else {
                error = "Enter the verification code from your email."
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
