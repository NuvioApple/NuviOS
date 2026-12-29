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

    /// People whose name is what was typed, with what they are known for in
    /// place of a character. The last word may be unfinished, unless
    /// `wholeWords`: "Heat" is a film, not everyone called Heather.
    func people(for query: String, wholeWords: Bool, key: String) async -> [CastMember] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !key.isEmpty,
              let json = await get("/search/person", query: ["query": trimmed, "include_adult": "false"], key: key),
              let results = json["results"] as? [[String: Any]] else { return [] }
        // Those whose page would have something on it.
        let roles = ["Acting": "Actor", "Directing": "Director", "Writing": "Writer", "Production": "Producer"]
        let wanted = Self.words(trimmed)

        let found = results.compactMap { person -> CastMember? in
            guard let id = person["id"] as? Int,
                  let name = person["name"] as? String,
                  let photo = person["profile_path"] as? String,
                  let role = roles[(person["known_for_department"] as? String) ?? ""] else { return nil }
            let own = Self.words(name)
            let isMatch = wanted.enumerated().allSatisfy { index, word in
                own.contains(word)
                    || (!wholeWords && index == wanted.count - 1 && own.contains { $0.hasPrefix(word) })
            }
            guard !wanted.isEmpty, isMatch else { return nil }
            return CastMember(
                id: id, name: name, character: role,
                profileURL: URL(string: "https://image.tmdb.org/t/p/w300" + photo)
            )
        }
        return Array(found.prefix(12))
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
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

    /// Everything a person has acted in, directed or written, newest first.
    /// Chat shows, news and appearances as themselves are left out. What they
    /// produced only counts for someone who does nothing else.
    func filmography(of member: CastMember, key: String) async -> [TmdbHit] {
        guard !key.isEmpty else { return [] }
        var personID = member.id
        // Cast that came from an addon is a bare name with no TMDB id.
        if personID <= 0 {
            guard let person = await multi(member.name, key: key)
                .first(where: { $0.kind == .person && Self.matches($0.name, member.name) }) else { return [] }
            personID = person.tmdbID
        }
        guard let json = await get("/person/\(personID)/combined_credits", query: [:], key: key) else { return [] }
        func isTalk(_ entry: [String: Any]) -> Bool {
            let genres = (entry["genre_ids"] as? [Int]) ?? []
            return genres.contains(10767) || genres.contains(10763)
        }
        var roles = ((json["cast"] as? [[String: Any]]) ?? []).filter { role in
            let character = ((role["character"] as? String) ?? "").lowercased()
            return !isTalk(role)
                && !["self", "himself", "herself", "themselves"].contains { character.hasPrefix($0) }
        }
        let crew = ((json["crew"] as? [[String: Any]]) ?? []).filter { !isTalk($0) }
        func made(by jobs: Set<String>) -> [[String: Any]] {
            crew.filter { jobs.contains(($0["job"] as? String) ?? "") }
        }
        roles += made(by: ["Director", "Creator", "Writer", "Screenplay"])
        if roles.isEmpty { roles = made(by: ["Producer", "Executive Producer"]) }
        var seen = Set<String>()
        return roles
            .compactMap { hit(from: $0) }
            .filter { $0.kind != .person && ($0.poster != nil || $0.year != nil) && seen.insert($0.id).inserted }
            .sorted { ($0.year ?? "") > ($1.year ?? "") }
    }

    /// The titles among `works` that can be opened: the addons are asked by
    /// IMDb id, and not everything on TMDB has one. The ids are kept, so
    /// opening one afterwards is immediate.
    func openable(_ works: [TmdbHit], key: String) async -> [TmdbHit] {
        await withTaskGroup(of: Void.self) { group in
            for (index, work) in works.enumerated() {
                if index >= 12 { await group.next() }
                group.addTask { _ = await self.imdbID(for: work, key: key) }
            }
        }
        return works.filter { imdbCache[$0.id] != "" }
    }

    func metaItem(for hit: TmdbHit, key: String) async -> MetaItem? {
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
        // No answer is not the same as "has none": only the latter is kept.
        guard let json = await get(path, query: [:], key: key) else { return nil }
        let value = json["imdb_id"] as? String ?? ""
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
