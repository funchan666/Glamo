import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import AVFoundation

struct DriveBrowser: View {
    private enum ImportSource { case files, photos, newFolder, upload(CloudUploadSource, ServiceID?) }
    enum Surface {
        case files(search: () -> Void, profile: () -> Void)
        case search(focusRequest: Binding<Bool>, browse: () -> Void, profile: () -> Void)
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
    @EnvironmentObject private var feedback: DriveFeedback
    @AppStorage("drive.local.order") private var order = 0
    @State private var scope = FileScope.all
    @State private var loadingSurface = false
    @State private var selecting = false
    @State private var batchSelecting = false
    @State private var pickedOffline = Set<String>()
    @State private var picked = Set<UUID>()
    @State private var batch = false
    @State private var batchCompleted = false
    @State private var deleting = false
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
        let list = library.folders.filter { entry in
            !feedback.hidden(entry.id.uuidString) && (searchTerm.isEmpty ? scope == .all && entry.parentID == currentFolderID : entry.name.localizedStandardContains(searchTerm))
        }
        if order == 0 { return Array(list.reversed()) }
        let sizes = order == 2 ? Dictionary(uniqueKeysWithValues: list.map { ($0.id, library.batchSize([.folder($0)]) ?? 0) }) : [:]
        return list.sorted {
            if order == 2 { return (sizes[$0.id] ?? 0) > (sizes[$1.id] ?? 0) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var visibleFiles: [PracticeRecording] {
        library.movies.filter { movie in
            guard !feedback.hidden(movie.id.uuidString) else { return false }
            if !searchTerm.isEmpty { return movie.displayName.localizedStandardContains(searchTerm) }
            return scope.accepts(movie.isAudio ? .audio : .videos) && movie.folderID == currentFolderID
        }.sorted { a, b in
            if order == 2 { return (a.byteCount ?? 0) > (b.byteCount ?? 0) }
            if order == 1 {
                let order = a.displayName.localizedStandardCompare(b.displayName)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return a.date > b.date
        }
    }

    private var remoteFiles: [LessonClip] {
        library.favorites.filter { clip in
            guard !feedback.hidden("offline-" + clip.id) else { return false }
            if !searchTerm.isEmpty { return clip.title.localizedStandardContains(searchTerm) }
            return scope.accepts(.videos) && library.savedVideo(clip.id)?.folderID == currentFolderID
        }.sorted { a, b in
            if order == 2 { return (library.savedVideo(a.id)?.byteCount ?? 0) > (library.savedVideo(b.id)?.byteCount ?? 0) }
            if order == 1 { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            return (library.savedVideo(a.id)?.addedAt ?? .distantPast) > (library.savedVideo(b.id)?.addedAt ?? .distantPast)
        }
    }
    private var packageCollections: [DriveCollection] {
        guard (currentFolderID == nil && scope == .all) || !searchTerm.isEmpty else { return [] }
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
                case .search(let focusRequest, let browse, let profile):
                    searchWorkspace(folders: folders, movies: movies, width: paneWidth,
                                    canUseGrid: canUseGrid, focusRequest: focusRequest, browse: browse, profile: profile)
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
        .task(id: isActive) {
            guard isActive else { loadingSurface = false; return }
            if case .search = surface, !searchTerm.isEmpty || searchFocused { return }
            loadingSurface = true
            try? await Task.sleep(for: .milliseconds(140))
            loadingSurface = false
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
            VStack(alignment: .leading, spacing: 10) {
                SheetHeading(title: "Clear recent searches?", inset: false) { confirmingClearSearches = false }
                    .padding(.bottom, 5)
                LocalizedText("This removes your searches from this device. Your files won’t change.")
                    .dialogMessageStyle()
                DriveDialogActions {
                    Button { confirmingClearSearches = false } label: { LocalizedText("Cancel") }
                        .buttonStyle(DriveDialogButtonStyle())
                    Button {
                        recentSearchData = Data()
                        confirmingClearSearches = false
                    } label: { LocalizedText("Clear") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
                }
            }.padding(20)
        }
        .driveDialog(isPresented: $showingSearchGuide, maxWidth: 460, onDismiss: {
            if isActive { searchFocused = true }
        }) { VideoSearchGuideSheet() }
    }

    private func searchWorkspace(folders: [VideoFolder], movies: [PracticeRecording],
                                 width: CGFloat, canUseGrid: Bool, focusRequest: Binding<Bool>,
                                 browse: @escaping () -> Void, profile: @escaping () -> Void) -> some View {
        let hasItems = !folders.isEmpty || !movies.isEmpty || !remoteFiles.isEmpty || !packageCollections.isEmpty
        let candidates = folders.map(DriveItem.folder) + movies.map(DriveItem.file)
        let selected = candidates.filter { picked.contains($0.id) }
        let hasHistory = !recentSearches.isEmpty
        let compact = verticalSizeClass == .compact
        let searchOpen = searchFocused || confirmingClearSearches || showingSearchGuide

        return VStack(spacing: 0) {
            if !searchOpen && searchTerm.isEmpty {
                DriveWorkspaceHeader(title: "Home") {
                    IconButton(symbol: .driveActivity, label: "Transfers", action: showActivity)
                        .driveToolSurface(in: Circle()).overlay(alignment: .topTrailing) { TransferBadge(dot: true) }
                    DriveProfileButton(action: profile)
                }.padding(.horizontal, DriveStyle.pageInset).frame(minHeight: 60)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 8) {
                    IconButton(symbol: .back, label: "Back", glyphSize: 13, action: leaveSearch).driveToolSurface(in: Circle())
                    LocalizedText("Search").driveFont(18, relativeTo: .headline, weight: .bold)
                        .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
                    searchHelpButton
                }.padding(.horizontal, DriveStyle.pageInset).frame(minHeight: 60)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            searchBar(compact: width < 360 || typeSize >= .xxLarge)
                .padding(.horizontal, DriveStyle.pageInset)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
                .background(DriveStyle.background, ignoresSafeAreaEdges: [.horizontal, .top])

            GeometryReader { contentSpace in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let searchError { ErrorNote(message: searchError) }
                        if needsSearchConnection, api.session == nil { ConnectionPanel() }
                        importStatus
                        if searchOpen && hasHistory && searchTerm.isEmpty {
                            recentSearchHistory
                                .keyboardInputRegion("drive-search-input")
                        }
                        if !searchOpen && folder == nil && (!showingMatches || searchTerm.isEmpty) {
                            if loadingSurface { FileSkeleton(home: true) }
                            else { HomeHistory(play: play, search: { searchFocused = true }, browse: browse) }
                        } else if showingMatches && !searchTerm.isEmpty {
                            let owner = api.session?.userId
                            let matches = owner.map { inventory.matchingFiles(searchTerm, owner: $0) } ?? []
                            if let owner, !matches.isEmpty {
                                Text(verbatim: L10n.text("Cloud drive") + " (\(matches.count))").driveFont(19, relativeTo: .headline, weight: .bold)
                                CloudDriveListing(owner: owner, parentID: nil, history: matches, searchPaths: true)
                                    .id(CloudDriveSearchScope(owner: owner, text: searchTerm))
                            }
                            if hasItems {
                                Text(verbatim: L10n.text("On this device") + " (\(candidates.count + remoteFiles.count + packageCollections.count))")
                                    .driveFont(19, relativeTo: .headline, weight: .bold)
                                itemList(folders: folders, movies: movies)
                            } else if matches.isEmpty, searchError == nil {
                                if inventory.isRefreshing {
                                    FileSkeleton().frame(maxWidth: .infinity)
                                } else {
                                    DriveWorkspaceEmpty(artwork: "DriveSearchEmptyArtwork",
                                                        artworkWidth: min(width * 0.36, contentSpace.size.height * 0.34, 136),
                                                        title: "No matching files",
                                                        message: "Try a file name or paste an https:// link.") { EmptyView() }
                                        .frame(minHeight: max(0, contentSpace.size.height - 36 - bottomOverlayInset))
                                }
                            }
                        } else if let folder {
                            filesFolderHeader(folder)
                            if hasItems || scope != .all || selecting {
                                fileListToolbar(canUseGrid: canUseGrid)
                                itemList(folders: folders, movies: movies)
                            } else {
                                emptyOpenedFolder
                            }
                        } else if !hasHistory {
                            DriveWorkspaceEmpty(artwork: "DriveSearchEmptyArtwork",
                                                artworkWidth: min(width * 0.36, contentSpace.size.height * 0.34, 136),
                                                title: "No recent searches",
                                                message: "Try a file name or paste an https:// link.") { EmptyView() }
                                .frame(minHeight: max(0, contentSpace.size.height - 36 - bottomOverlayInset))
                        }
                    }
                    .padding(.horizontal, DriveStyle.pageInset)
                    .padding(.top, compact ? 4 : (searchOpen || !searchTerm.isEmpty ? 6 : 20)).padding(.bottom, 24 + bottomOverlayInset)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .refreshable {
                    loadingSurface = true
                    defer { loadingSurface = false }
                    if let owner = api.session?.userId { try? await inventory.refresh(api: api, owner: owner, force: true) }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            localActions(selected, candidates: candidates, visible: selecting && folder != nil)
        }
        .driveBatchDialog(isPresented: $batch, bottom: !deleting, onDismiss: finishBatch) {
            LocalBatchPanel(items: selected, offline: remoteFiles.filter { pickedOffline.contains($0.id) }, deleting: deleting) { batchCompleted = true }
        }
        .onChange(of: selecting) { _,_ in picked.removeAll(); pickedOffline.removeAll() }
        .onChange(of: scope) { _,_ in picked.removeAll(); pickedOffline.removeAll() }
        .onChange(of: currentFolderID) { _,_ in scope = .all; selecting = false }
        .onChange(of: searchTerm) { _,_ in selecting = false }
        .onAppear { query = linkDraft }
        .task(id: isActive && focusRequest.wrappedValue) {
            guard isActive, focusRequest.wrappedValue, !Task.isCancelled else { return }
            focusRequest.wrappedValue = false
            searchFocused = true
        }
        .dismissKeyboardOnOutsideTap($searchFocused, scope: "drive-search-input")
        .accessibilityAction(.escape) { leaveSearch() }
    }

    private func finishBatch() {
        guard batchCompleted else { return }
        batchCompleted = false
        selecting = false
    }

    private func localActions(_ selected: [DriveItem], candidates: [DriveItem], visible: Bool) -> some View {
        ZStack {
            if visible {
                let saved = Set(remoteFiles.map(\.id))
                let chosen = pickedOffline.intersection(saved)
                let count = selected.count + chosen.count
                let total = candidates.count + saved.count
                SelectionBar(count: count, total: total, size: library.batchSize(selected, offline: chosen),
                             all: {
                                 picked = count == total ? [] : Set(candidates.map(\.id))
                                 pickedOffline = count == total ? [] : saved
                             }, move: { deleting = false; batch = true }, remove: { deleting = true; batch = true },
                             cancel: { selecting = false })
                    .padding(.bottom, max(0, bottomOverlayInset - 18))
                    .transition(.driveNotice)
            }
        }
        .driveAnimation(visible)
    }

    private func fileWorkspace(folders: [VideoFolder], movies: [PracticeRecording], canUseGrid: Bool,
                               width: CGFloat, height: CGFloat, search: @escaping () -> Void,
                               profile: @escaping () -> Void) -> some View {
        let hasItems = !folders.isEmpty || !movies.isEmpty || !remoteFiles.isEmpty || !packageCollections.isEmpty
        let candidates = folders.map(DriveItem.folder) + movies.map(DriveItem.file)
        let selected = candidates.filter { picked.contains($0.id) }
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
            .opacity(batchSelecting ? 0 : 1).allowsHitTesting(!batchSelecting).accessibilityHidden(batchSelecting)
            .padding(.horizontal, DriveStyle.pageInset).padding(.vertical, 8)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if folder == nil && !batchSelecting { storageSelector }
                    importStatus
                    if folder == nil && showsCloudFiles {
                        if let owner = api.session?.userId {
                            CloudDriveListing(owner: owner, parentID: 0, refresh: cloudRefresh, canUseGrid: canUseGrid,
                                              emptyAction: canAddFiles ? { openImportSources() } : nil,
                                              browseDevice: { showsCloudFiles = false })
                                .id(owner)
                                .driveDialog(isPresented: $creatingCloudFolder) {
                                    CloudDriveEditor(owner: owner, parentID: 0, node: nil)
                                }
                        } else {
                            ConnectionPanel(forCloudDrive: true, browseDevice: { showsCloudFiles = false })
                        }
                    } else if loadingSurface || (library.importingVideo && !hasItems) {
                        fileListToolbar(canUseGrid: canUseGrid, loading: true)
                        FileSkeleton(grid: canUseGrid && prefersGrid)
                    } else if hasItems || scope != .all || selecting {
                        fileListToolbar(canUseGrid: canUseGrid).padding(.top, 4)
                        if !hasItems { LocalizedText("No matching files").foregroundStyle(DriveStyle.secondary) }
                        if prefersGrid && canUseGrid {
                            if !folders.isEmpty { folderShelf(folders, tile: true) }
                            if !movies.isEmpty { videoFiles(movies, canUseGrid: canUseGrid) }
                            if !remoteFiles.isEmpty { DriveRemoteVideoRows(clips: remoteFiles, rowInset: 6, selection: selecting ? $pickedOffline : nil) }
                            if !selecting && !packageCollections.isEmpty { DriveCollectionRows(collections: packageCollections) }
                        } else {
                            itemList(folders: folders, movies: movies)
                        }
                    } else if folder != nil {
                        FileTools(scope: $scope, sorting: $order, selecting: $selecting, grid: prefersGrid, canGrid: canUseGrid, empty: true) {
                            useGrid.toggle()
                        }
                        .padding(.top, 4)
                        emptyOpenedFolder
                    } else {
                        FileTools(scope: $scope, sorting: $order, selecting: $selecting, grid: prefersGrid, canGrid: canUseGrid, empty: true) {
                            useGrid.toggle()
                        }
                        DriveWorkspaceEmpty(artwork: "DriveImportArtwork", artworkWidth: min(width * 0.38, height * 0.3, 144),
                                            title: "No files on this device", message: "Add files to get started.") {
                            Button { openImportSources() } label: { LocalizedText("Import files") }
                                .buttonStyle(DrivePrimaryButtonStyle()).disabled(!canAddFiles)
                        }
                        .padding(.horizontal, DriveStyle.pageInset)
                    }
                }
                .padding(.horizontal, DriveStyle.pageInset).padding(.bottom, 24 + bottomOverlayInset)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                localActions(selected, candidates: candidates, visible: selecting && (!showsCloudFiles || folder != nil))
            }
            .selectionHost(inset: bottomOverlayInset)
            .driveBatchDialog(isPresented: $batch, bottom: !deleting, onDismiss: finishBatch) {
                LocalBatchPanel(items: selected, offline: remoteFiles.filter { pickedOffline.contains($0.id) }, deleting: deleting) { batchCompleted = true }
            }
            .onChange(of: selecting) { _,_ in picked.removeAll(); pickedOffline.removeAll() }
            .onChange(of: scope) { _,_ in picked.removeAll(); pickedOffline.removeAll() }
            .onChange(of: currentFolderID) { _,_ in scope = .all; selecting = false }
            .onChange(of: showsCloudFiles) { _,_ in selecting = false }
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
        .transformPreference(FileSelectionActive.self) { $0 = $0 || selecting }
        .selectionTitleHost()
        .onPreferenceChange(FileSelectionActive.self) { batchSelecting = $0 }
    }

    private var storageSelector: some View {
        HStack(spacing: 2) {
            storageButton("Cloud drive", cloud: true)
            storageButton("On this device", cloud: false)
        }
        .selectionIndicator(showsCloudFiles) {
            RoundedRectangle(cornerRadius: 14).fill(Color(red: 218/255, green: 235/255, blue: 1))
        }
        .padding(3)
        .driveToolSurface(in: RoundedRectangle(cornerRadius: 17))
    }

    private func storageButton(_ title: String, cloud: Bool) -> some View {
        let selected = showsCloudFiles == cloud
        return Button { showsCloudFiles = cloud } label: {
            LocalizedText(title)
                .driveFont(15, relativeTo: .subheadline, weight: selected ? .semibold : .regular)
                .foregroundStyle(selected ? DriveStyle.link : DriveStyle.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: 42)
                .contentShape(Rectangle().inset(by: -1))
        }
        .buttonStyle(PressStyle())
        .selectionTarget(selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func filesFolderHeader(_ folder: VideoFolder) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                IconButton(symbol: .back, label: "Parent folder", tint: DriveStyle.ink, glass: true, glyphSize: 13) {
                    openParent(of: folder)
                }
                FolderHeading(location: "On this device", count: library.directItemCount(in: folder),
                              bytes: library.batchSize([.folder(folder)]))
                addFilesButton(glass: true)
            }
            let path = library.folderPath(to: folder.id)
            FolderTrail(labels: [L10n.text("On this device")] + path.map(\.name)) { i in
                currentFolderID = i == 0 ? nil : path[i-1].id
            }
            .padding(.top, -4)
            .padding(.bottom, -10.5)
        }
    }

    private func itemList(folders: [VideoFolder], movies: [PracticeRecording]) -> some View {
        let localItems = folders.map(DriveItem.folder) + movies.map(DriveItem.file)
        let savedItems = remoteFiles
        let collections = selecting ? [] : packageCollections
        return VStack(spacing: 0) {
            if !localItems.isEmpty {
                DriveGroupedRows(items: localItems) { item in
                    switch item {
                    case .folder(let folder): folderCell(folder, tile: false)
                    case .file(let movie): fileCell(movie, queue: movies, tile: false)
                    }
                    if !searchTerm.isEmpty {
                        let parent: UUID? = { switch item { case .folder(let f): return f.parentID; case .file(let f): return f.folderID } }()
                        Text(verbatim: ([L10n.text("On this device")] + library.folderPath(to: parent).map(\.name)).joined(separator: " / "))
                            .font(.glam(.caption)).foregroundStyle(DriveStyle.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if !savedItems.isEmpty {
                if !localItems.isEmpty { DriveRowSeparator() }
                DriveRemoteVideoRows(clips: savedItems, rowInset: 6, selection: selecting ? $pickedOffline : nil, showLocation: !searchTerm.isEmpty)
            }
            if !collections.isEmpty {
                if !localItems.isEmpty || !savedItems.isEmpty { DriveRowSeparator() }
                DriveCollectionRows(collections: collections)
            }
        }
    }

    private func fileListToolbar(canUseGrid: Bool, includesLibraryActions: Bool = false,
                                 loading: Bool = false) -> some View {
        VStack(spacing: 0) {
            if includesLibraryActions && folder == nil {
                HStack { addFilesButton(glass: true); newFolderButton; Spacer() }
            }
            FileTools(scope: $scope, sorting: $order, selecting: $selecting, grid: prefersGrid, canGrid: canUseGrid, loading: loading) {
                if usesVideoWindow { usesVideoGrid.toggle() } else { useGrid.toggle() }
            }
        }
    }

    private func select(_ id: UUID) {
        if !picked.insert(id).inserted { picked.remove(id) }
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
        VStack(alignment: .leading, spacing: 10) {
            SheetHeading(title: uploadOnly ? "Upload to Ecloud" : addingInCloud ? "Add files" : "Import files",
                         inset: false) { choosingImportSource = false }
            if addingInCloud {
                if !uploadOnly {
                    LocalizedText("Cloud drive").driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                }
                importSourceButton(.upload(.photos, api.session?.userId), title: "Upload from Photos",
                                   detail: "Choose photos or videos.", glyph: .photo)
                    .disabled(api.session == nil)
                    .accessibilityIdentifier("cloud.uploadPhotos")
                importSourceButton(.upload(.files, api.session?.userId), title: "Upload from Files",
                                   detail: "Choose files to upload to your cloud drive.", glyph: .driveFolder)
                    .disabled(api.session == nil)
                    .accessibilityIdentifier("cloud.uploadFiles")
                importSourceButton(.upload(.folder, api.session?.userId), title: "Upload folder",
                                   detail: "Keep files and subfolders together.", glyph: .driveFolder)
                    .disabled(api.session == nil)
                    .accessibilityIdentifier("cloud.uploadFolder")
            }
            if addingInCloud && !uploadOnly { newFolderAction }
            if !uploadOnly && !addingInCloud {
                LocalizedText("On this device").driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                importSourceButton(.photos, title: "Import from Photos", detail: "Choose a file from Photos.",
                                   glyph: .photo)
                    .accessibilityIdentifier("video.importPhotos")
                importSourceButton(.files, title: "Import from Files", detail: "Choose one or more files.",
                                   glyph: .driveFolder)
                    .accessibilityIdentifier("video.importFiles")
            }
            if case .files = surface, !addingInCloud, !uploadOnly {
                newFolderAction
            }
        }.padding(20).foregroundStyle(DriveStyle.ink)
    }

    private var newFolderAction: some View {
        DriveSourceRow(title: "New folder", glyph: .driveAdd) { chooseImportSource(.newFolder) }
            .disabled(addingInCloud && api.session == nil)
    }

    private var addingInCloud: Bool {
        if case .files = surface { return showsCloudFiles && currentFolderID == nil }
        return false
    }

    private func importSourceButton(_ source: ImportSource, title: String, detail: String, glyph: GlamoGlyph) -> some View {
        DriveSourceRow(title: title, glyph: glyph) { chooseImportSource(source) }
            .accessibilityHint(Text(verbatim: L10n.text(detail)))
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
        case .upload(let kind, let owner):
            guard let owner, owner == api.session?.userId else { return }
            picker.openUpload(owner: owner, source: kind)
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
        HStack(spacing: 8) {
            searchField(compact: compact)
            searchPasteButton
                .background(Color(red: 231/255, green: 242/255, blue: 1), in: RoundedRectangle(cornerRadius: 14))
        }.frame(minHeight: 44).padding(.bottom, 4)
        .keyboardInputRegion("drive-search-input")
    }

    private func searchField(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        return HStack(spacing: 0) {
            Glyph(symbol: .search, size: 20, tint: DriveStyle.ink)
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .onTapGesture { searchFocused = true }
                .accessibilityHidden(true)
            TextField("", text: $query)
                .focused($searchFocused)
                .submitLabel(.search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit(submitSearch)
                .driveFieldPrompt(compact ? "Search" : "Search files or paste https:// link",
                                  isEmpty: query.isEmpty) {
                    searchFocused = true
                }
                .driveFont(16, relativeTo: .body)
                .lineLimit(1).minimumScaleFactor(0.9).tracking(-0.15)
                .frame(minHeight: 44)
                .accessibilityLabel("Search files or paste https:// link")
                .accessibilityIdentifier("drive.search")
                .padding(.trailing, 8)
            if !query.isEmpty {
                IconButton(symbol: .close, label: "Clear search", tint: DriveStyle.secondary, glyphSize: 12) {
                    query = ""
                    searchFocused = true
                }.padding(.trailing, 9)
            }
        }
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .background(.white, in: shape)
        .overlay {
            shape.strokeBorder(searchFocused ? DriveStyle.accent : .black.opacity(0.06))
                .allowsHitTesting(false)
        }
    }

    private var searchPasteButton: some View {
        IconButton(symbol: .copy, label: "Paste", tint: DriveStyle.link, glyphSize: 18, action: pasteSearch)
            .disabled(library.importingVideo)
            .accessibilityIdentifier("home.pasteLink")
    }

    private var searchHelpButton: some View {
        IconButton(symbol: .help, label: "How to search", tint: DriveStyle.secondary, glyphSize: 16) {
            showingSearchGuide = true
        }.driveToolSurface(in: Circle()).accessibilityIdentifier("home.linkHelp")
    }

    private var canSubmitSearch: Bool { !searchTerm.isEmpty && searchRequest == nil && !library.importingVideo }

    private func leaveSearch() {
        query = ""; linkDraft = ""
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
        if isWebLink(text) { submitSearch() } else { searchFocused = true; showingMatches = true }
    }

    private func isWebLink(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
    }

    private func submitSearch() {
        guard let text = query.nilIfBlank, canSubmitSearch else { return }
        searchFocused = false
        showingMatches = false
        rememberSearch()
        guard isWebLink(text) else { showingMatches = true; return }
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
        let heading = LocalizedText("Recent searches").driveFont(19.2, relativeTo: .headline, weight: .bold).tracking(-0.32)
            .foregroundStyle(DriveStyle.ink).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
        let clear = Button {
            searchFocused = false
            confirmingClearSearches = true
        } label: {
            LocalizedText("Clear")
                .driveFont(16, relativeTo: .body, weight: .medium)
                .foregroundStyle(DriveStyle.link)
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
            .padding(.top, 7).padding(.bottom, 6)

            ForEach(searches, id: \.self) { term in
                DriveSwipe(remove: {
                    if let encoded = try? JSONEncoder().encode(recentSearches.filter { $0 != term }) {
                        recentSearchData = encoded
                    }
                }) {
                    Button {
                        query = term
                        submitSearch()
                    } label: {
                        HStack(spacing: 10) {
                            Glyph(symbol: .driveRecent, size: 23, tint: DriveStyle.link)
                            Text(verbatim: term).driveFont(15.36, relativeTo: .body)
                                .foregroundStyle(DriveStyle.ink).multilineTextAlignment(.leading)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Glyph(symbol: .back, size: 13, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                        }
                        .padding(.horizontal, 5).padding(.vertical, 6)
                        .frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(PressStyle())
                }.overlay(alignment: .bottom) {
                    if term != searches.last { DriveStyle.separator.frame(height: 0.5).allowsHitTesting(false) }
                }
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
            LocalizedText("Files").driveFont(15, relativeTo: .headline, weight: .bold).accessibilityAddTraits(.isHeader)
            LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted(.number.locale(locale)))
                .font(.glam(.caption)).foregroundStyle(GlamoStyle.secondary)
        }
    }

    private func folderShelf(_ entries: [VideoFolder], tile: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                LocalizedText("Folders").driveFont(15, relativeTo: .headline, weight: .bold).accessibilityAddTraits(.isHeader)
                LocalizedText(entries.count == 1 ? "%@ item" : "%@ items", entries.count.formatted())
                    .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
            }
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
        let coverHeight: CGFloat = tile ? 75.67 : 50
        let layout = tile ? AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
                          : AnyLayout(HStackLayout(spacing: 10))
        let open = Button {
            rememberSearch()
            currentFolderID = entry.id
            query = ""
            searchFocused = false
        } label: {
            layout {
                DriveFolderCover(url: library.folderCoverURL(entry.id), maxArtworkWidth: tile ? 68 : 44)
                    .frame(width: tile ? 68 : 50, height: coverHeight)
                    .frame(maxWidth: tile ? .infinity : nil, alignment: .center)
                VStack(alignment: .leading, spacing: tile ? 4 : 2) {
                    Text(verbatim: entry.name)
                        .driveFont(tile ? 14.24 : 15.36, relativeTo: .subheadline, weight: tile ? .semibold : .regular)
                        .foregroundStyle(DriveStyle.ink).multilineTextAlignment(.leading)
                        .lineLimit(tile ? 2 : 1).frame(minHeight: tile ? 20 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                    let count = library.directItemCount(in: entry)
                    LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted())
                        .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                }
                .padding(.trailing, tile ? 34 : 0).frame(minHeight: tile ? 40 : nil, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, tile ? 10 : 6).padding(.trailing, tile ? 10 : 0)
            .padding(.top, tile ? 8 : 5).padding(.bottom, tile ? 10 : 5)
            .frame(minHeight: tile ? 56 : 68)
            .contentShape(Rectangle())
        }.buttonStyle(PressStyle())
        let more = Group {
            if tile {
                IconButton(symbol: .driveMore, label: "Folder options", tint: DriveStyle.secondary,
                           glyphSize: 14) { options = .folder(entry) }
            } else {
                DriveListOptionsButton(item: .folder(entry), pausePlayback: pausePlayback) {
                    options = .folder(entry)
                }
            }
        }
        .accessibilityValue(Text(verbatim: entry.name))
        .opacity(selecting ? 0 : 1)
        return Pickable(active: selecting, selected: picked.contains(entry.id), grid: tile, label: entry.name, toggle: { select(entry.id) }) {
            if tile {
                ZStack(alignment: .topTrailing) {
                    open.frame(maxWidth: .infinity, alignment: .leading)
                    more.padding(.top, coverHeight + 3).padding(.trailing, 2)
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
        DriveWorkspaceEmpty(artwork: "DriveFolderArtwork", artworkWidth: 140, title: "This folder is empty",
                            message: "Add files to get started.") {
            Button { openImportSources() } label: { LocalizedText("Import files") }
                .buttonStyle(DrivePrimaryButtonStyle())
                .disabled(!canAddFiles)
        }.padding(.horizontal, DriveStyle.pageInset)
    }

    private var newFolderButton: some View {
        Button { showNewFolder = true } label: {
            LocalizedText("New folder")
        }.buttonStyle(CompactActionStyle())
    }

    private func fileCell(_ movie: PracticeRecording, queue: [PracticeRecording], tile: Bool, compactTile: Bool = false) -> some View {
        Pickable(active: selecting, selected: picked.contains(movie.id), grid: tile, label: movie.displayName.driveTitle, toggle: { select(movie.id) }) {
            DriveFileCell(movie: movie, tile: tile, compactTile: compactTile, selecting: selecting,
                          videoPreview: usesVideoWindow && !movie.isAudio, play: {
                rememberSearch()
                searchFocused = false
                play(movie, queue)
            }, options: { options = .file(movie) }, pauseForMenu: pausePlayback)
        }
    }
}

enum CloudUploadSource {
    case photos, files, folder

    static let fileTypes: [UTType] = [.data, .audiovisualContent, .movie, .video, .mpeg4Movie, .quickTimeMovie]
}

struct DriveMediaPicker {
    var showingFiles = false
    var showingPhotos = false
    var showingUploadFiles = false
    private(set) var pickingFolder = false
    var showingUploadPhotos = false
    private(set) var uploadOwner: ServiceID?

    var isPresented: Bool { showingFiles || showingPhotos || showingUploadFiles || showingUploadPhotos }

    mutating func openUpload(owner: ServiceID, source: CloudUploadSource) {
        guard !isPresented else { return }
        uploadOwner = owner
        pickingFolder = source == .folder
        if source == .photos { showingUploadPhotos = true }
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
    @EnvironmentObject private var feedback: DriveFeedback
    @State private var uploadingFiles: UploadSelection?
    @State private var uploadVideos: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $picker.showingUploadFiles,
                          allowedContentTypes: picker.pickingFolder ? [.folder] : CloudUploadSource.fileTypes,
                          allowsMultipleSelection: !picker.pickingFolder) { selection in
                switch selection {
                case .success(let urls):
                    guard let first = urls.first, let owner = picker.uploadOwner, api.session?.userId == owner else { return }
                    uploadingFiles = UploadSelection(source: picker.pickingFolder ? .folder(first) : .files(urls), owner: owner)
                case .failure(let failure):
                    if let message = DriveMediaPicker.errorMessage(failure) { feedback.notify(message) }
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
            .driveDialog(item: $uploadingFiles, bottom: true) { CloudUploadPanel(selection: $0, destination: destination) }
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
            .driveDialog(isPresented: $showingDeviceSpace) { DriveDeviceSpaceNotice(message: "Remove some local files before importing.", required: requiredBytes) }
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
    @EnvironmentObject private var feedback: DriveFeedback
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
        let local = library.recentlyPlayedFiles.filter { !feedback.hidden("view-" + $0.id.uuidString) }.sorted { ($0.viewing?.date ?? .distantPast) > ($1.viewing?.date ?? .distantPast) }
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
        Group {
            if let owner, space.owner == owner, space.hasCurrentInventory, !space.isRefreshing,
               space.refreshError == nil, space.recentSaves.isEmpty, local.isEmpty,
               remote.isEmpty, shared.isEmpty, cloud.isEmpty {
                Button(action: search) {
                    VStack(spacing: 12) {
                        Image("DriveHistoryArtwork").resizable().scaledToFit()
                            .frame(width: 132, height: 132).accessibilityHidden(true)
                        LocalizedText("No saved files yet").driveFont(20, relativeTo: .headline, weight: .bold)
                            .foregroundStyle(DriveStyle.ink)
                        LocalizedText("Files you save will appear here.").driveFont(16, relativeTo: .body)
                            .foregroundStyle(DriveStyle.secondary)
                    }
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14).frame(maxWidth: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle()).accessibilityHint(LocalizedStringKey("Search"))
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    heading("Saved History", removable: !space.recentSaves.isEmpty && space.owner == owner)
                    if let owner, space.owner == owner {
                        if !space.recentSaves.isEmpty {
                            CloudDriveListing(owner: owner, parentID: nil, history: space.recentSaves).id(owner)
                        } else if let error = space.refreshError {
                            ErrorNote(message: error)
                            ActionButton(title: "Try again", primary: false) { retry += 1 }
                        } else if space.isRefreshing || !space.hasCurrentInventory {
                            FileSkeleton()
                        } else { savedFilesPrompt }
                    } else { ConnectionPanel(forCloudDrive: true) }
                    heading("View History", removable: !cloud.isEmpty || !shared.isEmpty || !local.isEmpty).padding(.top, 8)
                    if let owner, !cloud.isEmpty { CloudDriveListing(owner: owner, parentID: nil, history: cloud, viewingHistory: true).id(owner) }
                    if let owner, !shared.isEmpty {
                        DriveRemoteVideoRows(clips: shared, viewingHistory: true)
                            .environment(\.sharedPreviewOwner, owner.value)
                    }
                    if !local.isEmpty {
                        DriveGroupedRows(items: Array(local.prefix(10))) { movie in
                            DriveSwipe(remove: {
                                let store = library
                                feedback.schedule(["view-" + movie.id.uuidString]) {
                                    try store.updateLibrary { data in
                                        if let i = data.movies.firstIndex(where: { $0.id == movie.id && $0.viewing?.date == movie.viewing?.date }) {
                                            data.movies[i].viewing = nil
                                        }
                                    }
                                }
                            }) { DriveFileCell(movie: movie, play: { play(movie, local) }) }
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
            }
        }
        .task(id: [owner?.value, space.owner?.value, String(api.cloudDriveRevision), String(retry)]) {
            guard let owner, space.owner == owner else { return }
            try? await space.refresh(api: api, owner: owner, force: retry > 0 && space.refreshError != nil)
        }
    }

    private func heading(_ title: String, removable: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            LocalizedText(title).driveFont(19.2, relativeTo: .headline, weight: .bold).tracking(-0.32)
                .frame(minHeight: 25).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if removable {
                LocalizedText("Swipe left to remove").driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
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
    var selecting = false
    var detail: String? = nil
    var videoPreview = false
    let play: () -> Void
    var options: (() -> Void)? = nil
    var pauseForMenu: (() -> Void)? = nil

    var body: some View {
        if let options {
            DriveBrowserFileCard(movie: movie, tile: tile, compactTile: compactTile, selecting: selecting, detail: detail,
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
            Text(verbatim: movie.displayName.driveTitle)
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
    let selecting: Bool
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
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack(alignment: .leading, spacing: 7) {
            Button(action: play) {
                GlamoStyle.raised.aspectRatio(compactTile ? 16.0 / 9.0 : 8.0 / 5.0, contentMode: .fit)
                    .overlay { DriveThumbnail(movie: movie) }.clipShape(RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(PressStyle()).accessibilityHidden(true)
            HStack(alignment: .top, spacing: 0) {
                Button(action: play) {
                    VStack(alignment: .leading, spacing: 4) {
                        title.frame(minHeight: 20)
                        metadata.lineLimit(1).frame(minHeight: 16)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 2).contentShape(Rectangle())
                }.buttonStyle(PressStyle())
                moreButton.frame(height: 20).padding(.trailing, -6)
            }
        }.padding(8).padding(.bottom, 2)
        .clipShape(shape)
        .driveCard(radius: 16)
    }

    private var listCard: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                                  : AnyLayout(HStackLayout(spacing: 12))
        return HStack(spacing: 2) {
            Button(action: play) {
                HStack(spacing: 6) {
                    layout {
                        DriveThumbnail(movie: movie)
                            .frame(width: 50, height: 50)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: movie.displayName.driveTitle)
                                .driveFont(15, relativeTo: .subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(DriveStyle.ink)
                            let size = detail == nil ? movie.byteCount.map(driveBytes) : nil
                            let parts = [detail, time, size].compactMap { $0?.nilIfBlank }
                            Text(verbatim: parts.joined(separator: " · "))
                                .driveFont(12, relativeTo: .caption).foregroundStyle(DriveStyle.secondary)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 6).padding(.vertical, 5)
                .frame(minHeight: 68)
                .contentShape(Rectangle())
            }.buttonStyle(PressStyle())
            if let pauseForMenu {
                DriveListOptionsButton(item: .file(movie), pausePlayback: pauseForMenu, fallback: options).opacity(selecting ? 0 : 1)
            } else {
                moreButton
            }
        }
    }

    private var title: some View {
        Text(verbatim: movie.displayName.driveTitle)
            .driveFont(14.24, relativeTo: .subheadline, weight: .semibold).foregroundStyle(GlamoStyle.ink)
            .multilineTextAlignment(.leading).lineLimit(tile ? 2 : 1)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var metadata: some View {
        DriveFileMetadata(movie: movie, detail: detail, showsDate: videoPreview)
    }

    private var moreButton: some View {
        IconButton(symbol: .driveMore, label: "File options", tint: DriveStyle.secondary, action: options).opacity(selecting ? 0 : 1)
            .accessibilityValue(Text(verbatim: movie.displayName.driveTitle))
    }
}

private struct DriveFileMetadata: View {
    let movie: PracticeRecording
    let detail: String?
    var showsDuration = true
    var showsDate = false
    @Environment(\.locale) private var locale
    var body: some View {
        let duration = showsDuration ? movie.duration.map(durationLabel) : nil
        let date = showsDate ? movie.date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(locale)) : nil
        let parts = if showsDate { [date].compactMap { $0 } }
                    else { [duration, detail ?? movie.byteCount.map(driveBytes)].compactMap { $0 } }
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
                        .frame(maxWidth: 680).frame(maxWidth: .infinity)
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

fileprivate enum TransferEntry: Identifiable {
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

    var running: Bool {
        if case .offline(let item) = self { return item.state == .queued || item.state == .downloading }
        return false
    }

    var removable: Bool {
        if case .offline(let item) = self { return item.state == .ready || item.state == .failed }
        return true
    }
}

enum DriveActivityFilter: String, CaseIterable {
    case all = "All"
    case uploads = "Uploads"
    case downloads = "Downloads"
    case imports = "Imports"
    case exports = "Exports"
    case failed = "Failed"

    var emptyArtwork: String {
        switch self {
        case .all: "DriveActivityArtwork"
        case .imports: "DriveImportArtwork"
        case .exports: "DriveExportArtwork"
        case .uploads: "DriveImportArtwork"
        case .downloads: "DriveDownloadArtwork"
        case .failed: "DriveAllClearArtwork"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "No transfers yet"
        case .imports: "No imported videos"
        case .exports: "No exported files"
        case .uploads: "No uploads yet"
        case .downloads: "No downloads yet"
        case .failed: "No failed transfers"
        }
    }

    var emptyMessage: String {
        switch self {
        case .all, .downloads, .failed: "New transfers will appear here."
        case .imports: "Import files from Files or Photos."
        case .exports: "Export a video or audio file to see it here."
        case .uploads: "Upload a file to your cloud drive."
        }
    }
}

@MainActor private struct TransferOverview {
    let library: LibraryStore
    let transfers: DriveTransfers
    let feedback: DriveFeedback
    let owner: ServiceID?
    var availableJobs: [CloudTransfer] {
        transfers.jobs.filter { $0.owner == owner && $0.offlineID == nil && !feedback.hidden($0.id.uuidString) }
    }
    var uploadHistory: [UploadReceipt] {
        guard transfers.owner == owner else { return [] }
        let active = Set(transfers.jobs.filter(\.uploading).map(\.receiptID))
        return transfers.receipts.filter { !active.contains($0.id) && !feedback.hidden($0.id.uuidString) }
    }

    var visibleTransfers: [TransferEntry] {
        let hidden = library.snapshot.hiddenTransfers ?? []
        let local = library.movies.map(TransferEntry.local)
        let offline = library.savedVideos.filter { $0.state != .bookmarked }.map(TransferEntry.offline)
        return (local + offline).filter { !hidden.contains($0.id) && !feedback.hidden($0.id) && !feedback.hidden("transfer-" + $0.id) }.sorted { $0.date > $1.date }
    }

    var failedDownloads: [SavedVideo] {
        visibleTransfers.compactMap { entry in
            if case .offline(let item) = entry, item.state == .failed { return item }
            return nil
        }
    }

    var failedCount: Int { uploadHistory.filter(\.failed).count + availableJobs.filter { $0.error != nil }.count + failedDownloads.count + (library.fileImport?.failures.count ?? 0) }

    var runningCount: Int {
        availableJobs.filter(\.running).count + visibleTransfers.filter(\.running).count + (library.importingVideo ? 1 : 0)
    }
}

struct TransferBadge: View {
    var dot = false
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var feedback: DriveFeedback
    @EnvironmentObject private var api: APIClient

    var body: some View {
        let status = TransferOverview(library: library, transfers: transfers, feedback: feedback, owner: api.session?.userId)
        let running = status.runningCount
        let count = running > 0 ? running : status.failedCount
        if count > 0 {
            Text(verbatim: dot ? "" : String(count))
                .driveFont(11, relativeTo: .caption2, weight: .bold).foregroundStyle(.white)
                .padding(.horizontal, dot ? 0 : 4)
                .frame(minWidth: dot ? 10 : 18, minHeight: dot ? 10 : 18)
                .background(running > 0 ? DriveStyle.link : Color(red: 224/255, green: 38/255, blue: 60/255), in: Capsule())
                .overlay(Capsule().strokeBorder(.white, lineWidth: dot ? 1.5 : 0))
                .accessibilityHidden(dot).allowsHitTesting(false)
        }
    }
}

struct DriveActivityView: View {
    @EnvironmentObject private var feedback: DriveFeedback
    @EnvironmentObject private var transfers: DriveTransfers
    @EnvironmentObject private var api: APIClient
    private var activity: TransferOverview { TransferOverview(library: library, transfers: transfers, feedback: feedback, owner: api.session?.userId) }
    private var availableJobs: [CloudTransfer] { activity.availableJobs }
    private var uploadHistory: [UploadReceipt] { activity.uploadHistory }

    private func uploadRow(_ item: UploadReceipt) -> some View {
        HStack(spacing: 10) {
            FileThumbnailOrIconView(name: item.name, url: nil)
                .frame(width: 92, height: 56).clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.name.driveTitle).driveFont(15, relativeTo: .subheadline, weight: .semibold).lineLimit(2)
                LocalizedText(item.status.title).driveFont(13, relativeTo: .footnote)
                    .foregroundStyle(item.failed ? GlamoStyle.danger : item.status == .completed ? Color.green : DriveStyle.secondary)
                Text(item.date, format: .dateTime.month().day().hour().minute()).font(.glam(.caption))
                    .foregroundStyle(DriveStyle.secondary)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                feedback.schedule([item.id.uuidString]) { transfers.removeReceipt(item.id) }
            } label: { LocalizedText("Remove record") }
        }
    }

    private func hide(_ key: String) {
        let store = library
        feedback.schedule(["transfer-" + key]) { store.hideTransfers([key]) }
    }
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

    @State private var uploadDetail: CloudTransfer?
    @State private var downloadDetail: CloudTransfer?
    @State private var transferOptions = false
    @State private var confirmingRemoval = false
    @State private var dismissedBatch: UUID?
    @Environment(\.calendar) private var calendar

    private var visibleTransfers: [TransferEntry] { activity.visibleTransfers }
    private var failedDownloads: [SavedVideo] { activity.failedDownloads }
    private var failedCount: Int { activity.failedCount }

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
        let jobs = availableJobs.filter {
            filter == .all || (filter == .uploads && $0.uploading) || (filter == .downloads && !$0.uploading) || (filter == .failed && $0.error != nil)
        }
        let uploads = uploadHistory.filter { filter == .all || filter == .uploads || (filter == .failed && $0.failed) }
        let entries = visibleTransfers.filter { matches($0) }
        let grouped = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }
        let queue = entries.compactMap { entry -> PracticeRecording? in
            if case .local(let file) = entry { return file }
            return nil
        }

        VStack(spacing: 0) {
            activityHeader.padding(.horizontal, DriveStyle.pageInset).padding(.top, 8)
            GeometryReader { container in
                if entries.isEmpty && jobs.isEmpty && uploads.isEmpty && !showBatch && failures.isEmpty {
                    ScrollView {
                        emptyTransfers(in: container.size)
                            .padding(.horizontal, DriveStyle.pageInset)
                    }.scrollBounceBehavior(.basedOnSize)
                } else {
                    List {
                        ForEach(jobs) { job in
                            CloudTransferRow(job: job) {
                                if job.uploading { uploadDetail = job }
                                else { downloadDetail = job }
                            }.listRowBackground(Color.clear)
                        }
                        ForEach(uploads) { upload in
                            uploadRow(upload).listRowBackground(Color.clear)
                        }
                        if showBatch {
                            batchStatus(batch)
                                .listRowInsets(EdgeInsets(top: 20, leading: DriveStyle.pageInset, bottom: 8, trailing: DriveStyle.pageInset))
                                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                        }
                        if !failures.isEmpty {
                            VStack(alignment: .leading) { importFailures(failures); retryImportButton }
                                .listRowBackground(Color.clear)
                        }
                        ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                            HStack {
                                Text(verbatim: calendar.isDateInToday(day) ? L10n.text("Today") : day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
                                    .font(.glam(.title3, weight: .bold)).accessibilityAddTraits(.isHeader)
                                Spacer()
                                if day == grouped.keys.max() {
                                    LocalizedText("Swipe left to remove").font(.glam(.footnote)).foregroundStyle(DriveStyle.secondary)
                                }
                            }
                                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                            ForEach(grouped[day] ?? []) { entry in
                                transfer(entry, queue: queue)
                                    .listRowBackground(Color.clear)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        if entry.removable {
                                            Button(role: .destructive) { hide(entry.id) } label: {
                                                LocalizedText("Remove record")
                                            }
                                        }
                                    }
                            }
                        }
                    }.listStyle(.plain).scrollContentBackground(.hidden).contentMargins(.bottom, 28, for: .scrollContent)
                }
            }
            if jobs.contains(where: \.running) || entries.contains(where: \.running) {
                Button {
                    back()
                    feedback.notify(L10n.text("Running in Transfers"))
                } label: { LocalizedText("Run in background") }
                .buttonStyle(DriveDialogButtonStyle())
                .padding(.horizontal, DriveStyle.pageInset)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: 680).frame(maxWidth: .infinity)
        .driveScreenBackground()
        .modifier(DriveImportPresenter(picker: $picker, folderID: batch?.folderID, isActive: !choosingExportVideo) {
            if filter == .failed { filter = .imports }
        })
        .fullScreenCover(isPresented: $choosingExportVideo) { EditorSheet(exportOnly: true) }
        .driveDialog(item: $uploadDetail, bottom: uploadDetail?.error == nil) { TransferDetail(job: $0) }
        .fullScreenCover(item: $downloadDetail) { TransferDetail(job: $0) }
        .driveDialog(isPresented: $transferOptions, onDismiss: { confirmingRemoval = false }) {
            VStack(spacing: 0) {
                SheetHeading(title: confirmingRemoval ? "Remove all records?" : "Transfers", inset: false) {
                    transferOptions = false
                }.padding(.bottom, 15)
                if confirmingRemoval {
                    LocalizedText("Files and active transfers will be kept.")
                        .foregroundStyle(DriveStyle.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 14)
                    DriveDialogActions {
                        Button { confirmingRemoval = false } label: { LocalizedText("Cancel") }
                            .buttonStyle(DriveDialogButtonStyle())
                        Button { removeRecords(completedOnly: false) } label: { LocalizedText("Remove") }
                            .buttonStyle(DriveDialogButtonStyle(destructive: true))
                    }
                } else {
                    if entries.isEmpty && jobs.isEmpty && uploads.isEmpty && !showBatch && failures.isEmpty {
                        if filter == .all {
                            transferOption("Import files", symbol: .driveAdd) {
                                transferOptions = false
                                filter = .imports
                            }
                            Divider()
                            transferOption("Browse files", symbol: .driveFolder) {
                                transferOptions = false
                                browse()
                            }
                            Divider()
                        } else if filter == .downloads {
                            transferOption("Browse Cloud drive", symbol: .driveFolder) {
                                transferOptions = false
                                browseCloud()
                            }
                            Divider()
                        }
                    }
                    if !failedDownloads.isEmpty || !retryableJobs.isEmpty {
                        transferOption("Retry all failed", symbol: .retry) {
                            failedDownloads.forEach { library.offline.enqueue($0.id) }
                            retryableJobs.forEach { _ = transfers.submit($0, feedback: feedback) }
                            transferOptions = false
                        }
                        Divider()
                    }
                    if showBatch, !library.importingVideo, let batch {
                        transferOption("Dismiss", symbol: .close) {
                            dismissedBatch = batch.id
                            transferOptions = false
                        }
                        Divider()
                    }
                    transferOption("Clear completed", symbol: .clean) { removeRecords(completedOnly: true) }
                        .disabled(!visibleTransfers.contains(where: \.complete) && !uploadHistory.contains { $0.status == .completed })
                    Divider()
                    transferOption("Remove all records", symbol: .trash) { confirmingRemoval = true }
                        .disabled(!visibleTransfers.contains(where: \.removable) && uploadHistory.isEmpty &&
                                  !availableJobs.contains { !$0.running } && (library.importingVideo || library.fileImport == nil))
                }
            }.padding(20)
        }
    }

    private var retryableJobs: [CloudTransfer] {
        availableJobs.filter { $0.canStart && $0.error != nil && !$0.uncertain }
    }

    private func transferOption(_ title: String, symbol: GlamoGlyph, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Glyph(symbol: symbol, size: 18, tint: symbol == .trash ? GlamoStyle.danger : DriveStyle.link)
                LocalizedText(title).driveFont(16, relativeTo: .body)
                    .foregroundStyle(symbol == .trash ? GlamoStyle.danger : DriveStyle.ink)
                Spacer(minLength: 4)
                if symbol != .trash {
                    Glyph(symbol: .back, size: 12, tint: DriveStyle.secondary).rotationEffect(.degrees(180))
                }
            }.padding(.horizontal, 6).frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }

    private func removeRecords(completedOnly: Bool) {
        let items = Set(visibleTransfers.filter { completedOnly ? $0.complete : $0.removable }.map(\.id))
        let receipts = Set(uploadHistory.filter { !completedOnly || $0.status == .completed }.map(\.id))
        let jobs = availableJobs.filter { !$0.running && !completedOnly }
        if !items.isEmpty { library.hideTransfers(items) }
        if let owner = api.session?.userId {
            transfers.removeReceipts(receipts, owner: owner)
            for job in jobs where job.owner == owner { transfers.remove(job.id) }
        }
        if !library.importingVideo, let batch = library.fileImport {
            if !completedOnly {
                for failure in batch.failures { library.removeFailure(failure.id) }
            }
            if !completedOnly || batch.failures.isEmpty { dismissedBatch = batch.id }
        }
        transferOptions = false
    }

    @ViewBuilder private func transfer(_ entry: TransferEntry, queue: [PracticeRecording]) -> some View {
        let time = entry.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        switch entry {
        case .local(let file):
            let status = L10n.text(file.isExport ? "Exported" : "Imported")
            Button { play(file, queue) } label: {
                HStack(spacing: 10) {
                    DriveThumbnail(movie: file).frame(width: 92, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: file.displayName.driveTitle).driveFont(15, relativeTo: .subheadline, weight: .semibold)
                            .lineLimit(2)
                        Text(verbatim: status).driveFont(13, relativeTo: .footnote).foregroundStyle(.green)
                        Text(verbatim: [time, file.byteCount.map(driveBytes)].compactMap { $0 }.joined(separator: " · "))
                            .driveFont(13, relativeTo: .footnote).foregroundStyle(DriveStyle.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Glyph(symbol: .play, size: 18, tint: DriveStyle.link).frame(width: 44, height: 44)
                }.multilineTextAlignment(.leading).frame(minHeight: 65).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
        case .offline(let record):
            OfflineTransferRow(cache: library.offline, record: record, time: time) {
                hide(entry.id)
            }
        }
    }

    @ViewBuilder private func emptyTransfers(in size: CGSize) -> some View {
        DriveWorkspaceEmpty(artwork: filter.emptyArtwork,
                            artworkWidth: min(size.width * 0.37, size.height * 0.34, 140),
                            title: filter.emptyTitle, message: filter.emptyMessage) {
            switch filter {
            case .all, .downloads:
                EmptyView()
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
            case .uploads:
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
                IconButton(symbol: .driveMore, label: "More", glass: true) { transferOptions = true }
            }
            let count = failedCount
            ViewThatFits(in: .horizontal) {
                filterTabs(failures: count, gap: 8)
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        filterTabs(failures: count, gap: 14).padding(.horizontal, 4)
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
            .padding(.top, 5).padding(.bottom, 6)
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
                            .driveFont(13, relativeTo: .subheadline, weight: .semibold)
                            .foregroundStyle(selected ? DriveStyle.link : DriveStyle.ink.opacity(0.68))
                        if choice == .failed && failures > 0 {
                            Text(failures, format: .number)
                                .font(.glam(.caption2, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(GlamoStyle.danger)

                        }
                    }
                    .padding(.vertical, 10)
                    .frame(minWidth: 26, minHeight: 44)
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .selectionTarget(selected)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(choice)
            }
        }
        .selectionIndicator(filter) {
            Capsule().fill(DriveStyle.link).frame(width: 24, height: 3)
        }
    }

    @ViewBuilder private func batchStatus(_ batch: VideoImportBatch?) -> some View {
        if library.importingVideo {
            VStack(alignment: .leading, spacing: 0) {
                LocalizedText("Importing files")
                    .driveFont(19.2, relativeTo: .headline, weight: .bold)
                    .frame(minHeight: 24.5).accessibilityAddTraits(.isHeader)
                if let batch {
                    let progress = Double(batch.processed) / Double(max(batch.total, 1))
                    DriveMeter(value: progress, thickness: 6).padding(.top, 19).padding(.bottom, 12)
                    Text(verbatim: progress.formatted(.percent.precision(.fractionLength(0)).locale(locale)))
                        .driveFont(12.96, relativeTo: .caption).monospacedDigit().foregroundStyle(DriveStyle.secondary)
                        .frame(minHeight: 17.25)
                        .accessibilityValue(Text(verbatim: batch.currentName))
                } else {
                    AccountLoadingIndicator(title: "Importing…")
                }
                Button { library.cancelImport() } label: { LocalizedText("Cancel import") }
                    .buttonStyle(DriveDialogButtonStyle())
            }
        } else if let batch {
            let failed = !batch.failures.isEmpty
            VStack(alignment: .leading, spacing: 12) {
                LocalizedText(failed ? "Some files couldn’t be imported" : "Import complete")
                    .driveFont(19.2, relativeTo: .headline, weight: .bold)
                    .foregroundStyle(failed ? DriveStyle.ink : Color(red: 0.01, green: 0.47, blue: 0.27))
                    .frame(maxWidth: .infinity, minHeight: 24.5, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(importResult(batch))
                    .accessibilityAction(named: Text(verbatim: L10n.text("Dismiss"))) { dismissedBatch = batch.id }
                if failed {
                    Button { filter = .failed } label: { LocalizedText("Review failed files") }
                        .buttonStyle(DrivePrimaryButtonStyle())
                }
            }
        }
    }

    private func importResult(_ batch: VideoImportBatch) -> Text {
        let count = max(0, batch.processed - batch.failures.count - batch.removedFailures)
        let value = L10n.format("Imported %@ of %@", [count.formatted(.number.locale(locale)),
                                                    batch.total.formatted(.number.locale(locale))], language: AppLanguage.from(locale))
        return Text(verbatim: value)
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
        LocalizedText(title).driveFont(29.28, relativeTo: .title, weight: .bold).tracking(-1.02).accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct DriveWorkspaceHeader<Actions: View>: View {
    let title: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let heading = DrivePageTitle(title: title)
        let tools = HStack(spacing: 10) { actions() }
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
            .driveToolSurface(in: Capsule())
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
    var messageWidth: CGFloat = 303
    var minimumMessageHeight: CGFloat = 0
    @ViewBuilder let actions: () -> Actions
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let compact = verticalSizeClass == .compact
        VStack(spacing: compact ? 8 : 12) {
            if !typeSize.isAccessibilitySize, artworkWidth > 0 {
                DriveEmptyIllustration(artwork, size: min(artworkWidth, compact ? 96 : 135))
            }
            VStack(spacing: 12) {
                LocalizedText(title)
                    .driveFont(19.2, relativeTo: .headline, weight: .bold).frame(minHeight: 24.5).accessibilityAddTraits(.isHeader)
                if let message {
                    LocalizedText(message)
                        .driveFont(16, relativeTo: .subheadline).foregroundStyle(DriveStyle.secondary)
                        .lineSpacing(3.67).padding(.vertical, 1.83)
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : messageWidth, minHeight: minimumMessageHeight)
                }
            }
            VStack(spacing: 10) { actions() }
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, compact ? 12 : 20)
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
                .driveToolSurface(in: Circle())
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
                let fraction = value.isFinite ? min(1, max(0, value)) : 0
                Capsule().fill(tint).frame(width: track.size.width * CGFloat(fraction))
                    .driveAnimation(fraction, duration: fraction > 0 && fraction < 1 ? 0.14 : 0)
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
    @EnvironmentObject private var feedback: DriveFeedback
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var commerce: CommerceStore
    let item: DriveItem
    let pausePlayback: () -> Void
    private let closeVideoOptions: (() -> Void)?
    private let fromPlayer: Bool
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
        case actions, rename, move, remove

        var id: Self { self }
    }

    init(item: DriveItem, pausePlayback: @escaping () -> Void, closeVideoOptions: (() -> Void)? = nil, fromPlayer: Bool = false) {
        self.fromPlayer = fromPlayer
        self.item = item
        self.pausePlayback = pausePlayback
        self.closeVideoOptions = closeVideoOptions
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
        case .remove: isFile ? "Delete file?" : "Delete folder?"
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
        VStack(alignment: .leading, spacing: mode == .actions ? 0 : 10) {
            if mode == .move { EmptyView() }
            else if mode != .actions {
                SheetHeading(title: sheetTitle, inset: false) { returnToActions() }.padding(.bottom, 5)
            } else {
                SheetHeading(title: mode == .actions ? (isFile ? currentName.driveTitle : currentName) : sheetTitle, inset: false) {
                    if let closeVideoOptions { closeVideoOptions() } else { dismiss() }
                }
            }
            switch mode {
            case .actions:

                Color.clear.frame(height: 15)
                if case .file(let file) = current {
                    if sharing || shareError != nil || share != nil || shareOutcome != nil { shareStatus(for: file) }
                    if !file.isAudio {
                        compactOption("Export video", glyph: .exportFile, action: beginExport)
                    }
                    if file.isAudio || (closeVideoOptions == nil && !fromPlayer) {
                        compactOption(shareActionTitle, glyph: .driveShare) { shareFile(file) }.disabled(sharing)
                    }
                }
                compactOption("Rename", glyph: .edit) { openDetail(.rename) }
                compactOption("Move to folder", glyph: .move) { openDetail(.move) }
                compactOption("Delete", glyph: .trash) { openDetail(.remove) }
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
                LocalBatchPanel(items: [current], deleting: false, closeOverlay: closeVideoOptions) {}
            case .remove:
                if case .folder(let folder) = current, library.directItemCount(in: folder) > 0 {
                    let count = library.directItemCount(in: folder)
                    HStack {
                        Text(verbatim: currentName).driveFont(15, relativeTo: .subheadline, weight: .semibold)
                        LocalizedText(count == 1 ? "%@ item" : "%@ items", count.formatted())
                            .foregroundStyle(DriveStyle.secondary)
                    }
                    LocalizedText("Files and subfolders will move up one level. No files will be deleted.").dialogMessageStyle()
                } else {
                    LocalizedText("%@ will be removed from this device.", isFile ? currentName.driveTitle : currentName)
                        .dialogMessageStyle()
                        .frame(minHeight: 45.8, alignment: .topLeading)
                }
                errorMessage
                DriveDialogActions { removalActions(disabled: false) }
            }
        }
        .padding(mode == .move ? 0 : 20)
        .preference(key: DriveMediaMenu.self, value: mode == .actions && (closeVideoOptions != nil || fromPlayer))
        .preference(key: DriveDialogBottom.self, value: mode == .actions ? nil : mode == .move)
    }

    private func compactOption(_ title: String, glyph: GlamoGlyph,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            DriveMenuLabel(title: title, glyph: glyph)
        }.buttonStyle(PressStyle())
    }

    private func openDetail(_ detail: Mode) { mode = detail }

    private func returnToActions() {
        mode = .actions
        error = nil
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

    @ViewBuilder private func removalActions(disabled: Bool) -> some View {
        Button(action: returnToActions) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
        Button(role: .destructive) {
            let item = current, store = library
            feedback.schedule([item.id.uuidString]) { try store.removeItems([item]) }
            dismiss()
        } label: { LocalizedText("Delete") }
        .buttonStyle(DriveDialogButtonStyle(destructive: true)).disabled(disabled)
    }

    @ViewBuilder private var errorMessage: some View {
        if let error { ErrorNote(message: error) }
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
    var title = "Not enough space on this device"
    var message = DeviceSpaceFailure.message
    var required: Int64?
    @State private var available: Int64?
    @State private var managing = false

    var body: some View {
        if managing {
            StorageManagementSheet()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                SheetHeading(title: title, inset: false) { dismiss() }
                    .lineSpacing(2.5).padding(.bottom, 5)
                LocalizedText(message).dialogMessageStyle()
                if let required, required > 0 {
                    LocalizedText("Required: %@", driveBytes(required))
                    if let available { LocalizedText("Available: %@", driveBytes(available)) }
                }
                Button { managing = true } label: { LocalizedText("Manage files") }
                    .buttonStyle(DriveDialogButtonStyle(primary: true))
            }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).padding(20)
            .task(id: required) {
                guard let required, required > 0 else { return }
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
        VStack(alignment: .leading, spacing: 15) {
            SheetHeading(title: title, inset: false) { dismiss() }
            DriveNameForm(startingName: startingName, creatingFolder: startingName.isEmpty, cancel: { dismiss() }) { name in
                try save(name)
                dismiss()
            }
        }.padding(20).foregroundStyle(DriveStyle.ink)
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

    private var proposed: String { name.preservingSuffix(suffix) }
    private var unchanged: Bool { !creatingFolder && proposed == startingName }
    private var nameIsEmpty: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var fieldTitle: String { creatingFolder ? "Folder name" : "New name" }
    private var validationMessage: String? {
        error ?? (nameIsEmpty && (editedName || !creatingFolder)
            ? (creatingFolder ? "Enter a folder name." : "Enter a new name.") : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                FileNameField(title: fieldTitle, value: $name, suffix: "", submit: commit)
                if let validationMessage { ErrorNote(message: validationMessage).fixedSize(horizontal: false, vertical: true) }
            }
            DriveDialogActions {
                Button(action: cancel) { LocalizedText("Cancel") }.buttonStyle(DriveDialogButtonStyle())
                Button(action: commit) { LocalizedText(creatingFolder ? "Create" : "Save") }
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
