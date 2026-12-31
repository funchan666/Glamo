import SwiftUI

struct VideoSearchRequest: Identifiable {
    let id = UUID()
    let query: String
}

struct VideoSearchGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: "How to search", inset: false) { dismiss() }.padding(.bottom, 5)
            Text(verbatim: L10n.text("Paste an https:// share link to open its files.") + " " + L10n.text("Search by name across folders on this device and in your cloud drive."))
                .driveFont(16, relativeTo: .body).lineSpacing(3.5).foregroundStyle(DriveStyle.secondary)
                .fixedSize(horizontal: false, vertical: true).frame(minHeight: 91.5, alignment: .topLeading)
            Button { dismiss() } label: { LocalizedText("Search files") }
                .buttonStyle(DriveDialogButtonStyle(primary: true))
        }
        .padding(20).foregroundStyle(DriveStyle.ink)
    }
}
