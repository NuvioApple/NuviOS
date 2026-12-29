import SwiftUI

/// How likely a source is to start, as a percentage.
///
/// Each kind of source begins with a cautious starting estimate, which is
/// then corrected by what really happened on this device: every source that
/// started, or didn't, counts. So the number is an estimate at first and
/// becomes a track record with use.
@MainActor
final class LoadChance {
    static let shared = LoadChance()

    enum Kind: String {
        /// Already held by the debrid host.
        case ready
        /// A direct link that answered its test.
        case answered
        /// A direct link nobody has been able to test.
        case untested
        case refused
        case seeds100, seeds20, seeds5, seedsFew, seedsUnknown

        var startingEstimate: Double {
            switch self {
            case .ready: 0.95
            case .answered: 0.9
            case .untested: 0.65
            case .refused: 0.05
            case .seeds100: 0.9
            case .seeds20: 0.75
            case .seeds5: 0.5
            case .seedsFew: 0.15
            case .seedsUnknown: 0.4
            }
        }
    }

    /// How many real results it takes to outweigh the starting estimate.
    private static let priorWeight = 8.0
    private static let storageKey = "nuvios.loadChance.results"
    private var results: [String: [Int]]
    /// The source being opened, until it is known whether it worked.
    private var opening: (url: URL, kind: Kind)?
    private var proving: Task<Void, Never>?

    private init() {
        results = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: [Int]] ?? [:]
    }

    static func kind(of stream: Stream, probe: StreamProbe? = nil) -> Kind {
        if stream.isTorrentOnly {
            guard let seeds = stream.seeders else { return .seedsUnknown }
            switch seeds {
            case 100...: return .seeds100
            case 20...: return .seeds20
            case 5...: return .seeds5
            default: return .seedsFew
            }
        }
        if case .unreachable = probe?.verdict { return .refused }
        if stream.cacheState == .ready { return .ready }
        return probe?.isReachable == true ? .answered : .untested
    }

    func percent(for kind: Kind) -> Int {
        let tally = results[kind.rawValue] ?? [0, 0]
        let started = Double(tally.first ?? 0), failed = Double(tally.last ?? 0)
        let chance = (kind.startingEstimate * Self.priorWeight + started) / (Self.priorWeight + started + failed)
        // Never a promise either way.
        return min(99, max(1, Int((chance * 100).rounded())))
    }

    func record(_ kind: Kind, started: Bool) {
        var tally = results[kind.rawValue] ?? [0, 0]
        tally[started ? 0 : 1] += 1
        // Old results fade, so a service that improves is not held to its past.
        if tally[0] + tally[1] > 60 { tally = tally.map { $0 / 2 } }
        results[kind.rawValue] = tally
        UserDefaults.standard.set(results, forKey: Self.storageKey)
        print("[chance] \(kind.rawValue) \(started ? "started" : "failed"), now \(percent(for: kind))%")
    }

    // MARK: The player's side

    func begin(url: URL, kind: Kind) {
        proving?.cancel()
        proving = nil
        opening = (url, kind)
    }

    func percent(opening url: URL?) -> Int? {
        guard let opening, opening.url == url else { return nil }
        return percent(for: opening.kind)
    }

    /// A picture appeared. It counts once it has lasted, because a host's
    /// "not ready yet" clip also opens and plays, for a few seconds.
    func pictureStarted(url: URL?) {
        guard let opening, opening.url == url, proving == nil else { return }
        proving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, let current = self.opening, current.url == url else { return }
            self.record(current.kind, started: true)
            self.opening = nil
            self.proving = nil
        }
    }

    func sourceFailed(url: URL?) {
        guard let opening, opening.url == url else { return }
        proving?.cancel()
        proving = nil
        record(opening.kind, started: false)
        self.opening = nil
    }

    /// The viewer left before there was a result; that says nothing.
    func abandon() {
        proving?.cancel()
        proving = nil
        opening = nil
    }
}

enum LoadingStatus {
    /// Reads "Buffering 34% · 12 peers" or "downloading 34%" as 0.34.
    nonisolated static func fraction(in status: String?) -> Double? {
        guard let status, let range = status.range(of: #"\d+(?=%)"#, options: .regularExpression),
              let percent = Double(status[range]) else { return nil }
        return percent / 100
    }
}
