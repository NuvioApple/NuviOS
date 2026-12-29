import Foundation

/// A stretch of an episode the viewer may want to jump over.
struct SkipSegment: Equatable {
    enum Kind: String {
        case recap, intro, credits

        var label: String {
            switch self {
            case .recap: "Skip Recap"
            case .intro: "Skip Intro"
            case .credits: "Next Episode"
            }
        }
    }

    let kind: Kind
    let start: Double
    let end: Double

    /// Nothing is offered in the last moments: the jump would be shorter than
    /// the time it takes to press the button.
    func offersSkip(at seconds: Double) -> Bool {
        seconds >= start && seconds < end - 1
    }
}

/// How IntroDB names an episode.
struct SkipLookup: Equatable, Hashable {
    let imdbID: String
    let season: Int
    let episode: Int

    /// Episode ids from the usual addons read "tt0903747:1:2". Others number
    /// the episode separately, with the show's own id carrying the IMDb part.
    init?(itemID: String, videoID: String?, season: Int?, episode: Int?) {
        let parts = (videoID ?? "").split(separator: ":").map(String.init)
        let ids = [parts.first, itemID.split(separator: ":").first.map(String.init)]
        guard let imdb = ids.compactMap({ $0 }).first(where: Self.isIMDb) else { return nil }

        let hasNumbers = parts.count >= 3 && Self.isIMDb(parts[0])
        guard let season = season ?? (hasNumbers ? Int(parts[1]) : nil),
              let episode = episode ?? (hasNumbers ? Int(parts[2]) : nil),
              season > 0, episode > 0 else { return nil }
        self.imdbID = imdb
        self.season = season
        self.episode = episode
    }

    private static func isIMDb(_ id: String) -> Bool {
        id.hasPrefix("tt") && id.count > 2 && id.dropFirst(2).allSatisfy(\.isNumber)
    }
}

/// Reads intro, recap and credits times from introdb.app, the source Android uses too.
@MainActor
enum SkipSegments {
    private static var cache: [SkipLookup: [SkipSegment]] = [:]

    /// Empty when the episode isn't in the database or it can't be reached:
    /// the player simply has no button to show.
    static func fetch(_ lookup: SkipLookup) async -> [SkipSegment] {
        if let known = cache[lookup] { return known }

        var components = URLComponents(string: "https://api.introdb.app/segments")!
        components.queryItems = [
            URLQueryItem(name: "imdb_id", value: lookup.imdbID),
            URLQueryItem(name: "season", value: String(lookup.season)),
            URLQueryItem(name: "episode", value: String(lookup.episode))
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let segments = try? decode(data) else { return [] }
        cache[lookup] = segments
        return segments
    }

    nonisolated static func decode(_ data: Data) throws -> [SkipSegment] {
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        // Credits with no end run to the end of the file.
        let credits = answer.outro?.start_sec.map {
            SkipSegment(kind: .credits, start: $0, end: answer.outro?.end_sec ?? .infinity)
        }
        return [segment(.recap, answer.recap), segment(.intro, answer.intro), credits].compactMap { $0 }
    }

    nonisolated private static func segment(_ kind: SkipSegment.Kind, _ times: Answer.Times?) -> SkipSegment? {
        guard let times, let end = times.end_sec else { return nil }
        // No start means it opens the episode.
        let start = max(0, times.start_sec ?? 0)
        // Under a few seconds there is nothing worth skipping.
        guard end - start >= 4 else { return nil }
        return SkipSegment(kind: kind, start: start, end: end)
    }

    nonisolated private struct Answer: Decodable {
        struct Times: Decodable {
            let start_sec: Double?
            let end_sec: Double?
        }
        let intro: Times?
        let recap: Times?
        let outro: Times?
    }
}

/// The profile's "Skip Intro" switch from the account's TV settings, kept on
/// the device so playback never waits for it.
@MainActor
enum SkipIntroSetting {
    static let feature = "player_settings"
    static let key = "skip_intro_enabled"
    private static let storageKey = "skipIntroEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: storageKey) as? Bool ?? true
    }

    static func remember(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: storageKey)
    }

    /// Reads the profile's choice. Offline keeps the last known one.
    static func refresh(session: AppSession, profileIndex: Int) async {
        let store = NuvioSettingsStore()
        await store.load(session: session, profileIndex: profileIndex)
        guard !Task.isCancelled else { return }
        switch store.phase {
        case .loaded, .noBlob:
            remember(store.bool(feature, key, default: true))
            PostPlaySetting.remember(store.bool(PostPlaySetting.feature, PostPlaySetting.key, default: true))
        default: break
        }
    }
}
