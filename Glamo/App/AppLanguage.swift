import SwiftUI

/// Follows the system by default; explicit overrides never rebuild business stores.
enum AppLanguage: String, CaseIterable, Identifiable {
    case en, ko, ja, id, pt, ar, es
    // A new key migrates the former fixed-English default to Follow system once.
    static let preferenceKey = "glamo.language.selection"
    static let systemSelection = "system"
    static func systemLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard let first = preferredLanguages.first else { return .en }
        return from(Locale(identifier: first))
    }
    static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? systemSelection) ?? systemLanguage()
    }
    var id: String { rawValue }
    var nativeName: String {
        switch self {
        case .en: "English"
        case .ko: "한국어"
        case .ja: "日本語"
        case .id: "Bahasa Indonesia"
        case .pt: "Português"
        case .ar: "العربية"
        case .es: "Español"
        }
    }
    static func from(_ locale: Locale) -> AppLanguage {
        AppLanguage(rawValue: locale.language.languageCode?.identifier ?? "en") ?? .en
    }
    var locale: Locale { Locale(identifier: rawValue) }
    var direction: LayoutDirection { self == .ar ? .rightToLeft : .leftToRight }
}

enum L10n {
    private static let bundles: [AppLanguage: Bundle] = Dictionary(uniqueKeysWithValues:
        AppLanguage.allCases.compactMap { language -> (AppLanguage, Bundle)? in
            guard let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
                  let bundle = Bundle(path: path) else { return nil }
            return (language, bundle)
        })

    static func text(_ key: String, language: AppLanguage = .current) -> String {
        bundles[language]?.localizedString(forKey: key, value: key, table: "Localizable") ?? key
    }


    // Existing service/store contracts return String messages. Translate their known templates
    // at display time so a language switch also updates a visible error or quota message.
    private static let messagePatterns: [(String, NSRegularExpression)] = [
        "Error: %@",
        "Continue with %@",
        "%@, %@ per %@",
        "per %@",
        "Version %@",
        "%@ videos",
        "%@ views left today",
        "Exporting · %@%",
        "Final duration · %@",
        "Rotate 90° · %@°",
        "No ad is available right now. %@",
        "Purchase service is unavailable (%@).",
        "The service is unavailable (%@). Please try again.",
        "Purchase is pending confirmation. %@",
        "The ad finished, but its reward could not be saved. %@",
        "An ad could not be loaded. Please try again later. %@",
        "Preview could not play. %@",
        "Couldn’t save the export to your library. %@",

    ].compactMap { key -> (String, NSRegularExpression)? in
        let pattern = "\\A" + key.components(separatedBy: "%@")
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "(.+?)") + "\\z"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
        return (key, expression)
    }

    static func display(_ value: String, language: AppLanguage = .current, depth: Int = 0) -> String {
        let exact = text(value, language: language)
        guard exact == value, language != .en, depth < 3 else { return exact }
        let source = value as NSString
        for (key, expression) in messagePatterns {
            guard let match = expression.firstMatch(in: value, range: NSRange(location: 0, length: source.length)) else { continue }
            let arguments = (1..<match.numberOfRanges).map {
                display(source.substring(with: match.range(at: $0)), language: language, depth: depth + 1)
            }
            return format(key, arguments, language: language)
        }
        return value
    }

    /// Explicit arguments keep amounts, file names and server content out of translation lookup.
    static func format(_ key: String, _ arguments: [String], language: AppLanguage = .current) -> String {
        let template = text(key, language: language)
        let pattern = #"%(?:(\d+)\$)?@"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return template }
        let source = template as NSString
        var output = "", cursor = 0, nextArgument = 0
        for match in expression.matches(in: template, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let position = match.range(at: 1)
            let index = position.location == NSNotFound ? nextArgument : (Int(source.substring(with: position)) ?? 1) - 1
            output += arguments.indices.contains(index) ? arguments[index] : source.substring(with: match.range)
            nextArgument += 1
            cursor = NSMaxRange(match.range)
        }
        output += source.substring(from: cursor)
        return output
    }
}

/// Localizes owned copy at display time, including String-valued labels from existing models.
/// Use Text(verbatim:) for remote titles, user file names and monetary amounts.
struct LocalizedText: View {
    let key: String
    var arguments: [String] = []
    @Environment(\.locale) private var locale
    init(_ key: String, _ arguments: String...) { self.key = key; self.arguments = arguments }
    var body: some View {
        let language = AppLanguage.from(locale)
        Text(verbatim: arguments.isEmpty ? L10n.display(key, language: language) : L10n.format(key, arguments, language: language))
    }
}

struct LanguagePicker: View {
    @AppStorage(AppLanguage.preferenceKey) private var languageCode = AppLanguage.systemSelection

    var body: some View {
        VStack(spacing: 0) {
            option(AppLanguage.systemSelection) { LocalizedText("Follow system") }
            ForEach(AppLanguage.allCases) { language in
                Divider().overlay(GlamoStyle.line)
                option(language.rawValue) {
                    Text(verbatim: language.nativeName)
                        .environment(\.layoutDirection, language.direction)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .glamoCard()
        .foregroundStyle(GlamoStyle.ink)
    }

    private func option<Label: View>(_ code: String, @ViewBuilder label: () -> Label) -> some View {
        let selected = languageCode == code
        let name = label().font(.glam(.body, weight: .medium))
        let selection = LocalizedText("Selected").font(.glam(.caption, weight: .semibold))
            .foregroundStyle(DriveStyle.link)
        return Button { languageCode = code } label: {
            Group {
                if selected {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            name.fixedSize()
                            Spacer(minLength: 0)
                            selection.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            name
                            selection
                        }
                    }
                } else {
                    name
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(selected ? GlamoStyle.paperMuted.opacity(0.66) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("language.\(code)")
    }
}

struct LocalizedDateText: View {
    let date: Date
    @Environment(\.locale) private var locale
    var body: some View {
        Text(verbatim: date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
    }
}
