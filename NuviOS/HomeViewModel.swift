import SwiftUI
import Combine

/// One home row: a single catalog from a single addon.
struct CatalogRow: Identifiable, Equatable {
    enum Content: Equatable {
        case loading
        case loaded([MetaItem])
        case failed(String)
    }

    let id: String
    let title: String
    let addonName: String
    let addonBaseURL: String
    let type: String
    let catalogID: String
    /// Already in one of the user's collections, so Home, which shows the
    /// collections, doesn't repeat it. The Movies and Series tabs still do.
    var isInCollection = false
    var content: Content = .loading

    var items: [MetaItem] {
        if case .loaded(let items) = content { return items }
        return []
    }

    /// Rows an addon picked for this viewer, told by the names they go by.
    /// Home puts them ahead of everything but Continue Watching.
    enum Personal: Equatable { case recommendations, becauseYouWatched }

    var personal: Personal? {
        let lowered = title.lowercased()
        if lowered.contains("because you watched") { return .becauseYouWatched }
        if lowered.contains("recommend") || lowered.contains("for you") { return .recommendations }
        return nil
    }

    /// A row nobody can act on — loaded but empty — is worth hiding.
    var isEmptyAfterLoading: Bool {
        if case .loaded(let items) = content { return items.isEmpty }
        return false
    }
}

/// A title promoted into the hero carousel, tagged with the addon it came
/// from so its detail can still be fetched.
struct HeroItem: Identifiable, Equatable {
    /// Why a title is in the carousel.
    enum Reason: Equatable { case recommended, new }

    let item: MetaItem
    let addonBaseURL: String
    var reason: Reason?

    var id: String { "\(addonBaseURL)|\(item.type)|\(item.id)" }

    /// What its tag says. Titles that only fill an empty place have none.
    var tag: String? {
        switch reason {
        case .recommended: "Recommended for You"
        case .new: item.type.lowercased() == "movie" ? "New Movie" : "New Series"
        case nil: nil
        }
    }
}

/// One catalog that can answer a search query, kept aside at load time so the
/// Search tab doesn't have to refetch every manifest.
struct SearchSource: Identifiable, Equatable {
    let addonName: String
    let addonBaseURL: String
    let type: String
    let catalogID: String

    var id: String { "\(addonBaseURL)|\(type)|\(catalogID)" }
}

@MainActor
final class HomeViewModel: ObservableObject {
    /// Enough to fill a TV screen several scrolls deep without hammering every
    /// addon the user has installed.
    private static let maxRows = 24

    /// The same limit for catalogs that are also in a collection. Counted
    /// apart, so they don't use up the places of rows Home can show.
    private static let maxCollectionRows = 12

    /// The hero carousel: the viewer's top recommendations, then the newest
    /// titles out.
    private static let heroRecommendations = 5
    private static let heroNewest = 5
    private static let maxHeroItems = heroRecommendations + heroNewest

    @Published private(set) var rows: [CatalogRow] = []
    @Published private(set) var heroItems: [HeroItem] = []
    /// What the catalogs would put in the hero; only used to fill places the
    /// recommendations and new titles leave empty.
    private var catalogHeroItems: [HeroItem] = []
    private var heroJob: Task<Void, Never>?
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    /// Every searchable catalog the loaded addons advertise.
    @Published private(set) var searchSources: [SearchSource] = []
    /// The user's own shelves, authored on Android and synced per profile.
    /// Pinned collections come first, as they do upstream.
    @Published private(set) var collections: [MediaCollection] = []
    /// The loaded manifests, keyed by id, so a collection source can be
    /// resolved back to the addon that serves it.
    @Published private(set) var addons = AddonIndex()
    /// What this account is part-way through, read from the same backend rows
    /// the TV app writes. Reloaded on its own clock: coming back from the
    /// player should move this shelf without refetching every catalog behind it.
    @Published private(set) var continueWatching: [ContinueWatchingItem] = [] {
        didSet { rebuildHero() }
    }

    /// The content types the loaded rows actually cover, in a stable order,
    /// so the filter bar only ever offers tabs that lead somewhere.
    var availableTypes: [String] {
        var seen = Set<String>()
        return rows.compactMap { row in
            let type = row.type.lowercased()
            guard !type.isEmpty, seen.insert(type).inserted else { return nil }
            return type
        }
    }

    func rows(matching type: String?) -> [CatalogRow] {
        guard let type else { return rows }
        return rows.filter { $0.type.caseInsensitiveCompare(type) == .orderedSame }
    }

    private let client = AddonClient()
    private var hasLoaded = false

    /// Which profile's addons are currently on screen, so a profile switch
    /// can be told apart from an ordinary re-appearance.
    private var loadedProfileID: Int?
    /// The profile itself, not its addon stand-in. Two profiles sharing the
    /// primary's addons collapse to the same `effectiveAddonProfileID`, so that
    /// value alone cannot tell a switch between them from a re-appearance —
    /// which left the second profile looking at the first one's resume shelf.
    private var loadedProfileIndex: Int?
    /// The addon list behind the loaded rows, kept so the resume shelf can be
    /// rebuilt without resolving it again.
    private var loadedAddonURLs: [String] = []
    private var continueWatchingJob: Task<Void, Never>?

    /// Loads once per appearance; `refresh()` forces a reload.
    func loadIfNeeded(session: AppSession, profile: Profile) async {
        guard !hasLoaded else { return }
        hasLoaded = true
        await load(session: session, profile: profile)
    }

    /// Reloads when the profile actually changed — by either measure.
    ///
    /// The addon profile decides which catalogs to fetch; the profile's own
    /// index decides whose watch history the resume shelf belongs to. Two
    /// profiles sharing an addon list differ only in the second, so both are
    /// compared: skipping on the addon id alone leaves one profile showing the
    /// other's Continue Watching.
    func loadIfProfileChanged(session: AppSession, profile: Profile) async {
        guard hasLoaded else { return }
        guard loadedProfileID != profile.effectiveAddonProfileID
            || loadedProfileIndex != profile.index else { return }
        await load(session: session, profile: profile)
    }

    func refresh(session: AppSession, profile: Profile) async {
        await load(session: session, profile: profile)
    }

    /// Re-reads only the resume shelf — what changes when a viewer comes back
    /// from the player, without disturbing the catalogs.
    func refreshContinueWatching(session: AppSession, profile: Profile) {
        guard !loadedAddonURLs.isEmpty else { return }
        loadContinueWatching(session: session, profile: profile, addonURLs: loadedAddonURLs)
    }

    /// Drops a card at once, then removes its progress everywhere.
    func removeFromContinueWatching(_ resume: ContinueWatchingItem, session: AppSession, profile: Profile) {
        continueWatching.removeAll { $0.progress.contentID == resume.progress.contentID }
        Task {
            await ContinueWatchingLoader.remove(contentID: resume.progress.contentID, session: session, profile: profile)
            refreshContinueWatching(session: session, profile: profile)
        }
    }

    private func loadContinueWatching(session: AppSession, profile: Profile, addonURLs: [String]) {
        continueWatchingJob?.cancel()
        continueWatchingJob = Task { [weak self] in
            let items = await ContinueWatchingLoader.load(
                session: session,
                profile: profile,
                addonURLs: addonURLs
            )
            guard !Task.isCancelled else { return }
            self?.continueWatching = items
        }
    }

    private func load(session: AppSession, profile: Profile) async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        loadedProfileID = profile.effectiveAddonProfileID
        loadedProfileIndex = profile.index
        await ImportedLinks.installHostedAddons(profileID: profile.effectiveAddonProfileID)
        let addonURLs = ImportedLinks.merging(
            into: await resolveAddonURLs(session: session, profile: profile),
            profileID: profile.effectiveAddonProfileID
        )
        loadedAddonURLs = addonURLs
        let manifests = await manifests(for: addonURLs)

        guard !manifests.isEmpty else {
            rows = []
            loadError = "Couldn't reach any of your addons."
            return
        }

        addons = AddonIndex(manifests)
        searchSources = Self.buildSearchSources(from: manifests)
        loadContinueWatching(session: session, profile: profile, addonURLs: addonURLs)
        await loadCollections(session: session, profile: profile)
        rows = Self.buildRows(from: manifests, collections: collections, addons: addons)
        guard !rows.isEmpty else {
            loadError = "None of your addons publish a browsable catalog."
            return
        }

        await fillRows()
    }

    /// The account's collections, then any imported by link on this device.
    /// A failure here is quiet: the home screen still has its catalogs.
    private func loadCollections(session: AppSession, profile: Profile) async {
        var fetched: [MediaCollection] = []
        if case .signedIn = session.state,
           let configuration = session.configuration,
           let token = await session.validAccessToken() {
            fetched = (try? await CollectionsDirectory.collections(
                configuration: configuration,
                accessToken: token,
                profileID: profile.effectiveAddonProfileID
            )) ?? []
        }
        // The account's copy wins if the same collection is in both.
        for imported in await ImportedLinks.collections(profileID: profile.effectiveAddonProfileID)
        where !fetched.contains(where: { $0.id == imported.id }) {
            fetched.append(imported)
        }
        // A collection whose folders all point at addons this profile no
        // longer has installed would open on an empty screen, so it is not
        // offered at all.
        collections = fetched
            .map { collection in
                MediaCollection(
                    id: collection.id,
                    title: collection.title,
                    backdropImageURL: collection.backdropImageURL,
                    pinToTop: collection.pinToTop,
                    showAllTab: collection.showAllTab,
                    folders: collection.visibleFolders.filter { folder in
                        folder.addonSources.contains { source in
                            source.addonCatalog.map { addons.entry($0.addonID) != nil } ?? false
                        }
                    }
                )
            }
            .filter { !$0.folders.isEmpty }
        // Partitioned rather than sorted: `sorted` isn't stable, and the
        // author's own order within each group is the point.
        collections = collections.filter(\.pinToTop) + collections.filter { !$0.pinToTop }
    }

    /// A signed-in user's own addon list, or the defaults for guests and for
    /// any backend that won't answer.
    private func resolveAddonURLs(session: AppSession, profile: Profile) async -> [String] {
        guard case .signedIn(let userID, _) = session.state,
              let configuration = session.configuration,
              let token = await session.validAccessToken()
        else { return AddonDirectory.defaultAddonURLs }

        do {
            return try await AddonDirectory.addons(
                configuration: configuration,
                userID: userID,
                accessToken: token,
                profileID: profile.effectiveAddonProfileID
            )
        } catch {
            return AddonDirectory.defaultAddonURLs
        }
    }

    /// Fetches every manifest in parallel, keeping the user's addon order.
    private func manifests(for urls: [String]) async -> [(url: String, manifest: AddonManifest)] {
        let client = client
        let fetched: [Int: (String, AddonManifest)] = await withTaskGroup(
            of: (Int, String, AddonManifest?).self
        ) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    (index, url, try? await client.manifest(baseURL: url))
                }
            }
            var result: [Int: (String, AddonManifest)] = [:]
            for await (index, url, manifest) in group {
                if let manifest { result[index] = (url, manifest) }
            }
            return result
        }
        return fetched.keys.sorted().compactMap { fetched[$0] }
    }

    /// At most a couple of catalogs per addon: fanning a query out to twenty
    /// endpoints on every keystroke would be slower than it is useful.
    private static func buildSearchSources(
        from manifests: [(url: String, manifest: AddonManifest)]
    ) -> [SearchSource] {
        var sources: [SearchSource] = []
        for (url, manifest) in manifests {
            var perAddon = 0
            for catalog in manifest.catalogs where catalog.supportsSearch {
                sources.append(
                    SearchSource(
                        addonName: manifest.name,
                        addonBaseURL: url,
                        type: catalog.type,
                        catalogID: catalog.id
                    )
                )
                perAddon += 1
                if perAddon >= 4 { break }
            }
        }
        return sources
    }

    private static func buildRows(
        from manifests: [(url: String, manifest: AddonManifest)],
        collections: [MediaCollection],
        addons: AddonIndex
    ) -> [CatalogRow] {
        let folders = collections.flatMap(\.folders)
        // A folder narrowed to one genre shows only part of its catalog, so
        // the whole catalog still earns a row of its own. Some addons write
        // "None" for no genre.
        let collected = Set(
            folders.flatMap(\.addonSources).compactMap { source -> String? in
                guard let catalog = source.addonCatalog,
                      ["", "none"].contains(catalog.genre?.trimmed.lowercased() ?? "")
                else { return nil }
                return "\(catalog.addonID)|\(catalog.type.lowercased())|\(catalog.catalogID)"
            }
        )
        let collectedNames = collectedNames(in: folders, addons: addons)
        var rows: [CatalogRow] = []
        var collectedCount = 0
        for (url, manifest) in manifests {
            // Which types each catalog name covers, so only a name that is
            // used twice has to say which one it is.
            var types: [String: Set<String>] = [:]
            for catalog in manifest.catalogs where !catalog.needsUserInput {
                types[baseTitle(for: catalog).lowercased(), default: []].insert(catalog.type.lowercased())
            }
            for catalog in manifest.catalogs where !catalog.needsUserInput {
                let isShared = (types[baseTitle(for: catalog).lowercased()]?.count ?? 0) > 1
                var row = CatalogRow(
                    id: "\(manifest.id)|\(catalog.type)|\(catalog.id)",
                    title: title(for: catalog, isShared: isShared),
                    addonName: manifest.name,
                    addonBaseURL: url,
                    type: catalog.type,
                    catalogID: catalog.id
                )
                // Personal rows lead Home whether or not they're collected.
                row.isInCollection = row.personal == nil && (
                    collected.contains("\(manifest.id)|\(catalog.type.lowercased())|\(catalog.id)")
                        || collectedNames.contains(comparableName(baseTitle(for: catalog)))
                )
                if row.isInCollection {
                    guard collectedCount < maxCollectionRows else { continue }
                    collectedCount += 1
                }
                rows.append(row)
                if rows.count - collectedCount >= maxRows { return rows }
            }
        }
        return rows
    }

    /// What the folders go by: their own titles, and the names of catalogs in
    /// them that are plainly the same thing. Two addons can each have an
    /// "Apple TV+" list, so a folder built from one still covers the other's.
    private static func collectedNames(in folders: [CollectionFolder], addons: AddonIndex) -> Set<String> {
        var names = Set<String>()
        for folder in folders {
            let title = comparableName(folder.title)
            guard title.count > 2 else { continue }
            names.insert(title)
            for source in folder.addonSources {
                guard let ref = source.addonCatalog,
                      let catalog = addons.catalog(addonID: ref.addonID, type: ref.type, catalogID: ref.catalogID)
                else { continue }
                let name = comparableName(baseTitle(for: catalog))
                guard name.count > 2, name.contains(title) || title.contains(name) else { continue }
                names.insert(name)
            }
        }
        return names
    }

    /// "Apple TV+", "Apple TV" and "Apple TV+ Series" all compare as one name.
    private static func comparableName(_ name: String) -> String {
        name.lowercased()
            .replacing(/[\s·]+(movies?|series|(tv )?shows?)\s*$/, with: "")
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func baseTitle(for catalog: AddonCatalog) -> String {
        catalog.name?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            ?? catalog.id.capitalized
    }

    /// Cinemeta names its movie and series catalogs identically, so the type
    /// goes in the title when two catalogs share a name, unless the addon
    /// already put it there. "Popular Movies" reads as a phrase; a longer name
    /// doesn't, so there the type is set apart.
    private static func title(for catalog: AddonCatalog, isShared: Bool) -> String {
        let base = baseTitle(for: catalog)
        guard isShared || !base.contains(" ") else { return base }
        let label = typeLabel(catalog.type)
        if base.localizedCaseInsensitiveContains(label)
            || base.localizedCaseInsensitiveContains(catalog.type) {
            return base
        }
        return base.contains(" ") ? "\(base) · \(label)" : "\(base) \(label)"
    }

    static func typeLabel(_ type: String) -> String {
        switch type.lowercased() {
        case "movie": "Movies"
        case "series": "Series"
        case "channel": "Channels"
        case "tv": "TV"
        default: type.capitalized
        }
    }

    /// Loads every row's first page in parallel, publishing each as it lands.
    private func fillRows() async {
        let client = client
        let descriptors = rows.map { ($0.id, $0.addonBaseURL, $0.type, $0.catalogID) }

        // The hero waits for the recommendations only, not the slowest row.
        var heroStarted = recommendationsSettled
        if heroStarted { rebuildHero() }

        await withTaskGroup(of: (String, CatalogRow.Content).self) { group in
            for (id, baseURL, type, catalogID) in descriptors {
                group.addTask {
                    do {
                        let items = try await client.catalog(
                            baseURL: baseURL,
                            type: type,
                            catalogID: catalogID
                        )
                        return (id, .loaded(items))
                    } catch {
                        return (id, .failed(error.localizedDescription))
                    }
                }
            }
            for await (id, content) in group {
                guard let index = rows.firstIndex(where: { $0.id == id }) else { continue }
                rows[index].content = content
                if !heroStarted, recommendationsSettled {
                    heroStarted = true
                    rebuildHero()
                }
            }
        }

        rows.removeAll(where: \.isEmptyAfterLoading)
        if rows.isEmpty { loadError = "Your addons didn't return anything to show." }
        catalogHeroItems = Self.pickHeroItems(from: rows)
        rebuildHero()
    }
}

extension HomeViewModel {
    private var recommendationRows: [CatalogRow] {
        rows.filter { $0.personal == .recommendations }
    }

    /// Every recommendations row has answered, or there are none.
    private var recommendationsSettled: Bool {
        !rows.isEmpty && recommendationRows.allSatisfy { $0.content != .loading }
    }

    /// Builds the hero carousel: the top recommendations, then the newest
    /// titles. A viewer whose addons recommend nothing gets titles similar to
    /// what they're watching instead, and the catalogs fill whatever is still
    /// empty, so Home is never left without a hero.
    private func rebuildHero() {
        // Before then there is nothing to build from, and a hero put up early
        // would be swapped out under the viewer a moment later.
        guard recommendationsSettled else { return }

        let lists = recommendationRows.map { row in
            row.items.map { HeroItem(item: $0, addonBaseURL: row.addonBaseURL) }
        }
        let seeds = continueWatching.filter { resume in
            let p = resume.progress
            return p.durationSeconds > 0 && p.positionSeconds / p.durationSeconds >= 0.4
        }
        let watchingIDs = Set(continueWatching.map(\.progress.contentID))
        let apiKey = TmdbSettings.shared.effectiveAPIKey

        heroJob?.cancel()
        heroJob = Task { [weak self] in
            async let newTitles = UpcomingTitles.shared.newest(
                limit: Self.maxHeroItems, apiKey: apiKey)

            var recommended = Self.interleaved(lists)
            if recommended.isEmpty {
                recommended = Self.interleaved(await Self.similarTitles(to: Array(seeds.prefix(5)), apiKey: apiKey))
            }
            var seen = watchingIDs
            var picked = await Self.heroReady(
                recommended, limit: Self.heroRecommendations, reason: .recommended, seen: &seen)

            let cinemeta = AddonDirectory.defaultAddonURLs[0]
            let newest = await newTitles.map { HeroItem(item: $0, addonBaseURL: cinemeta) }
            picked += await Self.heroReady(newest, limit: Self.heroNewest, reason: .new, seen: &seen)

            guard !Task.isCancelled, let self else { return }
            if picked.count < Self.maxHeroItems {
                picked += self.catalogHeroItems
                    .filter { seen.insert($0.item.id).inserted }
                    .prefix(Self.maxHeroItems - picked.count)
            }
            if !picked.isEmpty, picked != self.heroItems { self.heroItems = picked }
        }
    }

    /// The first of each list, then the second of each, and so on, so films
    /// and series both get a say.
    private static func interleaved(_ lists: [[HeroItem]]) -> [HeroItem] {
        (0..<(lists.map(\.count).max() ?? 0)).flatMap { depth in
            lists.compactMap { depth < $0.count ? $0[depth] : nil }
        }
    }

    /// The first `limit` titles not already in `seen` that have a backdrop.
    private static func heroReady(
        _ candidates: [HeroItem], limit: Int, reason: HeroItem.Reason, seen: inout Set<String>
    ) async -> [HeroItem] {
        // A few spare, for the ones without a backdrop.
        var fresh: [HeroItem] = []
        var ids = seen
        for hero in candidates where fresh.count < limit * 2 {
            if ids.insert(hero.item.id).inserted { fresh.append(hero) }
        }
        var ready: [Int: HeroItem] = [:]
        await withTaskGroup(of: (Int, HeroItem?).self) { group in
            for (index, hero) in fresh.enumerated() {
                group.addTask {
                    let item = await SynopsisCache.shared.heroReady(hero.item, addonBaseURL: hero.addonBaseURL)
                    return (index, item.map { HeroItem(item: $0, addonBaseURL: hero.addonBaseURL, reason: reason) })
                }
            }
            for await (index, hero) in group { ready[index] = hero }
        }
        let picked = Array(ready.keys.sorted().compactMap { ready[$0] }.prefix(limit))
        seen.formUnion(picked.map(\.item.id))
        return picked
    }

    private static func similarTitles(to seeds: [ContinueWatchingItem], apiKey: String) async -> [[HeroItem]] {
        await withTaskGroup(of: (Int, [HeroItem]).self) { group in
            for (index, seed) in seeds.enumerated() {
                group.addTask {
                    let found = await UpcomingTitles.shared.similar(
                        toIMDb: seed.progress.contentID, media: seed.progress.contentType, apiKey: apiKey)
                    return (index, found.map { HeroItem(item: $0, addonBaseURL: seed.addonBaseURL) })
                }
            }
            var byIndex: [Int: [HeroItem]] = [:]
            for await (index, found) in group { byIndex[index] = found }
            return byIndex.keys.sorted().compactMap { byIndex[$0] }
        }
    }

    static func pickHeroItems(from rows: [CatalogRow]) -> [HeroItem] {
        var seen = Set<String>()
        var picked: [HeroItem] = []

        // Round-robin across rows: first the best candidate from each row,
        // then the second from each, until the carousel is full.
        var depth = 0
        while picked.count < maxHeroItems, depth < 6 {
            var addedThisPass = false
            for row in rows {
                let candidates = row.items.filter { item in
                    item.background?.isEmpty == false
                }
                guard depth < candidates.count else { continue }
                let item = candidates[depth]
                guard seen.insert("\(item.type)|\(item.id)").inserted else { continue }
                picked.append(HeroItem(item: item, addonBaseURL: row.addonBaseURL))
                addedThisPass = true
                if picked.count >= maxHeroItems { break }
            }
            if !addedThisPass { break }
            depth += 1
        }
        return picked
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
