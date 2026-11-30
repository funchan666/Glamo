import SwiftUI
import UIKit

struct CloudFileDownloadView: View {
    let node: CloudDriveNode
    let owner: ServiceID
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var capacity: CloudSpaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var file: CloudExportCopy?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let file, api.session?.userId == owner, capacity.isLocked(node) == false {
                CloudDocumentExporter(file: file) { dismiss() }
            } else {
                CloudMediaStatus(title: node.name, loading: "Downloading…", error: error, retry: { attempt += 1 })
            }
        }
        .task(id: attempt) { await download() }
        .onChange(of: api.session?.userId) { _, current in if current != owner { dismiss() } }
        .onChange(of: capacity.isLocked(node)) { _, locked in if locked == true { dismiss() } }
    }

    private func download() async {
        guard let link = node.externalLinks?.nilIfBlank, !node.isFolder, file == nil else {
            if file == nil { error = "No download address is available for this file." }
            return
        }
        error = nil
        do {
            try await capacity.refresh(api: api, owner: owner)
            let current = try await api.ownedCloudNode(node, owner: owner)
            try capacity.requireUnlocked(current)
            let resource = try await api.sharedResource(link: link, owner: owner)
            guard let address = resource.fileURL else {
                throw GlamoError.service("No download address is available for this file.")
            }
            try capacity.requireUnlocked(current)
            let copy = try await CloudExportCopy.download(address, name: node.name)
            try Task.checkCancellation()
            guard api.session?.userId == owner else { throw GlamoError.unauthorized }
            try capacity.requireUnlocked(current)
            file = copy
        } catch {
            if !Task.isCancelled, api.session?.userId == owner { self.error = error.localizedDescription }
        }
    }
}

private final class CloudExportCopy: Sendable {
    let url: URL
    private let directory: URL

    private init(temporaryFile: URL, name: String, sourceName: String?) throws {
        let files = FileManager.default
        directory = files.temporaryDirectory.appendingPathComponent("EcloudDownload-" + UUID().uuidString, isDirectory: true)
        let reserved = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var component = name.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if component.isEmpty { component = "Ecloud" }
        while component.utf8.count > 200 { component.removeLast() }
        let sourceExtension = ((sourceName ?? "") as NSString).pathExtension
        if (component as NSString).pathExtension.isEmpty, !sourceExtension.isEmpty, sourceExtension.count <= 12,
           sourceExtension.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) {
            component += "." + sourceExtension
        }
        url = directory.appendingPathComponent(component, isDirectory: false)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do { try files.moveItem(at: temporaryFile, to: url) }
        catch { try? files.removeItem(at: directory); throw error }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func download(_ address: URL, name: String) async throws -> CloudExportCopy {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response) = try await session.download(from: address)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw GlamoError.service("Download failed")
        }
        let handle = try FileHandle(forReadingFrom: temp)
        let prefix = try handle.read(upToCount: 16) ?? Data()
        try handle.close()
        guard !prefix.starts(with: Data("#EXTM3U".utf8)),
              response.mimeType?.lowercased().contains("mpegurl") != true else {
            throw GlamoError.service("No download address is available for this file.")
        }
        return try CloudExportCopy(temporaryFile: temp, name: name, sourceName: response.suggestedFilename)
    }
}

private struct CloudDocumentExporter: UIViewControllerRepresentable {
    let file: CloudExportCopy
    let finish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish() }
    }
}
