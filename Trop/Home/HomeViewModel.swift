//
//  HomeViewModel.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class HomeViewModel {
    var homePage: HomePage?
    var homeSections: [HomeSection] = []
    var isLoading = true
    var isRefreshing = false
    var selectedChip: HomePage.Chip?
    var error: Error?

    var isLoggedIn = false

    var hideExplicit = false {
        didSet { mergeSections() }
    }

    /// True until the feed arrives or fails; Home shows placeholders in its place
    private(set) var isFeedLoading = true

    private var isHomeDataLoaded = false
    private var isLoadingMore = false
    private var loadGeneration = 0
    private var shelfGeneration = 0
    private var previousHomePage: HomePage?
    private let cookieStore = CookieStore()
    private let personalization = PersonalizationService.shared

    /// Shelves built from the library or the account; each loads on its own
    private enum PersonalShelf: CaseIterable {
        case quickPicks, keepListening, forgottenFavorites, dailyDiscover, playlists, artists

        /// These sit below the feed, so they wait for it
        var isBelowFeed: Bool { self == .playlists || self == .artists }

        /// The account's feed can bring its own version of these, and the fuller one wins
        var mayComeFromFeed: Bool { self == .keepListening || self == .forgottenFavorites }

        /// Empty shelf that keeps the place of one that isn't ready
        var placeholder: HomeSection? {
            switch self {
            case .keepListening: .keepListening(items: [])
            case .forgottenFavorites: .forgottenFavorites(items: [])
            case .dailyDiscover: .dailyDiscover(items: [])
            default: nil
            }
        }
    }

    /// No entry means the shelf hasn't loaded yet
    private var shelves: [PersonalShelf: [HomeSection]] = [:]

    /// The account's latest songs, fetched once per load however often Keep Listening is rebuilt
    private var accountSongs: Task<[SongItem], Never>?

    private let cleanup = HomeViewModelCleanup()

    deinit {
        for observer in cleanup.observers {
            NotificationCenter.default.removeObserver(observer)
        }
        cleanup.chipTask?.cancel()
    }

    init() {
        hideExplicit = SettingsStore.shared.hideExplicit
        // The suggested playlist's day may be over when Trop is reopened
        let mergeTriggers = [.blockListDidChange, UIApplication.willEnterForegroundNotification]
        cleanup.observers = [
            NotificationCenter.default.addObserver(
                forName: .personalizationDataUpdated,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.reloadLibraryShelves() }
            }
        ] + mergeTriggers.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.mergeSections() }
            }
        }
    }

    /// Re-reads the library's shelves once missing song details were filled in
    private func reloadLibraryShelves() async {
        await loadShelves([.quickPicks, .keepListening, .forgottenFavorites])
        await personalization.drainEnrichments()
        await loadShelves([.keepListening, .forgottenFavorites])
    }

    /// Re-reads settings that affect the feed (explicit filter, quick picks).
    func syncSettings() {
        let settings = SettingsStore.shared
        hideExplicit = settings.hideExplicit
    }

    func loadHomeData() {
        guard !isHomeDataLoaded else { return }
        isHomeDataLoaded = true
        Task { await load() }
    }

    /// Reloads the feed; only a pull to refresh deals new Quick Picks, Daily Discover stays for the day
    func refresh(reshufflingQuickPicks: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        // The loading page takes over, as a list that stays doesn't slide back after a pull
        isLoading = true
        if reshufflingQuickPicks {
            await personalization.reshuffleQuickPicks()
        }
        await load()
        isRefreshing = false
    }

    func restoreSession() async {
        let loggedIn = await cookieStore.isLoggedIn()
        // Once Home has loaded, only `handleSessionChange` may change this
        if !isHomeDataLoaded { isLoggedIn = loggedIn }
        guard loggedIn else { return }
        await InnerTubeClient.tropShared.loadState(from: cookieStore)
    }

    /// Signed in with tracking on, Keep Listening follows YouTube Music history instead of local plays
    private var usesRemoteHistory: Bool {
        isLoggedIn && SettingsStore.shared.trackPlayHistory
    }

    /// Reloads the personal shelves after signing in or out; restoring the saved session isn't a change
    func handleSessionChange(loggedIn: Bool) {
        guard loggedIn != isLoggedIn else { return }
        isLoggedIn = loggedIn
        shelfGeneration += 1
        accountSongs = nil
        if !loggedIn {
            // Daily Discover is built from local likes, so it outlives the account
            shelves[.playlists] = []
            shelves[.artists] = []
            mergeSections()
        }
        Task {
            if loggedIn {
                await InnerTubeClient.tropShared.loadState(from: cookieStore)
            }
            await loadShelves()
        }
    }

    // MARK: - Home Data Loading

    /// Loads the feed and the personal shelves side by side; a refresh shows them together, the first load as they arrive
    private func load() async {
        loadGeneration += 1
        shelfGeneration += 1
        let generation = loadGeneration
        error = nil
        accountSongs = nil
        isFeedLoading = homePage == nil

        async let personal: Void = loadShelves()
        await fetchHomePage(generation: generation)
        guard generation == loadGeneration else { return }
        isFeedLoading = false
        mergeSections()
        if isRefreshing {
            await personal
            guard generation == loadGeneration else { return }
            isLoading = false
        }
        await findQuickPicks(generation: generation)
        await personal
        guard generation == loadGeneration else { return }
        isLoading = false
    }

    private func fetchHomePage(generation: Int) async {
        do {
            let json = try await InnerTubeClient.tropShared.browseNode(browseId: "FEmusic_home")
            guard generation == loadGeneration else { return }
            guard let page = YouTubeMusicHomeParser.page(in: json).map(HomePage.init) else {
                throw InnerTubeError.decodingFailed
            }
            // The new feed isn't filtered by a chip
            cleanup.chipTask?.cancel()
            selectedChip = nil
            previousHomePage = nil
            homePage = page
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            Log.homeViewModel.error("Home feed failed: \(error)")
            self.error = error
        }
    }

    /// Looks for YouTube Music's own Quick Picks on up to three more pages
    private func findQuickPicks(generation: Int) async {
        guard SettingsStore.shared.showQuickPicks else { return }
        for _ in 0..<3 {
            guard generation == loadGeneration,
                  selectedChip == nil,
                  !hasQuickPicksServerSection(),
                  await loadNextPage() else { return }
        }
    }

    private func hasQuickPicksServerSection() -> Bool {
        homePage?.sections.contains { section in
            if case .quickPicks = mapServerSection(section, index: 0) { return true }
            return false
        } ?? false
    }

    /// Adds the feed's next page; false when there is none, it failed or one is already loading
    private func loadNextPage() async -> Bool {
        guard !isLoadingMore, let continuation = homePage?.continuation else { return false }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let json = try await InnerTubeClient.tropShared.browseNode(continuation: continuation)
            // A chip or a refresh may have replaced the feed meanwhile
            guard homePage?.continuation == continuation,
                  let next = YouTubeMusicHomeParser.continuation(in: json).map(HomePage.init) else { return false }
            homePage?.sections.append(contentsOf: next.sections)
            homePage?.continuation = next.continuation
            mergeSections()
            return true
        } catch {
            Log.homeViewModel.error("Continuation error: \(error)")
            return false
        }
    }

    /// Loads these personal shelves side by side and shows each as soon as it's ready
    private func loadShelves(_ kinds: [PersonalShelf] = PersonalShelf.allCases) async {
        let generation = shelfGeneration
        await withTaskGroup(of: Void.self) { group in
            for kind in kinds {
                group.addTask { await self.loadShelf(kind, generation: generation) }
            }
        }
    }

    private func loadShelf(_ kind: PersonalShelf, generation: Int) async {
        let sections = await buildShelf(kind)
        guard generation == shelfGeneration, !Task.isCancelled else { return }
        shelves[kind] = sections
        mergeSections()
    }

    /// Daily Discover and suggested playlists need no account; the other playlists and artists are empty when signed out
    private func buildShelf(_ kind: PersonalShelf) async -> [HomeSection] {
        let settings = SettingsStore.shared
        switch kind {
        case .quickPicks:
            guard settings.showQuickPicks else { return [] }
            let picks = await personalization.buildQuickPicks(limit: settings.topListsLength)
            return picks.items.isEmpty ? [] : [picks]
        case .keepListening:
            return [await personalization.buildKeepListening(accountSongs: await recentAccountSongs())]
        case .forgottenFavorites:
            return [await personalization.buildForgottenFavorites()]
        case .dailyDiscover:
            return [await personalization.buildDailyDiscover()]
        case .playlists:
            let suggestion = await SmartPlaylist.suggestion()
            let playlists = await personalization.buildAccountPlaylists().items
            return [.accountPlaylists(items: [suggestion].compactMap(\.self) + playlists)]
        case .artists:
            return await personalization.buildArtistSections()
        }
    }

    /// Nil when Keep Listening should follow local plays
    private func recentAccountSongs() async -> [SongItem]? {
        guard usesRemoteHistory else { return nil }
        let task = accountSongs ?? Task { [personalization] in await personalization.recentAccountSongs(limit: 6) }
        accountSongs = task
        return await task.value
    }

    func toggleChip(_ chip: HomePage.Chip?) {
        cleanup.chipTask?.cancel()
        if chip == nil || chip?.title == selectedChip?.title {
            homePage = previousHomePage
            previousHomePage = nil
            selectedChip = nil
            mergeSections()
            return
        }

        if selectedChip == nil {
            previousHomePage = homePage
        }

        selectedChip = chip
        let generation = loadGeneration
        cleanup.chipTask = Task {
            do {
                let json = try await InnerTubeClient.tropShared.browseNode(
                    browseId: "FEmusic_home",
                    params: chip?.params
                )
                guard !Task.isCancelled, generation == loadGeneration else { return }
                if let page = YouTubeMusicHomeParser.page(in: json).map(HomePage.init) {
                    homePage?.sections = page.sections
                    // The filtered feed carries its own continuation; reusing
                    // the unfiltered one would page wrong sections in below.
                    homePage?.continuation = page.continuation
                    mergeSections()
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard generation == loadGeneration else { return }
                homePage = previousHomePage
                previousHomePage = nil
                selectedChip = nil
                mergeSections()
            }
        }
    }

    func loadMoreIfNeeded(currentIndex: Int, total: Int) {
        guard total - currentIndex <= 3 else { return }
        Task { await loadNextPage() }
    }

    // MARK: - Section Management

    private func mergeSections() {
        let serverSections = homePage?.sections.enumerated().map { mapServerSection($1, index: $0) } ?? []
        homeSections = orderSections(personalSections(belowFeed: false) + serverSections + personalSections(belowFeed: true))
        // The library's shelves take a few ms, so Home opens with all of them
        let library: [PersonalShelf] = usesRemoteHistory
            ? [.quickPicks, .forgottenFavorites]
            : [.quickPicks, .keepListening, .forgottenFavorites]
        if isLoading, !isRefreshing, library.allSatisfy({ shelves[$0] != nil }), homeSections.contains(where: { !$0.items.isEmpty }) {
            isLoading = false
        }
    }

    private func personalSections(belowFeed: Bool) -> [HomeSection] {
        guard !belowFeed || !isFeedLoading else { return [] }
        return PersonalShelf.allCases
            .filter { $0.isBelowFeed == belowFeed }
            .flatMap { isWaiting($0) ? [$0.placeholder].compactMap(\.self) : shelves[$0] ?? [] }
    }

    /// Not loaded yet, or loaded but the feed may still replace it
    private func isWaiting(_ kind: PersonalShelf) -> Bool {
        guard let sections = shelves[kind] else { return true }
        return isFeedLoading && isLoggedIn && kind.mayComeFromFeed && sections.contains { !$0.items.isEmpty }
    }

    private func mapServerSection(_ section: HomePage.Section, index: Int) -> HomeSection {
        let title = section.title.lowercased()
        if title == "quick picks" || title.contains("quick pick") {
            if !SettingsStore.shared.showQuickPicks {
                return .quickPicks(items: [])
            }
            return .quickPicks(items: section.items)
        }
        if title.contains("listen again") || title.contains("keep listening") {
            return .keepListening(items: section.items)
        }
        if title.contains("forgotten") || title.contains("favorite") {
            return .forgottenFavorites(items: section.items)
        }
        return .homePageSection(section, index: index)
    }

    private func orderSections(_ sections: [HomeSection]) -> [HomeSection] {
        let placeholders = Set(PersonalShelf.allCases.filter(isWaiting).compactMap(\.placeholder?.id))
        let filtered = sections.compactMap { section -> HomeSection? in
            let f = applyFilters(section)
            if case .quickPicks = f { return f }
            return f.items.isEmpty == placeholders.contains(f.id) ? f : nil
        }

        var byId: [String: HomeSection] = [:]
        var firstSeen: [String: Int] = [:]
        for (position, section) in filtered.enumerated() {
            if let existing = byId[section.id] {
                if keepsExisting(existing, over: section) { continue }
                byId[section.id] = section
            } else {
                byId[section.id] = section
                firstSeen[section.id] = position
            }
        }

        // Ties keep feed order so equal-weight shelves don't shuffle between launches
        return byId.values.sorted { a, b in
            let weightA = sectionWeight(a)
            let weightB = sectionWeight(b)
            if weightA != weightB { return weightA > weightB }
            return firstSeen[a.id, default: 0] < firstSeen[b.id, default: 0]
        }
    }

    /// Picks between a local shelf and the server's of the same kind: local Quick Picks win at two full columns
    /// so the shelf doesn't swap sources when the feed arrives, otherwise the fuller shelf wins
    private func keepsExisting(_ existing: HomeSection, over candidate: HomeSection) -> Bool {
        if case .quickPicks = existing, existing.items.count >= 8 { return true }
        return existing.items.count >= candidate.items.count
    }

    /// False for hidden explicit items, a suggested playlist whose day is over, and songs, episodes and artist cards on the local block list
    private func isShown(_ item: YTItem) -> Bool {
        if case .playlist(let p) = item, let smart = SmartPlaylist(rawValue: p.id) { return smart == .today }
        if hideExplicit && item.isExplicit { return false }
        let blockList = BlockList.shared
        guard !blockList.isEmpty else { return true }
        switch item {
        case .song(let s): return !blockList.isBlocked(s)
        case .episode(let e): return !blockList.isBlocked(e.toSongItem())
        case .artist(let a): return !blockList.isBlocked(artist: YTArtist(name: a.name, id: a.browseId))
        default: return true
        }
    }

    private func applyFilters(_ section: HomeSection) -> HomeSection {
        let filteredItems = section.items.filter(isShown)

        switch section {
        case .quickPicks: return .quickPicks(items: filteredItems)
        case .keepListening: return .keepListening(items: filteredItems)
        case .forgottenFavorites: return .forgottenFavorites(items: filteredItems)
        case .homePageSection(var sectionData, let index):
            sectionData.items = filteredItems
            return .homePageSection(sectionData, index: index)
        case .accountPlaylists: return .accountPlaylists(items: filteredItems)
        case .similarRecommendation(_, let t): return .similarRecommendation(items: filteredItems, title: t)
        case .dailyDiscover: return .dailyDiscover(items: filteredItems)
        case .fromTheCommunity: return .fromTheCommunity(items: filteredItems)
        case .speedDial: return .speedDial(items: filteredItems)
        case .moodAndGenres: return .moodAndGenres(items: filteredItems)
        }
    }

    private func sectionWeight(_ section: HomeSection) -> Int {
        switch section {
        case .quickPicks: return 100
        case .keepListening: return 80
        case .forgottenFavorites: return 60
        case .homePageSection(_, let index): return 40 - index
        case .dailyDiscover: return 50
        case .similarRecommendation: return 35
        case .accountPlaylists: return 30
        case .fromTheCommunity: return 25
        case .speedDial: return 20
        case .moodAndGenres: return 15
        }
    }
}

private final class HomeViewModelCleanup: @unchecked Sendable {
    var chipTask: Task<Void, Never>?
    var observers: [NSObjectProtocol] = []
}
