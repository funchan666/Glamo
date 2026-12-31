import SwiftUI
import LinkPresentation
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation

enum VideoTool {
    case audio, speed, frame, studio
    var title: String {
        switch self {
        case .audio: return "Extract audio"
        case .speed: return "Change speed"
        case .frame: return "Crop & rotate"
        case .studio: return "Full editor"
        }
    }
    var detail: String {
        switch self {
        case .audio: return "Save the audio as an M4A file."
        case .speed: return "Slow down or speed up a video."
        case .frame: return "Crop to portrait, square or landscape."
        case .studio: return "Trim the clip, adjust its speed or change the frame."
        }
    }
    var editorTab: String {
        switch self {
        case .audio: return "Audio"
        case .speed: return "Speed"
        case .frame: return "Frame"
        case .studio: return "Trim"
        }
    }
}

struct VideoImportControls: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var photo: PhotosPickerItem?
    @State private var error: String?
    let onImport: (PracticeRecording) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { sources(fillsWidth: false) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) { sources(fillsWidth: true) }
            }
            .disabled(library.importingVideo || showFiles || showPhotos)
            if library.importingVideo { AccountLoadingIndicator(title: "Importing…") }
            if let error { ErrorNote(message: error) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie]) { result in
            switch result {
            case .success(let url): importVideo { try await library.importMovie(url) }
            case .failure(let failure): report(failure)
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photo, matching: .videos, photoLibrary: .shared())
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            importVideo { try await library.importPhoto(item) }
        }
    }

    @ViewBuilder private func sources(fillsWidth: Bool) -> some View {
        Button { error = nil; showFiles = true } label: {
            Label { LocalizedText("Import from Files") } icon: {
                Glyph(symbol: .folder, size: 17, tint: GlamoStyle.onAccent)
            }
        }.buttonStyle(GlamoActionStyle(fillsWidth: fillsWidth))
            .accessibilityIdentifier("video.importFiles")
        Button { error = nil; showPhotos = true } label: {
            Label { LocalizedText("Import from Photos") } icon: {
                Glyph(symbol: .feed, size: 17, tint: GlamoStyle.accent)
            }
        }.buttonStyle(GlamoActionStyle(primary: false, fillsWidth: fillsWidth))
            .accessibilityIdentifier("video.importPhotos")
    }

    private func importVideo(_ load: @escaping () async throws -> PracticeRecording) {
        guard library.beginVideoImport() else { return }
        error = nil
        Task {
            defer { library.finishVideoImport() }
            do {
                let movie = try await load()
                onImport(movie)
            }
            catch { report(error) }
        }
    }

    private func report(_ failure: Error) {
        let cocoa = failure as NSError
        guard !(failure is CancellationError),
              !(cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSUserCancelledError),
              !(cocoa.domain == NSURLErrorDomain && cocoa.code == NSURLErrorCancelled) else { return }
        error = DeviceSpaceFailure.description(for: failure)
    }
}

extension LibraryStore {
    func importPhoto(_ item: PhotosPickerItem, folderID: UUID? = nil) async throws -> PracticeRecording {
        guard let movie = try await item.loadTransferable(type: ImportedMovie.self) else {
            throw GlamoError.unsupportedMedia
        }
        defer { try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent()) }
        return try await importMovie(movie.url, folderID: folderID)
    }
}

struct EditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryStore
    var initialMovie: PracticeRecording? = nil
    var initialTool: VideoTool = .studio
    var exportOnly = false
    @StateObject private var departure = ExportDeparture()
    var body: some View {
        GeometryReader { container in
            VStack(spacing: 0) {
                if exportOnly {
                    AppNavigationHeader(title: departure.viewingExports ? "Exports" : "Export") {
                        if departure.viewingExports {
                            departure.viewingExports = false
                        } else if departure.reviewingFailure {
                            departure.reviewingFailure = false
                        } else if departure.choosingSource, initialMovie == nil {
                            departure.choosingSource = false
                        } else {
                            departure.request { dismiss() }
                        }
                    }
                        .disabled(library.importingVideo)
                } else {
                    SheetHeading(title: initialTool == .studio ? "Video editor" : initialTool.title, inset: false) {
                        departure.request { dismiss() }
                    }
                    .pageHorizontalMargins().padding(.vertical, 8)
                    .disabled(library.importingVideo)
                }
                EditorWorkspace(initialMovie: initialMovie, initialTool: initialTool, exportOnly: exportOnly)
            }
            .padding(.top, exportOnly ? DriveStyle.headerClearance(container) : 0)
            .padding(drivePaneMargins(in: container, includesHorizontalFold: true))
        }.glamoScreenBackground()
            .environmentObject(departure)
            .modifier(ExportDepartureProtection(departure: departure, additionalDismissalLock: library.importingVideo))
    }
}
private struct WorkspaceMargins: ViewModifier {
    let exportOnly: Bool
    func body(content: Content) -> some View {
        if exportOnly { content.padding(.horizontal, DriveStyle.pageInset) }
        else { content.pageHorizontalMargins() }
    }
}

struct EditorWorkspace: View {
    @EnvironmentObject private var commerce: CommerceStore
    @State private var showingExportMembership = false
    @EnvironmentObject private var departure: ExportDeparture
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    var initialMovie: PracticeRecording? = nil
    var initialTool: VideoTool = .studio
    var exportOnly = false
    @StateObject private var editor = VideoEditor()
    @State private var selected: PracticeRecording?
    @State private var completedExport: PracticeRecording?
    @State private var cancelledExportFormat: ExportFormat?
    @State private var exportFailure: ExportFailure?
    @State private var exportShareError: String?
    @State private var showingDeviceSpace = false
    @State private var exportSharePresentation: ExportSharePresentation?
    @State private var shareURL: SharedFile?
    @State private var tool = "Trim"
    @State private var audioOnly = false
    @State private var adjustingQuality = false
    @State private var exportTask: Task<Void, Never>?
    @State private var activeExport: ActiveExport?
    @State private var exportShareTask: Task<Void, Never>?
    @State private var openTask: Task<Void, Never>?
    @State private var didOpenInitialMovie = false
    private let tools = ["Trim", "Frame", "Speed", "Audio"]
    private static let exportCancelledMessage = "Export cancelled. Your original video is unchanged."

    private enum ExportScrollTarget: Hashable { case export, result }

    private enum ExportFormat: String {
        case mp4 = "MP4"
        case m4a = "M4A"
    }

    private struct ActiveExport {
        let format: ExportFormat
        var isFinishing = false
    }

    private struct ExportFailure {
        let format: ExportFormat
        let message: String
    }

    private struct ExportSharePresentation {
        let id: UUID
        var outcome: ShareSheet.Outcome? = nil
    }

    init(initialMovie: PracticeRecording? = nil, initialTool: VideoTool = .studio, exportOnly: Bool = false) {
        self.initialMovie = initialMovie
        self.initialTool = initialTool
        self.exportOnly = exportOnly
        _tool = State(initialValue: exportOnly ? "Export" : initialTool.editorTab)
    }
    var body: some View {
        GeometryReader { container in
            let short = container.size.height < 520
            let wide = container.size.width >= (short ? 660 : 820) && !typeSize.isAccessibilitySize
                && !driveHasReservedRegion(container)
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            let previewAspect: CGFloat = short ? 16.0 / 9.0 : 4.0 / 3.0
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let selected {
                            if exportOnly {
                                if showsExportResult {
                                    exportOutcome(selected).id(ExportScrollTarget.result)
                                } else {
                                    layout {
                                        ExportSourcePreview(editor: editor, title: selected.title, bytes: selected.byteCount,
                                                            interactive: !departure.running)
                                            .frame(maxWidth: wide ? 580 : .infinity)
                                        exportControls(selected).frame(maxWidth: wide ? 440 : .infinity)
                                    }
                                }
                            } else {
                                layout {
                                    previewPanel(selected, aspect: previewAspect)
                                        .frame(maxWidth: wide ? 580 : .infinity)
                                    editingPanel(selected)
                                        .frame(maxWidth: wide ? 440 : .infinity)
                                }
                            }
                        } else if exportOnly && initialMovie == nil && !departure.choosingSource {
                            DriveWorkspaceEmpty(artwork: "DriveExportArtwork", artworkWidth: 135, title: "Export video",
                                                message: "Choose a video on this device.") {
                                Button { departure.choosingSource = true } label: { LocalizedText("Choose video") }
                                    .buttonStyle(DrivePrimaryButtonStyle()).disabled(library.importingVideo)
                            }
                            .padding(.horizontal, DriveStyle.pageInset)
                        } else {
                            let exportHint = commerce.canExportMedia ? "MP4 and M4A export" : "Export is included with Plus."
                            GlamoEmptyState(title: "Choose a video", message: exportOnly ? exportHint : initialTool.detail,
                                            art: "DriveImportArtwork") {
                                VideoImportControls(onImport: choose)
                            }
                            let availableVideos = library.movies.filter { !$0.isAudio }
                            if !availableVideos.isEmpty {
                                SectionLabel(title: "Video files")
                                VStack(spacing: 0) {
                                    ForEach(availableVideos) { movie in
                                        if movie.id != availableVideos.first?.id {
                                            Divider().overlay(GlamoStyle.line).padding(.horizontal, 14)
                                        }
                                        Button { choose(movie) } label: {
                                            LocalMediaLabel(movie: movie)
                                                .padding(.horizontal, 14).padding(.vertical, 6)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(PressStyle())
                                        .disabled(library.importingVideo)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    .modifier(WorkspaceMargins(exportOnly: exportOnly)).padding(.top, exportOnly ? 0 : 12).padding(.bottom, 28)
                    .frame(maxWidth: wide && selected != nil ? 1060 : 680).frame(maxWidth: .infinity, alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: exportScrollTarget) { _, target in
                    if let target { scroll.scrollTo(target, anchor: target == .result ? .top : .center) }
                }
            }
        }.glamoScreenBackground()
            .onReceive(editor.preview.$error) { message in
                if let message { editor.error = "Preview could not play. \(message)" }
            }
            .sheet(item: $shareURL) { file in
                ShareSheet(items: [file.url], onCompletion: { [id = file.id, recordingID = file.recordingID] outcome in
                    guard exportSharePresentation?.id == id else { return }
                    if case .completed = outcome, let recordingID { library.recordSharedFile(recordingID) }
                    exportSharePresentation?.outcome = outcome
                })
            }
            .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(title: "Not enough space", message: "Free up space on your device to export this file.") }
            .fullScreenCover(isPresented: $showingExportMembership) { MembershipView(requiredBenefit: .mediaExport) }
            .task {
                guard !didOpenInitialMovie, selected == nil, let initialMovie else { return }
                didOpenInitialMovie = true
                choose(initialMovie)
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { editor.preview.pause() } }
            .onDisappear {
                editor.preview.pause()
                exportShareTask?.cancel()
            }
    }

    @ViewBuilder private func exportOutcome(_ movie: PracticeRecording) -> some View {
        if let file = completedExport {
            ExportOutcome(browsing: $departure.viewingExports, completed: true) { exportShareControls(file) }
        } else {
            ExportOutcome(browsing: .constant(false), reason: exportFailure?.message, retry: {
                export(audio: audioOnly, title: movie.title)
            }) { EmptyView() }
            .onAppear { departure.reviewingFailure = true }
            .onDisappear { departure.reviewingFailure = false }
            .onChange(of: departure.reviewingFailure) { _, reviewing in
                if !reviewing && !departure.running && completedExport == nil { clearExportFeedback() }
            }
        }
    }

    private func exportControls(_ movie: PracticeRecording) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let activeExport {
                ExportProgressPanel(format: activeExport.format.rawValue, progress: Double(editor.progress)) {
                    departure.request()
                }.id(ExportScrollTarget.export)
            } else {
                if let error = editor.error, error != Self.exportCancelledMessage { ErrorNote(message: error) }
                ExportFormatSelector(audio: $audioOnly) { export(audio: $0, title: movie.title) }
                    .disabled(previewOrExportDisabled || exportShareTask != nil)
                HStack {
                    changeVideoButton
                    Spacer(minLength: 4)
                    if !audioOnly {
                        Button { adjustingQuality.toggle() } label: { LocalizedText("Export quality") }
                            .buttonStyle(CompactActionStyle(embedded: true))
                    }
                }
                if !audioOnly && adjustingQuality { exportQuality }
            }
        }
    }

    private var previewOrExportDisabled: Bool {
        editor.isLoading || editor.isPreparingPreview || editor.duration <= 0
    }

    private var editingDisabled: Bool {
        departure.running || editor.isExporting || editor.isLoading || editor.isPreparingPreview
    }

    private var showsExportResult: Bool {
        !departure.running && (completedExport != nil || cancelledExportFormat != nil || exportFailure != nil)
    }

    private var exportScrollTarget: ExportScrollTarget? {
        guard selected != nil else { return nil }
        if departure.running { return .export }
        if showsExportResult, shareURL == nil { return .result }
        return nil
    }

    private func previewPanel(_ movie: PracticeRecording, aspect: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22)
        let title = Text(verbatim: completedExport?.displayName ?? movie.displayName)
            .font(.glam(.headline)).foregroundStyle(GlamoStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    title
                    changeVideoButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    title
                    changeVideoButton
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)

            GlamoStyle.paperMuted.overlay {
                VideoSurface(player: editor.preview.player, fill: false)
            }
            .aspectRatio(aspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        previewPlaybackControls
                        Spacer(minLength: 0)
                        applyPreviewButton
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        previewPlaybackControls
                        applyPreviewButton
                    }
                }
                if editor.isLoading || editor.isPreparingPreview {
                    HStack(spacing: 8) {
                        Image("GlamoLoadingMark").resizable().scaledToFit()
                            .frame(width: 26, height: 5).accessibilityHidden(true)
                        LocalizedText(editor.isPreparingPreview ? "Preparing preview…" : "Preparing your video…")
                            .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .clipShape(shape)
        .glamoGlass(in: shape, tint: GlamoStyle.paper, mediaBackdrop: true)
    }

    @ViewBuilder private var changeVideoButton: some View {
        if !departure.running, !editor.isExporting, !editor.isPreparingPreview {
            Button("Change video") {
                if exportOnly { departure.choosingSource = true }
                selected = nil
                openTask?.cancel()
                editor.close()
            }
            .buttonStyle(CompactActionStyle(embedded: true)).disabled(library.importingVideo || exportShareTask != nil)
        }
    }

    private var previewPlaybackControls: some View {
        HStack(spacing: 8) {
            PreviewButton(playback: editor.preview)
            DrivePlayerTimes(timeline: editor.preview.timeline, compact: true, fallbackDuration: editor.duration)
        }
    }

    @ViewBuilder private var applyPreviewButton: some View {
        if !exportOnly, !departure.running {
            Button("Preview changes") { Task { await editor.applyPreview() } }
                .buttonStyle(CompactActionStyle(embedded: true)).disabled(previewOrExportDisabled)
        }
    }

    private func editingPanel(_ movie: PracticeRecording) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if !exportOnly, initialTool == .studio { toolbar }
            if !exportOnly, tool != "Export" {
                controls.disabled(editingDisabled)
            }
            if let error = editor.error, error != exportFailure?.message,
               cancelledExportFormat == nil || error != Self.exportCancelledMessage {
                ErrorNote(message: error)
            }
            if showsExportResult {
                exportFeedback(movie).id(ExportScrollTarget.result)
            }
            exportPanel(movie).id(ExportScrollTarget.export)
        }
    }

    private var toolbar: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
                                                  : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tools, id: \.self) { name in
                        toolButton(name)
                    }
                }
            }
            toolButton("Export")
        }
        .padding(4)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 14), tint: GlamoStyle.surface)
    }

    private func toolButton(_ name: String) -> some View {
        let active = tool == name
        let export = name == "Export"
        return Button { tool = name } label: {
            LocalizedText(name)
                .font(.glam(.subheadline, weight: .semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: !export, vertical: true)
                .padding(.horizontal, 10).frame(minWidth: 44, minHeight: 44)
                .foregroundStyle(active ? GlamoStyle.onAccent : export ? GlamoStyle.accent : GlamoStyle.ink)
                .background(active ? GlamoStyle.accent : export ? GlamoStyle.paperMuted : .clear,
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func exportPanel(_ movie: PracticeRecording) -> some View {
        return VStack(alignment: .leading, spacing: 12) {
            SectionLabel(title: "Export").accessibilityAddTraits(.isHeader)
            if departure.confirming {
                EmptyView()
            } else if departure.running {
                exportProgress
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.paperMuted,
                                mediaBackdrop: true)
            } else {
                VStack(spacing: 8) {
                    if initialTool != .audio {
                        VStack(alignment: .leading, spacing: 0) {
                            exportOption(audio: false, title: movie.title)
                            if tool == "Export" { exportQuality }
                        }
                        .glamoGlass(in: RoundedRectangle(cornerRadius: 16), tint: GlamoStyle.paperMuted)
                    }
                    if initialTool == .studio || initialTool == .audio {
                        exportOption(audio: true, title: movie.title)
                            .glamoGlass(in: RoundedRectangle(cornerRadius: 16),
                                        tint: initialTool == .audio ? GlamoStyle.paperMuted : GlamoStyle.paper,
                                        interactive: !previewOrExportDisabled && exportShareTask == nil)
                    }
                }
            }
            ExportDestinationLabel()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var exportProgress: some View {
        let rawProgress = Double(editor.progress)
        let progress = rawProgress.isFinite ? min(1, max(0, rawProgress)) : 0
        let percentage = (progress * 100).rounded(.down) / 100
        let status = editor.isExporting ? "Exporting" : (activeExport?.isFinishing == true ? "Finishing export…" : "Preparing export…")
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                          : AnyLayout(HStackLayout(spacing: 12))

        return VStack(alignment: .leading, spacing: 12) {
            layout {
                VStack(alignment: .leading, spacing: 5) {
                    if let format = activeExport?.format {
                        Text(verbatim: format.rawValue == "MP4" ? "MP4 · " + editor.recipe.quality.rawValue : format.rawValue)
                            .font(.glam(.caption, weight: .semibold)).monospaced()
                            .foregroundStyle(GlamoStyle.accent)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(GlamoStyle.surface, in: Capsule())
                    }
                    LocalizedText(status)
                        .font(.glam(.headline))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if editor.isExporting {
                    Text(verbatim: percentage.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
                        .font(.glam(.title2, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(GlamoStyle.accent)
                } else {
                    ProgressView().tint(GlamoStyle.accent).accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)

            if editor.isExporting {
                DriveMeter(value: progress, thickness: 6)
            }
            Divider().overlay(GlamoStyle.line)
            ActionButton(title: "Cancel export", primary: false) { departure.request() }
        }
    }

    @ViewBuilder private func exportFeedback(_ movie: PracticeRecording) -> some View {
        if let completedExport {
            exportResultCard(completedExport)
        } else if let cancelledExportFormat {
            exportRecoveryCard(cancelledExportFormat, movie: movie, title: "Export cancelled")
        } else if let exportFailure {
            exportRecoveryCard(exportFailure.format, movie: movie, title: "Export failed",
                               reason: exportFailure.message)
        }
    }

    private func exportRecoveryCard(_ format: ExportFormat, movie: PracticeRecording, title: String,
                                    reason: String? = nil) -> some View {
        ExportResultStatusCard(title: title, file: movie, reason: reason) {
            Button { export(audio: format == .m4a, title: movie.title) } label: {
                LocalizedText("Export %@ again", format.rawValue)
            }
            .buttonStyle(GlamoActionStyle())
            .disabled(previewOrExportDisabled || exportShareTask != nil)
        }
    }

    private func exportResultCard(_ file: PracticeRecording) -> some View {
        ExportResultStatusCard(title: "Export complete", file: file, completed: true) {
            exportShareControls(file)
        }
    }

    @ViewBuilder private func exportShareControls(_ file: PracticeRecording) -> some View {
        if exportShareTask != nil {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).tint(GlamoStyle.accent)
                    .accessibilityHidden(true)
                LocalizedText("Preparing to share…")
                    .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 12))
        } else {
            let finishedPresentation = shareURL == nil ? exportSharePresentation : nil
            let cancelledAfterSaving: ShareSheet.Outcome? = cancelledExportFormat == nil ? nil : .cancelled
            let outcome = finishedPresentation?.outcome ?? cancelledAfterSaving
            if exportShareError != nil || finishedPresentation != nil || outcome != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let exportShareError {
                        exportIssue(title: "Share preparation failed", message: exportShareError)
                    } else if let outcome {
                        exportShareOutcomeDetails(outcome)
                    }
                    if library.movies.contains(where: { $0.id == file.id }) {
                        HStack(alignment: .top, spacing: 8) {
                            Glyph(symbol: .driveFolder, size: 16, tint: GlamoStyle.accent)
                            LocalizedText("Your exported file is still in your library.")
                                .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            let actionTitle = switch (exportShareError, outcome) {
            case (.some(_), _), (_, .some(.failed(_))): "Retry sharing"
            default: finishedPresentation == nil && outcome == nil ? "Share file" : "Share again"
            }
            Button {
                shareExport(file)
            } label: {
                Label { LocalizedText(actionTitle) } icon: {
                    Glyph(symbol: .driveShare, size: 17, tint: shareURL == nil ? DriveStyle.link : GlamoStyle.secondary)
                }
            }
            .buttonStyle(DriveDialogButtonStyle())
            .disabled(shareURL != nil)
        }
    }

    @ViewBuilder private func exportShareOutcomeDetails(_ outcome: ShareSheet.Outcome) -> some View {
        switch outcome {
        case .completed:
            LocalizedText("Share complete")
                .font(.glam(.headline)).foregroundStyle(GlamoStyle.accent)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .cancelled:
            LocalizedText("Share cancelled")
                .font(.glam(.headline)).foregroundStyle(GlamoStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .failed(let message):
            exportIssue(title: "Share failed", message: message)
        }
    }

    private func exportIssue(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            LocalizedText(title)
                .font(.glam(.headline)).foregroundStyle(GlamoStyle.danger)
                .accessibilityAddTraits(.isHeader)
            LocalizedText(message)
                .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.ink)
        }
        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }

    private var exportQuality: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(GlamoStyle.controlLine.opacity(0.24))
            LocalizedText("Export quality").font(.glam(.subheadline, weight: .semibold))
            FlowChoices(values: ExportQuality.allCases.map(\.rawValue), selected: editor.recipe.quality.rawValue) { value in
                editor.recipe.quality = ExportQuality(rawValue: value) ?? .full
            }
            LocalizedText("MP4 · Up to the selected resolution · 30 fps\nSmaller resolutions reduce export size. Source videos are never upscaled.")
                .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
        .disabled(editingDisabled)
    }

    private func exportOption(audio: Bool, title: String) -> some View {
        ExportFormatRow(audio: audio) { export(audio: audio, title: title) }
            .disabled(previewOrExportDisabled || exportShareTask != nil)
    }
    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch tool {
            case "Trim":
                trimControls
            case "Frame":
                LocalizedText("Crop & rotate").font(.glam(.title3, weight: .bold))
                FlowChoices(values: VideoFrame.allCases.map(\.rawValue), selected: editor.recipe.frame.rawValue) { value in editor.recipe.frame = VideoFrame(rawValue: value) ?? .original }
                ActionButton(title: "Rotate 90° · \((editor.recipe.quarterTurns % 4) * 90)°", primary: false) { editor.recipe.quarterTurns = (editor.recipe.quarterTurns + 1) % 4 }
                ActionButton(title: editor.recipe.mirrored ? "Mirror: On" : "Mirror: Off", primary: false) { editor.recipe.mirrored.toggle() }
                LocalizedText("Crop starts at the center. Tap Preview changes to check the result.").font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
            case "Speed":
                LocalizedText("Playback speed").font(.glam(.title3, weight: .bold))
                FlowChoices(values: ["0.5×", "0.75×", "1×", "1.5×", "2×"], selected: String(format: "%g×", editor.recipe.speed)) { value in editor.recipe.speed = Double(value.replacingOccurrences(of: "×", with: "")) ?? 1 }
            case "Audio":
                if initialTool == .audio {
                    LocalizedText("Choose a clip with sound to export its audio.")
                        .font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
                } else {
                    LocalizedText("Video sound").font(.glam(.title3, weight: .bold))
                    ActionButton(title: editor.recipe.muted ? "Audio: Muted" : "Audio: Original", primary: false) { editor.recipe.muted.toggle() }
                    LocalizedText("Audio extraction uses your trim and speed settings.").font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                }
            default:
                EmptyView()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.surface)
    }

    private var trimControls: some View {
        let heading = LocalizedText("Trim video").font(.glam(.title3, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
        let duration = LocalizedText("Final duration · %@",
                                     durationLabel((editor.recipe.end - editor.recipe.start) / editor.recipe.speed))
            .font(.glam(.footnote, weight: .semibold)).monospacedDigit()
            .foregroundStyle(GlamoStyle.accent)
            .fixedSize(horizontal: false, vertical: true)
        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    heading
                    Spacer(minLength: 0)
                    duration
                }
                VStack(alignment: .leading, spacing: 4) {
                    heading
                    duration
                }
            }
            if !editor.thumbnails.isEmpty { trimFilmstrip }

            VStack(spacing: 2) {
                trimControl("Start", label: "Trim start", value: Binding(
                    get: { editor.recipe.start },
                    set: {
                        editor.recipe.start = min($0, editor.recipe.end - 0.1)
                        editor.preview.seek($0)
                    }
                ))
                trimControl("End", label: "Trim end", value: Binding(
                    get: { editor.recipe.end },
                    set: { editor.recipe.end = max($0, editor.recipe.start + 0.1) }
                ))
            }
        }
    }

    private var trimFilmstrip: some View {
        GeometryReader { strip in
            let width = strip.size.width
            let frameWidth = width / CGFloat(max(1, editor.thumbnails.count))
            let duration = max(0.1, editor.duration)
            let start = width * CGFloat(min(1, max(0, editor.recipe.start / duration)))
            let end = width * CGFloat(min(1, max(0, editor.recipe.end / duration)))

            HStack(spacing: 0) {
                ForEach(Array(editor.thumbnails.enumerated()), id: \.offset) { _, image in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: frameWidth, height: strip.size.height)
                        .clipped()
                }
            }
            .overlay {
                HStack(spacing: 0) {
                    GlamoStyle.ink.opacity(0.58).frame(width: start)
                    Rectangle().strokeBorder(GlamoStyle.onAccent, lineWidth: 2)
                        .background(GlamoStyle.accent.opacity(0.16))
                        .frame(width: max(0, end - start))
                    GlamoStyle.ink.opacity(0.58).frame(width: width - end)
                }
            }
        }
        .frame(height: 62)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true).allowsHitTesting(false)
    }

    private func trimControl(_ title: String, label: String, value: Binding<Double>) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                LocalizedText(title).foregroundStyle(GlamoStyle.secondary)
                Spacer(minLength: 0)
                Text(verbatim: durationLabel(value.wrappedValue)).monospacedDigit()
                    .environment(\.layoutDirection, .leftToRight)
            }
            .font(.glam(.subheadline, weight: .semibold))
            GlamoScrubber(value: value, range: 0...max(0.1, editor.duration), label: label,
                          tint: GlamoStyle.accent, trackTint: GlamoStyle.controlLine.opacity(0.5))
        }
    }
    private func choose(_ movie: PracticeRecording) {
        openTask?.cancel()
        selected = movie
        if exportOnly { departure.choosingSource = false }
        clearExportFeedback()
        openTask = Task {
            guard !Task.isCancelled else { return }
            await editor.open(library.url(for: movie))
        }
    }
    private func export(audio: Bool, title: String) {
        guard exportTask == nil, exportShareTask == nil else { return }
        guard commerce.canExportMedia else { showingExportMembership = true; return }
        let folderID = selected?.folderID
        clearExportFeedback()
        let format: ExportFormat = audio ? .m4a : .mp4
        activeExport = ActiveExport(format: format)
        exportTask = Task {
            defer {
                if Task.isCancelled { cancelledExportFormat = format }
                exportTask = nil
                activeExport = nil
                departure.finish()
            }
            guard let output = await editor.export(audioOnly: audio) else {
                if !Task.isCancelled, editor.error != Self.exportCancelledMessage {
                    let message = editor.error ?? "Export could not finish. Your original video is unchanged."
                    exportFailure = ExportFailure(format: format, message: message)
                    showingDeviceSpace = message == DeviceSpaceFailure.message
                }
                return
            }
            if Task.isCancelled { try? FileManager.default.removeItem(at: output); return }
            activeExport?.isFinishing = true
            do {
                defer { try? FileManager.default.removeItem(at: output) }
                try commerce.requireMediaExport()
                let suffix = L10n.text(audio ? "Audio" : "Edit")
                let saved = try await library.importMovie(output, exported: true, title: "\(title) · \(suffix)",
                                                          folderID: folderID)
                if !Task.isCancelled { completedExport = saved }
                if !exportOnly { await presentExportShare(saved) }
            } catch is CancellationError { }
            catch {
                let message = DeviceSpaceFailure.description(for: error)
                showingDeviceSpace = message == DeviceSpaceFailure.message
                exportFailure = ExportFailure(format: format, message: showingDeviceSpace ? message
                    : "Couldn’t save the export to your library. \(message)")
            }
        }
        departure.begin { exportTask?.cancel(); editor.cancelExport() }
    }

    private func clearExportFeedback() {
        completedExport = nil
        cancelledExportFormat = nil
        exportFailure = nil
        exportShareError = nil
        exportSharePresentation = nil
    }

    private func shareExport(_ file: PracticeRecording) {
        guard exportTask == nil, exportShareTask == nil, shareURL == nil else { return }
        guard commerce.canExportMedia else { showingExportMembership = true; return }
        exportShareError = nil
        exportSharePresentation = nil
        cancelledExportFormat = nil
        exportShareTask = Task {
            defer { exportShareTask = nil }
            await presentExportShare(file)
        }
    }

    private func presentExportShare(_ file: PracticeRecording) async {
        do {
            let share = try await library.shareFile(for: file, commerce: commerce)
            if !Task.isCancelled {
                let sharedFile = SharedFile(url: share, recordingID: file.id)
                exportSharePresentation = ExportSharePresentation(id: sharedFile.id)
                shareURL = sharedFile
            }
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled {
                let message = DeviceSpaceFailure.description(for: error)
                exportShareError = message
                showingDeviceSpace = message == DeviceSpaceFailure.message
            }
        }
    }
}

struct LocalMediaLabel: View {
    let movie: PracticeRecording
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            LocalMediaThumbnail(movie: movie)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: movie.title).font(.glam(.subheadline, weight: .semibold))
                    .multilineTextAlignment(.leading)
                Text(verbatim: metadata)
                    .fixedSize(horizontal: false, vertical: true)
                .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
                .accessibilityElement(children: .combine)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
        }
        .foregroundStyle(GlamoStyle.ink)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var metadata: String {
        var parts = [movie.fileExtension.uppercased()]
        if let duration = movie.duration, duration > 0 { parts.append(durationLabel(duration)) }
        if let bytes = movie.byteCount { parts.append(driveBytes(bytes)) }
        parts.append(movie.date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

@MainActor
func makeVideoThumbnail(_ url: URL, edge: CGFloat) async -> UIImage? {
    let options: [String: Any]? = url.isFileURL ? nil : [
        AVURLAssetAllowsCellularAccessKey: false,
        AVURLAssetAllowsExpensiveNetworkAccessKey: false,
        AVURLAssetAllowsConstrainedNetworkAccessKey: false
    ]
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url, options: options))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: edge, height: edge)
    let frame = await withTaskCancellationHandler {
        try? await generator.image(at: .zero)
    } onCancel: {
        generator.cancelAllCGImageGeneration()
    }
    guard let frame, !Task.isCancelled else { return nil }
    return UIImage(cgImage: frame.image)
}

private struct LocalMediaThumbnail: View {
    @EnvironmentObject private var library: LibraryStore
    let movie: PracticeRecording
    @State private var image: UIImage?

    var body: some View {
        GlamoStyle.raised.overlay {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Glyph(symbol: movie.isAudio ? .sound : .feed, size: 19, tint: GlamoStyle.secondary)
            }
        }
        .frame(width: 68, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
        .task(id: movie.id) {
            image = nil
            guard !movie.isAudio else { return }
            image = await makeVideoThumbnail(library.url(for: movie), edge: 208)
        }
    }
}

struct PreviewButton: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        IconButton(symbol: playback.isPlaying ? .pause : .play,
                   label: playback.isPlaying ? "Pause preview" : "Play preview",
                   tint: GlamoStyle.onAccent) { playback.toggle() }
            .glamoGlass(in: Circle(), tint: DriveStyle.link, interactive: true, prominent: true)
    }
}
struct FlowChoices: View {
    let values: [String]
    let selected: String
    var action: (String) -> Void
    var body: some View {
        ChipFilter(values: values, selected: selected, select: action)
    }
}
struct SharedFile: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    var recordingID: UUID? = nil
}
struct ShareSheet: UIViewControllerRepresentable {
    enum Outcome: Sendable {
        case completed
        case cancelled
        case failed(String)
    }

    let items: [Any]
    var onCompletion: (@MainActor @Sendable (Outcome) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sources: [Any] = items.map { item -> Any in
            guard let url = item as? URL, url.isFileURL else { return item }
            return SharedMediaSource(url: url)
        }
        let controller = UIActivityViewController(activityItems: sources, applicationActivities: nil)
        if let onCompletion {
            controller.completionWithItemsHandler = { @Sendable _, completed, _, error in
                let outcome: Outcome
                if let error {
                    outcome = .failed(error.localizedDescription)
                } else {
                    outcome = completed ? .completed : .cancelled
                }
                Task { @MainActor in onCompletion(outcome) }
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

@MainActor
final class ExportDeparture: ObservableObject {
    @Published private(set) var running = false
    @Published var confirming = false
    @Published var choosingSource = false
    @Published var reviewingFailure = false
    @Published var viewingExports = false
    private var cancellation: (() -> Void)?
    private var afterCancellation: (() -> Void)?
    func begin(cancel: @escaping () -> Void) { running = true; cancellation = cancel }
    func finish() {
        running = false; cancellation = nil
        confirming = false; afterCancellation = nil
    }
    func request(_ close: @escaping () -> Void = {}) {
        guard running else { close(); return }
        afterCancellation = close; confirming = true
    }
    func keepWorking() { confirming = false; afterCancellation = nil }
    func stop() {
        let close = afterCancellation
        cancellation?()
        confirming = false; afterCancellation = nil
        close?()
    }
}

struct ExportDepartureProtection: ViewModifier {
    @ObservedObject var departure: ExportDeparture
    var additionalDismissalLock = false

    func body(content: Content) -> some View {
        content.interactiveDismissDisabled(departure.running || additionalDismissalLock)
            .allowsHitTesting(!departure.confirming)
            .accessibilityHidden(departure.confirming)
            .overlay {
                if departure.confirming {
                    StopExportConfirmDialog(resume: departure.keepWorking, stop: departure.stop)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape) { departure.keepWorking() }
                    .onAppear { UIAccessibility.post(notification: .screenChanged, argument: L10n.text("Cancel export?")) }
                }
            }
    }

}

struct ExportResultStatusCard<Actions: View>: View {
    let title: String
    var file: PracticeRecording? = nil
    var source: LessonClip? = nil
    var completed = false
    var reason: String? = nil
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Glyph(symbol: completed ? .check : reason == nil ? .close : .retry,
                      size: 24, tint: completed ? .green : reason == nil ? DriveStyle.secondary : GlamoStyle.danger)
                LocalizedText(title).font(.glam(.title3, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            HStack(spacing: 12) {
                Group {
                    if let file, !file.isAudio { DriveThumbnail(movie: file) }
                    else if let file { FileThumbnailOrIconView(name: file.displayName, hint: .music) }
                    else if let source { FileThumbnailOrIconView(name: source.title, url: source.coverURL, hint: .film) }
                }.frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: file?.displayName ?? source?.title ?? "")
                        .font(.glam(.subheadline, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let file {
                        let detail = [file.fileExtension.uppercased(), file.byteCount.map(driveBytes)].compactMap { $0 }
                        Text(verbatim: detail.joined(separator: " · ")).font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let reason {
                ErrorNote(message: UserFacingErrorMapper.clean(reason))
            } else if !completed {
                LocalizedText("Your original video will stay available.").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            }
            if completed { ExportDestinationLabel() }
            Divider()
            actions()
        }
        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.surface, mediaBackdrop: true)
    }
}

private struct ExportPreviewSurface: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        VideoSurface(player: playback.player, preferredGravity: playback.isPlaying ? .resizeAspect : .resizeAspectFill)
    }
}

struct ExportSourcePreview: View {
    @ObservedObject var editor: VideoEditor
    let title: String
    let bytes: Int64?
    var interactive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GlamoStyle.paperMuted
                .aspectRatio(1.5, contentMode: .fit)
                .overlay {
                    ExportPreviewSurface(playback: editor.preview)
                    if editor.isLoading || editor.isPreparingPreview {
                        AccountLoadingIndicator(title: "Preparing video…")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .bottomTrailing) {
                    if interactive && editor.duration > 0 {
                        PreviewButton(playback: editor.preview).padding(8)
                    }
                }
            Text(verbatim: title.driveTitle).driveFont(18, relativeTo: .headline, weight: .bold).frame(minHeight: 23)
                .fixedSize(horizontal: false, vertical: true)
            if let bytes, bytes > 0 {
                Text(verbatim: driveBytes(bytes)).driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary).frame(minHeight: 17)
            }
        }
    }
}

struct ExportFormatSelector: View {
    @Binding var audio: Bool
    let start: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LocalizedText("Format").driveFont(19.2, relativeTo: .headline, weight: .bold)
                .frame(minHeight: 24.5).padding(.top, 14).padding(.bottom, 12).accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                ForEach([false, true], id: \.self) { sound in
                    Button { audio = sound } label: {
                        Text(verbatim: sound ? "M4A" : "MP4")
                            .driveFont(15, relativeTo: .subheadline, weight: audio == sound ? .semibold : .regular)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(audio == sound ? DriveStyle.link : DriveStyle.secondary)
                            .background(audio == sound ? DriveStyle.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 14))
                            .contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityAddTraits(audio == sound ? .isSelected : [])
                }
            }.padding(2).background(.white, in: RoundedRectangle(cornerRadius: 16))
            LocalizedText(audio ? "Keep just the soundtrack as an M4A file." : "Export video and audio.")
                .driveFont(16, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary).frame(minHeight: 23)
            Button { start(audio) } label: { LocalizedText(audio ? "Export M4A" : "Export MP4") }
                .buttonStyle(DrivePrimaryButtonStyle())
        }
    }
}

struct ExportProgressPanel: View {
    let format: String
    let progress: Double
    let cancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            LocalizedText("Exporting %@", format)
                .driveFont(19.2, relativeTo: .headline, weight: .bold).frame(minHeight: 24.5)
            DriveMeter(value: progress, tint: DriveStyle.accent, thickness: 6)
                .padding(.top, 29).padding(.bottom, 12)
            Text(progress, format: .percent.precision(.fractionLength(0)))
                .driveFont(12.96, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                .frame(minHeight: 17.25).padding(.bottom, 10)
            Button(action: cancel) { LocalizedText("Cancel export") }
                .buttonStyle(DriveDialogButtonStyle())
        }.padding(.top, 14)
    }
}

struct ExportOutcome<Extra: View>: View {
    @Binding var browsing: Bool
    var completed = false
    var reason: String?
    var cloudSource = false
    var retry: (() -> Void)?
    @ViewBuilder let extra: () -> Extra
    @State private var options: DriveItem?
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        if browsing {
            LazyVStack(spacing: 12) {
                extra()
                ForEach(library.movies.filter(\.isExport)) { file in
                    Button { options = .file(file) } label: { LocalMediaLabel(movie: file) }
                        .buttonStyle(PressStyle())
                }
                if !library.movies.contains(where: \.isExport) {
                    ExportDestinationLabel()
                }
            }
            .driveDialog(item: $options) { DriveItemSheet(item: $0, pausePlayback: {}) }
        } else {
            DriveWorkspaceEmpty(artwork: completed ? "DriveAllClearArtwork" : "DriveExportArtwork",
                                artworkWidth: 135,
                                title: completed ? "Export complete" : reason == nil ? "Export cancelled" : "Export failed",
                                message: reason ?? (completed ? "Your file has been saved on this device." : "Your original file is unchanged."),
                                minimumMessageHeight: cloudSource && reason != nil ? 45.8 : 0) {
                if completed {
                    Button { browsing = true } label: { LocalizedText("View files") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                } else if let retry {
                    Button(action: retry) { LocalizedText("Try again") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }
            .padding(.horizontal, DriveStyle.pageInset)
        }
    }
}

struct ExportFormatRow: View {
    let audio: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 12))
        Button(action: action) {
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: audio ? "M4A" : "MP4").font(.glam(.headline))
                    LocalizedText(audio ? "Keep just the soundtrack as an M4A file." : "Save a standalone MP4 video copy.")
                        .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                LocalizedText("Export").font(.glam(.subheadline, weight: .semibold))
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .foregroundStyle(.white).background(DriveStyle.link, in: Capsule())
            }.multilineTextAlignment(.leading).padding(14).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

struct ExportDestinationLabel: View {
    var body: some View {
        Text(verbatim: ["Profile", "Transfers", "Exports"].map { L10n.text($0) }.joined(separator: " › "))
            .font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct StopExportConfirmDialog: View {
    let resume: () -> Void
    let stop: () -> Void
    var body: some View {
        DriveFloatingDialog(title: "Cancel export?", close: resume) {
            VStack(alignment: .leading, spacing: 10) {
                LocalizedText("The original file will be kept.").driveFont(16, relativeTo: .body).frame(minHeight: 23).foregroundStyle(DriveStyle.secondary)
                DriveDialogActions {
                    Button(action: resume) { LocalizedText("Continue") }
                        .buttonStyle(DriveDialogButtonStyle())
                    Button(action: stop) { LocalizedText("Stop export") }
                        .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }
        }
    }
}

private final class SharedMediaSource: NSObject, UIActivityItemSource {
    let url: URL
    init(url: URL) { self.url = url }
    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { url }
    func activityViewController(_ activityViewController: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? { url }
    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = url.lastPathComponent
        metadata.originalURL = url
        metadata.url = url
        return metadata
    }
}
