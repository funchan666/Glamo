import SwiftUI
import UniformTypeIdentifiers

extension String {
    var driveTitle: String {
        let path = self as NSString
        let ext = path.pathExtension
        guard !ext.isEmpty, ext.count <= 12, ext.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              UTType(filenameExtension: ext)?.isDeclared == true || ["mkv","m4a","webm","avi","m3u8","ts","flac","rar","7z"].contains(ext.lowercased()) else { return self }
        return path.deletingPathExtension
    }

    func preservingSuffix(_ suffix: String) -> String {
        let stem = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else { return stem }
        return (stem.lowercased().hasSuffix(suffix.lowercased()) ? String(stem.dropLast(suffix.count)) : stem) + suffix
    }
}

enum FileScope: String, CaseIterable {
    case all = "All", videos = "Videos", photos = "Photos", docs = "Docs", audio = "Audio"
    func accepts(_ kind: Self) -> Bool { self == .all || self == kind }
}

extension CloudDriveNode {
    var scope: FileScope {
        if isFolder { return .all }
        switch flowDetail?.mediaKind ?? storageMediaKind {
        case .video: return .videos
        case .image: return .photos
        case .audio: return .audio
        case nil: break
        }
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        if isAudio || type?.conforms(to: .audio) == true { return .audio }
        if photoURL != nil || type?.conforms(to: .image) == true { return .photos }
        if playbackURL != nil || type?.conforms(to: .movie) == true { return .videos }
        return .docs
    }
    var displayTitle: String { isFolder ? name : name.driveTitle }
}

private struct SelectionBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

extension View {
    func selectionTarget(_ selected: Bool) -> some View {
        anchorPreference(key: SelectionBounds.self, value: .bounds) { selected ? $0 : nil }
    }

    func selectionIndicator<Value: Equatable, Indicator: View>(_ selection: Value, @ViewBuilder indicator: @escaping () -> Indicator) -> some View {
        backgroundPreferenceValue(SelectionBounds.self) { bounds in
            GeometryReader { proxy in
                if let bounds {
                    let rect = proxy[bounds]
                    indicator()
                        .frame(width: rect.width, height: rect.height, alignment: .bottom)
                        .position(x: rect.midX, y: rect.midY)
                        .driveAnimation(selection, duration: 0.22)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

struct FileTools: View {
    @Binding var scope: FileScope
    @Binding var sorting: Int
    @Binding var selecting: Bool
    let grid: Bool
    let canGrid: Bool
    let toggle: () -> Void
    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Button { sorting = (sorting + 1) % 3 } label: {
                    HStack(spacing: 6) {
                        LocalizedText(["Newest first","Name A–Z","Size"][sorting]).font(.glam(.subheadline))
                        Glyph(symbol: .back, size: 10, tint: DriveStyle.secondary).rotationEffect(.degrees(-90))
                    }.padding(.horizontal, 12).frame(minHeight: 44).background(GlamoStyle.surface, in: Capsule())
                }.buttonStyle(PressStyle())
                Spacer(minLength: 0)
                Button { selecting.toggle() } label: {
                    LocalizedText(selecting ? "Cancel" : "Select").font(.glam(.subheadline, weight: .semibold))
                        .frame(minWidth: 48, minHeight: 44)
                }.buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link)
                if canGrid { IconButton(symbol: grid ? .driveList : .driveGrid, label: grid ? "List view" : "Grid view",
                                         tint: DriveStyle.secondary, glyphSize: 17, action: toggle).cloudToolbarBackground() }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(FileScope.allCases, id: \.self) { value in
                        Button { scope = value } label: {
                            LocalizedText(value.rawValue).font(.glam(.subheadline, weight: scope == value ? .semibold : .regular))
                                .foregroundStyle(scope == value ? DriveStyle.link : DriveStyle.secondary)
                                .padding(.horizontal, 10).frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressStyle())
                        .selectionTarget(scope == value)
                        .accessibilityAddTraits(scope == value ? .isSelected : [])
                    }
                }
                .selectionIndicator(scope) {
                    Capsule().fill(DriveStyle.link).frame(height: 2)
                }
            }
        }
    }
}

struct FolderTrail: View {
    let labels: [String]
    let jump: (Int) -> Void
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(labels.indices, id: \.self) { i in
                        let last = i == labels.count - 1
                        if i > 0 { Glyph(symbol: .back, size: 10, tint: DriveStyle.secondary).rotationEffect(.degrees(180)) }
                        Button { jump(i) } label: {
                            Text(verbatim: labels[i]).font(.glam(.footnote, weight: last ? .semibold : .regular))
                                .foregroundStyle(last ? DriveStyle.link : DriveStyle.secondary)
                                .lineLimit(1).padding(.horizontal, 9).padding(.vertical, 6)
                                .background(last ? DriveStyle.link.opacity(0.1) : .clear, in: Capsule()).frame(minHeight: 44)
                        }.buttonStyle(PressStyle()).disabled(last).id(i)
                    }
                }
            }.onChange(of: labels, initial: true) { _, ids in proxy.scrollTo(ids.count - 1, anchor: .trailing) }
        }
    }
}

struct PickMark: View {
    let checked: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 7).fill(checked ? DriveStyle.link : GlamoStyle.surface)
            .overlay {
                if checked {
                    Glyph(symbol: .check, size: 17, tint: .white)
                        .transition(.scale(scale: 0.65).combined(with: .opacity))
                }
            }
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(DriveStyle.secondary.opacity(0.35)) }
            .frame(width: 25, height: 25).frame(width: 44, height: 44)
            .driveAnimation(checked, duration: 0.14)
    }
}

struct Pickable<Content: View>: View {
    let active: Bool
    let selected: Bool
    let grid: Bool
    let label: String
    let toggle: () -> Void
    @ViewBuilder let content: () -> Content
    var body: some View {
        if active {
            content().allowsHitTesting(false).accessibilityHidden(true)
                .overlay {
                    Button(action: toggle) {
                        PickMark(checked: selected).frame(maxWidth: .infinity, maxHeight: .infinity,
                            alignment: grid ? .topTrailing : .trailing).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityLabel(Text(verbatim: label))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
        } else { content() }
    }
}

struct SelectionBar: View {
    let count: Int
    let total: Int
    let size: Int64?
    let all: () -> Void
    let move: () -> Void
    let remove: () -> Void
    var movable = true
    var allReady = true
    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Button(action: all) { LocalizedText(count == total && total > 0 ? "Deselect all" : "Select all").frame(minHeight: 44) }
                    .disabled(!allReady || total == 0).opacity(allReady ? 1 : 0.5)
                    .buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link)
                Spacer()
                Text(verbatim: "\(count) / \(total)" + (size.map { " · " + driveBytes($0) } ?? ""))
                    .font(.glam(.footnote)).monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
                    .driveAnimation(count, duration: 0.16)
            }
            DriveDialogActions {
                Button(action: move) { LocalizedText("Move to folder") }.buttonStyle(DriveDialogButtonStyle()).disabled(count == 0 || !movable)
                Button(action: remove) { LocalizedText("Delete") }.buttonStyle(DriveDialogButtonStyle(destructive: true)).disabled(count == 0)
            }
        }.padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 8).background(.regularMaterial)
    }
}

@MainActor final class DriveFeedback: ObservableObject {
    struct Pending: Identifiable {
        let id = UUID()
        let label: String
        let keys: Set<String>
        let commit: @MainActor () async throws -> Void
    }
    @Published var committing = Set<UUID>()
    @Published var pending: [Pending] = []
    @Published var message: String?
    private var hide: Task<Void,Never>?
    func undo(_ id: UUID) {
        guard !committing.contains(id) else { return }
        pending.removeAll { $0.id == id }
    }
    func hidden(_ key: String) -> Bool { pending.contains { $0.keys.contains(key) } }
    func notify(_ text: String) {
        hide?.cancel()
        message = text
        hide = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { message = nil }
        }
    }
    func schedule(_ keys: Set<String>, label: String = "Removed", commit: @escaping @MainActor () async throws -> Void) {
        guard !keys.isEmpty, !keys.contains(where: hidden) else { return }
        let item = Pending(label: label, keys: keys, commit: commit)
        pending.append(item)
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard pending.contains(where: { $0.id == item.id }) else { return }
            committing.insert(item.id)
            defer { committing.remove(item.id) }
            do { try await item.commit() }
            catch { notify(error.localizedDescription) }
            pending.removeAll { $0.id == item.id }
        }
    }
}

struct DriveFeedbackBar: View {
    @EnvironmentObject var feedback: DriveFeedback
    var body: some View {
        let visible = feedback.pending.filter { !feedback.committing.contains($0.id) }
        VStack {
            ForEach(visible) { item in
                HStack {
                    LocalizedText(item.label)
                    Spacer()
                    Button { feedback.undo(item.id) } label: {
                        LocalizedText("Undo").font(.glam(.body, weight: .semibold)).foregroundStyle(DriveStyle.link).frame(minHeight: 44)
                    }.buttonStyle(PressStyle())
                }.padding(.horizontal,16).background(.regularMaterial, in: Capsule()).transition(.driveNotice)
            }
            if let message = feedback.message {
                Text(verbatim: message).padding(12).background(.regularMaterial, in: Capsule())
                    .transition(.driveNotice).allowsHitTesting(false)
            }
        }
        .driveAnimation(visible.map(\.id))
        .driveAnimation(feedback.message != nil)
        .padding(.horizontal, 16).frame(maxWidth: 600)
    }
}

struct DriveSwipe<Content: View>: View {
    let remove: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.layoutDirection) private var direction
    @State private var revealed = false
    @GestureState private var drag: CGFloat = 0
    private var sign: CGFloat { direction == .rightToLeft ? 1 : -1 }
    private var width: CGFloat { min(80, max(0, (revealed ? 72 : 0) + drag)) }

    var body: some View {
        content()
            .allowsHitTesting(!revealed)
            .offset(x: sign * width)
            .overlay {
                if revealed {
                    Color.clear.contentShape(Rectangle()).onTapGesture { revealed = false }
                }
            }
            .overlay(alignment: .trailing) {
                if width > 0 {
                    Button(action: remove) {
                        Glyph(symbol: .trash, size: 23, tint: .white)
                            .frame(width: width).frame(maxHeight: .infinity)
                            .background(GlamoStyle.danger, in: RoundedRectangle(cornerRadius: 13))
                    }.buttonStyle(PressStyle()).accessibilityLabel("Delete")
                }
            }
            .clipped()
            .driveAnimation(revealed)
            .highPriorityGesture(DragGesture(minimumDistance: 20)
                .updating($drag) { value, state, _ in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        state = sign * value.translation.width
                    }
                }
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    let distance = sign * value.translation.width
                    revealed = revealed ? distance > -28 : distance > 36
                })
            .accessibilityAction(named: Text("Delete"), remove)
    }
}

struct FileSkeleton: View {
    var grid = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var pulse = false
    var body: some View {
        LazyVGrid(columns: grid ? DriveStyle.fileColumns : [GridItem(.flexible())], spacing: 12) {
            ForEach(0..<6, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 14).fill(DriveStyle.secondary.opacity(pulse ? 0.06 : 0.14))
                    .frame(height: grid ? 160 : 60)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("Loading…")
            .onAppear { if !reduce { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { pulse = true } } }
    }
}


private struct SelectionPreference: PreferenceKey {
    static var defaultValue: AnyView? { nil }
    static func reduce(value: inout AnyView?, nextValue: () -> AnyView?) { value = nextValue() ?? value }
}
extension View {
    func selectionDock(_ show: Bool, @ViewBuilder content: () -> some View) -> some View {
        padding(.bottom, show ? 146 : 0)
            .preference(key: SelectionPreference.self, value: show ? AnyView(content()) : nil)
    }
    func selectionHost(inset: CGFloat = 0) -> some View {
        overlayPreferenceValue(SelectionPreference.self, alignment: .bottom) { view in
            ZStack {
                if let view {
                    view.padding(.bottom, max(0, inset - 20)).transition(.driveNotice)
                }
            }
            .driveAnimation(view != nil)
        }
    }
}

extension View {
    func driveBatchDialog<Panel: View>(isPresented: Binding<Bool>, onDismiss: @escaping () -> Void,
                                       @ViewBuilder content: @escaping () -> Panel) -> some View {
        background {
            Color.clear
                .allowsHitTesting(false)
                .driveDialog(isPresented: isPresented, onDismiss: onDismiss, content: content)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
        }
    }
}

struct LocalBatchPanel: View {
    let items: [DriveItem]
    var offline: [LessonClip] = []
    let deleting: Bool
    var closeOverlay: (() -> Void)? = nil
    let finish: () -> Void
    @EnvironmentObject private var feedback: DriveFeedback
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var target: UUID?
    @State private var adding = false
    @State private var error: String?
    private var original: UUID? {
        switch items.first {
        case .file(let f): f.folderID
        case .folder(let f): f.parentID
        case nil: offline.first.flatMap { library.savedVideo($0.id)?.folderID }
        }
    }
    private func closePanel() {
        if let closeOverlay { closeOverlay() } else { dismiss() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(deleting ? "Delete" : "Move to folder").font(.glam(.title2, weight: .semibold))
            let count = items.count + offline.count
            if count == 1, let clip = offline.first {
                Text(verbatim: clip.title.driveTitle).lineLimit(2)
            } else if count == 1, let item = items.first {
                switch item {
                case .file(let file): Text(verbatim: file.displayName.driveTitle).lineLimit(2)
                case .folder(let folder): Text(verbatim: folder.name).lineLimit(2)
                }
            } else { LocalizedText("%@ items", String(count)).font(.glam(.subheadline)) }
            if deleting {
                let folderCount = items.filter { if case .folder = $0 { return true }; return false }.count
                if folderCount == 0 {
                    LocalizedText("Remove the selected files from this device? The originals in Photos or Files will not be deleted.")
                } else if folderCount == count {
                    LocalizedText("Files and subfolders will move up one level. No files will be deleted.")
                } else {
                    LocalizedText("Local files will be removed. Folder contents move to the parent folder.")
                }
                DriveDialogActions {
                    Button { closePanel() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button {
                        let store = library
                        let pending = items
                        let saved = Set(offline.map(\.id))
                        let keys = pending.map { $0.id.uuidString } + saved.map { "offline-" + $0 }
                        feedback.schedule(Set(keys)) {
                            try store.removeItems(pending)
                            for id in saved { try store.removeSavedVideo(id) }
                        }
                        finish()
                        closePanel()
                    } label: { LocalizedText("Delete") }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            } else {
                FolderTrail(labels: [L10n.text("On this device")] + library.folderPath(to: target).map(\.name)) { i in
                    let path = library.folderPath(to: target)
                    guard i <= path.count else { return }
                    target = i == 0 ? nil : path[i-1].id
                }
                ForEach(library.folders.filter { $0.parentID == target }) { folder in
                    let blocked = items.contains { $0.id == folder.id }
                    Button { target = folder.id } label: {
                        HStack {
                            DriveFolderCover(url: library.folderCoverURL(folder.id)).frame(width: 38, height: 34)
                            Text(verbatim: folder.name)
                            Spacer()
                            if folder.id == original { LocalizedText("Current location").font(.glam(.caption)) }
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).disabled(blocked).opacity(blocked ? 0.38 : 1)
                }
                if adding {
                    DriveNameForm(startingName: "", creatingFolder: true, cancel: { adding = false }) { value in
                        try library.createFolder(named: value, parentID: target)
                        target = library.folders.last?.id
                        adding = false
                    }
                } else {
                    Button { adding = true } label: { LocalizedText("+ New folder") }.buttonStyle(DriveEmptyActionStyle())
                    Button {
                        do {
                            try library.moveItems(items, into: target, offline: Set(offline.map(\.id)))
                            finish()
                            closePanel()
                        } catch { self.error = error.localizedDescription }
                    } label: { LocalizedText("Move here") }.buttonStyle(DrivePrimaryButtonStyle()).disabled(target == original || count == 0)
                }
                Button { closePanel() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                if let error { ErrorNote(message: error) }
            }
        }.padding(20)
    }
}

extension LibraryStore {
    func moveItems(_ items: [DriveItem], into folderID: UUID?, offline: Set<String> = []) throws {
        let ids = Set(items.map(\.id))
        guard folderID == nil || folders.contains(where: { $0.id == folderID }),
              folderPath(to: folderID).allSatisfy({ !ids.contains($0.id) }) else {
            throw GlamoError.service("Choose a folder outside this folder.")
        }
        var entries = folders
        for index in entries.indices where ids.contains(entries[index].id) {
            let name = entries[index].name
            guard !entries.contains(where: { $0.parentID == folderID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                throw GlamoError.service("A folder with this name already exists.")
            }
            entries[index].parentID = folderID
        }
        try updateLibrary { next in
            next.folders = entries
            for i in next.savedVideos?.indices ?? 0..<0 {
                if let id = next.savedVideos?[i].id, offline.contains(id) { next.savedVideos?[i].folderID = folderID }
            }
            for i in next.movies.indices where ids.contains(next.movies[i].id) { next.movies[i].folderID = folderID }
        }
    }

    func removeItems(_ items: [DriveItem]) throws {
        for item in items {
            switch item {
            case .file(let f): delete(f)
            case .folder(let f): try removeFolder(f.id)
            }
        }
    }
    func batchSize(_ items: [DriveItem], offline: Set<String> = []) -> Int64? {
        let ids = Set(items.map(\.id))
        let files = movies.filter { ids.contains($0.id) || folderPath(to: $0.folderID).contains { ids.contains($0.id) } }
        let saved = savedVideos.filter { offline.contains($0.id) || folderPath(to: $0.folderID).contains { ids.contains($0.id) } }
        let sizes = files.compactMap(\.byteCount) + saved.compactMap(\.byteCount)
        guard sizes.count == files.count + saved.count else { return nil }
        return sizes.reduce(0,+)
    }
}

struct CloudBatchPanel: View {
    let owner: ServiceID
    let items: [CloudDriveNode]
    let deleting: Bool
    let finish: () -> Void
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var feedback: DriveFeedback
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var path: [CloudDriveNode] = []
    @State private var adding = false
    @State private var busy = false
    @State private var error: String?
    @State private var completed = Set<Int64>()
    private var destination: Int64 { path.last?.id ?? 0 }
    var body: some View {
        let pending = items.filter { !completed.contains($0.id) }
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(deleting ? "Delete" : "Move to folder").font(.glam(.title2, weight: .semibold))
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    LocalizedText("Please wait…")
                }
            } else if pending.count == 1, let file = pending.first {
                Text(verbatim: file.displayTitle).lineLimit(2)
            } else {
                LocalizedText("%@ items", String(pending.count))
            }
            if deleting {
                LocalizedText("Remove selected items and their contents from your cloud drive?")
                DriveDialogActions {
                    Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                    Button {
                        let client = api, batch = items, account = owner
                        feedback.schedule(Set(batch.map { "cloud-\(account.value)-\($0.id)" })) {
                            for node in batch {
                                guard client.session?.userId == account else { throw GlamoError.unauthorized }
                                try await client.deleteCloudNode(id: node.id, owner: account)
                            }
                        }
                        finish()
                        dismiss()
                    } label: { LocalizedText("Delete") }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            } else {
                FolderTrail(labels: [L10n.text("Cloud drive")] + path.map(\.name)) { index in path = Array(path.prefix(index)) }
                CloudDestinationLevel(owner: owner, parentID: destination, excluded: -1,
                                      blocked: Set(items.map(\.id)), isSubmitting: busy) { path.append($0) }.id(destination)
                if adding {
                    DriveNameForm(startingName: "", creatingFolder: true, cancel: { adding = false }) { name in
                        update {
                            let folder = try await api.createCloudFolder(name: name, parentID: destination, owner: owner)
                            path.append(folder)
                            adding = false
                            try await capacity.refresh(api: api, owner: owner, force: true)
                        }
                    }
                } else {
                    Button { adding = true } label: { LocalizedText("+ New folder") }.buttonStyle(DriveEmptyActionStyle())
                    Button {
                        update(finishesBatch: true) {
                            let target = destination
                            if let last = path.last { try capacity.requireUnlocked(last) }
                            guard !pending.isEmpty, pending.allSatisfy({ capacity.canMove($0) && $0.parentId != target }) else { throw CloudSpaceError.unavailable }
                            for node in pending {
                                try await api.moveCloudNode(id: node.id, parentID: target, owner: owner)
                                completed.insert(node.id)
                            }
                        }
                    } label: { LocalizedText("Move here") }.buttonStyle(DrivePrimaryButtonStyle())
                        .disabled(pending.isEmpty || pending.contains { $0.parentId == destination } || capacity.isLocked(id: destination) != false)
                }
                Button { dismiss() } label: { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                if let error { ErrorNote(message: error) }
            }
        }.padding(20).disabled(busy || api.session?.userId != owner).interactiveDismissDisabled(busy)
            .onChange(of: api.session?.userId) { _, value in if value != owner { dismiss() } }
    }
    private func update(finishesBatch: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                try await work()
                if finishesBatch {
                    finish()
                    dismiss()
                    return
                }
            } catch {
                self.error = error.localizedDescription
                try? await capacity.refresh(api: api, owner: owner, force: true)
            }
            busy = false
        }
    }
}


@MainActor final class CloudMiniSession: ObservableObject {
    struct Current: Identifiable {
        let id = UUID()
        let clip: LessonClip
        let owner: ServiceID
        let player: PlaybackController
        let clips: [LessonClip]
        let authorize: @MainActor (LessonClip) async throws -> LessonClip
    }
    @Published var current: Current?
    @Published var expanded: Current?
    private weak var library: LibraryStore?

    func receive(_ item: Current, library: LibraryStore) {
        close()
        self.library = library
        current = item
    }
    func checkpoint() {
        guard let item = current, item.player.timeline.duration > 0 else { return }
        library?.recordRemotePlayback(item.clip, seconds: item.player.timeline.elapsed,
            duration: item.player.timeline.duration, owner: item.owner.value, owned: true)
    }
    func close() {
        checkpoint()
        current?.player.release()
        current = nil
    }
    func open() {
        let item = current
        close()
        expanded = item
    }
}

struct CloudMiniBar: View {
    let item: CloudMiniSession.Current
    @ObservedObject var player: PlaybackController
    @EnvironmentObject private var mini: CloudMiniSession
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var capacity: CloudSpaceStore
    @State private var queue = false
    @State private var notice: String?
    @State private var choosing = false

    private var canPlay: Bool {
        guard api.session?.userId == item.owner, let id = Int64(item.clip.id.dropFirst(6)),
              let node = capacity.historyNode(id, owner: item.owner) else { return false }
        return capacity.isLocked(node) == false
    }

    var body: some View {
        HStack(spacing: 4) {
            Button { mini.open() } label: {
                HStack(spacing: 8) {
                    VideoSurface(player: player.player, fill: true).frame(width: 62, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text(verbatim: item.clip.title.driveTitle).lineLimit(2).font(.glam(.subheadline, weight: .medium))
                        .foregroundStyle(DriveStyle.ink)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            IconButton(symbol: player.isPlaying ? .pause : .play, label: player.isPlaying ? "Pause" : "Play") { player.toggle() }
            IconButton(symbol: .driveList, label: "Play queue") { queue = true }
            IconButton(symbol: .close, label: "Close") { mini.close() }
        }.padding(8).frame(maxWidth: 560).background(.regularMaterial, in: Capsule())
        .onChange(of: canPlay, initial: true) { _, allowed in if !allowed { mini.close() } }
        .driveDialog(isPresented: $queue) {
            VStack(alignment: .leading, spacing: 6) {
                SheetHeading(title: "Play queue", inset: false) { queue = false }
                if let notice { ErrorNote(message: notice) }
                ForEach(Array(item.clips.enumerated()), id: \.offset) { _, clip in
                    Button {
                        guard !choosing else { return }
                        choosing = true
                        Task {
                            defer { choosing = false }
                            do {
                                let verified = try await item.authorize(clip)
                                guard canPlay, queue, mini.current?.id == item.id else { return }
                                queue = false
                                mini.close()
                                mini.expanded = .init(clip: verified, owner: item.owner, player: player,
                                                      clips: item.clips, authorize: item.authorize)
                            } catch { notice = UserFacingErrorMapper.message(error) }
                        }
                    } label: {
                        Text(verbatim: clip.title.driveTitle).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .foregroundStyle(clip.id == item.clip.id ? DriveStyle.link : DriveStyle.ink)
                    }.buttonStyle(PressStyle())
                }
            }.padding(20)
        }
    }
}

struct PlayerGestureNotice: ViewModifier {
    @ObservedObject var playback: PlaybackController
    let enabled: Bool
    var rightEdge: CGFloat = .infinity
    @State private var message: String?
    @State private var generation = UUID()
    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 32).onEnded { value in
            let delta = value.translation
            guard enabled, abs(delta.width) > 68, abs(delta.width) > 2 * abs(delta.height),
                  value.startLocation.x > 36, value.startLocation.x < rightEdge, playback.timeline.duration > 0 else { return }
            let shift: Double = delta.width > 0 ? 10 : -10
            playback.seek(min(playback.timeline.duration, max(0, playback.timeline.elapsed + shift)))
            message = shift > 0 ? "+10 s" : "−10 s"
            generation = UUID()
        })
        .overlay {
            GeometryReader { area in
                ZStack {
                    if let message {
                        Text(verbatim: message).font(.glam(.headline)).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 12).background(Color.black.opacity(0.64), in: Capsule())
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                }
                .driveAnimation(message != nil, duration: 0.13)
                .position(x: area.size.width / 2, y: max(area.size.height / 4, area.size.height / 2 - 94))
            }
            .allowsHitTesting(false)
        }
        .task(id: generation) {
            guard message != nil else { return }
            do { try await Task.sleep(for: .milliseconds(720)); message = nil } catch {}
        }
    }
}

