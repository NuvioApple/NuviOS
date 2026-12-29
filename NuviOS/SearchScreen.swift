#if os(iOS) || os(macOS) || os(tvOS)
import SwiftUI
import Combine

/// One search hit, tagged with the addon that answered.
struct SearchResult: Identifiable, Equatable {
    let item: MetaItem
    let addonBaseURL: String

    var id: String { "\(item.type)|\(item.id)" }
}

/// Runs a query across every searchable catalog the loaded addons advertise.
@MainActor
final class SearchViewModel: ObservableObject {
    private static let recentsKey = "nuvio.search.recents"
    private static let maxRecents = 8

    @Published private(set) var results: [SearchResult] = []
    /// People the query names, shown above the titles.
    @Published private(set) var people: [CastMember] = []
    @Published private(set) var isSearching = false
    @Published private(set) var hasSearched = false
    @Published private(set) var recents: [String] = []
    /// Titles and people offered while typing, from TMDB.
    @Published private(set) var suggestions: [TmdbHit] = []
    private var suggestTask: Task<Void, Never>?

    /// Where TMDB-found titles get their details from: they carry IMDb ids,
    /// which Cinemeta answers for.
    private static let metaBaseURL = "https://v3-cinemeta.strem.io"

    private let client = AddonClient()
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.recents = defaults.stringArray(forKey: Self.recentsKey) ?? []
    }

    /// Debounced: a query fires 350ms after the last keystroke, so typing a
    /// title doesn't queue a fan-out per letter.
    func search(_ query: String, sources: [SearchSource], tmdbKey: String = "") {
        task?.cancel()

        let trimmed = query.trimmed
        guard trimmed.count >= 2 else {
            results = []
            people = []
            hasSearched = false
            isSearching = false
            return
        }

        isSearching = true
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.run(trimmed, sources: sources, tmdbKey: tmdbKey)
        }
    }

    /// Autocomplete, a little quicker than the search itself.
    func suggest(_ query: String, tmdbKey: String) {
        suggestTask?.cancel()
        let trimmed = query.trimmed
        guard trimmed.count >= 2, !tmdbKey.isEmpty else {
            suggestions = []
            return
        }
        suggestTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await TmdbSearch.shared.suggestions(for: trimmed, key: tmdbKey)
            guard !Task.isCancelled else { return }
            self?.suggestions = found
        }
    }

    private func run(_ query: String, sources: [SearchSource], tmdbKey: String) async {
        // TMDB is asked at the same time as the addons. It knows people as
        // well as titles, so its answers lead.
        async let tmdbItems = TmdbSearch.shared.items(for: query, key: tmdbKey)
        async let namedPeople = TmdbSearch.shared.people(for: query, wholeWords: false, key: tmdbKey)
        let addonResults = await fetch(query, sources: sources)
        let fromTmdb = await tmdbItems.map { SearchResult(item: $0, addonBaseURL: Self.metaBaseURL) }
        guard !Task.isCancelled else { return }

        var seenIDs = Set<String>()
        var merged = (fromTmdb + addonResults).filter { seenIDs.insert($0.id).inserted }

        // "Heal by Princess of Wales" names the maker, which no catalog
        // searches on. If nothing matched the title as typed, try just the
        // part before "by".
        if !merged.contains(where: { Self.relevance($0.item.name, to: query) <= 2 }),
           let title = query.components(separatedBy: " by ").first?.trimmed,
           title.count >= 2, title.caseInsensitiveCompare(query) != .orderedSame {
            async let extraTmdb = TmdbSearch.shared.items(for: title, key: tmdbKey)
            let extraAddons = await fetch(title, sources: sources)
            let extra = await extraTmdb.map { SearchResult(item: $0, addonBaseURL: Self.metaBaseURL) } + extraAddons
            guard !Task.isCancelled else { return }
            var seen = Set(merged.map(\.id))
            merged = extra.filter { seen.insert($0.id).inserted } + merged
            merged = Self.ranked(merged, for: title)
        } else {
            merged = Self.ranked(merged, for: query)
        }

        var named = await namedPeople
        if !named.isEmpty, merged.contains(where: { Self.relevance($0.item.name, to: query) == 0 }) {
            named = await TmdbSearch.shared.people(for: query, wholeWords: true, key: tmdbKey)
        }
        guard !Task.isCancelled else { return }

        results = merged
        people = named
        hasSearched = true
        isSearching = false
        remember(query)
    }

    /// Asks every searchable catalog, and returns the answers in the order the
    /// catalogs are listed — not the order they happened to reply in.
    private func fetch(_ query: String, sources: [SearchSource]) async -> [SearchResult] {
        let client = client
        let found: [Int: [SearchResult]] = await withTaskGroup(of: (Int, [SearchResult]).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    let items = (try? await client.search(
                        baseURL: source.addonBaseURL,
                        type: source.type,
                        catalogID: source.catalogID,
                        query: query
                    )) ?? []
                    return (index, items.map { SearchResult(item: $0, addonBaseURL: source.addonBaseURL) })
                }
            }
            var collected: [Int: [SearchResult]] = [:]
            for await (index, batch) in group { collected[index] = batch }
            return collected
        }

        // Addons overlap heavily — the same IMDb id comes back from several —
        // so the first answer for an id wins and the rest are dropped.
        var seen = Set<String>()
        var merged: [SearchResult] = []
        for index in sources.indices {
            for result in found[index] ?? [] where seen.insert(result.id).inserted {
                merged.append(result)
            }
        }
        return merged
    }

    /// 0 exact title, 1 starts with the query, 2 contains every word, 3 the rest.
    private static func relevance(_ name: String, to query: String) -> Int {
        func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let title = fold(name), wanted = fold(query)
        if title == wanted { return 0 }
        if title.hasPrefix(wanted) { return 1 }
        let words = wanted.split(separator: " ")
        if !words.isEmpty, words.allSatisfy({ title.contains($0) }) { return 2 }
        return 3
    }

    /// Best matches first; equally good ones keep their catalog order.
    private static func ranked(_ results: [SearchResult], for query: String) -> [SearchResult] {
        results.enumerated()
            .sorted {
                let a = relevance($0.element.item.name, to: query), b = relevance($1.element.item.name, to: query)
                return a != b ? a < b : $0.offset < $1.offset
            }
            .map(\.element)
    }

    func clear() {
        task?.cancel()
        results = []
        people = []
        hasSearched = false
        isSearching = false
    }

    private func remember(_ query: String) {
        var updated = recents.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        updated.insert(query, at: 0)
        recents = Array(updated.prefix(Self.maxRecents))
        defaults.set(recents, forKey: Self.recentsKey)
    }

    func forgetRecents() {
        recents = []
        defaults.removeObject(forKey: Self.recentsKey)
    }
}

/// The Search tab.
///
/// Every streaming app leads with search, and the Stremio protocol already
/// answers `search=` on any catalog that advertises it — so this fans one
/// query out across the profile's own addons.
struct SearchScreen: View {
    @ObservedObject var model: HomeViewModel
    @StateObject private var search = SearchViewModel()

    @EnvironmentObject private var tmdb: TmdbSettings
    @State private var query = ""
    @State private var selected: MetaSelection?
    @State private var person: CastMember?
    @Environment(\.palette) private var palette
    #if os(tvOS) || os(macOS)
    @EnvironmentObject private var profiles: ProfileStore
    @StateObject private var live = LiveTVStore()
    @State private var playing: PlaybackRequest?
    #endif

    /// Adaptive rather than a fixed count, so a wider window fills with more
    /// columns of the shelves' own poster size instead of stretched ones.
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: Phone.posterWidth, maximum: Phone.posterWidth + Phone.posterSpacing), spacing: Phone.posterSpacing)]
    }

    var body: some View {
        NavigationStack {
            ZStack {
                palette.background.ignoresSafeArea()
                #if os(tvOS) || os(macOS)
                VStack(spacing: 0) {
                    channelResults(live.search(query.trimmed))
                    content(for: query.trimmed)
                }
                #else
                content(for: query.trimmed)
                #endif
            }
            #if os(tvOS) || os(macOS)
            .task(id: profiles.current.effectiveAddonProfileID) {
                live.loadIfNeeded()
                await live.loadPlaylists(profileID: profiles.current.effectiveAddonProfileID)
            }
            #endif
            #if !os(tvOS)
            // On tvOS the tab bar already says where you are; the title only
            // floated, faded, over the keyboard.
            .navigationTitle("Search")
            #endif
            .scrollEdgeEffectStyle(.soft, for: .top)
            // `navigationBarDrawer` is an iOS placement. macOS puts the field
            // in the toolbar and tvOS gives search its own focusable keyboard
            // screen; `.automatic` is right on both.
            #if !os(iOS)
            .searchable(text: $query, prompt: "Movies, series, people")
            #else
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Movies, series, people"
            )
            #endif
            // Apple-style autocomplete: titles and people, completing the
            // field with what was picked.
            .searchSuggestions {
                ForEach(search.suggestions) { hit in
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(hit.name)
                            Text(Self.subtitle(for: hit))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: hit.kind == .person ? "person" : (hit.kind == .tv ? "tv" : "film"))
                    }
                    .searchCompletion(hit.name)
                }
            }
            .onChange(of: query) { _, new in
                search.search(new, sources: model.searchSources, tmdbKey: tmdb.effectiveAPIKey)
                search.suggest(new, tmdbKey: tmdb.effectiveAPIKey)
            }
            .navigationDestination(item: $selected) { selection in
                TitleDetail(selection: selection)
            }
            .navigationDestination(item: $person) { PersonScreen(member: $0) }
        }
        #if os(tvOS) || os(macOS)
        .platformPlayerCover(item: $playing) { request in
            NuvioPlayerScreen(request: request)
        }
        #endif
    }

    #if os(tvOS) || os(macOS)
    /// Matching live channels, in one row above the films and series.
    @ViewBuilder
    private func channelResults(_ channels: [LiveChannel]) -> some View {
        if !channels.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Live channels")
                    .font(.headline)
                    .foregroundStyle(.white)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(channels) { channel in
                            Button {
                                live.noteWatched(channel)
                                playing = channel.request
                            } label: {
                                Label(channel.name, systemImage: "dot.radiowaves.left.and.right")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.glass)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Phone.pagePadding)
            .padding(.vertical, 12)
        }
    }
    #endif

    private static func subtitle(for hit: TmdbHit) -> String {
        switch hit.kind {
        case .person: "Person"
        case .movie: ["Movie", hit.year].compactMap { $0 }.joined(separator: " · ")
        case .tv: ["Series", hit.year].compactMap { $0 }.joined(separator: " · ")
        }
    }

    @ViewBuilder
    private func content(for trimmed: String) -> some View {
        if trimmed.count < 2 {
            idle
        } else if search.isSearching && search.results.isEmpty && search.people.isEmpty {
            grid(placeholders: 9)
        } else if search.results.isEmpty && search.people.isEmpty && search.hasSearched {
            EmptyState(
                message: "No addon had anything for “\(trimmed)”.",
                systemImage: "magnifyingglass"
            )
            .padding(.horizontal, Phone.pagePadding)
        } else {
            results
        }
    }

    @ViewBuilder
    private var peopleRow: some View {
        if !search.people.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("People")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, Phone.pagePadding)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(search.people) { member in
                            Button { person = member } label: {
                                CastCell(member: member).frame(width: CastCell.width)
                            }
                            #if os(tvOS)
                            .buttonStyle(BarePlatterStyle())
                            #else
                            .buttonStyle(.pressable)
                            #endif
                            .accessibilityLabel(member.name)
                            .accessibilityHint("Shows their films and series")
                        }
                    }
                    .padding(.horizontal, Phone.pagePadding)
                }
                // A face grows past the row's edge when it is pointed at.
                .scrollClipDisabled()
            }
            .padding(.top, 8)
            .padding(.bottom, Phone.posterSpacing * 1.5)
        }
    }

    private var results: some View {
        ScrollView {
            peopleRow
            LazyVGrid(columns: columns, spacing: Phone.posterSpacing * 1.5) {
                ForEach(search.results) { result in
                    PosterCard(
                        item: result.item,
                        addonBaseURL: result.addonBaseURL,
                        // The shelves' own size: a fixed phone width left the
                        // TV's posters lost in cells sized for the real thing.
                        width: Phone.posterWidth
                    ) {
                        selected = MetaSelection(
                            item: result.item,
                            addonBaseURL: result.addonBaseURL
                        )
                    }
                }
            }
            .padding(.horizontal, Phone.pagePadding)
            .padding(.bottom, Phone.tabBarClearance)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func grid(placeholders count: Int) -> some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: Phone.posterSpacing * 1.5) {
                ForEach(0..<count, id: \.self) { _ in
                    SkeletonBlock(cornerRadius: Phone.posterRadius)
                        .frame(width: Phone.posterWidth, height: (Phone.posterWidth * 3 / 2).rounded())
                }
            }
            .padding(.horizontal, Phone.pagePadding)
        }
        .allowsHitTesting(false)
    }

    /// Before anything is typed: what was searched before, then what the
    /// profile's own catalogs can answer.
    private var idle: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !search.recents.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Recent searches")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Spacer()
                            Button("Clear") { search.forgetRecents() }
                                .font(.subheadline)
                                .tint(palette.accent)
                        }

                        ForEach(search.recents, id: \.self) { recent in
                            Button {
                                query = recent
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.white.opacity(0.4))
                                    Text(recent)
                                        .foregroundStyle(.white.opacity(0.85))
                                    Spacer()
                                    Image(systemName: "arrow.up.left")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.3))
                                }
                                .font(.subheadline)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RowHighlightStyle())
                        }
                    }
                    .padding(16)
                    .glassCard(cornerRadius: 22)
                }

                Text(
                    model.searchSources.isEmpty
                        ? "None of your addons offer search."
                        : "Searching \(model.searchSources.count) catalog\(model.searchSources.count == 1 ? "" : "s") across your addons."
                )
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.4))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, Phone.pagePadding)
            .padding(.top, 8)
            .padding(.bottom, Phone.tabBarClearance)
        }
    }
}
/// A full-width row's focus: it lights up where it sits rather than growing,
/// since a row as wide as its card can only grow out of the card.
private struct RowHighlightStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        FocusReader { isFocused in
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(isFocused ? 0.14 : 0))
                )
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        #else
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
        #endif
    }
}

#endif
