//
//  LibraryOrganizeViews.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import GRDB
import PhotosUI
import SwiftUI

// MARK: - Grid and sort

enum LibraryGrid {
    /// The user's column count on iPhone; wide screens get two more
    static func columns(setting: Int, sizeClass: UserInterfaceSizeClass?) -> [GridItem] {
        let count = sizeClass == .regular ? setting + 2 : setting
        let spacing: CGFloat = setting >= 3 ? 12 : 16
        return Array(repeating: GridItem(.flexible(), spacing: spacing), count: count)
    }
}

extension LibraryCollectionSort {
    /// Orders library items; undated items sort last by date
    func sorted<T>(_ items: [T], name: (T) -> String, added: (T) -> Date?) -> [T] {
        switch self {
        case .name:
            return items.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        case .nameDescending:
            return items.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedDescending }
        case .recentlyAdded:
            return items.sorted { (added($0) ?? .distantPast) > (added($1) ?? .distantPast) }
        }
    }
}

// MARK: - Cells

/// A square artwork tile with a title and an optional subtitle
struct LibraryItemCell: View {
    let url: String?
    let title: String
    var subtitle: Text?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncImageView(url: url)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(title).lineLimit(1).font(.callout)
            if let subtitle {
                subtitle.font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

/// A library playlist tile, showing a custom cover when one is set
struct LibraryPlaylistCell: View {
    let playlist: PlaylistEntity
    let organization: LibraryOrganization
    let songCount: Int?

    var body: some View {
        let isHidden = organization.isHidden(playlist.id)
        LibraryItemCell(
            url: organization.coverURLString(for: playlist.id) ?? playlist.thumbnailUrl,
            title: playlist.name,
            subtitle: songCount.map { Text("\($0) songs") }
        )
        // The artwork spans the cell's width, so this corner is the artwork's
        .overlay(alignment: .topTrailing) {
            if isHidden {
                Image(systemName: "eye.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .padding(6)
                    .accessibilityLabel("Hidden")
            }
        }
        .opacity(isHidden ? 0.6 : 1)
    }
}

/// A folder tile in the library playlists grid
struct LibraryFolderCell: View {
    @Environment(SettingsStore.self) private var settings
    let folder: PlaylistFolderEntity
    let playlistCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.themed(\.fill, else: Color(.secondarySystemFill)))
                    .aspectRatio(1, contentMode: .fill)
                Image(systemName: "folder.fill")
                    .font(.largeTitle)
                    .foregroundStyle(settings.accentColor)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(folder.name).lineLimit(1).font(.callout)
            Text(playlistCount == 1 ? "1 playlist" : "\(playlistCount) playlists")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - Prompts

extension View {
    /// The "Rename Folder" prompt, shown while `folder` is set; put its current name in `name` before setting `folder`
    func renameFolderPrompt(_ folder: Binding<PlaylistFolderEntity?>, name: Binding<String>) -> some View {
        textPrompt(
            "Rename Folder",
            isPresented: Binding(get: { folder.wrappedValue != nil }, set: { if !$0 { folder.wrappedValue = nil } }),
            placeholder: "Folder name",
            text: name,
            okTitle: "Rename"
        ) {
            guard let id = folder.wrappedValue?.id else { return }
            let newName = name.wrappedValue
            LibraryOrganizer.perform { try await LibraryOrganizer.renameFolder(id: id, to: newName) }
        }
    }
}

// MARK: - Organize sheet

/// Custom cover, folder and visibility for one playlist; covers of the account's own playlists also go to YouTube Music
struct PlaylistOrganizeSheet: View {
    let playlistId: String
    let playlistName: String

    @Environment(\.dismiss) private var dismiss
    @State private var organization = LibraryOrganization()
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isChangingCover = false
    /// The playlist's own artwork, previewed when there's no custom cover
    @State private var playlistArtworkURL: String?
    @State private var showNewFolderPrompt = false
    @State private var newFolderName = ""
    @State private var errorMessage: String?
    @State private var syncsCover = false

    private var meta: PlaylistLocalMetaEntity? { organization.meta(for: playlistId) }

    var body: some View {
        NavigationStack {
            ThemedForm {
                coverSection
                folderSection
                Section {
                    Toggle(isOn: Binding(
                        get: { meta?.isHidden ?? false },
                        set: { hidden in perform { try await LibraryOrganizer.setHidden(hidden, playlistId: playlistId) } }
                    )) {
                        Label("Hide from Library", systemImage: "eye.slash")
                    }
                } footer: {
                    Text("Hidden playlists stay in your account. Show them again from the Library view menu.")
                }
            }
            .navigationTitle(playlistName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { dismiss() }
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
                perform {
                    let folder = try await LibraryOrganizer.createFolder(name: name)
                    try await LibraryOrganizer.move(playlistId: playlistId, toFolder: folder.id)
                }
            }
            .alert(
                "Couldn't Save",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onChange(of: pickedPhoto) { _, item in
                guard let item else { return }
                saveCover(from: item)
            }
            .task {
                async let syncs = LibraryOrganizer.syncsCover(playlistId: playlistId)
                async let artwork = LibraryOrganizer.playlistArtworkURL(playlistId: playlistId)
                organization = await LibraryOrganizer.load()
                playlistArtworkURL = await artwork
                syncsCover = await syncs
            }
        }
        .appSheetChrome([.large])
    }

    private var coverSection: some View {
        Section {
            HStack(spacing: 16) {
                AsyncImageView(url: organization.coverURLString(for: playlistId) ?? playlistArtworkURL)
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        if isChangingCover { ProgressView() }
                    }
                VStack(alignment: .leading, spacing: 8) {
                    PhotosPicker(selection: $pickedPhoto, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo")
                    }
                    if meta?.coverPath != nil {
                        Button(role: .destructive) {
                            removeCover()
                        } label: {
                            Label("Remove Custom Cover", systemImage: "trash")
                        }
                    }
                }
                // Borderless, or a Form row fires every button in it on one tap
                .buttonStyle(.borderless)
                // One cover change at a time, so the replaced file is always removed
                .disabled(isChangingCover)
            }
        } header: {
            Text("Cover")
        } footer: {
            if syncsCover {
                Text("Also changes the cover on YouTube Music.")
            } else {
                Text("Custom covers are stored on this device only.")
            }
        }
    }

    private var folderSection: some View {
        Section {
            folderRow(name: String(localized: "None"), folderId: nil)
            ForEach(organization.folders) { folder in
                folderRow(name: folder.name, folderId: folder.id)
            }
            Button {
                newFolderName = ""
                showNewFolderPrompt = true
            } label: {
                Label("New Folder…", systemImage: "folder.badge.plus")
            }
        } header: {
            Text("Folder")
        }
    }

    private func folderRow(name: String, folderId: String?) -> some View {
        Button {
            perform { try await LibraryOrganizer.move(playlistId: playlistId, toFolder: folderId) }
        } label: {
            HStack {
                Label(name, systemImage: folderId == nil ? "square.grid.2x2" : "folder")
                    .foregroundStyle(.primary)
                Spacer()
                if organization.folderId(for: playlistId) == folderId {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func saveCover(from item: PhotosPickerItem) {
        isChangingCover = true
        perform {
            defer {
                isChangingCover = false
                pickedPhoto = nil
            }
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw LibraryOrganizer.OrganizerError.unreadableImage
            }
            try await LibraryOrganizer.setCover(imageData: data, playlistId: playlistId)
        }
    }

    private func removeCover() {
        isChangingCover = true
        perform {
            defer { isChangingCover = false }
            try await LibraryOrganizer.removeCover(playlistId: playlistId)
            playlistArtworkURL = await LibraryOrganizer.playlistArtworkURL(playlistId: playlistId)
        }
    }

    /// Runs an edit, shows any failure, then reloads what the sheet shows
    private func perform(_ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                Log.libraryOrganizer.error("Organising playlist failed: \(error)")
                errorMessage = error.localizedDescription
            }
            organization = await LibraryOrganizer.load()
        }
    }
}

// MARK: - Folder page

/// The playlists inside one library folder
struct PlaylistFolderView: View {
    let folderId: String

    @Environment(SettingsStore.self) private var settings
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var organization = LibraryOrganization()
    @State private var playlists: [PlaylistEntity] = []
    @State private var songCounts: [String: Int] = [:]
    @State private var organizing: PlaylistEntity?
    @State private var folderToRename: PlaylistFolderEntity?
    @State private var folderName = ""
    @State private var showDeleteConfirm = false

    private var folder: PlaylistFolderEntity? {
        organization.folders.first { $0.id == folderId }
    }

    var body: some View {
        ScrollView {
            if playlists.isEmpty {
                ContentUnavailableView(
                    "Empty Folder",
                    systemImage: "folder",
                    description: Text("Long-press a playlist in your library and choose Organize to move it here.")
                )
                .padding(.top, 40)
            } else {
                LazyVGrid(
                    columns: LibraryGrid.columns(setting: settings.libraryGridColumns, sizeClass: horizontalSizeClass),
                    spacing: 16
                ) {
                    ForEach(settings.libraryCollectionSort.sorted(playlists, name: \.name, added: \.bookmarkedAt), id: \.id) { playlist in
                        NavigationLink(value: DetailRoute.playlist(playlistId: playlist.id, title: playlist.name)) {
                            LibraryPlaylistCell(
                                playlist: playlist,
                                organization: organization,
                                songCount: songCounts[playlist.id]
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                organizing = playlist
                            } label: {
                                Label("Organize…", systemImage: "folder")
                            }
                            Button {
                                LibraryOrganizer.perform { try await LibraryOrganizer.move(playlistId: playlist.id, toFolder: nil) }
                            } label: {
                                Label("Remove from Folder", systemImage: "folder.badge.minus")
                            }
                        }
                    }
                }
                .padding(.horizontal, DesignTokens.screenHPadding)
                .padding(.vertical, 16)
            }
        }
        .navigationTitle(folder?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        folderName = folder?.name ?? ""
                        folderToRename = folder
                    } label: {
                        Label("Rename Folder", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("Delete Folder", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Folder options")
            }
        }
        .renameFolderPrompt($folderToRename, name: $folderName)
        .destructiveConfirm(
            "Delete Folder",
            isPresented: $showDeleteConfirm,
            message: Text("The playlists inside move back to your library."),
            confirmTitle: "Delete"
        ) {
            Task {
                do {
                    try await LibraryOrganizer.deleteFolder(id: folderId)
                    dismiss()
                } catch {
                    Log.libraryOrganizer.error("Deleting folder failed: \(error)")
                }
            }
        }
        .sheet(item: $organizing) { playlist in
            PlaylistOrganizeSheet(playlistId: playlist.id, playlistName: playlist.name)
        }
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryOrganizationDidChange)) { _ in
            Task { await load() }
        }
        .miniPlayerTracksScroll()
    }

    private func load() async {
        organization = await LibraryOrganizer.load()
        let keys = organization.playlistKeys(inFolder: folderId)
        guard !keys.isEmpty else {
            playlists = []
            return
        }
        // Library rows use "VL…" ids for remote playlists
        let ids = Array(keys) + keys.map { "VL\($0)" }
        async let counts = LibraryCounts.playlistSongCounts()
        do {
            let fetched = try await DatabaseService.shared.fetchAll(
                PlaylistEntity.self,
                sql: """
                    SELECT * FROM playlist
                    WHERE bookmarked_at IS NOT NULL AND id IN (\(DatabaseService.placeholders(count: ids.count)))
                    """,
                arguments: StatementArguments(ids)
            )
            var seen = Set<String>()
            playlists = fetched.filter { seen.insert(LibraryOrganizer.key(for: $0.id)).inserted }
        } catch {
            Log.libraryOrganizer.error("Loading folder failed: \(error)")
        }
        songCounts = await counts
    }
}

extension PlaylistEntity: Identifiable {}

// MARK: - Counts

enum LibraryCounts {
    /// Stored song count per playlist, counting only songs that have rows
    static func playlistSongCounts() async -> [String: Int] {
        do {
            let rows: [(String, Int)] = try await DatabaseService.shared.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT playlist_id, COUNT(*) as cnt "
                        + "FROM playlist_song_map "
                        + "WHERE EXISTS (SELECT 1 FROM song WHERE id = song_id) "
                        + "GROUP BY playlist_id"
                )
                .map { ($0["playlist_id"] as String, $0["cnt"] as Int) }
            }
            return Dictionary(rows, uniquingKeysWith: { first, _ in first })
        } catch {
            Log.libraryView.error("Counting playlist songs failed: \(error)")
            return [:]
        }
    }
}
