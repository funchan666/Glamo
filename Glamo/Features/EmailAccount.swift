import SwiftUI

enum EmailAction {
    case link, change, recover

    var title: String {
        switch self {
        case .link: "Link email"
        case .change: "Change email"
        case .recover: "Recover account"
        }
    }
}

// These are presentation values. The service owns password verification, device
// reassociation and reward eligibility. An absent service must never accept credentials.
@MainActor
protocol EmailAccountService {
    func linkedEmail(owner: ServiceID) async throws -> String?
    func submit(_ action: EmailAction, owner: ServiceID, email: String, password: String) async throws -> EmailReceipt
}

struct EmailReceipt {
    let maskedEmail: String
    let restoredVisitor: VisitorSession?
    let grantedOneDay: Bool
}

@MainActor
final class EmailAccount: ObservableObject {
    enum Status: Equatable {
        case unavailable, checking, unlinked, linked(String)
    }

    enum Placement { case launch, videoSaved }

    private let service: (any EmailAccountService)?
    private let firstLaunch: Bool
    private var loadID = UUID()
    private var invitedOwners = Set<String>()
    @Published private(set) var owner: ServiceID?
    @Published private(set) var status: Status = .unavailable
    @Published private(set) var saving = false

    init(service: (any EmailAccountService)? = nil) {
        self.service = service
        firstLaunch = !UserDefaults.standard.bool(forKey: "Ecloud.introComplete")
    }

    var canRetry: Bool { service != nil && owner != nil }

    func refresh(api: APIClient) async {
        let current = api.session?.userId
        if current == owner && saving { return }
        let id = UUID()
        loadID = id
        owner = current
        guard let current, let service else { status = .unavailable; return }
        status = .checking
        do {
            let address = try await service.linkedEmail(owner: current)
            guard id == loadID, current == api.session?.userId else { return }
            if let address {
                guard let masked = address.nilIfBlank else { throw GlamoError.invalidResponse }
                status = .linked(masked)
            } else {
                status = .unlinked
            }
        } catch {
            if id == loadID { status = .unavailable }
        }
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

    func submit(_ action: EmailAction, for owner: ServiceID, address: String, password: String, api: APIClient,
                commerce: CommerceStore) async throws -> String {
        guard self.owner == owner, owner == api.session?.userId, let service, !saving,
              !commerce.busy, !commerce.preparingPurchase else { throw GlamoError.unauthorized }
        switch (action, status) {
        case (.link, .unlinked), (.change, .linked), (.recover, .unlinked), (.recover, .linked): break
        default: throw GlamoError.unauthorized
        }
        saving = true
        defer { saving = false }
        let id = loadID
        let receipt = try await service.submit(action, owner: owner, email: address, password: password)
        guard id == loadID, owner == api.session?.userId, let masked = receipt.maskedEmail.nilIfBlank else {
            throw GlamoError.invalidResponse
        }
        if action == .recover {
            guard let visitor = receipt.restoredVisitor else { throw GlamoError.invalidResponse }
            try api.restoreVisitor(visitor, replacing: owner)
            self.owner = visitor.userId
        }
        status = .linked(masked)
        if action == .recover || (action == .link && receipt.grantedOneDay) {
            // An in-flight rights lookup may predate the server's confirmation.
            await commerce.refresh(afterEntitlementChange: true)
        }
        guard self.owner == api.session?.userId, id == loadID else { throw CancellationError() }
        switch action {
        case .link: return receipt.grantedOneDay ? "Email linked. You received 1 day of Ecloud Plus." : "Email linked."
        case .change: return "Email changed."
        case .recover: return "Account recovered."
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
    @EnvironmentObject private var space: CloudSpaceStore
    @EnvironmentObject private var library: LibraryStore
    @State private var editing = false
    @State private var recovering = false
    @State private var address = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var error: String?
    @State private var result: String?
    @State private var submitting = false
    @FocusState private var focus: Field?
    private enum Field { case address, password, confirmation }

    private var linked: String? {
        guard let owner = api.session?.userId, owner == account.owner,
              case .linked(let address) = account.status else { return nil }
        return address
    }
    private var action: EmailAction { recovering ? .recover : (linked == nil ? .link : .change) }
    private var normalizedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool {
        guard let owner = api.session?.userId, owner == account.owner else { return false }
        return account.status == .unlinked || linked != nil
    }
    private var blocked: Bool {
        submitting || access.isBusy || account.saving || commerce.busy || commerce.preparingPurchase
            || (recovering && (space.isSaving || library.importingVideo))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: invitation != nil && !editing ? "Link email" : "Email & recovery", inset: false) {
                dismiss()
            }.disabled(submitting)
            if let result {
                LocalizedText(result).fixedSize(horizontal: false, vertical: true)
                Button { dismiss() } label: { LocalizedText("Done") }.buttonStyle(DrivePrimaryButtonStyle())
            } else if invitation != nil && !editing && ready && linked == nil {
                invitationContent
            } else if account.status == .checking {
                AccountLoadingIndicator(title: "Loading…").frame(maxWidth: .infinity)
            } else if ready {
                form
            } else {
                explanation
                LocalizedText("Email linking and account recovery are currently unavailable.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if account.canRetry {
                    Button { Task { await account.refresh(api: api) } } label: { LocalizedText("Try again") }
                        .buttonStyle(DrivePrimaryButtonStyle())
                }
            }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
        .interactiveDismissDisabled(submitting)
        .onAppear {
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
            if !submitting && result == nil { dismiss() }
        }
        .onDisappear { clearFields() }
    }

    private var explanation: some View {
        LocalizedText("Link an email to recover your cloud files after reinstalling Ecloud.")
            .font(.glam(.body)).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var invitationContent: some View {
        explanation
        rewardHint
        LocalizedText("You can also link it later in Profile under Email & recovery.")
            .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Button { editing = true } label: { LocalizedText("Link email") }
            .buttonStyle(DrivePrimaryButtonStyle())
        Button { dismiss() } label: { LocalizedText("Maybe Later") }
            .buttonStyle(DriveDialogButtonStyle())
    }

    private var rewardHint: some View {
        LocalizedText("Eligible accounts get 1 day of Ecloud Plus. Once per device and email.")
            .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var form: some View {
        if recovering {
            LocalizedText("Recovery switches this device to the account linked to your email.")
                .fixedSize(horizontal: false, vertical: true)
        } else if let linked {
            Text(verbatim: linked).font(.glam(.headline)).privacySensitive()
                .fixedSize(horizontal: false, vertical: true)
        } else {
            explanation
            rewardHint
        }
        VStack(spacing: 10) {
            TextField(LocalizedStringKey(action == .change ? "New email address" : "Email address"), text: $address)
                .textContentType(.emailAddress).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focus, equals: .address).submitLabel(.next).onSubmit { focus = .password }
                .glamoField().privacySensitive()
            SecureField(LocalizedStringKey(action == .link ? "Create a password" : "Password"), text: $password)
                .textContentType(action == .link ? .newPassword : .password)
                .focused($focus, equals: .password).submitLabel(action == .link ? .next : .done)
                .onSubmit { focus = action == .link ? .confirmation : nil }
                .glamoField().privacySensitive()
            if action == .link {
                SecureField("Confirm password", text: $confirmation)
                    .textContentType(.newPassword).focused($focus, equals: .confirmation)
                    .submitLabel(.done).onSubmit { focus = nil }.glamoField().privacySensitive()
            }
        }
        .disabled(submitting)
        if let error { ErrorNote(message: error) }
        Button(action: submit) { LocalizedText(submitting ? "Loading…" : action.title) }
            .buttonStyle(DrivePrimaryButtonStyle())
            .disabled(blocked || normalizedAddress.isEmpty || password.isEmpty || (action == .link && confirmation.isEmpty))
        Button {
            clearFields()
            recovering.toggle()
        } label: { LocalizedText(recovering ? "Back" : "Recover account") }
            .buttonStyle(DriveDialogButtonStyle()).disabled(submitting)
    }

    private func clearFields() {
        focus = nil
        address = ""
        password = ""
        confirmation = ""
        error = nil
    }

    private func submit() {
        guard ready, !blocked, let owner = api.session?.userId else { return }
        let parts = normalizedAddress.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts.contains(where: { $0.isEmpty }),
              !normalizedAddress.contains(where: \.isWhitespace) else {
            error = "Enter a valid email address."
            focus = .address
            return
        }
        guard !password.isEmpty else { focus = .password; return }
        guard action != .link || password == confirmation else {
            error = "Passwords do not match."
            focus = .confirmation
            return
        }
        let request = (action, normalizedAddress, password)
        focus = nil
        error = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await access.perform("Loading…") {
                    result = try await account.submit(request.0, for: owner, address: request.1, password: request.2,
                                                      api: api, commerce: commerce)
                }
                clearFields()
            } catch {
                password = ""
                confirmation = ""
                self.error = "Couldn’t verify your details. Check them and try again."
            }
        }
    }
}
