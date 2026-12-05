import Foundation

// Search and autocomplete backed by TMDB.
//
// Addon catalogs match on title text alone, so a query like "Heal by Princess
// of Wales" — or just the name of someone involved — finds nothing, and
// exact titles can be buried. TMDB knows titles *and* people, so the Search
// tab asks it too, turns each hit into the IMDb id the stream addons speak,
// and puts those results first.

nonisolated struct TmdbHit: Sendable, Equatable, Identifiable {
    enum Kind: String, Sendable { case movie, tv, person }

    let kind: Kind
    let tmdbID: Int
    let name: String
    let year: String?
    let poster: String?
    let backdrop: String?
    let overview: String?
    let rating: Double?

    var id: String { "\(kind.rawValue)|\(tmdbID)" }
}

actor TmdbSearch {
    static let shared = TmdbSearch()

    private let base = "https://api.themoviedb.org/3"
    private let posterBase = "https://image.tmdb.org/t/p/w500"
    private let backdropBase = "https://image.tmdb.org/t/p/w1280"
    private let session = URLSession.shared
    private var imdbCache: [String: String] = [:]

    // MARK: Autocomplete

    /// A few titles and people to offer while the viewer types.
    func suggestions(for query: String, key: String) async -> [TmdbHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !key.isEmpty else { return [] }
        let hits = await multi(trimmed, key: key)
        var seen = Set<String>()
        return hits
            .filter { seen.insert("\($0.kind == .person ? "p" : "t")|\($0.name.lowercased())").inserted }
            .prefix(6)
            .map { $0 }
    }

    // MARK: Results

    /// Titles for the grid: direct title matches first, then the works of a
    /// person whose name the query matches. Only items with an IMDb id are
    /// returned, since that is what the stream addons are asked for.
    func items(for query: String, key: String) async -> [MetaItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !key.isEmpty else { return [] }

        let hits = await multi(trimmed, key: key)
        var candidates = hits.filter { $0.kind != .person }.prefix(12).map { $0 }

        if let person = hits.first(where: { $0.kind == .person && Self.matches($0.name, trimmed) }) {
            let works = await credits(personID: person.tmdbID, key: key)
            var seen = Set(candidates.map(\.id))
            candidates += works.filter { seen.insert($0.id).inserted }
        }

        let resolved: [Int: MetaItem] = await withTaskGroup(of: (Int, MetaItem?).self) { group in
            for (index, hit) in candidates.enumerated() {
                group.addTask { (index, await self.metaItem(for: hit, key: key)) }
            }
            var collected: [Int: MetaItem] = [:]
            for await (index, item) in group { if let item { collected[index] = item } }
            return collected
        }
        return candidates.indices.compactMap { resolved[$0] }
    }

    // MARK: TMDB calls

    private func multi(_ query: String, key: String) async -> [TmdbHit] {
        guard let json = await get("/search/multi", query: ["query": query, "include_adult": "false"], key: key),
              let results = json["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { hit(from: $0) }
    }

    /// A person's films and series, newest first. Crew counts only where the
    /// role is one that shapes a title.
    private func credits(personID: Int, key: String) async -> [TmdbHit] {
        guard let json = await get("/person/\(personID)/combined_credits", query: [:], key: key) else { return [] }
        let wanted: Set<String> = ["Director", "Producer", "Executive Producer", "Writer", "Creator", "Screenplay"]
        let cast = (json["cast"] as? [[String: Any]]) ?? []
        let crew = ((json["crew"] as? [[String: Any]]) ?? []).filter { wanted.contains(($0["job"] as? String) ?? "") }

        var seen = Set<String>()
        let entries = (cast + crew)
            .compactMap { hit(from: $0) }
            .filter { $0.kind != .person && seen.insert($0.id).inserted }
        return entries
            .sorted { ($0.year ?? "") > ($1.year ?? "") }
            .prefix(20)
            .map { $0 }
    }

    private func metaItem(for hit: TmdbHit, key: String) async -> MetaItem? {
        guard let imdb = await imdbID(for: hit, key: key) else { return nil }
        return MetaItem(
            id: imdb,
            type: hit.kind == .tv ? "series" : "movie",
            name: hit.name,
            poster: hit.poster.map { posterBase + $0 },
            background: hit.backdrop.map { backdropBase + $0 },
            description: hit.overview,
            releaseInfo: hit.year,
            imdbRating: hit.rating.flatMap { $0 > 0 ? String(format: "%.1f", $0) : nil }
        )
    }

    private func imdbID(for hit: TmdbHit, key: String) async -> String? {
        let cacheKey = hit.id
        if let cached = imdbCache[cacheKey] { return cached.isEmpty ? nil : cached }
        let path = "/\(hit.kind == .tv ? "tv" : "movie")/\(hit.tmdbID)/external_ids"
        let value = (await get(path, query: [:], key: key))?["imdb_id"] as? String ?? ""
        imdbCache[cacheKey] = value
        return value.isEmpty ? nil : value
    }

    // MARK: Plumbing

    private func hit(from d: [String: Any], forcedKind: TmdbHit.Kind? = nil) -> TmdbHit? {
        let kind: TmdbHit.Kind
        if let forcedKind { kind = forcedKind }
        else if let type = d["media_type"] as? String, let parsed = TmdbHit.Kind(rawValue: type) { kind = parsed }
        else { return nil }
        guard let id = d["id"] as? Int else { return nil }

        let name = (kind == .movie ? d["title"] : d["name"]) as? String
        guard let name, !name.isEmpty else { return nil }
        let date = (d["release_date"] as? String) ?? (d["first_air_date"] as? String)
        return TmdbHit(
            kind: kind,
            tmdbID: id,
            name: name,
            year: date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil },
            poster: d["poster_path"] as? String,
            backdrop: d["backdrop_path"] as? String,
            overview: (d["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            rating: d["vote_average"] as? Double
        )
    }

    private func get(_ path: String, query: [String: String], key: String) async -> [String: Any]? {
        var components = URLComponents(string: base + path)
        components?.queryItems = ([("api_key", key)] + query.map { ($0.key, $0.value) })
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Whether a person's name is what the query asked for.
    private static func matches(_ name: String, _ query: String) -> Bool {
        func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let title = fold(name)
        let words = fold(query).split(separator: " ")
        return !words.isEmpty && words.allSatisfy { title.contains($0) }
    }
}
