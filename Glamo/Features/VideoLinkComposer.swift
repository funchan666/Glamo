import SwiftUI

// Shared search presentation and help. The search field lives in DriveBrowser.
struct VideoSearchRequest: Identifiable {
    let id = UUID()
    let query: String
}

struct VideoSearchGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeading(title: "Search your files", inset: false) { dismiss() }
            FeatureRow(symbol: .search, title: "Search files", detail: "Enter a file or folder name to filter your library as you type.")
            FeatureRow(symbol: .link, title: "Copy the URL", detail: "Copy the file link from the share menu or address bar.")
            FeatureRow(symbol: .edit, title: "Paste it here", detail: "Paste the link or code, then tap Search.")
            FeatureRow(symbol: .driveFolder, title: "Choose files", detail: "Save files to open them in Files, or preview them here with Ecloud Plus.")
            ActionButton(title: "Got it") { dismiss() }
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
    }
}
