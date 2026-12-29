import Foundation

/// Where each title was left off, so reopening one resumes rather than
/// restarts. Local only — the backend's own watch history is a separate
/// concern, and a position is worth keeping even for a guest.
///
/// Scoped to a profile. One account can be several people, and what one of
/// them is part-way through is not the others' business.
enum PlaybackProgress {
    /// Positions are per profile, the way the library is: two people sharing
    /// an account are not sharing a place in a film. `activate(profile:)` sets
    /// which one is being written, and is called wherever the library is
    /// activated.
    private static func key(profile: Int) -> String { "nuvio.playback.progress.\(profile)" }

    /// The profile currently watching. Defaults to the primary so a position
    /// recorded before anyone switches still lands somewhere sensible.
    private static var profileIndex = Profile.primaryIndex

    /// The single shared store this used to write, kept only long enough to
    /// hand its contents to the primary profile once.
    private static let legacyKey = "nuvio.playback.progress"
    private static let legacyMigratedKey = "nuvio.playback.progress.migrated"

    static func activate(profile: Profile) {
        profileIndex = profile.index
        migrateLegacyStoreIfNeeded()
    }

    /// Everything watched before positions were split by profile belongs to
    /// whoever was using the app then, and the primary profile is the only
    /// defensible guess. Runs once; the old key is left in place rather than
    /// deleted, so a downgrade doesn't lose anything.
    private static func migrateLegacyStoreIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyMigratedKey) else { return }
        defaults.set(true, forKey: legacyMigratedKey)

        guard let data = defaults.data(forKey: legacyKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data),
              !decoded.isEmpty
        else { return }

        let destination = key(profile: Profile.primaryIndex)
        guard defaults.data(forKey: destination) == nil else { return }
        defaults.set(data, forKey: destination)
    }

    /// Anything past this is treated as watched, and its position dropped —
    /// resuming four seconds before the credits helps nobody.
    private static let completionThreshold = 0.95

    /// Below this there is nothing worth resuming from.
    private static let minimumResume: Double = 30

    struct Entry: Codable, Equatable {
        var seconds: Double
        var duration: Double
        var updated: Date
    }

    static func position(for key: String) -> Double? {
        guard let entry = all()[key], entry.duration > 0 else { return nil }
        guard entry.seconds >= minimumResume,
              entry.seconds / entry.duration < completionThreshold
        else { return nil }
        return entry.seconds
    }

    static func record(key: String, seconds: Double, duration: Double) {
        guard duration > 0, seconds.isFinite else { return }

        var entries = all()
        if seconds / duration >= completionThreshold || seconds < minimumResume {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = Entry(seconds: seconds, duration: duration, updated: Date())
        }
        save(entries)
        if seconds / duration >= completionThreshold { markFinished(key: key, at: Date()) }
    }

    /// Takes a position recorded elsewhere — another device, through the
    /// account — unless what is held here is newer.
    ///
    /// Kept apart from `record` because the rules differ: `record` is the
    /// player writing what it just watched, and may drop an entry that has run
    /// to the end. This is a reconciliation, and the later of the two writers
    /// wins.
    static func adopt(key: String, seconds: Double, duration: Double, updated: Date) {
        guard duration > 0, seconds.isFinite, seconds > 0 else { return }

        // Finished here since: the older place in it is no longer wanted.
        if let finished = finished()[key], finished >= updated { return }

        var entries = all()
        if let existing = entries[key], existing.updated >= updated { return }
        entries[key] = Entry(seconds: seconds, duration: duration, updated: updated)
        save(entries)
    }

    /// Forgets every resume point of a title: the film, or each episode.
    static func clear(contentID: String) {
        var entries = all()
        for key in entries.keys {
            let id = key.split(separator: "|", maxSplits: 1).last.map(String.init) ?? key
            if id == contentID || id.hasPrefix(contentID + ":") { entries.removeValue(forKey: key) }
        }
        save(entries)
        // What was finished stays finished; it just stops offering what's next.
        var held = dismissed()
        held[contentID] = Date()
        UserDefaults.standard.set(held, forKey: dismissedKey(profile: profileIndex))
    }

    private static func dismissedKey(profile: Int) -> String { "nuvio.playback.dismissed.\(profile)" }

    /// When each title was last taken off Continue Watching.
    static func dismissed() -> [String: Date] {
        UserDefaults.standard.dictionary(forKey: dismissedKey(profile: profileIndex)) as? [String: Date] ?? [:]
    }

    static func clear(key: String) {
        var entries = all()
        entries.removeValue(forKey: key)
        save(entries)
    }

    /// Everything started and not finished on this device, newest first.
    ///
    /// The Continue Watching shelf is built from the account's rows, but those
    /// only exist for a signed-in user whose progress lives on the backend —
    /// and never for a guest. What this device watched is known here regardless,
    /// so the shelf falls back on it rather than being empty.
    static func inProgress() -> [(key: String, entry: Entry)] {
        all()
            .filter { _, entry in
                // Anything with a resume point is on the shelf, so it can be
                // removed from there; a 2% floor hid an hour-long film's first
                // minutes while the detail page still offered to resume them.
                guard entry.duration > 0, entry.seconds >= minimumResume else { return false }
                return entry.seconds / entry.duration < completionThreshold
            }
            .sorted { $0.value.updated > $1.value.updated }
            .map { ($0.key, $0.value) }
    }

    // MARK: Finished

    private static func finishedKey(profile: Int) -> String { "nuvio.playback.finished.\(profile)" }

    /// What this profile has watched to the end, and when. A finished title has
    /// no position left, so without this a show forgot the episode was seen.
    static func finished() -> [String: Date] {
        guard let data = UserDefaults.standard.data(forKey: finishedKey(profile: profileIndex)),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Notes titles finished on another device, unless what is held is newer.
    static func adoptFinished(_ incoming: [String: Date]) {
        var held = finished()
        var entries = all()
        for (key, date) in incoming {
            if let known = held[key], known >= date { continue }
            if let entry = entries[key] {
                if entry.updated >= date { continue }
                entries.removeValue(forKey: key)
            }
            held[key] = date
        }
        save(entries)
        saveFinished(held)
    }

    private static func markFinished(key: String, at date: Date) {
        var held = finished()
        held[key] = date
        saveFinished(held)
    }

    private static func saveFinished(_ held: [String: Date]) {
        let kept = held.sorted { $0.value > $1.value }.prefix(1000).map { ($0.key, $0.value) }
        guard let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: kept)) else { return }
        UserDefaults.standard.set(data, forKey: finishedKey(profile: profileIndex))
    }

    /// The episode a show carries on with, from whichever was watched last:
    /// that one if it was left part-way, the one after it if it was finished.
    /// Nil when nothing was watched, or when no later episode is out.
    static func upNext(type: String, seasons: [(season: Int, episodes: [MetaVideo])]) -> (episode: MetaVideo, isResume: Bool)? {
        let episodes = seasons.flatMap(\.episodes)
        let byKey = Dictionary(episodes.map { ("\(type)|\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })

        let partial = inProgress().lazy.compactMap { row in byKey[row.key].map { ($0, row.entry.updated) } }.first
        let done = finished().filter { byKey[$0.key] != nil }.max { $0.value < $1.value }

        if let partial, partial.1 >= (done?.value ?? .distantPast) { return (partial.0, true) }
        guard let done, let last = byKey[done.key] else { return nil }

        // Specials sit outside the story, so a season never runs on into them.
        let order = (last.season ?? 0) == 0
            ? episodes.filter { ($0.season ?? 0) == 0 }
            : seasons.filter { $0.season > 0 }.sorted { $0.season < $1.season }.flatMap(\.episodes)
        guard let index = order.firstIndex(where: { $0.id == last.id }), index + 1 < order.count else { return nil }
        let next = order[index + 1]
        guard !next.isUpcoming else { return nil }
        return (next, position(for: "\(type)|\(next.id)") != nil)
    }

    private static func all() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key(profile: profileIndex)),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func save(_ entries: [String: Entry]) {
        // Positions are cheap but unbounded otherwise; the oldest are dropped
        // once the list gets long.
        var trimmed = entries
        if trimmed.count > 200 {
            let oldest = trimmed.sorted { $0.value.updated < $1.value.updated }
                .prefix(trimmed.count - 200)
                .map(\.key)
            for key in oldest { trimmed.removeValue(forKey: key) }
        }
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        UserDefaults.standard.set(data, forKey: key(profile: profileIndex))
    }
}
