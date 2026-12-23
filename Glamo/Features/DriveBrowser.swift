import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import AVFoundation

struct DriveBrowser: View {
    private enum ImportSource { case files, photos, newFolder, uploadFiles(ServiceID?), uploadPhotos(ServiceID?) }
    enum Surface {
        case files(search: () -> Void, profile: () -> Void)
        case search(focusRequest: Binding<Bool>, browse: () -> Void)
    }

    @Environment(\.driveBottomOverlayInset) private var bottomOverlayInset
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var inventory: CloudSpaceStore
    @EnvironmentObject private var safety: ShareSafety
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("drive.useGrid") private var useGrid = false
    @AppStorage("drive.sortByName") private var sortByName = false
    @AppStorage("drive.recentSearches") private var recentSearchData = Data()
    @SceneStorage("home.linkDraft") private var linkDraft = ""
    @State private var currentFolderID: UUID?
    @State private var query = ""
    @State private var showingMatches = false
    @Environment(\.incomingShareID) private var incomingShareID
    @State private var searchRequest: VideoSearchRequest?
    @State private var refocusAfterResults = false
    @State private var confirmingClearSearches = false
    @State private var searchError: String?
    @State private var needsSearchConnection = false
    @State private var showingSearchGuide = false
    @State private var showingAllVideos = false
    @State private var choosingImportSource = false
    @State private var uploadOnly = false
    @State private var importSource: ImportSource?
    @State private var picker = DriveMediaPicker()
    @State private var showNewFolder = false
    @State private var showsCloudFiles = true
    @State private var creatingCloudFolder = false
    @State private var cloudRefresh = 0
    @State private var options: DriveItem?
    @State private var usesVideoGrid = true
    @FocusState private var searchFocused: Bool
    let surface: Surface
    @Binding var isSearching: Bool
    let play: (PracticeRecording, [PracticeRecording]) -> Void
    let pausePlayback: () -> Void
    let showActivity: () -> Void
    let isActive: Bool
    var folderVisibility: (Bool) -> Void = { _ in }
    var usesVideoWindow = false
    var playVideos: (([PracticeRecording]) -> Void)? = nil
    var cloudRequest: Binding<Bool> = .constant(false)

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var prefersGrid: Bool { usesVideoWindow ? usesVideoGrid : useGrid }
    private var folder: VideoFolder? { library.folders.first { $0.id == currentFolderID } }
    private var recentSearches: [String] {
        (try? JSONDecoder().decode([String].self, from: recentSearchData)) ?? []
    }

    private var visibleFolders: [VideoFolder] {
        library.folders.filter { entry in
            searchTerm.isEmpty ? entry.parentID == currentFolderID : entry.name.localizedStandardContains(searchTerm)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var visibleFiles: [PracticeRecording] {
        library.movies.filter { movie in
            if !searchTerm.isEmpty { return movie.displayName.localizedStandardContains(searchTerm) }
            return movie.folderID == currentFolderID
        }.sorted { a, b in
            if sortByName {
                let order = a.displayName.localizedStandardCompare(b.displayName)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return a.date > b.date
        }
    }

    private var remoteFiles: [LessonClip] {
        library.favorites.filter { clip in
            if !searchTerm.isEmpty { return clip.title.localizedStandardContains(searchTerm) }
            return library.savedVideo(clip.id)?.folderID == currentFolderID
        }.sorted { a, b in
            if sortByName { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            return (library.savedVideo(a.id)?.addedAt ?? .distantPast) > (library.savedVideo(b.id)?.addedAt ?? .distantPast)
        }
    }
    private var packageCollections: [DriveCollection] {
        guard currentFolderID == nil || !searchTerm.isEmpty else { return [] }
        return (library.snapshot.packageCollections ?? []).filter {
            safety.allows($0) && (searchTerm.isEmpty || $0.title.localizedStandardContains(searchTerm))
        }
    }

    var body: some View {
        GeometryReader { container in
            let pane = drivePaneMargins(in: container, includesHorizontalFold: true)
            let paneWidth = max(0, container.size.width - pane.leading - pane.trailing)
            let paneHeight = max(0, container.size.height - pane.top - pane.bottom)
            let canUseGrid = paneWidth >= 300 && !typeSize.isAccessibilitySize && !driveHasReservedRegion(container)
            let folders = visibleFolders
            let movies = visibleFiles

            Group {
                switch surface {
                case .files(let search, let profile):
                    fileWorkspace(folders: folders, movies: movies, canUseGrid: canUseGrid,
                                  width: paneWidth, height: paneHeight, search: search, profile: profile)
                        .modifier(DriveUploadPresenter(picker: $picker))
                case .search(let focusRequest, let browse):
                    searchWorkspace(folders: folders, movies: movies, width: paneWidth,
                                    canUseGrid: canUseGrid, focusRequest: focusRequest, browse: browse)
                }
            }
            .padding(pane)
        }
        .driveScreenBackground()
        .onChange(of: searchFocused) { _, focused in
            isSearching = focused
            if focused { showingMatches = true }
        }
        .onChange(of: incomingShareID) { _, _ in
            leaveSearch()
            showingSearchGuide = false
            confirmingClearSearches = false
            refocusAfterResults = false
            searchRequest = nil
        }
        .onChange(of: query) { _, value in
            if case .search = surface { linkDraft = value }
            if searchFocused || searchTerm.isEmpty {
                searchError = nil
                needsSearchConnection = false
            }
        }
        .onChange(of: api.session == nil) { _, missing in
            if !missing { needsSearchConnection = false; searchError = nil }
            if missing && api.needsNewVisitor {
                leaveSearch()
                searchRequest = nil
                query = ""
                linkDraft = ""
            }
        }
        .onChange(of: cloudRequest.wrappedValue, initial: true) { _, requested in
            guard requested else { return }
            currentFolderID = nil
            showsCloudFiles = true
            cloudRequest.wrappedValue = false
        }
        .onChange(of: folder?.id, initial: true) { _, id in
            if id == nil { currentFolderID = nil }
            folderVisibility(id != nil)
        }
        .onDisappear { isSearching = false }
        .modifier(DriveImportPresenter(picker: $picker, folderID: folder?.id, isActive: isActive) {
            if addingInCloud { showsCloudFiles = false }
        })
        .driveDialog(isPresented: $choosingImportSource, onDismiss: presentImportPicker) { importSources }
        .driveDialog(isPresented: $showNewFolder) {
            DriveNameSheet(title: "New folder", startingName: "") { name in
                try library.createFolder(named: name, parentID: currentFolderID)
            }
        }
        .driveDialog(item: $options) { item in
            DriveItemSheet(item: item, pausePlayback: pausePlayback)
        }
        .fullScreenCover(item: $searchRequest, onDismiss: {
            defer { refocusAfterResults = false }
            if refocusAfterResults, isActive { searchFocused = true }
        }) { request in
            VideoSearchResultsView(search: request.query, returnToSearch: { clear in
                if clear {
                    query = ""
                    linkDraft = ""
                }
                refocusAfterResults = true
            }) { query, clip in
                library.record(link: query, title: clip.title)
            }
        }
        .driveDialog(isPresented: $confirmingClearSearches, onDismiss: {
            if isActive { searchFocused = true }
        }) {
            VStack(alignment: .leading, spacing: 16) {
                LocalizedText("Clear recent searches?").font(.glam(.headline))
                LocalizedText("This removes your searches from this device. Your files won’t change.")
                    .font(.glam(.subheadline)).foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                DriveDialogActions {
                    Button { confirmingClearSearches = false } label: { LocalizedText("Cancel") }
                        .buttonStyle(DriveDialogButtonStyle())
                    Button {
                        recentSearchData = Data()
                        confirmingClearSearches = false
                    } label: { LocalizedText("Clear") }
                    .buttonStyle(DriveDialogButtonStyle(destructive: true))
                }
            }.padding(20)
        }
        .driveDialog(isPresented: $showingSearchGuide, maxWidth: 460) { VideoSearchGuideSheet() }
    }

    private func searchWorkspace(folders: [VideoFolder], movies: [PracticeRecording],
                                 width: CGFloat, canUseGrid: Bool, focusRequest: Binding<Bool>,
                                 browse: @escaping () -> Void) -> some View {
        let hasItems = !folders.isEmpty || !movies.isEmpty || !remoteFiles.isEmpty || !packageCollections.isEmpty
        let hasHistory = !recentSearches.isEmpty
        let compact = verticalSizeClass == .compact

        return VStack(spacing: 0) {
            searchBar(compact: width < 360 || typeSize >= .xxLarge)
                .padding(.horizontal, DriveStyle.pageInset)
                .padding(.top, compact ? 4 : 16).padding(.bottom, 8)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                .background(DriveStyle.background, ignoresSafeAreaEdges: [.horizontal, .top])

            GeometryReader { contentSpace in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let searchError { ErrorNote(message: searchError) }
                        if needsSearchConnection, api.session == nil { ConnectionPanel() }
                        importStatus
                        if searchFocused && hasHistory && searchTerm.isEmpty {
                            recentSearchHistory
                                .keyboardInputRegion("drive-search-input")
                        }
                        if !searchFocused && folder == nil && (!showingMatches || searchTerm.isEmpty) {
                            HomeHistory(play: play, search: { searchFocused = true }, browse: browse)
                        } else if showingMatches && !searchTerm.isEmpty {
                            let owner = api.session?.userId
                            let matches = owner.map { inventory.matchingFiles(searchTerm, owner: $0) } ?? []
                            if let owner, !matches.isEmpty {
                                LocalizedText("Cloud drive").driveFont(17, relativeTo: .headline, weight: .semibold)
                                CloudDriveListing(owner: owner, parentID: nil, history: matches)
                                    .id(CloudDriveSearchScope(owner: owner, text: searchTerm))
                            }
                            if hasItems {
                                LocalizedText("On this device").driveFont(17, relativeTo: .headline, weight: .semibold)
                                itemList(folders: folders, movies: movies)
                            } else if matches.isEmpty, searchError == nil {
                                if inventory.isRefreshing {
                                    AccountLoadingIndicator(title: "Loading files…").frame(maxWidth: .infinity)
                                } else {
                                    DriveWorkspaceEmpty(artwork: "DriveSearchEmptyArtwork",
                                                        artworkWidth: min(width * 0.36, contentSpace.size.height * 0.34, 136),
                                                        title: "No matching files",
                                                        message: inventory.hasCurrentInventory
                                                            ? "Search by file name, link or code."
                                                            : "On this device") { EmptyView() }
                                        .frame(minHeight: max(0, contentSpace.size.height - 36 - bottomOverlayInset))
                                }
                            }
                        } else if let folder {
                            filesFolderHeader(folder)
                            if hasItems {
                                fileListToolbar(canUseGrid: canUseGrid)
                                itemList(folders: folders, movies: movies)
                            } else {
                                emptyOpenedFolder
                            }
                        } else if !hasHistory {
                            DriveWorkspaceEmpty(artwork: "DriveSearchEmptyArtwork",
                                                artworkWidth: min(width * 0.36, contentSpace.size.height * 0.34, 136),
                                                title: "No recent searches",
                                                message: "Search by file name, link or code.") { EmptyView() }
                                .frame(minHeight: max(0, contentSpace.size.height - 36 - bottomOverlayInset))
                        }
                    }
                    .padding(.horizontal, DriveStyle.pageInset)
                    .padding(.top, compact ? 4 : 12).padding(.bottom, 24 + bottomOverlayInset)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .onAppear { query = linkDraft }
        .task(id: isActive && focusRequest.wrappedValue) {
            guard isActive, focusRequest.wrappedValue, !Task.isCancelled else { return }
            focusRequest.wrappedValue = false
            searchFocused = true
        }
        .dismissKeyboardOnOutsideTap($searchFocused, scope: "drive-search-input")
        .accessibilityAction(.escape) { leaveSearch() }
    }

    private func fileWorkspace(folders: [VideoFolder], movies: [PracticeRecording], canUseGrid: Bool,
                               width: CGFloat, height: CGFloat, search: @escaping () -> Void,
                               profile: @escaping () -> Void) -> some View {
        let hasItems = !folders.isEmpty || !movies.isEmpty || !remoteFiles.isEmpty || !packageCollections.isEmpty
        let videos = movies.filter { !$0.isAudio }
        return VStack(spacing: 0) {
            Group {
                if let folder {
                    filesFolderHeader(folder)
                } else {
                    DriveWorkspaceHeader(title: "All Files") {
                        DriveHeaderToolGroup {
                            IconButton(symbol: .search, label: "Search files and folders", tint: DriveStyle.ink, action: search)
                            addFilesButton()
                        }
                        DriveProfileButton(action: profile)
                    }
                }
            }
            .padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if folder == nil { storageSelector }
                    importStatus
                    if folder == nil && showsCloudFiles {
                        if let owner = api.session?.userId {
                            CloudDriveListing(owner: owner, parentID: 0, refresh: cloudRefresh, canUseGrid: canUseGrid,
                                              emptyAction: canAddFiles ? { openImportSources(uploadOnly: true) } : nil,
                                              browseDevice: { showsCloudFiles = false })
                                .id(owner)
                                .driveDialog(isPresented: $creatingCloudFolder) {
                                    CloudDriveEditor(owner: owner, parentID: 0, node: nil)
                                }
                        } else {
                            ConnectionPanel(forCloudDrive: true, browseDevice: { showsCloudFiles = false })
                        }
                    } else if hasItems {
                        fileListToolbar(canUseGrid: canUseGrid, videos: videos).padding(.top, 4)
                        if prefersGrid && canUseGrid {
                            if !folders.isEmpty { folderShelf(folders, tile: true) }
                            if !movies.isEmpty { videoFiles(movies, canUseGrid: canUseGrid) }
                            if !remoteFiles.isEmpty { DriveRemoteVideoRows(clips: remoteFiles, rowInset: 6) }
                            if !packageCollections.isEmpty { DriveCollectionRows(collections: packageCollections) }
                        } else {
                            itemList(folders: folders, movies: movies)
                        }
                    } else if folder != nil {
                        emptyOpenedFolder.frame(minHeight: max(0, height - 194 - bottomOverlayInset))
                    } else {
                        DriveWorkspaceEmpty(artwork: "DriveShelf", artworkWidth: min(width * 0.42, height * 0.34, 164),
                                            title: "No files yet", message: "Add your first file to keep everything in one place.") {
                            DriveImportActions(picker: $picker)
                                .disabled(!canAddFiles)
                        }
                        .frame(minHeight: max(0, height - 148 - bottomOverlayInset))
                    }
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 24 + bottomOverlayInset)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .refreshable {
                cloudRefresh &+= 1
                if let owner = api.session?.userId {
                    if folder == nil && showsCloudFiles {
                        try? await inventory.refreshPlanAndUsage(commerce: commerce, owner: owner)
                    } else {
                        await commerce.refresh()
                    }
                    if let release = commerce.release { await library.refreshPackageCollections(release.lcList?.us ?? [], api: api) }
                }
            }
        }
    }

    private var storageSelector: some View {
        HStack(spacing: 4) {
            storageButton("Cloud drive", cloud: true)
            storageButton("On this device", cloud: false)
        }
        .padding(3)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 19))
        .padding(.bottom, 4)
    }

    private func storageButton(_ title: String, cloud: Bool) -> some View {
        let selected = showsCloudFiles == cloud
        return Button { showsCloudFiles = cloud } label: {
            LocalizedText(title)
                .driveFont(15, relativeTo: .subheadline, weight: selected ? .semibold : .regular)
                .foregroundStyle(selected ? DriveStyle.link : DriveStyle.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? DriveStyle.accent.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func filesFolderHeader(_ folder: VideoFolder) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                IconButton(symbol: .back, label: "Parent folder", tint: DriveStyle.ink, glass: true, glyphSize: 13) {
                    openParent(of: folder)
                }
                DriveInlineTitle(text: folder.name)
                    .driveFont(20, relativeTo: .headline, weight: .medium)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                IconButton(symbol: .driveMore, label: "Folder options", tint: DriveStyle.ink, glass: true, glyphSize: 15) {
                    options = .folder(folder)
                }
            }
            if library.folderPath(to: folder.id).count > 1 {
                folderBreadcrumb(folder)
            }
        }
    }

    private func itemList(folders: [VideoFolder], movies: [PracticeRecording]) -> some View {
        let localItems = folders.map(DriveItem.folder) + movies.map(DriveItem.file)
        let savedItems = remoteFiles
        let collections = packageCollections
        return VStack(spacing: 0) {
            if !localItems.isEmpty {
                DriveGroupedRows(items: localItems) { item in
                    switch item {
                    case .folder(let folder): folderCell(folder, tile: false)
                    case .file(let movie): fileCell(movie, queue: movies, tile: false)
                    }
                }
            }
            if !savedItems.isEmpty {
                if !localItems.isEmpty { DriveRowSeparator() }
                DriveRemoteVideoRows(clips: savedItems, rowInset: 6)
            }
            if !collections.isEmpty {
                if !localItems.isEmpty || !savedItems.isEmpty { DriveRowSeparator() }
                DriveCollectionRows(collections: collections)
            }
        }
    }

    private func fileListToolbar(canUseGrid: Bool, includesLibraryActions: Bool = false,
                                 videos: [PracticeRecording]? = nil) -> some View {
        let controls = HStack(spacing: 4) {
            if folder != nil || includesLibraryActions { addFilesButton(glass: true) }
            if includesLibraryActions { newFolderButton }
            if canUseGrid {
                IconButton(symbol: prefersGrid ? .driveList : .driveGrid,
                           label: prefersGrid ? "List view" : "Grid view", tint: DriveStyle.secondary,
                           glass: true, glyphSize: 17) {
                    if usesVideoWindow { usesVideoGrid.toggle() }
                    else { useGrid.toggle() }
                }
            }
            if let videos, let playVideos {
                Button {
                    if !usesVideoWindow { usesVideoGrid = true }
                    playVideos(videos)
                } label: {
                    Glyph(symbol: .play, size: 17, tint: videos.isEmpty ? DriveStyle.secondary : DriveStyle.link)
                        .frame(width: 44, height: 44)
                        .glamoGlass(in: Circle(), tint: usesVideoWindow ? GlamoStyle.paperMuted : .white,
                                    interactive: !videos.isEmpty)
                        .contentShape(Circle())
                }
                .buttonStyle(PressStyle())
                .disabled(videos.isEmpty)
                .accessibilityLabel("Play all")
                .accessibilityHint(videos.isEmpty ? Text("No videos in this folder") : Text(""))
                .accessibilityAddTraits(usesVideoWindow ? .isSelected : [])
                .accessibilityIdentifier("drive.playVideos")
            }
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                compactSortButton.fixedSize()
                Spacer(minLength: 0)
                controls.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                compactSortButton
                controls.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var compactSortButton: some View {
        let order = sortByName ? "Name A–Z" : "Newest first"
        return Button { sortByName.toggle() } label: {
            HStack(spacing: 6) {
                LocalizedText(order)
                    .driveFont(20, relativeTo: .subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Glyph(symbol: .back, size: 9, tint: DriveStyle.secondary)
                    .rotationEffect(.degrees(layoutDirection == .leftToRight ? -90 : 90))
            }
            .foregroundStyle(DriveStyle.secondary)
            .padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .glamoGlass(in: Capsule(), tint: GlamoStyle.surface, interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Sort by")
        .accessibilityValue(Text(LocalizedStringKey(order)))
        .accessibilityHint("Change file sort order")
    }

    @ViewBuilder
    private var importStatus: some View {
        if library.importingVideo || library.fileImport?.failures.isEmpty == false {
            Button {
                searchFocused = false
                showActivity()
            } label: {
                HStack(spacing: 8) {
                    Glyph(symbol: .driveActivity, size: 16, tint: GlamoStyle.accent)
                    LocalizedText(library.importingVideo ? "Importing…" : "View import results")
                        .font(.glam(.subheadline, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Glyph(symbol: .back, size: 12, tint: GlamoStyle.accent)
                        .rotationEffect(.degrees(180))
                }.padding(.horizontal, 12).frame(minHeight: 44)
                    .glamoCard(radius: 12, fill: GlamoStyle.paper).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
        }
    }

    private func openParent(of folder: VideoFolder) {
        currentFolderID = folder.parentID
        query = ""
        searchFocused = false
    }

    private func folderBreadcrumb(_ folder: VideoFolder) -> some View {
        let path = library.folderPath(to: folder.id)
        return ScrollView(.horizontal) {
            HStack(spacing: 7) {
                LocalizedText("Files")
                ForEach(path) { component in
                    Glyph(symbol: .back, size: 9, tint: GlamoStyle.secondary)
                        .rotationEffect(.degrees(180))
                    Text(verbatim: component.name)
                        .foregroundStyle(component.id == folder.id ? GlamoStyle.accent : GlamoStyle.secondary)
                }
            }
            .font(.glam(.footnote, weight: .medium)).foregroundStyle(GlamoStyle.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 12), tint: GlamoStyle.paper)
    }

    private var canAddFiles: Bool {
        !library.importingVideo && !picker.isPresented && !choosingImportSource && importSource == nil
    }

    private func openImportSources(uploadOnly: Bool = false) {
        guard canAddFiles else { return }
        searchFocused = false
        self.uploadOnly = uploadOnly
        choosingImportSource = true
    }

    private func addFilesButton(glass: Bool = false) -> some View {
        IconButton(symbol: .driveAdd, label: "Add files", tint: DriveStyle.ink, glass: glass,
                   action: { openImportSources() })
            .disabled(!canAddFiles)
            .accessibilityIdentifier("drive.import")
    }

    private var importButton: some View {
        Button(action: { openImportSources() }) {
            HStack(spacing: 7) {
                Glyph(symbol: .driveAdd, size: 15, tint: GlamoStyle.onAccent)
                LocalizedText(library.importingVideo ? "Importing…" : "Import files")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(DriveDialogButtonStyle(primary: true))
        .disabled(!canAddFiles)
        .accessibilityIdentifier("drive.import")
    }

    private var importSources: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetHeading(title: uploadOnly ? "Upload to Ecloud" : addingInCloud ? "Add files" : "Add to device",
                         inset: false) { choosingImportSource = false }
            if addingInCloud {
                if !uploadOnly {
                    LocalizedText("Cloud drive").driveFont(14, relativeTo: .subheadline)
                }
                importSourceButton(.uploadPhotos(api.session?.userId), title: "Upload from Photos",
                                   detail: "Choose photos or videos.", glyph: .photo, tint: GlamoStyle.paper)
                    .disabled(api.session == nil)
                    .accessibilityIdentifier("cloud.uploadPhotos")
                importSourceButton(.uploadFiles(api.session?.userId), title: "Upload from Files",
                                   detail: "Choose files to upload to your cloud drive.", glyph: .driveFolder, tint: GlamoStyle.paper)
                    .disabled(api.session == nil)
                    .accessibilityIdentifier("cloud.uploadFiles")
            }
            if addingInCloud && !uploadOnly { newFolderAction }
            if !uploadOnly && !addingInCloud {
                importSourceButton(.files, title: "Import from Files", detail: "Choose one or more files.",
                                   glyph: .driveFolder, tint: GlamoStyle.paper)
                    .accessibilityIdentifier("video.importFiles")
                importSourceButton(.photos, title: "Import from Photos", detail: "Choose a file from Photos.",
                                   glyph: .photo, tint: GlamoStyle.paper)
                    .accessibilityIdentifier("video.importPhotos")
            }
            if case .files = surface, !addingInCloud, !uploadOnly {
                Divider().overlay(DriveStyle.separator)
                newFolderAction
            }
        }.padding(16).foregroundStyle(DriveStyle.ink)
    }

    private var newFolderAction: some View {
        Button { chooseImportSource(.newFolder) } label: {
            HStack(spacing: 12) {
                Glyph(symbol: .driveAdd, size: 20, tint: DriveStyle.accent).frame(width: 42)
                LocalizedText("New folder").driveFont(16, relativeTo: .subheadline)
                Spacer(minLength: 0)
                Glyph(symbol: .back, size: 12, tint: DriveStyle.link).rotationEffect(.degrees(180))
            }.padding(.horizontal, 12).frame(minHeight: 60)
                .glamoGlass(in: RoundedRectangle(cornerRadius: 18), tint: GlamoStyle.paper, interactive: true, mediaBackdrop: true)
                .contentShape(Rectangle())
        }.buttonStyle(PressStyle()).disabled(addingInCloud && api.session == nil)
    }

    private var addingInCloud: Bool {
        if case .files = surface { return showsCloudFiles && currentFolderID == nil }
        return false
    }

    private func importSourceButton(_ source: ImportSource, title: String, detail: String,
                                    glyph: GlamoGlyph, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18)
        return Button { chooseImportSource(source) } label: {
            HStack(spacing: 12) {
                Glyph(symbol: glyph, size: 22, tint: GlamoStyle.accent)
                    .frame(width: 42, height: 42)
                    .background(GlamoStyle.paper, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    LocalizedText(title)
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.ink)
                    LocalizedText(detail)
                        .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Glyph(symbol: .back, size: 12, tint: GlamoStyle.accent)
                    .rotationEffect(.degrees(180))
            }
            .padding(12)
            .frame(minHeight: 68)
            .glamoGlass(in: shape, tint: tint, interactive: true, mediaBackdrop: true)
            .contentShape(shape)
        }
        .buttonStyle(PressStyle())
    }

    private func chooseImportSource(_ source: ImportSource) {
        guard choosingImportSource, importSource == nil else { return }
        importSource = source
        choosingImportSource = false
    }

    private func presentImportPicker() {
        let source = importSource
        importSource = nil
        guard isActive, canAddFiles else { return }
        switch source {
        case .uploadFiles(let owner):
            guard let owner, owner == api.session?.userId else { return }
            picker.openUpload(owner: owner, photos: false)
        case .uploadPhotos(let owner):
            guard let owner, owner == api.session?.userId else { return }
            picker.openUpload(owner: owner, photos: true)
        case .files:
            picker.openFiles()
        case .photos:
            picker.openPhotos()
        case .newFolder:
            if addingInCloud { creatingCloudFolder = true } else { showNewFolder = true }
        case nil: break
        }
    }

    private func searchBar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if searchFocused || (showingMatches && !searchTerm.isEmpty) {
                    IconButton(symbol: .back, label: "Back", glass: true, glyphSize: 13, action: leaveSearch)
                }
                searchField(compact: compact)
                if !compact, !searchTerm.isEmpty {
                    IconButton(symbol: .search, label: "Search files", tint: .white, glyphSize: 17,
                               action: submitSearch)
                        .glamoGlass(in: Circle(), tint: DriveStyle.link, interactive: canSubmitSearch, prominent: true)
                        .disabled(!canSubmitSearch)
                        .accessibilityIdentifier("drive.search.submit")
                }
            }
            if compact, !searchTerm.isEmpty {
                ActionButton(title: "Search files", action: submitSearch)
                    .disabled(!canSubmitSearch)
                    .accessibilityIdentifier("drive.search.submit")
            }
            if searchTerm.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        searchPasteButton.fixedSize()
                        Spacer(minLength: 8)
                        searchHelpButton.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) { searchPasteButton; searchHelpButton }
                }
            }
        }
        .keyboardInputRegion("drive-search-input")
    }

    private func searchField(compact: Bool) -> some View {
        let shape = Capsule()
        return HStack(spacing: 9) {
            Glyph(symbol: .search, size: 17, tint: DriveStyle.ink)
                .padding(.leading, 13)
            TextField("", text: $query)
                .focused($searchFocused)
                .submitLabel(.search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit(submitSearch)
                .driveFieldPrompt(compact ? "Search" : "Search files, links or codes",
                                  isEmpty: query.isEmpty, shortTitle: compact ? nil : "Search") {
                    searchFocused = true
                }
                .driveFont(15, relativeTo: .subheadline)
                .frame(minHeight: 44)
                .accessibilityLabel("Search files, links or codes")
            if !query.isEmpty {
                IconButton(symbol: .close, label: "Clear search", tint: DriveStyle.secondary, glyphSize: 12) {
                    query = ""
                    searchFocused = true
                }
            }
        }
        .padding(.trailing, 6)
        .frame(minHeight: 46)
        .glamoGlass(in: shape, tint: .white)
        .overlay {
            shape.strokeBorder(searchFocused ? DriveStyle.accent : .white.opacity(0.65))
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("drive.search")
    }

    private var searchPasteButton: some View {
        Button(action: pasteSearch) {
            LocalizedText("Paste").font(.glam(.footnote, weight: .semibold))
                .foregroundStyle(DriveStyle.link).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).frame(minWidth: 44, minHeight: 36)
                .glamoGlass(in: Capsule(), tint: GlamoStyle.surface, interactive: !library.importingVideo)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).disabled(library.importingVideo)
        .accessibilityIdentifier("home.pasteLink")
    }

    private var searchHelpButton: some View {
        Button { showingSearchGuide = true } label: {
            LocalizedText("How to search").font(.glam(.footnote, weight: .medium))
                .foregroundStyle(DriveStyle.link).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityIdentifier("home.linkHelp")
    }

    private var canSubmitSearch: Bool { !searchTerm.isEmpty && searchRequest == nil && !library.importingVideo }

    private func leaveSearch() {
        searchFocused = false
        showingMatches = false
        searchError = nil
        needsSearchConnection = false
    }

    private func pasteSearch() {
        guard let text = UIPasteboard.general.string, text.nilIfBlank != nil else {
            searchError = "Copy a link, then try pasting again."
            return
        }
        query = text
        searchFocused = true
    }

    private func submitSearch() {
        guard let text = query.nilIfBlank, canSubmitSearch else { return }
        searchFocused = false
        showingMatches = false
        rememberSearch()
        guard api.session != nil else {
            needsSearchConnection = true
            searchError = "Connect to Ecloud, then search again."
            return
        }
        searchError = nil
        needsSearchConnection = false
        pausePlayback()
        searchRequest = VideoSearchRequest(query: text)
    }

    private var recentSearchHistory: some View {
        let searches = recentSearches
        let heading = LocalizedText("Recent searches").driveFont(17, relativeTo: .headline, weight: .semibold)
            .foregroundStyle(DriveStyle.ink).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
        let clear = Button {
            searchFocused = false
            confirmingClearSearches = true
        } label: {
            LocalizedText("Clear")
                .driveFont(14, relativeTo: .footnote, weight: .medium)
                .foregroundStyle(GlamoStyle.danger)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Clear recent searches")

        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    clear.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    clear.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)

            ForEach(searches, id: \.self) { term in
                DriveRowSeparator(leading: term == searches.first ? 16 : 58)
                HStack(spacing: 4) {
                    Button {
                        query = term
                        submitSearch()
                    } label: {
                        HStack(spacing: 10) {
                            Glyph(symbol: .driveRecent, size: 17, tint: DriveStyle.link)
                                .frame(width: 32, height: 32)
                                .background(GlamoStyle.paperMuted, in: RoundedRectangle(cornerRadius: 9))
                            Text(verbatim: term).driveFont(16, relativeTo: .subheadline, weight: .medium)
                                .foregroundStyle(DriveStyle.ink)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 6)
                        .frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                    IconButton(symbol: .close, label: "Remove search", tint: DriveStyle.secondary, glyphSize: 12) {
                        if let encoded = try? JSONEncoder().encode(recentSearches.filter { $0 != term }) {
                            recentSearchData = encoded
                        }
                    }
                    .accessibilityValue(Text(verbatim: term))
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
            }
        }
        .padding(.bottom, 4)
    }

    private func rememberSearch() {
        let term = query
        guard term.nilIfBlank != nil else { return }
        let others = recentSearches.filter { $0.compare(term, options: .literal) != .orderedSame }
        let history = Array(([term] + others).prefix(20))
        if let encoded = try? JSONEncoder().encode(history) {
            recentSearchData = encoded
        }
    }

    private func filesHeading(_ count: Int) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                                                 : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            LocalizedText("Video files").font(.glam(.headline)).accessibilityAddTraits(.isHeader)
            LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted(.number.locale(locale)))
                .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
        }
    }

    private func folderShelf(_ entries: [VideoFolder], tile: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "\(L10n.text("Folders")) (\(entries.count))")
                .font(.glam(.headline)).accessibilityAddTraits(.isHeader)
            if tile {
                LazyVGrid(columns: DriveStyle.fileColumns, alignment: .leading, spacing: 12) {
                    ForEach(entries) { folderCell($0, tile: true) }
                }
            } else {
                DriveGroupedRows(items: entries) { folderCell($0, tile: false) }
            }
        }
    }

    private func folderCell(_ entry: VideoFolder, tile: Bool) -> some View {
        let coverHeight: CGFloat = tile ? 56 : 44
        let layout = tile ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                          : AnyLayout(HStackLayout(spacing: 10))
        let open = Button {
            rememberSearch()
            currentFolderID = entry.id
            query = ""
            searchFocused = false
        } label: {
            layout {
                DriveFolderCover(url: library.folderCoverURL(entry.id))
                    .frame(width: tile ? 64 : 44, height: coverHeight)
                    .frame(maxWidth: tile ? .infinity : nil, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: entry.name)
                        .driveFont(15, relativeTo: .subheadline, weight: .medium)
                        .foregroundStyle(DriveStyle.ink).multilineTextAlignment(.leading)
                        .lineLimit((tile ? 2 : 1)...)
                        .fixedSize(horizontal: false, vertical: true)
                    let count = library.directItemCount(in: entry)
                    LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted())
                        .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                }
                .padding(.trailing, tile ? 40 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, tile ? 10 : 6).padding(.trailing, tile ? 10 : 0)
            .padding(.vertical, tile ? 10 : 5)
            .frame(minHeight: tile ? 56 : 53)
            .contentShape(Rectangle())
        }.buttonStyle(PressStyle())
        let more = Group {
            if tile {
                IconButton(symbol: .driveMore, label: "Folder options", tint: GlamoStyle.accent,
                           glyphSize: 14) { options = .folder(entry) }
            } else {
                DriveListOptionsButton(item: .folder(entry), pausePlayback: pausePlayback) {
                    options = .folder(entry)
                }
            }
        }
        .accessibilityValue(Text(verbatim: entry.name))
        return Group {
            if tile {
                ZStack(alignment: .topTrailing) {
                    open.frame(maxWidth: .infinity, alignment: .leading)
                    more.padding(.top, coverHeight + 4).padding(.trailing, 4)
                }
                .driveCard(radius: 16)
            } else {
                HStack(spacing: 2) {
                    open
                    more.padding(.trailing, 4)
                }
            }
        }
    }

    private func videoFiles(_ movies: [PracticeRecording], canUseGrid: Bool) -> some View {
        let isOverview = if case .search = surface { currentFolderID == nil && searchTerm.isEmpty } else { false }
        let previewCount = 2
        let canExpand = isOverview && movies.count > previewCount
        let previewing = isOverview && !showingAllVideos
        let entries = previewing ? Array(movies.prefix(previewCount)) : movies
        return VStack(alignment: .leading, spacing: 6) {
            if canExpand {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        filesHeading(movies.count)
                        Spacer(minLength: 0)
                        videoExpansionButton
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        filesHeading(movies.count)
                        videoExpansionButton
                    }
                }
            } else {
                filesHeading(movies.count)
            }
            if !entries.isEmpty {
                if prefersGrid, canUseGrid {
                    LazyVGrid(columns: DriveStyle.fileColumns, alignment: .leading, spacing: 12) {
                        ForEach(entries) { fileCell($0, queue: movies, tile: true, compactTile: isOverview) }
                    }
                } else {
                    DriveGroupedRows(items: entries) { movie in
                        fileCell(movie, queue: movies, tile: false)
                    }
                }
            }
        }
    }

    private var videoExpansionButton: some View {
        Button {
            showingAllVideos.toggle()
        } label: {
            HStack(spacing: 6) {
                LocalizedText(showingAllVideos ? "Show fewer videos" : "Show all videos")
                    .font(.glam(.footnote, weight: .semibold))
                Glyph(symbol: .back, size: 10, tint: GlamoStyle.accent)
                    .rotationEffect(.degrees(showingAllVideos ? 90 : -90))
            }.foregroundStyle(GlamoStyle.accent)
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 44)
                .glamoGlass(in: Capsule(), tint: GlamoStyle.surface, interactive: true)
                .contentShape(Capsule())
        }.buttonStyle(PressStyle())
    }

    private var emptyOpenedFolder: some View {
        DriveWorkspaceEmpty(artwork: "DriveFolderArtwork", artworkWidth: 136, title: "This folder is empty",
                            message: "Import files from Files or Photos.") {
            VStack(spacing: 10) {
                importButton
                Button { showNewFolder = true } label: { LocalizedText("New folder") }
                    .buttonStyle(DriveDialogButtonStyle())
            }.frame(maxWidth: 300)
        }
    }

    private var newFolderButton: some View {
        Button { showNewFolder = true } label: {
            LocalizedText("New folder")
        }.buttonStyle(CompactActionStyle())
    }

    private func fileCell(_ movie: PracticeRecording, queue: [PracticeRecording], tile: Bool, compactTile: Bool = false) -> some View {
        DriveFileCell(movie: movie, tile: tile, compactTile: compactTile,
                      videoPreview: usesVideoWindow && !movie.isAudio, play: {
            rememberSearch()
            searchFocused = false
            play(movie, queue)
        }, options: { options = .file(movie) }, pauseForMenu: pausePlayback)
    }
}

struct DriveMediaPicker {
    var showingFiles = false
    var showingPhotos = false
    var showingUploadFiles = false
    var showingUploadPhotos = false
    private(set) var uploadOwner: ServiceID?

    var isPresented: Bool { showingFiles || showingPhotos || showingUploadFiles || showingUploadPhotos }

    mutating func openUpload(owner: ServiceID, photos: Bool) {
        guard !isPresented else { return }
        uploadOwner = owner
        if photos { showingUploadPhotos = true }
        else { showingUploadFiles = true }
    }

    mutating func openFiles() {
        guard !isPresented else { return }
        uploadOwner = nil
        showingFiles = true
    }

    mutating func openPhotos() {
        guard !isPresented else { return }
        uploadOwner = nil
        showingPhotos = true
    }

    static func errorMessage(_ failure: Error) -> String? {
        let error = failure as NSError
        guard !(failure is CancellationError),
              !(error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError),
              !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return nil }
        return DeviceSpaceFailure.description(for: failure)
    }
}

struct DriveUploadPresenter: ViewModifier {
    @Binding var picker: DriveMediaPicker
    var destination: CloudDriveNode? = nil
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var library: LibraryStore
    @State private var uploadingFiles: UploadSelection?
    @State private var uploadVideos: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $picker.showingUploadFiles,
                          allowedContentTypes: [.data, .audiovisualContent, .movie, .video, .mpeg4Movie, .quickTimeMovie],
                          allowsMultipleSelection: true) { selection in
                switch selection {
                case .success(let urls):
                    guard !urls.isEmpty, let owner = picker.uploadOwner, api.session?.userId == owner else { return }
                    uploadingFiles = UploadSelection(source: .files(urls), owner: owner)
                case .failure(let failure):
                    if let message = DriveMediaPicker.errorMessage(failure) { library.error = message }
                }
            }
            .photosPicker(isPresented: $picker.showingUploadPhotos, selection: $uploadVideos,
                          maxSelectionCount: nil, selectionBehavior: .ordered, matching: .any(of: [.images, .videos]),
                          preferredItemEncoding: .current, photoLibrary: .shared())
            .onChange(of: picker.showingUploadPhotos ? [] : uploadVideos) { _, videos in
                guard !videos.isEmpty else { return }
                uploadVideos = []
                guard let owner = picker.uploadOwner, api.session?.userId == owner else { return }
                uploadingFiles = UploadSelection(source: .photos(videos), owner: owner)
            }
            .driveDialog(item: $uploadingFiles) { CloudUploadPanel(selection: $0, destination: destination) }
    }
}

private struct DriveImportPresenter: ViewModifier {
    @Binding var picker: DriveMediaPicker
    let folderID: UUID?
    let isActive: Bool
    let didPickLocalMedia: () -> Void
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.pauseLocalPlayback) private var pausePlayback
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var showingDeviceSpace = false
    @State private var requiredBytes: Int64?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $picker.showingFiles, allowedContentTypes: [.movie],
                          allowsMultipleSelection: true) { selection in
                switch selection {
                case .success(let urls):
                    guard !urls.isEmpty else { return }
                    didPickLocalMedia()
                    library.startFileImport(urls, folderID: folderID)
                case .failure(let failure): showImportError(failure)
                }
            }
            .photosPicker(isPresented: $picker.showingPhotos, selection: $selectedPhoto,
                          matching: .videos, photoLibrary: .shared())
            .onChange(of: selectedPhoto) { _, selected in
                guard let selected else { return }
                selectedPhoto = nil
                didPickLocalMedia()
                importPhoto(selected)
            }
            .onChange(of: library.importingVideo) { _, importing in
                if isActive, !importing,
                   library.fileImport?.failures.contains(where: { $0.message == DeviceSpaceFailure.message }) == true {
                    requiredBytes = library.fileImport?.spaceRequired
                    showingDeviceSpace = true
                }
            }
            .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(required: requiredBytes) }
    }

    private func importPhoto(_ selection: PhotosPickerItem) {
        let destination = folderID
        library.startPhotoImport(folderID: destination) {
            _ = try await library.importPhoto(selection, folderID: destination)
            pausePlayback()
        }
    }

    private func showImportError(_ failure: Error) {
        guard let message = DriveMediaPicker.errorMessage(failure) else { return }
        if message == DeviceSpaceFailure.message { requiredBytes = nil; showingDeviceSpace = true }
        else { library.error = message }
    }
}

extension LibraryStore {
    func folderCoverURL(_ folderID: UUID?) -> URL? {
        guard let folderID else { return nil }
        if let movie = movies.first(where: { $0.folderID == folderID && !$0.isAudio }) {
            return url(for: movie)
        }
        guard let saved = savedVideos.first(where: { $0.folderID == folderID }) else { return nil }
        return favorites.first(where: { $0.id == saved.id })?.coverURL ?? offlineURL(for: saved)
    }

    fileprivate func directItemCount(in folder: VideoFolder) -> Int {
        movies.lazy.filter { $0.folderID == folder.id }.count
            + folders.lazy.filter { $0.parentID == folder.id }.count
            + savedVideos.lazy.filter { $0.folderID == folder.id }.count
    }
}

private struct DriveImportActions: View {
    @Binding var picker: DriveMediaPicker
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        VStack(spacing: 10) {
            Button { picker.openFiles() } label: { LocalizedText("Import from Files") }
                .buttonStyle(DriveDialogButtonStyle(primary: true))
                .accessibilityIdentifier("video.importFiles")
            Button { picker.openPhotos() } label: { LocalizedText("Import from Photos") }
                .buttonStyle(DriveDialogButtonStyle())
                .accessibilityIdentifier("video.importPhotos")
        }
        .frame(maxWidth: 300)
        .disabled(library.importingVideo || picker.isPresented)
    }
}

private struct HomeHistory: View {
    @EnvironmentObject private var safety: ShareSafety
    let play: (PracticeRecording, [PracticeRecording]) -> Void
    let search: () -> Void
    let browse: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var space: CloudSpaceStore
    @EnvironmentObject private var commerce: CommerceStore
    @State private var retry = 0

    var body: some View {
        let local = library.recentlyPlayedFiles.sorted { ($0.viewing?.date ?? .distantPast) > ($1.viewing?.date ?? .distantPast) }
        let records = library.recentRemotePlayback
        let remote = records.filter { $0.owner == nil }.map(\.clip)
        let owner = api.session?.userId
        let cloud = records.compactMap { record -> CloudDriveNode? in
            guard let owner, record.owner == owner.value, record.owned == true,
                  record.id.hasPrefix("cloud-"), let id = Int64(record.id.dropFirst(6)) else { return nil }
            return space.historyNode(id, owner: owner)
        }
        let shared = records.filter {
            $0.owner != nil && $0.owner == owner?.value && $0.owned != true
                && commerce.hasVerifiedMembership && safety.allowsClip($0.clip)
        }.map(\.clip)
        VStack(alignment: .leading, spacing: 12) {
            heading("Saved History")
            if let owner, space.owner == owner {
                if !space.recentSaves.isEmpty {
                    CloudDriveListing(owner: owner, parentID: nil, history: space.recentSaves).id(owner)
                } else if let error = space.refreshError {
                    ErrorNote(message: error)
                    ActionButton(title: "Try again", primary: false) { retry += 1 }
                } else if space.isRefreshing || !space.hasCurrentInventory {
                    AccountLoadingIndicator(title: "Loading files…")
                } else { savedFilesPrompt }
            } else { ConnectionPanel(forCloudDrive: true) }
            heading("View History").padding(.top, 8)
            if let owner, !cloud.isEmpty { CloudDriveListing(owner: owner, parentID: nil, history: cloud, viewingHistory: true).id(owner) }
            if let owner, !shared.isEmpty {
                DriveRemoteVideoRows(clips: shared, viewingHistory: true)
                    .environment(\.sharedPreviewOwner, owner.value)
            }
            if !local.isEmpty {
                DriveGroupedRows(items: Array(local.prefix(10))) { movie in
                    DriveFileCell(movie: movie, play: { play(movie, local) })
                }
            }
            if !remote.isEmpty { DriveRemoteVideoRows(clips: remote, viewingHistory: true) }
            if local.isEmpty && remote.isEmpty && shared.isEmpty && cloud.isEmpty {
                Button(action: browse) {
                    DriveEmptyHint(artwork: "DriveHistoryArtwork", title: "Browse files",
                                   message: "Videos you watch will appear here.")
                        .padding(16).driveCard()
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .foregroundStyle(DriveStyle.link)
                .multilineTextAlignment(.leading)
            }
        }
        .task(id: [owner?.value, space.owner?.value, String(api.cloudDriveRevision), String(retry)]) {
            guard let owner, space.owner == owner else { return }
            try? await space.refresh(api: api, owner: owner, force: retry > 0 && space.refreshError != nil)
        }
    }

    private func heading(_ title: String) -> some View {
        LocalizedText(title).driveFont(19, relativeTo: .headline, weight: .semibold).accessibilityAddTraits(.isHeader)
    }

    private var savedFilesPrompt: some View {
        Button(action: search) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 14) {
                    LocalizedText("Save files here from a shared link.")
                        .driveFont(16, relativeTo: .body, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 7) {
                        Glyph(symbol: .search, size: 15, tint: GlamoStyle.onAccent)
                        LocalizedText("Search")
                            .driveFont(17, relativeTo: .body, weight: .semibold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 44)
                    .foregroundStyle(GlamoStyle.onAccent)
                    .glamoGlass(in: Capsule(), tint: DriveStyle.link, prominent: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !typeSize.isAccessibilitySize {
                    DriveEmptyIllustration("DriveSharedArtwork", size: typeSize >= .xxLarge ? 80 : 112)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(20)
            .driveCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .keyboardInputRegion("drive-search-input")
        .accessibilityLabel("Search")
        .accessibilityHint("Save files here from a shared link.")
    }
}

struct DriveRowSeparator: View {
    var leading: CGFloat = 56

    var body: some View {
        Rectangle().fill(DriveStyle.separator)
            .frame(height: 1 / displayScale)
            .padding(.leading, leading).padding(.trailing, 16)
            .accessibilityHidden(true).allowsHitTesting(false)
    }

    @Environment(\.displayScale) private var displayScale
}

struct DriveGroupedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var separatorInset: CGFloat = 56
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(items) { item in
                VStack(spacing: 0) {
                    if item.id != items.first?.id {
                        DriveRowSeparator(leading: separatorInset)
                    }
                    row(item)
                }
            }
        }
    }
}

struct DriveFileCell: View {
    let movie: PracticeRecording
    var tile = false
    var compactTile = false
    var detail: String? = nil
    var videoPreview = false
    let play: () -> Void
    var options: (() -> Void)? = nil
    var pauseForMenu: (() -> Void)? = nil

    var body: some View {
        if let options {
            DriveBrowserFileCard(movie: movie, tile: tile, compactTile: compactTile, detail: detail,
                                 videoPreview: videoPreview,
                                 play: play, options: options, pauseForMenu: pauseForMenu)
        } else if tile {
            Button(action: play) {
                VStack(alignment: .leading, spacing: 0) {
                    DriveThumbnail(movie: movie)
                        .aspectRatio(compactTile ? 2 : 1.58, contentMode: .fit)
                        .overlay(alignment: .bottomTrailing) { playMark.padding(8) }
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    fileName
                        .frame(minHeight: 44, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
        } else {
            HStack(spacing: 6) {
                Button(action: play) {
                    HStack(spacing: 11) {
                        DriveThumbnail(movie: movie).frame(width: detail == nil ? 70 : 80, height: detail == nil ? 48 : 45)
                            .overlay(alignment: .bottom) {
                                if detail == nil, let position = movie.viewing { DriveMeter(value: position.fraction, thickness: 4) }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        fileName
                        Glyph(symbol: .play, size: 14, tint: GlamoStyle.accent)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }.buttonStyle(PressStyle())
            }
        }
    }

    private var fileName: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: movie.displayName)
                .font(.glam(.subheadline, weight: .semibold))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            if detail == nil, let position = movie.viewing {
                Text(verbatim: position.resumeLabel).font(.glam(.caption)).monospacedDigit().foregroundStyle(DriveStyle.secondary)
            } else { DriveFileMetadata(movie: movie, detail: detail) }
        }
        .foregroundStyle(GlamoStyle.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var playMark: some View {
        Glyph(symbol: .play, size: 14, tint: .white)
            .frame(width: 32, height: 32)
            .modifier(DriveVideoGlass(shape: Circle(), shade: 0.66))
            .allowsHitTesting(false)
    }
}

private struct DriveBrowserFileCard: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var measuredDuration: Double?
    let movie: PracticeRecording
    let tile: Bool
    let compactTile: Bool
    let detail: String?
    let videoPreview: Bool
    let play: () -> Void
    let options: () -> Void
    let pauseForMenu: (() -> Void)?

    var body: some View {
        Group {
            if tile { gridCard }
            else { listCard }
        }
        .task(id: movie.id) {
            measuredDuration = nil
            guard movie.duration == nil, movie.viewing?.duration == nil else { return }
            let asset = AVURLAsset(url: library.url(for: movie))
            guard let seconds = try? await asset.load(.duration).seconds,
                  !Task.isCancelled, seconds.isFinite, seconds > 0 else { return }
            measuredDuration = seconds
        }
    }

    private var time: String? {
        guard let seconds = movie.duration ?? movie.viewing?.duration ?? measuredDuration,
              seconds.isFinite, seconds > 0 else { return nil }
        return durationLabel(seconds)
    }

    private var gridCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18)
        return ZStack(alignment: .bottomTrailing) {
            Button(action: play) {
                VStack(alignment: .leading, spacing: 0) {
                    GlamoStyle.raised
                        .aspectRatio(compactTile ? 16.0 / 9.0 : 8.0 / 5.0, contentMode: .fit)
                        .frame(minHeight: 80)
                        .overlay { DriveThumbnail(movie: movie) }
                        .overlay {
                            if videoPreview {
                                Glyph(symbol: .play, size: 15, tint: .white)
                                    .frame(width: 36, height: 36)
                                    .modifier(DriveVideoGlass(shape: Circle(), shade: 0.48))
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if !videoPreview || time != nil { previewLabel.padding(7) }
                        }
                    title.padding(.horizontal, 10).padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    metadata.padding(.leading, 10).padding(.trailing, 48)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            moreButton.padding(.trailing, 3)
        }
        .clipShape(shape)
        .driveCard(radius: 18)
    }

    private var listCard: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                                  : AnyLayout(HStackLayout(spacing: 12))
        return HStack(spacing: 2) {
            Button(action: play) {
                HStack(spacing: 6) {
                    layout {
                        DriveThumbnail(movie: movie)
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: movie.displayName)
                                .driveFont(15, relativeTo: .subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(DriveStyle.ink)
                            let size = detail == nil ? movie.byteCount.map(driveBytes) : nil
                            let parts = [detail ?? movie.fileExtension.uppercased(), time, size].compactMap { $0?.nilIfBlank }
                            Text(verbatim: parts.joined(separator: " · "))
                                .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 6).padding(.vertical, 5)
                .frame(minHeight: 53)
                .contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            if let pauseForMenu {
                DriveListOptionsButton(item: .file(movie), pausePlayback: pauseForMenu, fallback: options)
            } else {
                moreButton
            }
        }
    }

    private var title: some View {
        Text(verbatim: movie.displayName)
            .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.ink)
            .multilineTextAlignment(.leading).lineLimit((tile ? 2 : 1)...)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var metadata: some View {
        DriveFileMetadata(movie: movie, detail: detail, showsDuration: false, showsDate: videoPreview)
    }

    @ViewBuilder
    private var previewLabel: some View {
        let label = HStack(spacing: 5) {
            if !videoPreview { Glyph(symbol: .play, size: 12, tint: GlamoStyle.onAccent) }
            if let time {
                Text(verbatim: time)
                    .font(.glam(.caption2, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(GlamoStyle.onAccent)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        if videoPreview {
            label.background(GlamoStyle.ink.opacity(0.88), in: Capsule())
                .allowsHitTesting(false)
        } else {
            label.modifier(DriveVideoGlass(shape: Capsule(), shade: 0.66))
                .allowsHitTesting(false)
        }
    }

    private var moreButton: some View {
        IconButton(symbol: .driveMore, label: "File options", tint: GlamoStyle.accent, action: options)
            .accessibilityValue(Text(verbatim: movie.displayName))
    }
}

private struct DriveFileMetadata: View {
    let movie: PracticeRecording
    let detail: String?
    var showsDuration = true
    var showsDate = false
    @Environment(\.locale) private var locale
    var body: some View {
        let format = movie.fileExtension.uppercased()
        let duration = showsDuration ? movie.duration.map(durationLabel) : nil
        let date = showsDate ? movie.date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(locale)) : nil
        let parts = if showsDate { [date].compactMap { $0 } }
                    else { [format.isEmpty ? nil : format, duration, detail ?? movie.byteCount.map(driveBytes)].compactMap { $0 } }
        Text(verbatim: parts.joined(separator: " · "))
            .font(.glam(.caption)).monospacedDigit()
            .foregroundStyle(GlamoStyle.secondary)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }
}

struct DriveThumbnail: View {
    @EnvironmentObject private var library: LibraryStore
    let movie: PracticeRecording
    @State private var frame: UIImage?

    var body: some View {
        GlamoStyle.raised.overlay {
            GeometryReader { size in
                Group {
                    if let frame { Image(uiImage: frame).resizable().scaledToFill() }
                    else { Glyph(symbol: movie.isAudio ? .music : .film, size: 24, tint: movie.isAudio ? .purple : DriveStyle.accent) }
                }
                .frame(width: size.size.width, height: size.size.height)
            }
            .allowsHitTesting(false)
        }
        .clipped()
        .contentShape(.interaction, Rectangle())
        .accessibilityHidden(true)
        .task(id: movie.id) {
            frame = nil
            guard !movie.isAudio else { return }
            frame = await makeVideoThumbnail(library.url(for: movie), edge: 480)
        }
    }
}

struct DriveSharedFilesView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var toast: String?
    @State private var options: DriveItem?
    let play: (PracticeRecording, [PracticeRecording]) -> Void
    let pausePlayback: () -> Void
    let browse: () -> Void
    let back: () -> Void

    var body: some View {
        let files = library.movies.filter { $0.lastSharedAt != nil }
            .sorted { ($0.lastSharedAt ?? .distantPast) > ($1.lastSharedAt ?? .distantPast) }
        GeometryReader { container in
            VStack(spacing: 0) {
                AppNavigationHeader(title: "My shares", back: back)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)

                ScrollView {
                    ActiveShareRows(showEmpty: files.isEmpty, toast: $toast).padding(.horizontal, DriveStyle.pageInset)
                    if !files.isEmpty {
                        LazyVStack(spacing: 10) {
                            ForEach(files) { file in
                                let date = (file.lastSharedAt ?? file.date)
                                    .formatted(.dateTime.day().month().year().locale(locale))
                                if file.id != files.first?.id { DriveRowSeparator() }
                                DriveFileCell(movie: file,
                                              detail: [L10n.format("Shared %@", [date], language: AppLanguage.from(locale)), file.byteCount.map(driveBytes)].compactMap { $0 }.joined(separator: " · "),
                                              play: { play(file, files) }, options: { options = .file(file) },
                                              pauseForMenu: pausePlayback)
                            }
                        }
                        .padding(.horizontal, DriveStyle.pageInset).padding(.top, 12).padding(.bottom, 24)
                        .frame(maxWidth: 680).frame(maxWidth: .infinity)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .driveScreenBackground()
        .modifier(ToastOverlay(message: $toast))
        .driveDialog(item: $options) { DriveItemSheet(item: $0, pausePlayback: pausePlayback) }
    }
}

private enum TransferEntry: Identifiable {
    case local(PracticeRecording)
    case offline(SavedVideo)

    var date: Date {
        switch self {
        case .local(let item): item.date
        case .offline(let item): item.addedAt
        }
    }

    var id: String {
        switch self {
        case .local(let item): item.id.uuidString
        case .offline(let item): "offline-\(item.id)-\(item.addedAt.timeIntervalSinceReferenceDate)"
        }
    }

    var complete: Bool {
        switch self {
        case .local: true
        case .offline(let item): item.state == .ready
        }
    }

    var removable: Bool {
        if case .offline(let item) = self { return item.state == .ready || item.state == .failed }
        return true
    }
}

enum DriveActivityFilter: String, CaseIterable {
    case all = "All"
    case imports = "Imports"
    case exports = "Exports"
    case downloads = "Downloads"
    case failed = "Failed"

    var emptyArtwork: String {
        switch self {
        case .all: "DriveActivityArtwork"
        case .imports: "DriveImportArtwork"
        case .exports: "DriveExportArtwork"
        case .downloads: "DriveDownloadArtwork"
        case .failed: "DriveAllClearArtwork"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "No transfers yet"
        case .imports: "No imported videos"
        case .exports: "No exported files"
        case .downloads: "No offline downloads"
        case .failed: "No failed transfers"
        }
    }

    var emptyMessage: String {
        switch self {
        case .all: "Imports, downloads and exports appear here."
        case .imports: "Import files from Files or Photos."
        case .exports: "Export a video or audio file to see it here."
        case .downloads: "Save an online video to make it available offline."
        case .failed: "Failed transfers appear here."
        }
    }
}

struct DriveActivityView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.locale) private var locale
    @Environment(\.pauseLocalPlayback) private var pausePlayback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var picker = DriveMediaPicker()
    @State private var choosingExportVideo = false
    @Binding var filter: DriveActivityFilter
    let play: (PracticeRecording, [PracticeRecording]) -> Void
    let browse: () -> Void
    let browseCloud: () -> Void
    let back: () -> Void

    @State private var transferOptions = false
    @State private var dismissedBatch: UUID?
    @Environment(\.calendar) private var calendar

    private var visibleTransfers: [TransferEntry] {
        let hidden = library.snapshot.hiddenTransfers ?? []
        let local = library.movies.map(TransferEntry.local)
        let offline = library.savedVideos.filter { $0.state != .bookmarked }.map(TransferEntry.offline)
        return (local + offline).filter { !hidden.contains($0.id) }.sorted { $0.date > $1.date }
    }

    private var failedDownloads: [SavedVideo] {
        visibleTransfers.compactMap { entry in
            if case .offline(let item) = entry, item.state == .failed { return item }
            return nil
        }
    }

    private var failedCount: Int { failedDownloads.count + (library.fileImport?.failures.count ?? 0) }

    private func matches(_ entry: TransferEntry) -> Bool {
        switch (filter, entry) {
        case (.all, _), (.downloads, .offline): true
        case (.exports, .local(let file)): file.isExport
        case (.imports, .local(let file)): !file.isExport
        case (.failed, .offline(let file)): file.state == .failed
        default: false
        }
    }

    var body: some View {
        let batch = library.fileImport
        let showBatch = (filter == .all || filter == .imports) &&
            (library.importingVideo || (batch != nil && dismissedBatch != batch?.id))
        let failures = filter == .failed ? (batch?.failures ?? []) : []
        let entries = visibleTransfers.filter { matches($0) }
        let grouped = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }
        let queue = entries.compactMap { entry -> PracticeRecording? in
            if case .local(let file) = entry { return file }
            return nil
        }

        VStack(spacing: 0) {
            activityHeader.padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
            GeometryReader { container in
                if entries.isEmpty && !showBatch && failures.isEmpty {
                    ScrollView {
                        emptyTransfers(in: container.size)
                            .frame(minHeight: max(0, container.size.height - 28))
                            .padding(.horizontal, DriveStyle.pageInset)
                    }.scrollBounceBehavior(.basedOnSize)
                } else {
                    List {
                        if showBatch {
                            batchStatus(batch).listRowBackground(Color.clear).listRowSeparator(.hidden)
                        }
                        if !failures.isEmpty {
                            VStack(alignment: .leading) { importFailures(failures); retryImportButton }
                                .listRowBackground(Color.clear)
                        }
                        ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                            Text(verbatim: day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
                                .font(.glam(.headline)).accessibilityAddTraits(.isHeader)
                                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                            ForEach(grouped[day] ?? []) { entry in
                                transfer(entry, queue: queue)
                                    .listRowBackground(Color.clear)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        if entry.removable {
                                            Button(role: .destructive) { library.hideTransfers([entry.id]) } label: {
                                                LocalizedText("Remove record")
                                            }
                                        }
                                    }
                            }
                        }
                    }.listStyle(.plain).scrollContentBackground(.hidden).contentMargins(.bottom, 28, for: .scrollContent)
                }
            }
        }
        .frame(maxWidth: 680).frame(maxWidth: .infinity)
        .driveScreenBackground()
        .modifier(DriveImportPresenter(picker: $picker, folderID: batch?.folderID, isActive: !choosingExportVideo) {
            if filter == .failed { filter = .imports }
        })
        .fullScreenCover(isPresented: $choosingExportVideo) { EditorSheet(exportOnly: true) }
        .driveDialog(isPresented: $transferOptions, title: "Transfers") {
            VStack(spacing: 10) {
                Button {
                    failedDownloads.forEach { library.offline.enqueue($0.id) }
                    transferOptions = false
                } label: { LocalizedText("Retry all downloads") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(failedDownloads.isEmpty)
                Button {
                    library.hideTransfers(Set(visibleTransfers.filter(\.complete).map(\.id)))
                    dismissedBatch = batch?.id
                    transferOptions = false
                } label: { LocalizedText("Clear completed records") }
                    .buttonStyle(DriveDialogButtonStyle()).disabled(!visibleTransfers.contains(where: \.complete))
                LocalizedText("Files on your device are kept.").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
            }
        }
    }

    @ViewBuilder private func transfer(_ entry: TransferEntry, queue: [PracticeRecording]) -> some View {
        let time = entry.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        switch entry {
        case .local(let file):
            let status = L10n.text(file.isExport ? "Exported" : "Imported")
            let info = [status, L10n.text("On this device"), time, file.byteCount.map(driveBytes)].compactMap { $0 }
            DriveFileCell(movie: file, detail: info.joined(separator: " · "), play: { play(file, queue) })
        case .offline(let record):
            OfflineTransferRow(cache: library.offline, record: record, time: time) {
                library.hideTransfers([entry.id])
            }
        }
    }

    @ViewBuilder private func emptyTransfers(in size: CGSize) -> some View {
        DriveWorkspaceEmpty(artwork: filter.emptyArtwork,
                            artworkWidth: min(size.width * 0.46, size.height * 0.38, 184),
                            title: filter.emptyTitle, message: filter.emptyMessage) {
            switch filter {
            case .all:
                Button { filter = .imports } label: { LocalizedText("Import files") }
                    .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                Button(action: browse) { LocalizedText("Browse files") }
                    .buttonStyle(DriveEmptyActionStyle())
            case .imports:
                DriveImportActions(picker: $picker)
            case .exports:
                Button {
                    guard !choosingExportVideo, !library.importingVideo else { return }
                    pausePlayback()
                    choosingExportVideo = true
                } label: { LocalizedText("Choose a file") }
                .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
                .disabled(choosingExportVideo || library.importingVideo)
            case .downloads:
                Button(action: browseCloud) { LocalizedText("Browse Cloud drive") }
                    .buttonStyle(DrivePrimaryButtonStyle(fillsWidth: false))
            case .failed:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var retryImportButton: some View {
        if let folderID = library.fileImport?.folderID, !library.folders.contains(where: { $0.id == folderID }) {
            Button(action: browse) { LocalizedText("Browse files") }
                .buttonStyle(DriveEmptyActionStyle())
        } else {
            Button {
                if library.fileImport?.fromPhotos == true { picker.openPhotos() } else { picker.openFiles() }
            } label: { LocalizedText(library.fileImport?.fromPhotos == true ? "Import from Photos" : "Import from Files") }
                .buttonStyle(DriveEmptyActionStyle())
                .disabled(library.importingVideo || picker.isPresented)
        }
    }

    private var activityHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IconButton(symbol: .back, label: "Back", tint: DriveStyle.ink, glass: true, glyphSize: 13, action: back)
                LocalizedText("Transfers")
                    .driveFont(18, relativeTo: .headline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                IconButton(symbol: .driveMore, label: "More") { transferOptions = true }
            }
            let count = failedCount
            ViewThatFits(in: .horizontal) {
                filterTabs(failures: count, gap: 12)
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        filterTabs(failures: count, gap: 20)
                    }
                    .scrollIndicators(.hidden)
                    .onAppear { scroll.scrollTo(filter, anchor: .center) }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                        scroll.scrollTo(filter, anchor: .center)
                    }
                    .onChange(of: filter) { _, selected in
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            scroll.scrollTo(selected, anchor: .center)
                        }
                    }
                }
            }
            .background(alignment: .bottom) { DriveStyle.separator.frame(height: 0.5) }
        }
    }

    private func filterTabs(failures: Int, gap: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(DriveActivityFilter.allCases, id: \.self) { choice in
                if choice != .all { Spacer(minLength: gap) }
                let selected = filter == choice
                Button { filter = choice } label: {
                    HStack(spacing: 4) {
                        LocalizedText(choice.rawValue)
                            .driveFont(14, relativeTo: .subheadline, weight: .semibold)
                            .foregroundStyle(selected ? DriveStyle.link : DriveStyle.ink.opacity(0.68))
                        if choice == .failed && failures > 0 {
                            Text(failures, format: .number)
                                .font(.glam(.caption2, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(GlamoStyle.danger)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(GlamoStyle.danger.opacity(0.09), in: Capsule())
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .fixedSize()
                    .overlay(alignment: .bottom) {
                        Capsule().fill(DriveStyle.link).frame(width: 24, height: 3)
                            .opacity(selected ? 1 : 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(choice)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: filter)
    }

    private func batchStatus(_ batch: VideoImportBatch?) -> some View {
        let progress = batch.map { Double($0.processed) / Double(max($0.total, 1)) }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 14) {
                importStatusHeading(progress).frame(maxWidth: .infinity, alignment: .leading)
                if library.importingVideo {
                    Button { library.cancelImport() } label: { LocalizedText("Cancel").font(.glam(.subheadline)) }
                        .buttonStyle(PressStyle()).foregroundStyle(DriveStyle.link).frame(minHeight: 44)
                } else if batch?.failures.isEmpty == true {
                    ModalCloseButton { dismissedBatch = batch?.id }
                }
            }
            if let batch, let progress {
                if library.importingVideo {
                    DriveMeter(value: progress, thickness: 6)
                    if !batch.currentName.isEmpty {
                        Text(verbatim: batch.currentName).font(.glam(.subheadline, weight: .semibold))
                            .foregroundStyle(GlamoStyle.ink).fixedSize(horizontal: false, vertical: true)
                    }
                }
                let failureCount = batch.failures.count
                LocalizedText("Imported %@ of %@",
                              max(0, batch.processed - failureCount - batch.removedFailures).formatted(.number.locale(locale)),
                              batch.total.formatted(.number.locale(locale)))
                    .font(.glam(.footnote)).monospacedDigit().foregroundStyle(DriveStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if failureCount > 0 {
                    LocalizedText("%@ failed", failureCount.formatted(.number.locale(locale)))
                        .font(.glam(.footnote, weight: .semibold)).foregroundStyle(GlamoStyle.danger)
                    importFailures(batch.failures)
                    if !library.importingVideo {
                        Button { dismissedBatch = batch.id } label: { LocalizedText("Dismiss") }
                            .buttonStyle(DriveEmptyActionStyle())
                    }
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.paper)
    }

    private func importStatusHeading(_ progress: Double?) -> some View {
        let title = LocalizedText(library.importingVideo ? "Importing…" : "Import results")
            .font(.glam(.headline)).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                title
                Spacer(minLength: 8)
                importStatusIndicator(progress)
            }
            VStack(alignment: .leading, spacing: 4) {
                title
                importStatusIndicator(progress)
            }
        }
    }

    @ViewBuilder
    private func importStatusIndicator(_ progress: Double?) -> some View {
        if library.importingVideo {
            if let progress {
                Text(verbatim: progress.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
                    .font(.glam(.headline)).monospacedDigit().foregroundStyle(GlamoStyle.accent)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Image("GlamoLoadingMark").resizable().scaledToFit()
                    .frame(width: 32, height: 6).accessibilityHidden(true)
            }
        }
    }

    private func importFailures(_ failures: [VideoImportBatch.Failure]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(failures) { failure in
                Divider().overlay(GlamoStyle.line)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: failure.name).font(.glam(.subheadline, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    LocalizedText(UserFacingErrorMapper.clean(failure.message)).font(.glam(.footnote))
                        .foregroundStyle(GlamoStyle.danger).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                Button { library.removeFailure(failure.id) } label: { LocalizedText("Remove record") }
                    .buttonStyle(DriveEmptyActionStyle()).disabled(library.importingVideo)
            }
        }
    }
}

struct DrivePageTitle: View {
    let title: String
    var body: some View {
        LocalizedText(title).driveFont(30, relativeTo: .title, weight: .bold).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct DriveWorkspaceHeader<Actions: View>: View {
    let title: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let heading = DrivePageTitle(title: title)
        let tools = HStack(spacing: 4) { actions() }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                heading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                tools.fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                heading
                tools
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DriveHeaderToolGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0, content: content)
            .glamoGlass(in: Capsule(), tint: GlamoStyle.surface)
    }
}

private struct DriveEmptyIllustration: View {
    let artwork: String
    let size: CGFloat

    init(_ artwork: String, size: CGFloat) {
        self.artwork = artwork
        self.size = max(0, size)
    }

    var body: some View {
        Image(artwork).resizable().interpolation(.high).scaledToFit()
            .frame(maxWidth: size, maxHeight: size)
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct DriveEmptyHint: View {
    let artwork: String
    var title: String? = nil
    let message: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 14) {
            if !typeSize.isAccessibilitySize {
                DriveEmptyIllustration(artwork, size: typeSize >= .xxLarge ? 52 : 72)
            }
            VStack(alignment: .leading, spacing: 5) {
                if let title {
                    LocalizedText(title)
                        .driveFont(17, relativeTo: .headline, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                }
                LocalizedText(message)
                    .driveFont(15, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                    .lineSpacing(2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DriveWorkspaceEmpty<Actions: View>: View {
    let artwork: String
    let artworkWidth: CGFloat
    let title: String
    let message: String?
    var messageWidth: CGFloat = 296
    @ViewBuilder let actions: () -> Actions
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let compact = verticalSizeClass == .compact
        VStack(spacing: compact ? 8 : 16) {
            if !typeSize.isAccessibilitySize, artworkWidth > 0 {
                DriveEmptyIllustration(artwork, size: compact ? min(artworkWidth, 96) : artworkWidth)
            }
            VStack(spacing: 7) {
                LocalizedText(title)
                    .driveFont(21, relativeTo: .headline, weight: .semibold).accessibilityAddTraits(.isHeader)
                if let message {
                    LocalizedText(message)
                        .driveFont(15, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                        .lineSpacing(2)
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : messageWidth)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions() }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) { actions() }
            }
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }
}

struct DriveProfileAvatar: View {
    let size: CGFloat

    var body: some View {
        Image("GlamoLaunchMark").resizable().scaledToFill()
            .frame(width: size, height: size).clipShape(Circle())
            .accessibilityHidden(true)
    }
}

private struct DriveProfileButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            DriveProfileAvatar(size: 36)
                .frame(width: 44, height: 44)
                .glamoGlass(in: Circle(), tint: GlamoStyle.surface, interactive: true)
                .contentShape(Rectangle())
        }.buttonStyle(PressStyle()).accessibilityLabel("Profile")
    }
}

struct DriveMeter: View {
    let value: Double
    var tint = GlamoStyle.accent
    var thickness: CGFloat = 3
    var body: some View {
        GeometryReader { track in
            Capsule().fill(tint.opacity(0.2)).overlay(alignment: .leading) {
                Capsule().fill(tint).frame(width: track.size.width * CGFloat(value.isFinite ? min(1, max(0, value)) : 0))
            }
        }.frame(height: thickness).accessibilityHidden(true).allowsHitTesting(false)
    }
}

enum DriveItem: Identifiable {
    case file(PracticeRecording)
    case folder(VideoFolder)

    var id: UUID {
        switch self {
        case .file(let file): file.id
        case .folder(let folder): folder.id
        }
    }
}

private struct DriveListOptionsButton: View {
    let item: DriveItem
    let pausePlayback: () -> Void
    let fallback: () -> Void

    var body: some View {
        let metadata: (label: String, name: String) = switch item {
        case .file(let file): ("File options", file.displayName)
        case .folder(let folder): ("Folder options", folder.name)
        }
        IconButton(symbol: .driveMore, label: metadata.label, tint: DriveStyle.secondary,
                   glyphSize: 14, action: fallback)
            .accessibilityValue(Text(verbatim: metadata.name))
    }
}

struct MoveDestinationHeader: View {
    let create: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            LocalizedText("Destination folder").font(.glam(.headline))
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
            Button(action: create) { LocalizedText("New folder") }.buttonStyle(CompactActionStyle())
        }.fixedSize(horizontal: false, vertical: true)
    }
}

struct DriveItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    let item: DriveItem
    let pausePlayback: () -> Void
    private let closeVideoOptions: (() -> Void)?
    @State private var mode: Mode = .actions
    @State private var exporting = false
    @State private var paywall = false
    @State private var share: SharedFile?
    @State private var sharing = false
    @State private var shareByteCount: Int64?
    @State private var shareError: String?
    @State private var shareOutcome: ShareSheet.Outcome?
    @State private var sharePresentationID: UUID?
    @State private var showingDeviceSpace = false
    @State private var error: String?

    private enum Mode: Hashable, Identifiable {
        case actions, rename, move, newFolder, remove

        var id: Self { self }
    }

    init(item: DriveItem, pausePlayback: @escaping () -> Void, closeVideoOptions: (() -> Void)? = nil) {
        self.item = item
        self.pausePlayback = pausePlayback
        self.closeVideoOptions = closeVideoOptions
    }

    private struct MoveDestination: Identifiable {
        let folder: VideoFolder
        let path: [VideoFolder]
        var id: UUID { folder.id }
    }

    private var current: DriveItem {
        switch item {
        case .file(let file): .file(library.movies.first { $0.id == file.id } ?? file)
        case .folder(let folder): .folder(library.folders.first { $0.id == folder.id } ?? folder)
        }
    }

    private var isFile: Bool {
        if case .file = current { return true }
        return false
    }

    private var currentName: String {
        switch current {
        case .file(let file): file.displayName
        case .folder(let folder): folder.name
        }
    }

    private var optionsTitle: String {
        switch item {
        case .file: "File options"
        case .folder: "Folder options"
        }
    }

    private var sheetTitle: String {
        switch mode {
        case .actions: optionsTitle
        case .rename: "Rename"
        case .move: "Move to folder"
        case .newFolder: "New folder"
        case .remove: removalDetails.title
        }
    }

    var body: some View {
        Group {
            if let closeVideoOptions {
                DriveFloatingDialog(overVideo: true, close: { if !sharing { closeVideoOptions() } }) {
                    sheetContent
                }
            } else {
                sheetContent
            }
        }
        .allowsHitTesting(!sharing)
        .interactiveDismissDisabled(sharing)
        .fullScreenCover(isPresented: $exporting) {
            if case .file(let movie) = current { EditorSheet(initialMovie: movie, exportOnly: true) }
        }
        .fullScreenCover(isPresented: $paywall) { MembershipView(requiredBenefit: .mediaExport) }
        .sheet(item: $share) { file in
            ShareSheet(items: [file.url], onCompletion: { [id = file.id] outcome in
                guard sharePresentationID == id else { return }
                shareOutcome = outcome
                if case .completed = outcome, let id = file.recordingID { library.recordSharedFile(id) }
            })
        }
        .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(required: shareByteCount) }
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: mode == .actions ? 8 : 16) {
            if mode != .actions {
                LocalizedText(sheetTitle).driveFont(20, relativeTo: .headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16)
            } else {
                SheetHeading(title: mode == .actions ? currentName : sheetTitle, inset: false) {
                    if let closeVideoOptions { closeVideoOptions() } else { dismiss() }
                }
            }
            switch mode {
            case .actions:

                if case .file(let file) = current {
                    favoriteOption(file)
                    if sharing || shareError != nil || share != nil || shareOutcome != nil { shareStatus(for: file) }
                    if !file.isAudio {
                        compactOption("Export video", glyph: .exportFile,
                                      tint: Color(red: 0.98, green: 0.58, blue: 0.15), action: beginExport)
                    }
                    compactOption(shareActionTitle, glyph: .driveShare,
                                  tint: Color(red: 0.16, green: 0.72, blue: 0.90)) { shareFile(file) }
                        .disabled(sharing)
                }
                compactOption("Rename", glyph: .edit, tint: DriveStyle.accent) { openDetail(.rename) }
                compactOption("Move to folder", glyph: .move, tint: Color(red: 0.22, green: 0.68, blue: 0.37)) {
                    openDetail(.move)
                }
                Divider().overlay(DriveStyle.separator)
                compactOption("Delete", glyph: .trash, tint: GlamoStyle.danger) { openDetail(.remove) }
                errorMessage
            case .rename:
                DriveNameForm(startingName: currentName, file: isFile, cancel: returnToActions) { name in
                    switch current {
                    case .file(let file): try library.renameFile(file.id, to: name)
                    case .folder(let folder): try library.renameFolder(folder.id, to: name)
                    }
                    returnToActions()
                }
            case .move:
                movePanel
                Button(action: returnToActions) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
            case .newFolder:
                Text(verbatim: movePath(library.folderPath(to: currentLocation)))
                    .foregroundStyle(DriveStyle.secondary).padding(.horizontal, 16)
                DriveNameForm(startingName: "", creatingFolder: true, cancel: { mode = .move }) { name in
                    try library.createFolder(named: name, parentID: currentLocation)
                    mode = .move
                }
            case .remove:
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: currentName).driveFont(15, relativeTo: .subheadline, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .folder(let folder) = current, removalDetails.containsItems {
                        let count = library.directItemCount(in: folder)
                        LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted())
                            .foregroundStyle(DriveStyle.secondary)
                    }
                    LocalizedText(removalDetails.explanation).driveFont(14, relativeTo: .footnote)
                        .foregroundStyle(DriveStyle.secondary).fixedSize(horizontal: false, vertical: true)
                    errorMessage
                }
                .padding(.horizontal, 16)
                DriveDialogActions { removalActions(disabled: false) }
            }
        }
        .padding(16).foregroundStyle(DriveStyle.ink).environment(\.colorScheme, .light)
    }

    private func compactOption(_ title: String, glyph: GlamoGlyph, tint: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Glyph(symbol: glyph, size: 24, tint: glyph == .trash ? GlamoStyle.danger : DriveStyle.link)
                    .frame(width: 32, height: 32)
                LocalizedText(title).driveFont(16, relativeTo: .subheadline).foregroundStyle(glyph == .trash ? GlamoStyle.danger : DriveStyle.ink)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 2).frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }

    private func openDetail(_ detail: Mode) { mode = detail }

    private func returnToActions() {
        mode = .actions
        error = nil
    }

    private func favoriteOption(_ file: PracticeRecording) -> some View {
        Button {
            perform { try library.toggleFileFavorite(file.id) }
        } label: {
            HStack(spacing: 10) {
                Glyph(symbol: .bookmark, size: 24, tint: DriveStyle.link).frame(width: 32, height: 32)
                LocalizedText(file.isFavorite == true ? "Remove bookmark" : "Bookmark")
                    .font(.glam(.subheadline, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.multilineTextAlignment(.leading).padding(.vertical, 8)
                .frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }

    private func beginExport() {
        pausePlayback()
        exporting = true
    }

    private var shareActionTitle: String {
        if shareError != nil { return "Retry sharing" }
        switch shareOutcome {
        case .some(.failed(_)): return "Retry sharing"
        case .some(.completed), .some(.cancelled): return "Share again"
        case nil: return "Share file"
        }
    }

    private func shareStatus(for file: PracticeRecording) -> some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                                          : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        let size = shareByteCount?.formatted(.byteCount(style: .file).locale(locale))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Glyph(symbol: .driveShare, size: 18, tint: GlamoStyle.accent)
                    .frame(width: 34, height: 34)
                    .background(GlamoStyle.surface, in: RoundedRectangle(cornerRadius: 9))
                Text(verbatim: share?.url.lastPathComponent ?? file.displayName)
                    .font(.glam(.headline)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }

            layout {
                shareDetail("Format", value: file.fileExtension.uppercased().nilIfBlank)
                shareDetail("File size", value: size)
            }

            if sharing {
                Divider().overlay(GlamoStyle.line)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(GlamoStyle.accent)
                        .accessibilityHidden(true)
                    LocalizedText("Preparing to share…")
                        .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.accent)
                }
            } else if let shareError {
                Divider().overlay(GlamoStyle.line)
                shareFeedback("Share preparation failed", detail: shareError, tint: GlamoStyle.danger)
            } else if let shareOutcome {
                Divider().overlay(GlamoStyle.line)
                switch shareOutcome {
                case .completed: shareFeedback("Share complete", tint: GlamoStyle.accent)
                case .cancelled: shareFeedback("Share cancelled", tint: GlamoStyle.ink)
                case .failed(let message): shareFeedback("Share failed", detail: message, tint: GlamoStyle.danger)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.paperMuted, mediaBackdrop: true)
    }

    private func shareFeedback(_ title: String, detail: String? = nil, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LocalizedText(title)
                .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(tint)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                LocalizedText(detail).font(.glam(.subheadline)).foregroundStyle(GlamoStyle.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func shareDetail(_ title: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LocalizedText(title).font(.glam(.caption, weight: .medium)).foregroundStyle(GlamoStyle.secondary)
            Group {
                if let value { Text(verbatim: value) }
                else { LocalizedText("Unavailable") }
            }
            .font(.glam(.subheadline, weight: .semibold)).monospacedDigit()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var movePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            moveSummary
            errorMessage
            VStack(alignment: .leading, spacing: 8) {
                MoveDestinationHeader { mode = .newFolder }
                LazyVStack(spacing: 0) {
                    destination(nil)
                    ForEach(moveDestinations) { target in
                        Divider().overlay(GlamoStyle.line).padding(.horizontal, 12)
                        destination(target)
                    }
                }
                .glamoGlass(in: RoundedRectangle(cornerRadius: 16), tint: GlamoStyle.surface)
            }
        }
    }

    private var currentLocation: UUID? {
        switch current {
        case .file(let file): file.folderID
        case .folder(let folder): folder.parentID
        }
    }

    private var moveSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: currentName).font(.glam(.headline)).fixedSize(horizontal: false, vertical: true)
            Divider().overlay(GlamoStyle.line)
            VStack(alignment: .leading, spacing: 3) {
                LocalizedText("Current location")
                    .font(.glam(.caption, weight: .semibold)).foregroundStyle(GlamoStyle.secondary)
                Text(verbatim: movePath(library.folderPath(to: currentLocation)))
                    .font(.glam(.subheadline, weight: .medium)).foregroundStyle(GlamoStyle.ink)
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
        .padding(14)
        .glamoGlass(in: RoundedRectangle(cornerRadius: 20), tint: GlamoStyle.paperMuted, mediaBackdrop: true)
    }

    private var moveDestinations: [MoveDestination] {
        library.folders.filter { canMove(into: $0.id) }
            .map { MoveDestination(folder: $0, path: library.folderPath(to: $0.id)) }
            .sorted { first, second in
                for (left, right) in zip(first.path, second.path) where left.id != right.id {
                    let order = left.name.localizedStandardCompare(right.name)
                    return order == .orderedSame ? left.id.uuidString < right.id.uuidString : order == .orderedAscending
                }
                return first.path.count < second.path.count
            }
    }

    private var filesTitle: String {
        L10n.text("On this device", language: AppLanguage.from(locale))
    }

    private func movePath(_ folders: [VideoFolder]) -> String {
        ([filesTitle] + folders.map(\.name)).joined(separator: " / ")
    }

    @ViewBuilder private func removalActions(disabled: Bool) -> some View {
        Button(action: returnToActions) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
        Button(role: .destructive) {
            perform {
                switch current {
                case .file(let file): library.delete(file)
                case .folder(let folder): try library.removeFolder(folder.id)
                }
                dismiss()
            }
        } label: { LocalizedText("Delete") }
        .buttonStyle(DriveDialogButtonStyle(destructive: true)).disabled(disabled)
    }

    @ViewBuilder private var errorMessage: some View {
        if let error { ErrorNote(message: error) }
    }

    private var removalDetails: (title: String, explanation: String, containsItems: Bool) {
        switch current {
        case .file:
            return ("Delete local copy", "This deletes the file from Ecloud. Any original in Photos or Files stays there.", false)
        case .folder(let folder):
            let containsItems = library.directItemCount(in: folder) > 0
            let explanation = containsItems
                ? "Files and subfolders will move up one level. No files will be deleted."
                : "The empty folder will be removed from Ecloud."
            return ("Delete folder", explanation, containsItems)
        }
    }

    private func destination(_ target: MoveDestination?) -> some View {
        let folderID = target?.id
        let isCurrentLocation = folderID == currentLocation
        let ancestors = target.map { Array($0.path.dropLast()) } ?? []
        let indent = CGFloat(min(ancestors.count, 3)) * 8
        let usesStackedLayout = typeSize >= .xxLarge
        let layout = usesStackedLayout ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                       : AnyLayout(HStackLayout(spacing: 8))
        return Button {
            perform {
                switch current {
                case .file(let file): try library.moveFile(file.id, into: folderID)
                case .folder(let folder): try library.moveFolder(folder.id, into: folderID)
                }
                dismiss()
            }
        } label: {
            layout {
                HStack(spacing: 8) {
                    DriveFolderCover(url: library.folderCoverURL(folderID))
                        .frame(width: 36, height: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: target?.folder.name ?? filesTitle)
                            .font(.glam(.subheadline, weight: .semibold)).foregroundStyle(GlamoStyle.ink)
                        if target != nil {
                            Text(verbatim: movePath(ancestors))
                                .font(.glam(.footnote)).foregroundStyle(GlamoStyle.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                LocalizedText(isCurrentLocation ? "Current location" : "Move here")
                    .font(.glam(.footnote, weight: .semibold))
                    .foregroundStyle(isCurrentLocation ? GlamoStyle.secondary : GlamoStyle.accent)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: !usesStackedLayout, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(isCurrentLocation ? GlamoStyle.raised : GlamoStyle.accent.opacity(0.09), in: Capsule())
            }
            .padding(.leading, 12 + indent).padding(.trailing, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(PressStyle()).disabled(isCurrentLocation)
    }

    private func canMove(into folderID: UUID) -> Bool {
        guard case .folder(let folder) = current else { return true }
        return !library.folderPath(to: folderID).contains { $0.id == folder.id }
    }

    private func shareFile(_ file: PracticeRecording) {
        guard !sharing, share == nil else { return }
        shareError = nil
        shareOutcome = nil
        sharePresentationID = nil
        guard commerce.canExportMedia else {
            pausePlayback()
            paywall = true
            return
        }
        error = nil
        shareByteCount = file.byteCount
            ?? (try? library.url(for: file).resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        sharing = true
        Task {
            defer { sharing = false }
            do {
                let file = SharedFile(url: try await library.shareFile(for: file, commerce: commerce), recordingID: file.id)
                sharePresentationID = file.id
                share = file
            } catch {
                let message = DeviceSpaceFailure.description(for: error)
                shareError = message
                showingDeviceSpace = message == DeviceSpaceFailure.message
            }
        }
    }

    private func perform(_ work: () throws -> Void) {
        error = nil
        do { try work() }
        catch { self.error = DeviceSpaceFailure.description(for: error) }
    }
}

struct DriveDeviceSpaceNotice: View {
    @Environment(\.dismiss) private var dismiss
    var message = DeviceSpaceFailure.message

    var required: Int64?
    @State private var available: Int64?
    @State private var managing = false

    var body: some View {
        if managing {
            StorageManagementSheet()
        } else {
            VStack(alignment: .leading, spacing: 12) {
                LocalizedText("Not enough device space").driveFont(17, relativeTo: .headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if message != DeviceSpaceFailure.message {
                    LocalizedText(message).driveFont(14, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                }
                if let required, required > 0 { LocalizedText("Required: %@", driveBytes(required)) }
                if let available { LocalizedText("Available: %@", driveBytes(available)) }
                Button { managing = true } label: { LocalizedText("Manage files") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
                Button { dismiss() } label: { LocalizedText("Cancel") }
                    .buttonStyle(DriveDialogButtonStyle())
            }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).padding(20)
            .task {
                available = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
            }
        }
    }
}

struct DriveNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let startingName: String
    let save: (String) throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            LocalizedText(title).driveFont(20, relativeTo: .headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
            DriveNameForm(startingName: startingName, creatingFolder: startingName.isEmpty, cancel: { dismiss() }) { name in
                try save(name)
                dismiss()
            }
        }.padding(16).foregroundStyle(DriveStyle.ink)
    }
}

struct DriveNameForm: View {
    let creatingFolder: Bool
    let cancel: () -> Void
    let save: (String) throws -> Void
    private let startingName: String
    @State private var name: String
    @State private var error: String?
    @State private var editedName = false
    private let suffix: String

    init(startingName: String, creatingFolder: Bool = false, file: Bool = false, cancel: @escaping () -> Void,
         save: @escaping (String) throws -> Void) {
        self.startingName = startingName
        self.creatingFolder = creatingFolder
        self.cancel = cancel
        self.save = save
        let ext = file ? (startingName as NSString).pathExtension : ""
        let ending = ext.isEmpty ? "" : "." + ext
        suffix = ending
        _name = State(initialValue: String(startingName.dropLast(ending.count)))
    }

    private var proposed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) + suffix }
    private var unchanged: Bool { !creatingFolder && proposed == startingName }
    private var nameIsEmpty: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var fieldTitle: String { creatingFolder ? "Enter folder name" : "New name" }
    private var validationMessage: String? {
        error ?? (nameIsEmpty && (editedName || !creatingFolder)
            ? (creatingFolder ? "Enter a folder name." : "Enter a new name.") : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !creatingFolder {
                VStack(alignment: .leading, spacing: 3) {
                    LocalizedText("Current name").driveFont(12, relativeTo: .caption, weight: .medium)
                    Text(verbatim: startingName).driveFont(14, relativeTo: .subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }.foregroundStyle(DriveStyle.secondary).accessibilityElement(children: .combine)
                    .padding(.horizontal, 16)
            }
            VStack(alignment: .leading, spacing: 6) {
                LocalizedText(creatingFolder ? "Folder name" : fieldTitle).driveFont(12, relativeTo: .caption, weight: .medium)
                    .accessibilityHidden(true)
                FileNameField(title: fieldTitle, value: $name, suffix: suffix, submit: commit)
                if let validationMessage { ErrorNote(message: validationMessage).fixedSize(horizontal: false, vertical: true) }
            }
            .padding(.horizontal, 16)
            DriveDialogActions {
                Button(action: cancel) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                Button(action: commit) { LocalizedText(creatingFolder ? "Create folder" : "Save name") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true)).disabled(nameIsEmpty || unchanged)
            }
        }
        .onChange(of: name) { _, _ in editedName = true; error = nil }
    }

    private func commit() {
        guard !nameIsEmpty else { editedName = true; return }
        error = nil
        guard !unchanged else { return }
        do { try save(proposed) }
        catch { self.error = DeviceSpaceFailure.description(for: error) }
    }
}

extension FileViewingPosition {
    var fraction: Double { duration > 0 ? min(1, max(0, seconds / duration)) : 0 }
    var resumeLabel: String {
        L10n.format("Resume at %@ · %@", [DriveRemoteVideoRows.time(seconds), DriveRemoteVideoRows.time(duration)])
    }
}
