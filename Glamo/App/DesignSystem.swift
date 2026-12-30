import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum GlamoStyle {
    static let background = DriveStyle.background
    static let surface = Color.white
    static let raised = Color(red: 229 / 255, green: 229 / 255, blue: 234 / 255)
    static let accent = DriveStyle.accent
    static let playbackProgress = DriveStyle.accent
    static let onAccent = Color.white
    static let ink = DriveStyle.ink
    static let secondary = DriveStyle.secondary
    static let paper = Color(red: 247 / 255, green: 248 / 255, blue: 252 / 255)
    static let paperMuted = Color(red: 223 / 255, green: 235 / 255, blue: 252 / 255)
    static let line = Color(red: 228 / 255, green: 228 / 255, blue: 234 / 255)
    static let controlLine = Color(red: 0.424, green: 0.475, blue: 0.565)
    static let danger = Color(red: 0.647, green: 0.176, blue: 0.212)
}

enum DriveStyle {
    static let background = Color(red: 242 / 255, green: 241 / 255, blue: 247 / 255)
    static let accent = Color(red: 0, green: 130 / 255, blue: 251 / 255)
    static let link = Color(red: 0, green: 101 / 255, blue: 200 / 255)
    static let ink = Color(red: 23 / 255, green: 23 / 255, blue: 23 / 255)
    static let secondary = Color(red: 113 / 255, green: 112 / 255, blue: 120 / 255)
    static let separator = Color.black.opacity(0.09)
    static let selectedTab = Color(red: 229 / 255, green: 229 / 255, blue: 233 / 255)
    static let pageInset: CGFloat = 18
    static let cardRadius: CGFloat = 24
    static var fileColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top), count: 2)
    }
    static let tabWidth: CGFloat = 344
    static let dialogWidth: CGFloat = 376
    static let dialogRadius: CGFloat = 28
    static let dialogInset: CGFloat = 20
}

private struct DriveBottomOverlayInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var driveBottomOverlayInset: CGFloat {
        get { self[DriveBottomOverlayInsetKey.self] }
        set { self[DriveBottomOverlayInsetKey.self] = newValue }
    }
}

@MainActor
final class AppModalHost: ObservableObject {
    @Published private(set) var activeModal: UUID?
    private var presented: [UUID] = []

    func present(_ id: UUID) {
        guard !presented.contains(id) else { return }
        presented.append(id)
        activeModal = id
    }

    func dismiss(_ id: UUID) {
        presented.removeAll { $0 == id }
        activeModal = presented.last
    }
}

struct WindowModalHost: ViewModifier {
    @StateObject private var host = AppModalHost()

    func body(content: Content) -> some View {
        content.environmentObject(host)
    }
}

private struct DriveMotion<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Value
    let duration: Double

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .easeOut(duration: duration), value: value)
    }
}

extension View {
    func driveAnimation<Value: Equatable>(_ value: Value, duration: Double = 0.18) -> some View {
        modifier(DriveMotion(value: value, duration: duration))
    }
}

extension AnyTransition {
    static var driveNotice: AnyTransition {
        .opacity.combined(with: .offset(y: 8))
    }
}

private struct DrivePress: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    let pressed: Bool
    var pressedOpacity: Double = 0.88
    var disabledOpacity: Double = 1

    func body(content: Content) -> some View {
        content.animation(reduceMotion || pressed ? nil : .easeOut(duration: 0.13)) {
            $0.opacity(enabled ? (pressed ? pressedOpacity : 1) : disabledOpacity)
        }
    }
}

struct DriveFloatingDialog<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var host: AppModalHost
    @State private var modalID = UUID()
    var maxWidth: CGFloat = DriveStyle.dialogWidth
    var title: String? = nil
    var overVideo = false
    var close: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var headingHeight: CGFloat = 0
    @State private var contentHeight: CGFloat?

    private var heading: some View {
        SheetHeading(title: title, inset: false) { if let close { close() } else { dismiss() } }
            .foregroundStyle(DriveStyle.ink)
            .padding(.horizontal, DriveStyle.dialogInset)
            .padding(.top, 16).padding(.bottom, 8)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headingHeight = $0 }
    }

    var body: some View {
        GeometryReader { container in
            let margins = drivePaneMargins(in: container, includesHorizontalFold: true)
            let width = max(0, min(maxWidth, container.size.width - margins.leading - margins.trailing - 48))
            let capacity = max(0, container.size.height - margins.top - margins.bottom - 32)
            let scrollHeading = headingHeight > capacity / 2
            let bodyLimit = max(0, capacity - (scrollHeading ? 0 : headingHeight))
            let inset = title == nil ? 0 : DriveStyle.dialogInset
            let shape = RoundedRectangle(cornerRadius: DriveStyle.dialogRadius)
            ZStack {
                VStack(spacing: 0) {
                    if title != nil && !scrollHeading { heading }
                    ScrollView {
                        VStack(spacing: 0) {
                            if title != nil && scrollHeading { heading }
                            content()
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, inset)
                                .padding(.top, title == nil ? 0 : 4)
                                .padding(.bottom, inset)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            contentHeight = $0
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                    .frame(height: min(contentHeight ?? bodyLimit, bodyLimit))
                }
                .frame(width: width)
                .foregroundStyle(DriveStyle.ink)
                .clipShape(shape)
                .background(.thickMaterial, in: shape)
                .background(Color.white.opacity(0.94), in: shape)
                .environment(\.colorScheme, .light)
                .shadow(color: .black.opacity(0.09), radius: 18, y: 6)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.19)) { card in
                    card.scaleEffect(contentHeight == nil && !reduceMotion ? 0.97 : 1)
                        .opacity(contentHeight == nil ? 0 : 1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(margins)
            }
        }
        .background {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close?() }
                .accessibilityHidden(true)
        }
        .presentationBackground(.clear)
        .opacity(host.activeModal == modalID ? 1 : 0)
        .accessibilityHidden(host.activeModal != modalID)
        .allowsHitTesting(host.activeModal == modalID)
        .accessibilityAddTraits(.isModal)
        .onAppear { host.present(modalID) }
        .onDisappear { host.dismiss(modalID) }
    }
}

struct DriveInlineTitle: View {
    let text: String

    var body: some View {
        let title = Text(verbatim: text).fixedSize()
        ViewThatFits(in: .horizontal) {
            title
            ScrollView(.horizontal) { title }
                .scrollBounceBehavior(.basedOnSize)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct DriveSettingLabel<Label: View, Value: View>: View {
    let label: Label
    let value: Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                label.fixedSize()
                Spacer(minLength: 0)
                value.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                label
                value
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FittedSheet<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var measured: CGFloat = 0
    @Environment(\.locale) private var locale

    var body: some View {
        GeometryReader { container in
            let margins = drivePaneMargins(in: container, includesHorizontalFold: true)
            ScrollView {
                content()
                    .frame(maxWidth: 520).frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: {
                        measured = $0
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .padding(margins)
        }
        .environment(\.layoutDirection, AppLanguage.from(locale).direction)
        .driveScreenBackground()
        .presentationDetents(measured > 0 ? [.height(measured)] : [.large])
        .presentationDragIndicator(.visible)
    }
}

struct DriveDialogButtonStyle: ButtonStyle {
    var primary = false
    var destructive = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let isPrimary = primary && !destructive && enabled
        return configuration.label
            .driveFont(17, relativeTo: .body, weight: .semibold)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(!enabled ? GlamoStyle.secondary : destructive ? GlamoStyle.danger : isPrimary ? GlamoStyle.onAccent : GlamoStyle.ink)
            .glamoGlass(in: Capsule(), tint: isPrimary ? DriveStyle.link : GlamoStyle.raised,
                        interactive: enabled, prominent: isPrimary)
            .modifier(DrivePress(pressed: configuration.isPressed, pressedOpacity: 0.75))
            .contentShape(Capsule())
    }
}

struct DriveDialogActions<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let content: () -> Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 16) { content() }
            }
            VStack(spacing: 8) { content() }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DrivePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var fillsWidth = true
    var radius: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .driveFont(17, relativeTo: .body, weight: .semibold)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: fillsWidth ? 48 : 44)
            .foregroundStyle(isEnabled ? GlamoStyle.onAccent : GlamoStyle.secondary)
            .glamoGlass(in: RoundedRectangle(cornerRadius: radius),
                        tint: isEnabled ? DriveStyle.link : GlamoStyle.raised,
                        interactive: isEnabled, prominent: isEnabled)
            .overlay {
                if !isEnabled && fillsWidth {
                    RoundedRectangle(cornerRadius: radius).fill(Color.black.opacity(0.085)).allowsHitTesting(false)
                }
            }
            .modifier(DrivePress(pressed: configuration.isPressed, pressedOpacity: 0.8))
            .contentShape(Rectangle())
    }
}

struct DriveEmptyActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .driveFont(17, relativeTo: .headline, weight: .semibold)
            .foregroundStyle(DriveStyle.link)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).frame(minWidth: 44, minHeight: 44)
            .glamoGlass(in: Capsule(), interactive: enabled)
            .modifier(DrivePress(pressed: configuration.isPressed, pressedOpacity: 0.65, disabledOpacity: 0.45))
            .contentShape(Rectangle())
    }
}

struct AssetMask: View {
    let name: String
    var tint: Color = GlamoStyle.ink
    var fallback: String? = nil
    var body: some View {
        if UIImage(named: name) != nil {
            Image(name).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                .foregroundStyle(tint)
                .environment(\.layoutDirection, .leftToRight)
                .allowsHitTesting(false)
        } else if let fallback {
            LocalizedText(fallback).font(.glam(.caption2, weight: .semibold))
                .foregroundStyle(tint).lineLimit(1).fixedSize()
                .allowsHitTesting(false)
        }
    }
}

enum GlamoGlyph: String, CaseIterable {
    case film, photo, music, document, check, download, upload, exportFile, trash, bookmark
    case copy, mail, clean, globe, help, legal, speed, retry, move, crown, adFree, chain, lock, eye, clock
    case feed, edit, link, search
    case tabHome, tabFiles, tabProfile
    case play, pause, close, back, sound, folder
    case driveFolder, driveRecent, driveActivity, driveSettings, driveGrid, driveList, driveAdd, driveMore, driveExpand, driveShare
    var assetName: String { "Glyph" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var fallback: String {
        switch self {
        case .feed: "Video"
        case .tabHome: "Home"
        case .tabFiles: "Files"
        case .tabProfile: "Profile"
        case .edit: "Edit"
        case .link: "Link"
        case .search: "Search"
        case .play: "Play"
        case .pause: "Pause"
        case .close: "Close"
        case .back: "Back"
        case .sound: "Audio"
        case .folder: "Folder"
        case .driveFolder: "Files"
        case .driveRecent: "Recent"
        case .driveActivity: "Transfers"
        case .driveSettings: "Settings"
        case .driveGrid: "Grid view"
        case .driveList: "List view"
        case .driveAdd: "Add"
        case .driveMore: "More"
        case .driveExpand: "Open player"
        case .driveShare: "Share file"
        default: rawValue
        }
    }
}

struct Glyph: View {
    @Environment(\.layoutDirection) private var direction
    let symbol: GlamoGlyph
    var size: CGFloat = 25
    var tint: Color = GlamoStyle.ink
    var body: some View {
        Group {
            if let icon = symbol.fileAction {
                Image(uiImage: icon).renderingMode(.template).resizable().interpolation(.high)
                    .scaledToFit().foregroundStyle(tint).frame(width: size, height: size)
            } else {
                AssetMask(name: symbol.assetName, tint: tint, fallback: symbol.fallback)
            }
        }
            .frame(minWidth: size, minHeight: size)
            .frame(height: size)
            .scaleEffect(x: symbol == .back && direction == .rightToLeft ? -1 : 1, y: 1)
            .accessibilityHidden(true)
    }
}

struct IconButton: View {
    let symbol: GlamoGlyph
    let label: String
    var selected = false
    var tint: Color = GlamoStyle.ink
    var glass = false
    var glyphSize: CGFloat = 20
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            let glyph = Glyph(symbol: symbol, size: glyphSize, tint: selected ? GlamoStyle.onAccent : tint)
                .frame(minWidth: 44, minHeight: 44)
            Group {
                if selected {
                    glyph.glamoGlass(in: Circle(), tint: DriveStyle.link, interactive: true, prominent: true)
                } else if glass {
                    glyph.glamoGlass(in: Circle(), interactive: true, mediaBackdrop: true)
                } else {
                    glyph
                }
            }.contentShape(.interaction, Rectangle())
        }.buttonStyle(PressStyle()).accessibilityLabel(LocalizedStringKey(label))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct GlamoGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    let mediaBackdrop: Bool
    let prominent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let fallbackTint = tint ?? GlamoStyle.surface
        if #available(iOS 26.0, *), !reduceTransparency {
            let strength = prominent ? 1.0 : (mediaBackdrop ? 0.28 : 0.22)
            content.glassEffect(.regular.tint(tint?.opacity(strength))
                .interactive(interactive && !reduceMotion), in: shape)
        } else if reduceTransparency || prominent {
            content.background(fallbackTint, in: shape)
                .overlay {
                    shape.strokeBorder(prominent ? Color.white.opacity(0.26) : GlamoStyle.line)
                        .allowsHitTesting(false)
                }
        } else {
            content.background {
                shape.fill(.regularMaterial)
                    .overlay { shape.fill(fallbackTint.opacity(mediaBackdrop ? 0.52 : 0.36)) }
                    .overlay { shape.strokeBorder(GlamoStyle.surface.opacity(0.82)) }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(DrivePress(pressed: configuration.isPressed, disabledOpacity: 0.75))
    }
}

struct CompactActionStyle: ButtonStyle {
    var embedded = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.glam(.footnote, weight: .semibold))
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(isEnabled ? GlamoStyle.ink : GlamoStyle.secondary)
        return Group {
            if embedded {
                label.background(GlamoStyle.paperMuted.opacity(0.66), in: Capsule())
            } else {
                label.glamoGlass(in: Capsule(), tint: GlamoStyle.paper, interactive: isEnabled)
            }
        }
        .contentShape(.interaction, Rectangle())
        .modifier(DrivePress(pressed: configuration.isPressed))
    }
}

struct GlamoActionStyle: ButtonStyle {
    var primary = true
    var fillsWidth = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.glam(.subheadline, weight: .semibold))
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(minWidth: 44, maxWidth: fillsWidth ? .infinity : nil, minHeight: 52)
        Group {
            if primary {
                label.foregroundStyle(isEnabled ? GlamoStyle.onAccent : GlamoStyle.secondary)
                    .glamoGlass(in: Capsule(), tint: isEnabled ? DriveStyle.link : GlamoStyle.raised,
                                interactive: isEnabled, prominent: isEnabled)
            } else {
                label.foregroundStyle(isEnabled ? GlamoStyle.ink : GlamoStyle.secondary)
                    .glamoGlass(in: Capsule(), tint: GlamoStyle.paper, interactive: isEnabled,
                                mediaBackdrop: !fillsWidth)
            }
        }
        .contentShape(.interaction, Capsule())
        .modifier(DrivePress(pressed: configuration.isPressed))
    }
}

struct ActionButton: View {
    let title: String
    var primary = true
    var busy = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            LocalizedText(busy ? "Please wait…" : title)
        }.buttonStyle(GlamoActionStyle(primary: primary)).disabled(busy)
    }
}
struct MessagePanel: View {
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LocalizedText(title).font(.glam(.headline)).foregroundStyle(GlamoStyle.ink)
            LocalizedText(message).font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary).fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action { ActionButton(title: actionTitle, primary: false, action: action) }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .glamoCard()
    }
}

struct GlamoEmptyState<Actions: View>: View {
    let title: String
    let message: String
    var art: String? = nil
    @ViewBuilder let actions: () -> Actions
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 18) {
            if let art, !typeSize.isAccessibilitySize, UIImage(named: art) != nil {
                Image(art).resizable().scaledToFit()
                    .frame(maxWidth: 168, maxHeight: 132)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 7) {
                LocalizedText(title).font(.glam(.title2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                LocalizedText(message)
                    .font(.glam(.subheadline))
                    .foregroundStyle(GlamoStyle.secondary)
                    .lineSpacing(2)
            }
            .frame(maxWidth: 350)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            actions().frame(maxWidth: 320)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: 560)
        .foregroundStyle(GlamoStyle.ink)
        .frame(maxWidth: .infinity)
    }
}

struct ErrorNote: View {
    @Environment(\.locale) private var locale
    let message: String
    var body: some View {
        LocalizedText(UserFacingErrorMapper.clean(message)).font(.glam(.subheadline)).foregroundStyle(GlamoStyle.danger)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            .accessibilityLabel(Text(verbatim: L10n.display("Error: \(UserFacingErrorMapper.clean(message))", language: AppLanguage.from(locale))))
    }
}
struct FieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.glam(.subheadline)).foregroundStyle(GlamoStyle.ink).padding(14)
            .background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14).strokeBorder(GlamoStyle.controlLine)
                    .allowsHitTesting(false)
            }
            .tint(GlamoStyle.accent)
    }
}
private struct KeyboardInputBounds: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $0.union($1) })
    }
}
private struct OutsideInputTap: ViewModifier {
    let focus: FocusState<Bool>.Binding
    let scope: String
    @State private var inputBounds: CGRect?
    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(scope)).onEnded { tap in
                guard focus.wrappedValue, let inputBounds, !inputBounds.contains(tap.location) else { return }
                focus.wrappedValue = false
            })
            .onPreferenceChange(KeyboardInputBounds.self) { inputBounds = $0[scope] }
            .coordinateSpace(name: scope)
    }
}

extension View {
    func driveDialog<Content: View>(isPresented: Binding<Bool>, maxWidth: CGFloat = DriveStyle.dialogWidth,
                                   title: String? = nil, onDismiss: (() -> Void)? = nil,
                                   @ViewBuilder content: @escaping () -> Content) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            DriveFloatingDialog(maxWidth: maxWidth, title: title, content: content)
        }
        .transaction(value: isPresented.wrappedValue) { $0.disablesAnimations = true }
    }

    func driveDialog<Item: Identifiable, Content: View>(item: Binding<Item?>, maxWidth: CGFloat = DriveStyle.dialogWidth,
                                                       onDismiss: (() -> Void)? = nil,
                                                       @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss) { value in
            DriveFloatingDialog(maxWidth: maxWidth) { content(value) }
        }
        .transaction(value: item.wrappedValue?.id) { $0.disablesAnimations = true }
    }

    func driveCard(radius: CGFloat = DriveStyle.cardRadius) -> some View {
        background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: radius))
    }

    func driveScreenBackground() -> some View {
        glamoScreenBackground(DriveStyle.background)
            .foregroundStyle(DriveStyle.ink)
            .preferredColorScheme(.light)
    }

    func glamoCard(radius: CGFloat = 22, fill: Color? = nil) -> some View {
        glamoGlass(in: RoundedRectangle(cornerRadius: radius), tint: fill)
    }

    func glamoGlass<S: InsettableShape>(in shape: S, tint: Color? = nil, interactive: Bool = false,
                                      mediaBackdrop: Bool = false, prominent: Bool = false) -> some View {
        modifier(GlamoGlass(shape: shape, tint: tint, interactive: interactive,
                            mediaBackdrop: mediaBackdrop, prominent: prominent))
    }

    func keyboardInputRegion(_ scope: String) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: KeyboardInputBounds.self,
                                       value: [scope: geometry.frame(in: .named(scope))])
            }.allowsHitTesting(false)
        }
    }
    func dismissKeyboardOnOutsideTap(_ focus: FocusState<Bool>.Binding, scope: String) -> some View {
        modifier(OutsideInputTap(focus: focus, scope: scope))
    }
    func glamoField() -> some View { modifier(FieldStyle()) }
    func glamoScreenBackground() -> some View {
        glamoScreenBackground(GlamoStyle.background)
            .foregroundStyle(GlamoStyle.ink)
            .preferredColorScheme(.light)
    }
    func glamoScreenBackground(_ color: Color) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { color.ignoresSafeArea(.container, edges: .all).allowsHitTesting(false).accessibilityHidden(true) }
            .presentationBackground(color)
    }
    func glamoPage() -> some View {
        pageHorizontalMargins().padding(.top, 16).padding(.bottom, 24)
            .frame(maxWidth: 680).frame(maxWidth: .infinity, alignment: .top)
    }
    @ViewBuilder
    func pageHorizontalMargins() -> some View {
        if #available(iOS 27.1, *) {
            contentMargins(for: .container, edges: .horizontal)
        } else {
            padding(.horizontal, 20)
        }
    }
}
struct ModalCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Glyph(symbol: .close, size: 15, tint: DriveStyle.secondary)
                .frame(width: 36, height: 36)
                .background(Color.black.opacity(0.07), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Close")
    }
}

struct SheetHeading: View {
    var title: String? = nil
    var inset = true
    var close: () -> Void
    @ViewBuilder
    var body: some View {
        if inset {
            heading.pageHorizontalMargins().padding(.top, 8)
        } else {
            heading
        }
    }

    private var heading: some View {
        HStack {
            if let title {
                LocalizedText(title).font(.glam(.headline))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            ModalCloseButton(action: close)
        }
    }
}

struct SectionLabel: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                LocalizedText(title).font(.glam(.title3))
                Spacer(minLength: 12)
                if let detail { LocalizedText(detail).font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary) }
            }
            VStack(alignment: .leading, spacing: 6) {
                LocalizedText(title).font(.glam(.title3))
                if let detail { LocalizedText(detail).font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct FeatureRow: View {
    let symbol: GlamoGlyph
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 16) {
            Glyph(symbol: symbol, size: 22)
                .frame(width: 48, height: 48)
                .background(GlamoStyle.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                LocalizedText(title).font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.ink)
                LocalizedText(detail).font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

struct ChipFilter: View {
    let values: [String]
    let selected: String
    let select: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(values, id: \.self) { value in
                    Button { select(value) } label: {
                        LocalizedText(value).font(.glam(.footnote, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(minHeight: 44)
                            .foregroundStyle(selected == value ? DriveStyle.link : GlamoStyle.ink)
                            .glamoGlass(in: Capsule(), tint: selected == value ? GlamoStyle.paperMuted : nil,
                                        interactive: true)
                            .overlay { Capsule().strokeBorder(selected == value ? GlamoStyle.accent : GlamoStyle.line).allowsHitTesting(false) }
                            .contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                        .accessibilityAddTraits(selected == value ? .isSelected : [])
                }
            }
        }
    }
}

private extension GlamoGlyph {
    static let actionImages: [GlamoGlyph: UIImage] = {
        guard let sheet = UIImage(named: "FileActions")?.cgImage else { return [:] }
        let columns = [0, 255, 510, 750, 998, 1254]
        let rows = [0, 278, 515, 779, 1010, 1254]
        var result: [GlamoGlyph: UIImage] = [:]
        for (index, glyph) in allCases.prefix(25).enumerated() {
            let x = index % 5, y = index / 5
            let rect = CGRect(x: columns[x], y: rows[y], width: columns[x + 1] - columns[x], height: rows[y + 1] - rows[y])
            if let piece = sheet.cropping(to: rect) { result[glyph] = UIImage(cgImage: piece) }
        }
        return result
    }()

    var fileAction: UIImage? { Self.actionImages[self] }
}

struct DriveFolderCover: View {
    let url: URL?
    var maxArtworkWidth: CGFloat = 64
    @State private var preview: (url: URL, image: UIImage)?

    var body: some View {
        GeometryReader { box in
            let scale = min(min(box.size.width, maxArtworkWidth) / 96, box.size.height / 84)
            Group {
                if let url, url.isFileURL {
                    artwork(preview.flatMap { $0.url == url ? Image(uiImage: $0.image) : nil }, scale: scale)
                        .task(id: url) {
                            preview = nil
                            guard let image = await makeVideoThumbnail(url, edge: 192), !Task.isCancelled else { return }
                            preview = (url, image)
                        }
                } else if let url {
                    AsyncImage(url: url) { phase in
                        artwork(phase.image, scale: scale)
                    }
                    .id(url)
                } else {
                    artwork(nil, scale: scale)
                }
            }
            .frame(width: 96 * scale, height: 84 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func artwork(_ image: Image?, scale: CGFloat) -> some View {
        if let image {
            let slot = RoundedRectangle(cornerRadius: 8 * scale)
            Image("DriveFolderBack").resizable()
                .overlay {
                    image.resizable().scaledToFill()
                        .frame(width: 70 * scale, height: 53 * scale)
                        .clipShape(slot)
                        .overlay { slot.strokeBorder(.white.opacity(0.48), lineWidth: 1.5 * scale) }
                        .offset(y: -3.5 * scale)
                }
                .overlay { Image("DriveFolderFront").resizable() }
        } else {
            Image("DriveFolderEmpty").resizable()
        }
    }
}

enum FileIconResolver {
    static func resolve(_ name: String, hint: GlamoGlyph?) -> (GlamoGlyph, Color) {
        let ext = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if ext == "pdf" { return (.document, .red) }
        if type?.conforms(to: .image) == true || hint == .photo { return (.photo, .green) }
        if type?.conforms(to: .audio) == true || hint == .music { return (.music, .purple) }
        if type?.conforms(to: .movie) == true || hint == .film { return (.film, DriveStyle.accent) }
        return (.document, DriveStyle.secondary)
    }
}

struct FileThumbnailOrIconView: View {
    let name: String
    var url: URL? = nil
    var folder = false
    var hint: GlamoGlyph? = nil
    var dark = false
    var body: some View {
        if folder {
            DriveFolderCover(url: url)
        } else {
            fileThumbnail
        }
    }

    private var fileThumbnail: some View {
        let icon = FileIconResolver.resolve(name, hint: hint)
        return GeometryReader { box in
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else {
                    ZStack {
                        dark ? Color.white.opacity(0.1) : icon.1.opacity(0.08)
                        Glyph(symbol: icon.0, size: min(48, min(box.size.width, box.size.height) * 0.72), tint: icon.1)
                    }
                }
            }.frame(width: box.size.width, height: box.size.height).clipped()
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .contentShape(.interaction, Rectangle())
        .accessibilityHidden(true)
    }
}

enum UserFacingErrorMapper {
    static func message(_ error: Error) -> String {
        if error is DecodingError { return "Couldn’t load files" }
        if error is URLError || (error as NSError).domain == NSURLErrorDomain {
            return "Check your connection and try again."
        }
        return clean(error.localizedDescription)
    }

    static func clean(_ text: String) -> String {
        let value = text.lowercased()
        if ["ssl", "tls", "nsurl", "certificate", "https://", "http://", "secure connection", "network connection"].contains(where: { value.contains($0) }) {
            return "Check your connection and try again."
        }
        if ["decoding", "cocoa error", "the operation couldn", "error domain", "data couldn", "json", "null"].contains(where: { value.contains($0) }) {
            return "Couldn’t load files"
        }
        return text
    }
}

struct ToastOverlay: ViewModifier {
    @Binding var message: String?
    @Environment(\.driveBottomOverlayInset) private var inset
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            ZStack {
                if let message {
                    HStack(spacing: 8) {
                        Glyph(symbol: .check, size: 17, tint: .green)
                        LocalizedText(message).font(.glam(.footnote, weight: .medium)).foregroundStyle(.white)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }.padding(.vertical, 12).padding(.horizontal, 20)
                        .background(Color(white: 0.14), in: Capsule())
                        .padding(.horizontal, 16).padding(.bottom, inset > 0 ? inset + 12 : 16)
                        .transition(.driveNotice)
                }
            }
            .driveAnimation(message != nil)
            .allowsHitTesting(false)
        }
        .task(id: message) {
            guard let message else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            UIAccessibility.post(notification: .announcement, argument: L10n.display(message))
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            self.message = nil
        }
    }
}

extension View {
    func driveFieldPrompt(_ title: String, isEmpty: Bool, shortTitle: String? = nil,
                          focus: @escaping () -> Void) -> some View {
        ZStack(alignment: .leading) {
            if isEmpty {
                ViewThatFits(in: .horizontal) {
                    if shortTitle != nil { LocalizedText(title).fixedSize() }
                    LocalizedText(shortTitle ?? title).fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(DriveStyle.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: focus)
                .accessibilityHidden(true)
            }
            self.accessibilityLabel(LocalizedStringKey(title))
        }
    }
}

struct FileNameField: View {
    let title: String
    @Binding var value: String
    var suffix = ""
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("", text: $value)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.done).focused($focused).onSubmit(submit)
                .driveFieldPrompt(title, isEmpty: value.isEmpty) { focused = true }
            if !suffix.isEmpty { Text(verbatim: suffix).foregroundStyle(DriveStyle.secondary) }
            if !value.isEmpty {
                IconButton(symbol: .close, label: "Clear", tint: DriveStyle.secondary, glyphSize: 12) {
                    value = ""
                    focused = true
                }
            }
        }.frame(minHeight: 48).padding(.leading, 12).padding(.trailing, 6)
        .background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(focused ? DriveStyle.accent : GlamoStyle.line) }
        .task { focused = true }
    }
}

func driveBytes(_ size: Int64) -> String {
    if size == 0 { return "0 B" }
    return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
}
