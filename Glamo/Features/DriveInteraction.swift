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

struct DriveSourceRow: View {
    let title: String
    let glyph: GlamoGlyph
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Glyph(symbol: glyph, size: 18, tint: DriveStyle.link).frame(width: 22)
                LocalizedText(title).driveFont(16, relativeTo: .body).foregroundStyle(DriveStyle.ink)
                    .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Glyph(symbol: .back, size: 11, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
            }.padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 60)
                .background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

struct FileTools: View {
    @Binding var scope: FileScope
    @Binding var sorting: Int
    @Binding var selecting: Bool
    let grid: Bool
    let canGrid: Bool
    var empty = false
    var loading = false
    let toggle: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !selecting {
                    Button { sorting = (sorting + 1) % 3 } label: {
                        HStack(spacing: 4) {
                            LocalizedText(["Newest first","Name A–Z","Size"][sorting])
                            Glyph(symbol: .back, size: 13, tint: DriveStyle.secondary).rotationEffect(.degrees(-90))
                        }.driveFont(15, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                            .padding(.horizontal, 16).frame(minHeight: 44).driveToolSurface(in: Capsule())
                    }.buttonStyle(PressStyle())
                }
                if !selecting && !empty {
                    Button { selecting = true } label: {
                        LocalizedText("Select").driveFont(15, relativeTo: .subheadline, weight: .semibold)
                            .padding(.horizontal, 16).frame(minHeight: 44).driveToolSurface(in: Capsule())
                    }.buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link).disabled(loading)
                }
                Spacer(minLength: 0)
                if canGrid {
                    IconButton(symbol: grid ? .driveList : .driveGrid, label: grid ? "List view" : "Grid view",
                               tint: DriveStyle.secondary, glyphSize: 20, action: toggle).driveToolSurface(in: Circle())
                }
            }.frame(minHeight: 44)
            if !selecting && !empty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(FileScope.allCases, id: \.self) { value in
                            Button { scope = value } label: {
                                LocalizedText(value.rawValue).driveFont(13.12, relativeTo: .footnote, weight: .semibold)
                                    .foregroundStyle(scope == value ? DriveStyle.link : Color(red: 90/255, green: 99/255, blue: 118/255))
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                    .background(scope == value ? Color(red: 218/255, green: 235/255, blue: 1) : .white.opacity(0.8), in: Capsule())
                                    .overlay(Capsule().strokeBorder(scope == value ? DriveStyle.link.opacity(0.16) : .black.opacity(0.07), lineWidth: 0.7))
                                    .frame(minWidth: 41, minHeight: 44).contentShape(Rectangle().inset(by: -1.5))
                            }.buttonStyle(PressStyle()).accessibilityAddTraits(scope == value ? .isSelected : [])
                        }
                    }
                }.padding(.bottom, -7)
            }
        }
    }
}

struct FolderHeading: View {
    let location: String
    let count: Int?
    let bytes: Int64?

    var body: some View {
        VStack(spacing: 3) {
            LocalizedText(location).driveFont(18, relativeTo: .headline, weight: .semibold)
            if let count {
                let items = L10n.format(count == 1 ? "%@ item" : "%@ items", [String(count)])
                Text(verbatim: count > 0 ? [items, bytes.map(driveBytes)].compactMap { $0 }.joined(separator: " · ") : items)
                    .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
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
                    Glyph(symbol: .check, size: 20, tint: .white)
                        .transition(.scale(scale: 0.65).combined(with: .opacity))
                }
            }
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(DriveStyle.secondary.opacity(0.35)) }
            .frame(width: 28, height: 28).frame(width: 44, height: 44)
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
                    if selected {
                        RoundedRectangle(cornerRadius: DriveStyle.cardRadius)
                            .fill(DriveStyle.link.opacity(0.06))
                            .strokeBorder(DriveStyle.link, lineWidth: grid ? 2 : 0).allowsHitTesting(false)
                    }
                }
                .overlay {
                    Button(action: toggle) {
                        PickMark(checked: selected).padding(grid ? 6 : 0).frame(maxWidth: .infinity, maxHeight: .infinity,
                            alignment: grid ? .topTrailing : .trailing).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityLabel(Text(verbatim: label))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
        } else { content() }
    }
}

struct AvailableSpaceBadge: View {
    let remaining: Int64
    let requested: Int64?
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let exceeded = (requested ?? 0) > remaining
        LocalizedText("%@ left", driveBytes(max(0, remaining)))
            .driveFont(12, relativeTo: .caption, weight: .semibold)
            .foregroundStyle(exceeded ? GlamoStyle.danger : DriveStyle.secondary)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background((exceeded ? GlamoStyle.danger : DriveStyle.link).opacity(0.08), in: Capsule())
            .fixedSize(horizontal: false, vertical: true).layoutPriority(typeSize.isAccessibilitySize ? 0 : 1)
    }
}

extension EnvironmentValues {
    @Entry var selectionBottomPadding: CGFloat = 10
}

struct SelectionBar: View {
    @Environment(\.selectionBottomPadding) private var bottomPadding
    let count: Int
    let total: Int
    let size: Int64?
    let all: () -> Void
    let move: () -> Void
    let remove: () -> Void
    var movable = true
    var allReady = true
    var cancel: () -> Void

    var body: some View {
        DriveDialogActions {
            Button(action: move) {
                HStack(spacing: 10) {
                    Glyph(symbol: .move, size: 18, tint: DriveStyle.ink)
                    LocalizedText("Move")
                }
                .driveFont(15.36, relativeTo: .body, weight: .semibold).foregroundStyle(DriveStyle.ink)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(.white, in: Capsule())
                .overlay(Capsule().strokeBorder(DriveStyle.dialogEdge, lineWidth: 0.7))
            }.buttonStyle(PressStyle()).disabled(count == 0 || !movable).opacity(count == 0 || !movable ? 0.5 : 1)
            Button(action: remove) {
                HStack(spacing: 10) {
                    Glyph(symbol: .trash, size: 18, tint: GlamoStyle.danger)
                    LocalizedText("Delete")
                }
                .driveFont(15.36, relativeTo: .body, weight: .semibold).foregroundStyle(GlamoStyle.danger)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(Color(red: 1, green: 0.94, blue: 0.95), in: Capsule())
                .overlay(Capsule().strokeBorder(GlamoStyle.danger.opacity(0.22)))
            }.buttonStyle(PressStyle()).disabled(count == 0).opacity(count == 0 ? 0.5 : 1)
        }
        .padding(.horizontal, DriveStyle.pageInset).padding(.top, 9).padding(.bottom, bottomPadding)
        .background(DriveStyle.background)
        .preference(key: SelectionTitle.self, value: AnyView(heading))
    }

    private var heading: some View {
        HStack(spacing: 4) {
            Button(action: cancel) {
                LocalizedText("Cancel").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            VStack(spacing: 3) {
                LocalizedText("%@ selected", count.formatted()).driveFont(18, relativeTo: .headline, weight: .bold)
                    .foregroundStyle(DriveStyle.ink)
                if let size, count > 0 {
                    Text(verbatim: driveBytes(size)).font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                }
            }.frame(maxWidth: .infinity).multilineTextAlignment(.center)
            Button(action: all) {
                LocalizedText(count == total && total > 0 ? "Deselect all" : "Select all")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            }.disabled(!allReady || total == 0).opacity(allReady ? 1 : 0.5)
        }.buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link).font(.glam(.subheadline, weight: .semibold))
            .padding(.horizontal, DriveStyle.pageInset).frame(maxWidth: 680, minHeight: 60)
            .frame(maxWidth: .infinity).background(DriveStyle.background)
    }
}

private struct SelectionTitle: PreferenceKey {
    static var defaultValue: AnyView? { nil }
    static func reduce(value: inout AnyView?, nextValue: () -> AnyView?) { value = nextValue() ?? value }
}

struct FileSelectionActive: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}

extension View {
    func selectionTitleHost() -> some View {
        overlayPreferenceValue(SelectionTitle.self, alignment: .top) { view in view }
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
    var home = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var pulse = false
    private let titles: [CGFloat] = [0.72, 0.84, 0.64, 0.78, 0.68, 0.80]
    private let details: [CGFloat] = [0.42, 0.50, 0.38, 0.46, 0.44, 0.40]

    private func bar(_ height: CGFloat, fraction: CGFloat = 1, radius: CGFloat = 8) -> some View {
        GeometryReader { area in
            RoundedRectangle(cornerRadius: radius)
                .fill(Color(red: 229/255, green: 234/255, blue: 243/255))
                .frame(width: area.size.width * fraction)
                .opacity(pulse ? 0.58 : 1)
        }.frame(height: height)
    }

    private func rows(_ count: Int, wide: Bool = false) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 8) {
                    bar(wide ? 56 : 50, radius: 10).frame(width: wide ? 92 : 50)
                    VStack(spacing: 7) {
                        bar(13, fraction: titles[index])
                        bar(10, fraction: details[index]).opacity(0.72)
                    }
                    bar(22, radius: 11).frame(width: 22)
                }.frame(minHeight: 68)
                if index + 1 < count { Divider() }
            }
        }
    }

    var body: some View {
        Group {
            if grid {
                LazyVGrid(columns: DriveStyle.fileColumns, spacing: 12) {
                    ForEach(0..<6, id: \.self) { index in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 11).fill(Color(red: 229/255, green: 234/255, blue: 243/255))
                                .aspectRatio(1.6, contentMode: .fit).opacity(pulse ? 0.58 : 1)
                            VStack(spacing: 6) {
                                bar(13, fraction: titles[index])
                                bar(10, fraction: details[index]).opacity(0.72)
                            }.padding(2).padding(.top, 2)
                        }.padding(8).driveCard()
                    }
                }
            } else if home {
                VStack(alignment: .leading, spacing: 10) {
                    bar(18).frame(width: 128)
                    rows(3)
                    bar(18).frame(width: 112).padding(.top, 12)
                    rows(2, wide: true)
                }
            } else { rows(6) }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading…")
        .onAppear { if !reduce { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { pulse = true } } }
    }
}

private struct SelectionPreference: PreferenceKey {
    static var defaultValue: AnyView? { nil }
    static func reduce(value: inout AnyView?, nextValue: () -> AnyView?) { value = nextValue() ?? value }
}
extension View {
    func selectionDock(_ show: Bool, @ViewBuilder content: () -> some View) -> some View {
        padding(.bottom, show ? 84 : 0)
            .preference(key: FileSelectionActive.self, value: show)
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
    func driveBatchDialog<Panel: View>(isPresented: Binding<Bool>, bottom: Bool, onDismiss: @escaping () -> Void,
                                       @ViewBuilder content: @escaping () -> Panel) -> some View {
        background {
            Color.clear
                .allowsHitTesting(false)
                .driveDialog(isPresented: isPresented, bottom: bottom, onDismiss: onDismiss, content: content)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
        }
    }
}

private struct MoveSummary: View {
    let name: String

    var body: some View {
        LocalizedText("Moving %@", name).driveFont(14, relativeTo: .subheadline)
            .lineLimit(2).foregroundStyle(DriveStyle.link)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct MoveRootRow: View {
    let name: String

    var body: some View {
        HStack(spacing: 10) {
            Glyph(symbol: .driveFolder, size: 20, tint: DriveStyle.secondary)
                .frame(width: 23)
            LocalizedText(name).driveFont(15.36, relativeTo: .body)
            Spacer(minLength: 4)
            LocalizedText("Current location").driveFont(12, relativeTo: .caption)
        }
        .padding(.horizontal, 5).frame(minHeight: 52)
        .foregroundStyle(DriveStyle.secondary)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .combine)
    }
}

private struct RemovalWarning: View {
    let message: String
    var includesCloudFolders = false

    var body: some View {
        LocalizedText(message)
            .driveFont(13.76, relativeTo: .footnote).lineSpacing(3.5)
            .foregroundStyle(Color(red: 158 / 255, green: 35 / 255, blue: 48 / 255))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: includesCloudFolders ? 80 : 60, alignment: .leading)
            .background(Color(red: 1, green: 243 / 255, blue: 244 / 255), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct BatchHeading: View {
    var local = false
    let deleting: Bool
    let count: Int
    let folders: Int
    let bytes: Int64?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                if count == 1 {
                    LocalizedText(deleting ? "Delete" : "Move to folder")
                } else {
                    LocalizedText(deleting ? (local ? "Remove %@ items?" : "Delete %@ items?") : "Move %@ items", String(count))
                }
                Spacer()
                ModalCloseButton(action: close)
            }.driveFont(18, relativeTo: .headline, weight: .bold)
            if count > 1 && deleting {
                let counts = L10n.format("Folders: %@ · Files: %@", [String(folders), String(count - folders)])
                let amount = bytes.map { " (" + driveBytes($0) + ")" } ?? ""
                LocalizedText(local ? "%@ will be removed from this device." : "%@ will be deleted from your cloud drive.", counts + amount)
                    .dialogMessageStyle().frame(minHeight: 45.8, alignment: .topLeading)
            } else if count > 1 {
                HStack {
                    if let bytes {
                        LocalizedText("Moving %@", L10n.format("%@ items", [String(count)]) + " (" + driveBytes(bytes) + ")")
                            .driveFont(14, relativeTo: .subheadline).foregroundStyle(DriveStyle.link)
                    }
                    Spacer(minLength: 4)
                    LocalizedText("Folders: %@ · Files: %@", String(folders), String(count - folders))
                }.driveFont(11.4, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 9).frame(minHeight: 36).background(DriveStyle.link.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

struct BatchFolderButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Glyph(symbol: .driveAdd, size: 20, tint: DriveStyle.link)
                LocalizedText("New folder").driveFont(15.36, relativeTo: .body, weight: .semibold).foregroundStyle(DriveStyle.link)
                Spacer()
                Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
            }.padding(.horizontal, 5).frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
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
        VStack(alignment: .leading, spacing: 10) {
            let count = items.count + offline.count
            let folderCount = items.filter { if case .folder = $0 { return true }; return false }.count
            BatchHeading(local: true, deleting: deleting, count: count, folders: folderCount,
                         bytes: library.batchSize(items, offline: Set(offline.map(\.id))), close: closePanel)
            if count == 1, let clip = offline.first {
                if deleting { Text(verbatim: clip.title.driveTitle).lineLimit(2) }
                else { MoveSummary(name: clip.title.driveTitle).padding(.top, 5) }
            } else if count == 1, let item = items.first {
                let name = switch item {
                case .file(let file): file.displayName.driveTitle
                case .folder(let folder): folder.name
                }
                if deleting { Text(verbatim: name).lineLimit(2) }
                else { MoveSummary(name: name).padding(.top, 5) }
            }
            if deleting {
                let message = folderCount == 0
                    ? "Remove the selected files from this device? The originals in Photos or Files will not be deleted."
                    : folderCount == count
                    ? "Files and subfolders will move up one level. No files will be deleted."
                    : "Local files will be removed. Folder contents move to the parent folder."
                if count > 1 {
                    RemovalWarning(message: message)
                } else {
                    LocalizedText(message).driveFont(16, relativeTo: .body).lineSpacing(3.5)
                        .foregroundStyle(DriveStyle.secondary)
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
                    } label: {
                        if count > 1 { LocalizedText("Remove (%@)", String(count)) }
                        else { LocalizedText("Delete") }
                    }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            } else {
                if target != nil {
                    FolderTrail(labels: [L10n.text("On this device")] + library.folderPath(to: target).map(\.name)) { i in
                        let path = library.folderPath(to: target)
                        guard i <= path.count else { return }
                        target = i == 0 ? nil : path[i-1].id
                    }
                }
                if !adding { BatchFolderButton { adding = true }.padding(.bottom, -10) }
                VStack(spacing: 0) {
                    if original == nil && target == nil { MoveRootRow(name: "On this device") }
                    ForEach(library.folders.filter { $0.parentID == target }) { folder in
                        let blocked = items.contains { $0.id == folder.id }
                        Button { target = folder.id } label: {
                            HStack {
                                Glyph(symbol: .driveFolder, size: 18, tint: DriveStyle.link)
                                Text(verbatim: folder.name)
                                Spacer()
                                if blocked { LocalizedText("Selected").font(.glam(.caption)) }
                                else {
                                    if folder.id == original { LocalizedText("Current location").font(.glam(.caption)) }
                                    Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                                }
                            }.padding(.horizontal, 5).frame(minHeight: 52).contentShape(Rectangle())
                                .driveFont(15.36, relativeTo: .body)
                                .overlay(alignment: .bottom) {
                                    if folder.id != library.folders.last(where: { $0.parentID == target })?.id { Divider() }
                                }
                        }.buttonStyle(PressStyle()).disabled(blocked).opacity(blocked ? 0.38 : (folder.id == original ? 0.7 : 1))
                    }
                }.padding(.horizontal, 14).padding(.vertical, 4).driveCard()
                if adding {
                    DriveNameForm(startingName: "", creatingFolder: true, cancel: { adding = false }) { value in
                        try library.createFolder(named: value, parentID: target)
                        target = library.folders.last?.id
                        adding = false
                    }
                } else {
                    if target != original && count > 0 {
                        Button {
                            do {
                                try library.moveItems(items, into: target, offline: Set(offline.map(\.id)))
                                finish()
                                closePanel()
                            } catch { self.error = error.localizedDescription }
                        } label: { LocalizedText("Move here") }.buttonStyle(DrivePrimaryButtonStyle())
                    }
                }
                if let error { ErrorNote(message: error) }
            }
        }.preference(key: DriveDialogBottom.self, value: !deleting)
            .padding(20)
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
        VStack(alignment: .leading, spacing: 10) {
            let singleDeletion = deleting && pending.count == 1
            if singleDeletion, let node = pending.first {
                SheetHeading(title: node.isFolder ? "Delete folder?" : "Delete file?", inset: false) { dismiss() }.padding(.bottom, 5)
            } else {
                let sizes = pending.compactMap { capacity.storedSize($0) }
                BatchHeading(deleting: deleting, count: pending.count, folders: pending.filter(\.isFolder).count,
                             bytes: sizes.count == pending.count ? sizes.reduce(0, +) : nil) { dismiss() }
            }
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    LocalizedText("Please wait…")
                }
            } else if !singleDeletion, pending.count == 1, let file = pending.first {
                MoveSummary(name: file.displayTitle).padding(.top, 5)
            }
            if deleting {
                if singleDeletion, let node = pending.first {
                    LocalizedText("%@ will be deleted from your cloud drive.", node.displayTitle).dialogMessageStyle()
                } else {
                    let includesFolders = pending.contains(where: \.isFolder)
                    RemovalWarning(message: includesFolders ? "Selected folders and all files inside them will be deleted. Check the contents before continuing." : "Remove selected items and their contents from your cloud drive?",
                                   includesCloudFolders: includesFolders)
                }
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
                    } label: {
                        if pending.count > 1 { LocalizedText("Delete (%@)", String(pending.count)) }
                        else { LocalizedText("Delete") }
                    }.buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            } else {
                if !path.isEmpty {
                    FolderTrail(labels: [L10n.text("Cloud drive")] + path.map(\.name)) { index in path = Array(path.prefix(index)) }
                }
                if !adding { BatchFolderButton { adding = true }.padding(.bottom, -10) }
                VStack(spacing: 0) {
                    if path.isEmpty && pending.first?.parentId == 0 { MoveRootRow(name: "Cloud drive") }
                    CloudDestinationLevel(owner: owner, parentID: destination, excluded: -1,
                                          blocked: Set(items.map(\.id)), currentLocation: pending.first?.parentId,
                                          isSubmitting: busy) { path.append($0) }.id(destination)
                }.padding(.horizontal, 12).padding(.vertical, 4).driveCard()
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
                    if !pending.isEmpty && !pending.contains(where: { $0.parentId == destination }) {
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
                            .disabled(capacity.isLocked(id: destination) != false)
                    }
                }
                if let error { ErrorNote(message: error) }
            }
        }.preference(key: DriveDialogBottom.self, value: !deleting)
            .padding(20).disabled(busy || api.session?.userId != owner).interactiveDismissDisabled(busy)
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
        .driveDialog(isPresented: $queue, bottom: true) {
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

