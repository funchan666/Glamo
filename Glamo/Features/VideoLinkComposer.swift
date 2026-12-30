import SwiftUI

struct VideoSearchRequest: Identifiable {
    let id = UUID()
    let query: String
}

struct VideoSearchGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Glyph(symbol: .help, size: 22, tint: DriveStyle.link).accessibilityHidden(true)
                LocalizedText("Search your files").font(.glam(.headline)).accessibilityAddTraits(.isHeader)
            }
            FeatureRow(symbol: .search, title: "Search files", detail: "Search by name across folders on this device and in your cloud drive.")
            FeatureRow(symbol: .link, title: "Copy the URL", detail: "Copy the file link from the share menu or address bar.")
            FeatureRow(symbol: .copy, title: "Paste it here", detail: "Paste an https:// share link to open its files.")
            FeatureRow(symbol: .driveFolder, title: "Choose files", detail: "Save files to open them in Files, or preview them here with Ecloud Plus.")
            ActionButton(title: "Got it") { dismiss() }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
    }
}
