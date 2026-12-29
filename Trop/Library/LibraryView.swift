//
//  LibraryView.swift
//  Trop
//
//  Created by 686udjie on 05/07/2026.
//

import SwiftUI
import GRDB

struct LibraryView: View {
    @Environment(SettingsStore.self) private var settings
    @State private var artists: [ArtistEntity] = []
    @State private var playlists: [PlaylistEntity] = []
    @State private var albums: [AlbumEntity] = []
    @State private var podcasts: [PodcastEntity] = []
    @State private var likedSongCount = 0
    @State private var isLoading = true
    @State private var selectedFilter: LibraryFilter?
    @State private var showCreateDialog = false
    @State private var playlistToDelete: PlaylistEntity?
    @State private var playlistSongCounts: [String: Int] = [:]
    @State private var organization = LibraryOrganization()
    @State private var showHiddenPlaylists = false
    @State private var organizingPlaylist: PlaylistEntity?
    @State private var showNewFolderPrompt = false
    @State private var newFolderName = ""
    @State private var folderToRename: PlaylistFolderEntity?
    @State private var folderRenameText = ""
    @State private var searchText = ""
    @State private var songMatches: [SongItem] = []
    @State private var pendingRoute: DetailRoute?

    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var uploadLibrary = UploadLibrary.shared

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private let accountState = AccountSheetState.shared

    private var gridColumns: [GridItem] {
        LibraryGrid.columns(setting: settings.libraryGridColumns, sizeClass: horizontalSizeClass)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var autoPlaylists: [AutoPlaylistInfo] {
        [
            AutoPlaylistInfo(id: "liked", title: "Liked Songs", icon: "heart.fill", subtitle: "\(likedSongCount) songs", route: .likedSongs),
            AutoPlaylistInfo(id: "downloads", title: "Downloads", icon: "arrow.down.circle.fill",
                             subtitle: downloadsSubtitle, route: nil, detailRoute: .downloads),
            AutoPlaylistInfo(id: "uploaded", title: "Uploaded", icon: "icloud.and.arrow.up.fill",
                             subtitle: "\(uploadLibrary.count) songs", route: .uploaded,
                             badge: uploadLibrary.hasNewUploads ? "New" : nil),
            AutoPlaylistInfo(id: "top100", title: "My Top 100", icon: "trophy.fill", subtitle: "Top 100", route: .topSongs(limit: 100))
        ]
    }

    private var downloadsSubtitle: String {
        downloadManager.persistedDownloadCount == 0
            ? "Offline"
            : "\(downloadManager.persistedDownloadCount) songs"
    }

    enum LibraryFilter: String, CaseIterable {
        case playlists = "Playlists"
        case albums = "Albums"
        case artists = "Artists"
        case podcasts = "Podcasts"
    }

    // MARK: - Shown content

    /// What the library shows for the current filter, search and sort
    private struct Shown {
        var songs: [SongItem] = []
        var autoPlaylists: [AutoPlaylistInfo] = []
        var folders: [PlaylistFolderEntity] = []
        var playlists: [PlaylistEntity] = []
        var albums: [AlbumEntity] = []
        var artists: [ArtistEntity] = []
        var podcasts: [PodcastEntity] = []

        var hasPlaylists: Bool { !autoPlaylists.isEmpty || !folders.isEmpty || !playlists.isEmpty }

        var isEmpty: Bool {
            songs.isEmpty && !hasPlaylists && albums.isEmpty && artists.isEmpty && podcasts.isEmpty
        }
    }

    /// The top level skips playlists in folders, and hidden ones unless shown; a search looks inside folders instead
    private var shown: Shown {
        let query = trimmedQuery
        let sort = settings.libraryCollectionSort
        func matches(_ name: String) -> Bool { query.isEmpty || name.localizedStandardContains(query) }
        func includes(_ filter: LibraryFilter) -> Bool { selectedFilter == nil || selectedFilter == filter }

        var shown = Shown()
        if selectedFilter == nil && !query.isEmpty {
            shown.songs = songMatches
        }
        if includes(.playlists) {
            shown.autoPlaylists = autoPlaylists.filter {
                matches(String(localized: String.LocalizationValue($0.title))) || matches($0.title)
            }
            if query.isEmpty {
                shown.folders = sort.sorted(organization.folders, name: \.name, added: \.createdAt)
            }
            let topLevel = playlists.filter { playlist in
                matches(playlist.name)
                    && (showHiddenPlaylists || !organization.isHidden(playlist.id))
                    && (!query.isEmpty || organization.folderId(for: playlist.id) == nil)
            }
            shown.playlists = sort.sorted(topLevel, name: \.name, added: \.bookmarkedAt)
        }
        if includes(.albums) {
            shown.albums = sort.sorted(albums.filter { matches($0.title) }, name: \.title, added: \.bookmarkedAt)
        }
        if includes(.artists) {
            shown.artists = sort.sorted(artists.filter { matches($0.name) }, name: \.name, added: \.bookmarkedAt)
        }
        if includes(.podcasts) {
            shown.podcasts = sort.sorted(podcasts.filter { matches($0.name) }, name: \.name, added: \.subscribedAt)
        }
        return shown
    }

    private func playlistCount(in folder: PlaylistFolderEntity) -> Int {
        let keys = organization.playlistKeys(inFolder: folder.id)
        return playlists.filter { keys.contains(LibraryOrganizer.key(for: $0.id)) }.count
    }

    var body: some View {
        NavigationStack(path: $router.libraryPath) {
            Group {
                if isLoading {
                    librarySkeleton
                } else {
                    feedContent
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .themedBackground()
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, placement: .toolbar, prompt: Text("Search your library"))
            .searchToolbarBehavior(.minimize)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    libraryMenu
                }
                DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                TabRootToolbar(
                    accountIsLoggedIn: accountState.isLoggedIn,
                    accountImageUrl: accountState.accountImageUrl,
                    onHistory: { router.libraryPath.append(DetailRoute.history) },
                    onAccount: { router.libraryPath.append(DetailRoute.settings) },
                    avatarHasGlass: true
                )
            }
            .detailRouteDestinations()
            .detailRouteSheet(item: $pendingRoute)
            .overlay {
                if showCreateDialog {
                    CreatePlaylistDialog(
                        isPresented: $showCreateDialog,
                        onCreated: { await loadContent() }
                    )
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: showCreateDialog)
            .task {
                await loadContent()
                await accountState.restoreSession()
                await accountState.fetchAccountInfo()
                Task {
                    await SyncBridge.checkAndSyncIfStale()
                    await loadContent()
                }
            }
            .task(id: isLoading) {
                guard !isLoading else { return }
                let urls = (playlists.map(\.thumbnailUrl) + albums.map(\.thumbnailUrl) + artists.map(\.thumbnailUrl) + podcasts.map(\.thumbnailUrl))
                    .compactMap { $0 }
                    .compactMap(URL.init)
                await ImagePreloader.shared.preload(urls)
            }
            .task(id: trimmedQuery) {
                await searchSongs(trimmedQuery)
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryOrganizationDidChange)) { _ in
                Task {
                    // A removed custom cover can bring new playlist artwork with it
                    async let rows = try? Self.fetchPlaylists()
                    organization = await LibraryOrganizer.load()
                    if let rows = await rows { playlists = rows }
                }
            }
            .refreshable {
                await SyncBridge.forceFullSync()
                await loadContent()
            }
            .destructiveConfirm(
                "Delete Playlist",
                isPresented: .init(
                    get: { playlistToDelete != nil },
                    set: { if !$0 { playlistToDelete = nil } }
                ),
                message: Text("Are you sure you want to delete \"\(playlistToDelete?.name ?? "")\"?"),
                confirmTitle: "Delete"
            ) {
                if let p = playlistToDelete {
                    Task { await deletePlaylist(p) }
                }
            }
            .textPrompt(
                "New Folder",
                isPresented: $showNewFolderPrompt,
                placeholder: "Folder name",
                text: $newFolderName,
                okTitle: "Create"
            ) {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                LibraryOrganizer.perform { try await LibraryOrganizer.createFolder(name: name) }
            }
            .renameFolderPrompt($folderToRename, name: $folderRenameText)
            .sheet(item: $organizingPlaylist) { playlist in
                PlaylistOrganizeSheet(playlistId: playlist.id, playlistName: playlist.name)
            }
        }
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        FilterChipBar(
            items: LibraryFilter.allCases,
            id: \.self,
            title: \.rawValue,
            isSelected: { selectedFilter == $0 },
            onTap: { filter in
                withAnimation(.snappy) {
                    selectedFilter = selectedFilter == filter ? nil : filter
                }
            }
        )
    }

    /// The toolbar's "⋯" menu: create, sort and view options
    private var libraryMenu: some View {
        @Bindable var settings = settings
        return Menu {
            Section {
                Button {
                    showCreateDialog = true
                } label: {
                    Label("New Playlist", systemImage: "music.note.list")
                }
                Button {
                    newFolderName = ""
                    showNewFolderPrompt = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            }

            Picker(selection: $settings.libraryCollectionSort) {
                ForEach(LibraryCollectionSort.allCases) { sort in
                    Text(LocalizedStringKey(sort.displayName)).tag(sort)
                }
            } label: {
                Label("Sort By", systemImage: "arrow.up.arrow.down")
            }
            .pickerStyle(.menu)

            Picker(selection: $settings.libraryGridColumns) {
                Label("2 Columns", systemImage: "square.grid.2x2").tag(2)
                Label("3 Columns", systemImage: "square.grid.3x3").tag(3)
            } label: {
                Label("Grid Size", systemImage: "square.grid.2x2")
            }
            .pickerStyle(.menu)

            Divider()

            Toggle(isOn: $showHiddenPlaylists) {
                Label("Show Hidden Playlists", systemImage: "eye")
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("View options")
    }

    // MARK: - Feed Content

    private var feedContent: some View {
        let content = shown
        return ScrollView {
            LazyVStack(spacing: 0) {
                filterBar
                    .padding(.bottom, 4)

                if !content.songs.isEmpty { songsSection(content.songs) }
                if content.hasPlaylists { playlistsSection(content) }
                if !content.albums.isEmpty { albumsSection(content.albums) }
                if !content.artists.isEmpty { artistsSection(content.artists) }
                if !content.podcasts.isEmpty { podcastsSection(content.podcasts) }

                if isSearching && content.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery)
                        .padding(.top, 24)
                }
            }
        }
        .scrollIndicators(.automatic)
        .scrollDismissesKeyboard(.immediately)
        .miniPlayerTracksScroll()
    }

    // MARK: - Songs (search)

    private func songsSection(_ songs: [SongItem]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.sectionSpacing) {
            sectionTitle("Songs", count: songs.count)
            VStack(spacing: 0) {
                ForEach(songs, id: \.videoId) { song in
                    SongRowView(
                        song: song,
                        onTap: { PlaybackQueue.play(song, in: songs, log: Log.libraryView, context: "librarySearch") },
                        onNavigate: { pendingRoute = $0 }
                    )
                }
            }
        }
        .padding(.bottom, 24)
    }

    // MARK: - Playlists (Auto + Folders + User)

    private func playlistsSection(_ content: Shown) -> some View {
        librarySection(title: "Playlists", count: content.playlists.count + content.folders.count) {
            ForEach(content.autoPlaylists) { info in
                if let route = info.detailRoute ?? info.route.map(DetailRoute.autoPlaylist) {
                    NavigationLink(value: route) {
                        autoPlaylistCell(info: info)
                    }
                    .buttonStyle(.plain)
                    .detailZoomSource(route)
                }
            }

            ForEach(content.folders) { folder in
                NavigationLink(value: DetailRoute.playlistFolder(id: folder.id)) {
                    LibraryFolderCell(folder: folder, playlistCount: playlistCount(in: folder))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        folderRenameText = folder.name
                        folderToRename = folder
                    } label: {
                        Label("Rename Folder", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        LibraryOrganizer.perform { try await LibraryOrganizer.deleteFolder(id: folder.id) }
                    } label: {
                        Label("Delete Folder", systemImage: "trash")
                    }
                }
            }

            ForEach(content.playlists, id: \.id) { playlist in
                NavigationLink(value: DetailRoute.playlist(playlistId: playlist.id, title: playlist.name)) {
                    LibraryPlaylistCell(
                        playlist: playlist,
                        organization: organization,
                        songCount: playlistSongCounts[playlist.id]
                    )
                }
                .buttonStyle(.plain)
                .detailZoomSource(DetailRoute.playlist(playlistId: playlist.id, title: playlist.name))
                .contextMenu { playlistContextMenu(playlist) }
            }
        }
    }

    @ViewBuilder
    private func playlistContextMenu(_ playlist: PlaylistEntity) -> some View {
        Button {
            organizingPlaylist = playlist
        } label: {
            Label("Organize…", systemImage: "folder")
        }
        let isHidden = organization.isHidden(playlist.id)
        Button {
            LibraryOrganizer.perform { try await LibraryOrganizer.setHidden(!isHidden, playlistId: playlist.id) }
        } label: {
            if isHidden {
                Label("Unhide", systemImage: "eye")
            } else {
                Label("Hide from Library", systemImage: "eye.slash")
            }
        }
        if playlist.isEditable {
            Button(role: .destructive) {
                playlistToDelete = playlist
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: - Artists

    private func artistsSection(_ artists: [ArtistEntity]) -> some View {
        librarySection(title: "Artists", count: artists.count) {
            ForEach(artists, id: \.id) { artist in
                NavigationLink(value: DetailRoute.artist(browseId: artist.id)) {
                    artistCell(
                        url: artist.thumbnailUrl,
                        name: artist.name
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Albums

    private func albumsSection(_ albums: [AlbumEntity]) -> some View {
        librarySection(title: "Albums", count: albums.count) {
            ForEach(albums, id: \.id) { album in
                NavigationLink(value: DetailRoute.album(browseId: album.id)) {
                    LibraryItemCell(
                        url: album.thumbnailUrl,
                        title: album.title,
                        subtitle: album.songCount > 0 ? Text("\(album.songCount) songs") : nil
                    )
                }
                .buttonStyle(.plain)
                .detailZoomSource(DetailRoute.album(browseId: album.id))
            }
        }
    }

    // MARK: - Podcasts

    private func podcastsSection(_ podcasts: [PodcastEntity]) -> some View {
        librarySection(title: "Podcasts", count: podcasts.count) {
            ForEach(podcasts, id: \.id) { podcast in
                NavigationLink(value: DetailRoute.podcast(browseId: podcast.id)) {
                    LibraryItemCell(url: podcast.thumbnailUrl, title: podcast.name)
                }
                .buttonStyle(.plain)
                .detailZoomSource(DetailRoute.podcast(browseId: podcast.id))
            }
        }
    }
}

// MARK: - Components, skeleton and loading

extension LibraryView {
    // MARK: - Components

    private func librarySection<Content: View>(
        title: String,
        count: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.sectionSpacing) {
            sectionTitle(title, count: count)

            LazyVGrid(columns: gridColumns, spacing: 16) {
                content()
            }
            .padding(.horizontal, DesignTokens.screenHPadding)
        }
        .padding(.bottom, 24)
    }

    private func sectionTitle(_ title: String, count: Int? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(LocalizedStringKey(title))
                .font(.title3)
                .fontWeight(.bold)
            Spacer()
            if let count {
                Text("\(count)")
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, DesignTokens.screenHPadding)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func autoPlaylistCell(info: AutoPlaylistInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(autoPlaylistGradient())
                    .aspectRatio(1, contentMode: .fill)
                Image(systemName: info.icon)
                    .font(.largeTitle)
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            .overlay(alignment: .topTrailing) {
                if let badge = info.badge {
                    Text(LocalizedStringKey(badge))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(settings.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white, in: Capsule())
                        .padding(8)
                }
            }

            Text(LocalizedStringKey(info.title))
                .lineLimit(1)
                .font(.callout)
            if let subtitle = info.subtitle {
                Text(LocalizedStringKey(subtitle))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func autoPlaylistGradient() -> LinearGradient {
        let accent = settings.accentColor
        return LinearGradient(
            colors: [accent.opacity(0.55), accent],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func artistCell(url: String?, name: String) -> some View {
        VStack(spacing: 8) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { AsyncImageView(url: url) }
                .clipShape(Circle())
                .frame(maxWidth: 120)
            Text(name).lineLimit(1).font(.callout)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Loading Skeleton

    private var librarySkeleton: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ShimmerChips(count: 4, width: 88)

                ForEach(0..<2, id: \.self) { _ in
                    ShimmerSectionTitle(width: 130)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                    LazyVGrid(columns: gridColumns, spacing: 16) {
                        ForEach(0..<6, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                ShimmerFill(radius: 12)
                                    .aspectRatio(1, contentMode: .fit)
                                ShimmerBlock(width: 110, height: 15, radius: 4)
                                ShimmerBlock(width: 70, height: 12, radius: 4)
                            }
                        }
                    }
                    .padding(.horizontal, DesignTokens.screenHPadding)
                }
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - Data Loading

    private static func fetchPlaylists() async throws -> [PlaylistEntity] {
        try await DatabaseService.shared.fetchAll(
            PlaylistEntity.self,
            sql: "SELECT * FROM playlist WHERE bookmarked_at IS NOT NULL ORDER BY name"
        )
    }

    private func loadContent() async {
        do {
            async let artistsFetch = DatabaseService.shared.fetchAll(
                ArtistEntity.self,
                sql: "SELECT * FROM artist WHERE bookmarked_at IS NOT NULL ORDER BY name"
            )
            async let playlistsFetch = Self.fetchPlaylists()
            async let organizationFetch = LibraryOrganizer.load()
            async let songCountsFetch = LibraryCounts.playlistSongCounts()
            async let albumsFetch = DatabaseService.shared.fetchAllAlbums()
            async let podcastsFetch = DatabaseService.shared.fetchAllPodcasts()
            async let countFetch = DatabaseService.shared.fetchAllLikedSongCount()
            artists = try await artistsFetch
            playlists = try await playlistsFetch
            albums = try await albumsFetch
            podcasts = try await podcastsFetch
            likedSongCount = try await countFetch
            organization = await organizationFetch
            playlistSongCounts = await songCountsFetch

            isLoading = false
        } catch {
            Log.libraryView.error("Failed to load: \(error)")
            isLoading = false
        }
    }

    /// Library songs (liked, saved, in a playlist or downloaded) whose title, artist or album matches the search
    private func searchSongs(_ query: String) async {
        guard !query.isEmpty else {
            songMatches = []
            return
        }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        // Escape LIKE wildcards, escaping the escape character first
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        do {
            let entities = try await DatabaseService.shared.fetchAll(
                SongEntity.self,
                sql: """
                    SELECT * FROM song
                    WHERE (liked = 1 OR in_library IS NOT NULL
                           OR id IN (SELECT song_id FROM playlist_song_map WHERE playlist_id IN (
                               SELECT id FROM playlist WHERE bookmarked_at IS NOT NULL))
                           OR id IN (SELECT id FROM downloaded_track))
                    AND (title LIKE ? ESCAPE '\\' OR artist_name LIKE ? ESCAPE '\\' OR album_name LIKE ? ESCAPE '\\')
                    ORDER BY liked DESC, total_play_time DESC
                    LIMIT 50
                    """,
                arguments: [pattern, pattern, pattern]
            )
            guard !Task.isCancelled else { return }
            songMatches = entities.toSongItems()
        } catch {
            Log.libraryView.error("Library song search failed: \(error)")
            songMatches = []
        }
    }

    private func deletePlaylist(_ playlist: PlaylistEntity) async {
        do {
            try await SyncBridge.mutations.deletePlaylist(playlistId: playlist.id)
            let playlistId = playlist.id
            LibraryOrganizer.perform { try await LibraryOrganizer.forget(playlistId: playlistId) }
            await loadContent()
        } catch {
            Log.libraryView.error("Failed to delete playlist: \(error)")
        }
    }
}

// MARK: - Create Playlist Dialog

struct CreatePlaylistDialog: View {
    @Environment(SettingsStore.self) private var settings
    @Binding var isPresented: Bool
    let onCreated: () async -> Void

    @State private var name = ""
    @State private var syncWithYouTube = false
    @State private var isCreating = false
    @State private var error: Error?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text("New Playlist")
                .font(.title3)
                .fontWeight(.bold)
                .padding(.top, 24)
                .padding(.bottom, 20)

            TextField("Playlist name", text: $name)
                .font(.body)
                .focused($isFocused)
                .padding(.horizontal, DesignTokens.screenHPadding)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.themed(\.fill, else: Color(.systemGray6)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isFocused ? settings.accentColor : Color(.systemGray4), lineWidth: 1)
                )
                .autocorrectionDisabled()
                .padding(.horizontal, 24)
                .padding(.bottom, 20)

            // Sync toggle
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync playlist")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text("Syncs with your YouTube Music account. This cannot be changed later.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                Toggle("", isOn: $syncWithYouTube)
                    .labelsHidden()
                    .tint(settings.accentColor)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)

            if let error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                    Text(error.localizedDescription)
                        .font(.caption)
                }
                .foregroundColor(.red)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
            }

            Divider()
                .padding(.bottom, 4)

            HStack(spacing: 12) {
                                Button(action: { isPresented = false }, label: {
                    Text("Cancel")
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.themed(\.fill, else: Color(.systemGray6)))
                        )
                })
                .buttonStyle(.plain)

                Button(action: {
                    guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    Task {
                        isCreating = true
                        do {
                            try await createPlaylist()
                            await onCreated()
                            isPresented = false
                        } catch {
                            self.error = error
                        }
                        isCreating = false
                    }
                }, label: {
                    HStack(spacing: 6) {
                        if isCreating {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.8)
                        }
                        Text("Create")
                            .font(.body.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(name.trimmingCharacters(in: .whitespaces).isEmpty ? settings.accentColor.opacity(0.4) : settings.accentColor)
                    )
                })
                .buttonStyle(.plain)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isCreating)
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .frame(width: 320)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.themed(\.background, else: Color(.systemBackground)))
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 30, y: 10)
        .onTapGesture { }
        .onAppear { isFocused = true }
    }

    private func createPlaylist() async throws {
        let title = name.trimmingCharacters(in: .whitespaces)
        if syncWithYouTube {
            _ = try await SyncBridge.mutations.createPlaylist(title: title)
        } else {
            let id = UUID().uuidString
            let entity = PlaylistEntity(
                id: id,
                browseId: nil,
                name: title,
                thumbnailUrl: nil,
                isEditable: true,
                bookmarkedAt: Date(),
                remoteSongCount: 0
            )
            try await DatabaseService.shared.insert(entity)
        }
    }
}

// MARK: - AutoPlaylist Info

struct AutoPlaylistInfo: Identifiable {
    let id: String
    let title: String
    let icon: String
    let subtitle: String?
    let route: AutoPlaylistRoute?
    var detailRoute: DetailRoute?
    /// Short label on the artwork, like "New"
    var badge: String?
}
