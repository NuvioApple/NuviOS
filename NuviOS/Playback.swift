import SwiftUI
import Combine

// MARK: - Which addons answer

/// The user's addon list, kept where any screen can reach it.
///
/// `HomeViewModel` resolves the same list for its rows, but a detail page
/// pushed from search or the library has no view model to ask, and every
/// installed addon — not just the one a poster came from — gets a say in what
/// a title can be played from.
@MainActor
final class AddonScope: ObservableObject {
    @Published private(set) var baseURLs: [String] = AddonDirectory.defaultAddonURLs

    private var loadedProfileID: Int?

    /// Reloads only when the effective profile changed; profiles can share a
    /// list, so this compares `effectiveAddonProfileID` rather than the index.
    func refresh(session: AppSession, profile: Profile, force: Bool = false) async {
        guard force || loadedProfileID != profile.effectiveAddonProfileID else { return }
        loadedProfileID = profile.effectiveAddonProfileID

        guard case .signedIn(let userID, _) = session.state,
              let configuration = session.configuration,
              let token = await session.validAccessToken()
        else {
            baseURLs = AddonDirectory.defaultAddonURLs
            return
        }

        do {
            baseURLs = try await AddonDirectory.addons(
                configuration: configuration,
                userID: userID,
                accessToken: token,
                profileID: profile.effectiveAddonProfileID
            )
        } catch {
            baseURLs = AddonDirectory.defaultAddonURLs
        }
    }
}

// MARK: - What is being played

/// Everything the player needs to open one thing: the address, and enough
/// naming for the transport bar and the now-playing card.
/// A source to fall back to, in the order the audition ranked them.
struct PlaybackAlternate: Equatable {
    let url: URL
    var headers: [String: String] = [:]
}

/// Enough to recognise one source again in a freshly fetched list.
///
/// Deliberately not the address: the address is the part that goes stale, and
/// a re-request exists precisely to replace it. What stays put across a
/// re-request is which addon answered and how the result described itself.
struct StreamFingerprint: Equatable, Sendable {
    var addonName: String
    var name: String?
    var title: String?
    var filename: String?

    init(_ stream: Stream) {
        addonName = stream.addonName
        name = stream.name
        title = stream.title
        filename = stream.behaviorHints.filename
    }

    /// The filename is the strongest signal — it names the actual release —
    /// but plenty of addons omit it, so the addon's own labelling stands in.
    func matches(_ stream: Stream) -> Bool {
        if let filename, let theirs = stream.behaviorHints.filename, !filename.isEmpty {
            return filename == theirs
        }
        return stream.addonName == addonName && stream.name == name && stream.title == title
    }
}

/// How to ask the addons for this title again.
///
/// Signed links are minted on request and die on their own schedule, so the
/// only real cure for an expired one is a new one. Carrying this into the
/// player is what lets it re-request without sending the viewer back to a list
/// to do by hand what the app can do for itself.
struct StreamRefresh: Equatable, Sendable {
    /// `movie` or `series`, as the addon protocol spells it.
    let type: String
    /// The meta id for a movie, the `series:season:episode` video id for an
    /// episode — the same id the picker asked with.
    let id: String
    let addonURLs: [String]
    /// The source that was playing, so the fresh list can be re-sorted to put
    /// the viewer's own choice back on top.
    let chosen: StreamFingerprint
    /// The debrid instructions for the source that was playing, when it had
    /// them. This is the direct line: rather than hoping the addon hands back
    /// a newer address than last time, the service is asked to mint one.
    var resolve: StreamClientResolve?
    var season: Int?
    var episode: Int?

    /// Mints a new address for the source that was playing, without going near
    /// an addon. Nil when this source isn't one the client can resolve.
    func reResolve() async -> PlaybackAlternate? {
        guard let resolve else { return nil }
        guard case .resolved(let url, _) = await DebridResolver.resolve(
            resolve,
            season: season,
            episode: episode
        ) else { return nil }
        return PlaybackAlternate(url: url)
    }

    /// Re-asks every addon and returns playable addresses, the viewer's source
    /// first when it is still on offer.
    func freshSources() async -> [PlaybackAlternate] {
        let streams = await StreamLoader.fetch(type: type, id: id, from: addonURLs)
        let playable = streams.filter(\.isPlayable)
        let mine = playable.filter { chosen.matches($0) }
        let rest = playable.filter { !chosen.matches($0) }
        return (mine + rest).compactMap { stream in
            guard let url = stream.playbackURL else { return nil }
            return PlaybackAlternate(url: url, headers: stream.behaviorHints.requestHeaders)
        }
    }
}

struct PlaybackRequest: Identifiable, Equatable {
    let url: URL
    let title: String
    let subtitle: String?
    /// Headers the source requires — `behaviorHints.proxyHeaders.request`.
    /// A link that needs a Referer answers 403 without them.
    var headers: [String: String] = [:]
    /// Identifies the title, not the stream, so a resume point survives
    /// picking a different source for the same episode next time.
    var resumeKey: String = ""
    /// The viewer chose Restart: open at zero whatever resume point is stored.
    var startsFromBeginning = false
    /// The runners-up, best first. A source that fails — on opening or an hour
    /// in — is replaced from here without the viewer being sent back to a list,
    /// which is the difference between a title that keeps playing and one that
    /// stops on an error the viewer has to answer.
    var alternates: [PlaybackAlternate] = []
    /// How to ask for this title again. A queue of alternates only helps while
    /// one of them is still alive; when a list has sat long enough for the
    /// chosen link to expire, its neighbours are usually just as stale, and
    /// re-requesting is the only thing that produces a live address.
    var refresh: StreamRefresh?
    /// When this address was minted by a client-side resolve, if it was. An
    /// address seconds old cannot have expired, so the player skips its
    /// pre-open link check and saves the viewer that round trip.
    var mintedAt: Date?
    /// A movie the viewer chose to watch, which is what earns a pre-roll.
    var isFeature = false
    /// The title's genres, so the trailer reel can match them.
    var genres: [String] = []

    /// Identity is the *first* source only. Failing over swaps the address
    /// inside the player; if it changed this id, the full-screen cover would be
    /// torn down and rebuilt, which is exactly the interruption being avoided.
    var id: String { url.absoluteString }
}

#if os(macOS)

/// The window-level home of the Mac player.
///
/// On iOS and tvOS a stream opens in a full-screen cover, which the system
/// draws over everything. macOS has no such presentation, and a sheet is the
/// wrong shape for video: it sizes itself to its content, it hangs off the
/// window rather than filling it, and it cannot be taken full screen — which
/// is how the Mac player ended up a small letterboxed panel over the library.
///
/// So the Mac player is drawn at the root of the window instead, over the
/// sidebar and all, and this carries the request from the detail screen up to
/// there. Closing it clears the detail screen's own state too, so the two
/// never disagree about whether something is playing.
@MainActor
final class PlayerPresenter: ObservableObject {
    static let shared = PlayerPresenter()

    @Published private(set) var request: PlaybackRequest?

    private var dismissal: (() -> Void)?

    private init() {}

    func present(_ request: PlaybackRequest, onClose: @escaping () -> Void) {
        self.request = request
        dismissal = onClose
    }

    func close() {
        request = nil
        dismissal?()
        dismissal = nil
    }
}

#endif

#if os(macOS)
/// Hands a chosen stream up to the window's player, and gets the picker out of
/// the way.
///
/// The picker is a sheet, and a sheet is drawn by the window *over* everything
/// inside it — the root player included. Handing the stream over is the end of
/// the picker's job, so it closes on the way.
private struct MacPlayerHandoff: ViewModifier {
    @Binding var item: PlaybackRequest?
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.onChange(of: item) { _, new in
            guard let new else { return }
            PlayerPresenter.shared.present(new) { item = nil }
            dismiss()
        }
    }
}
#endif

extension View {
    /// Presents a stream: a full-screen cover on iOS and tvOS, the
    /// window-level Mac player above.
    @ViewBuilder
    func platformPlayerCover(item: Binding<PlaybackRequest?>) -> some View {
        #if os(macOS)
        modifier(MacPlayerHandoff(item: item))
        #else
        fullScreenCover(item: item) { request in
            PreRollPlayer(request: request)
        }
        #endif
    }
}

/// A debrid link the viewer has been asked about.
private struct UnverifiedChoice: Identifiable {
    let id = UUID()
    let stream: Stream
    let download: Bool
}

// MARK: - Finding streams

/// Fans a `stream` request out across every installed addon and collects what
/// comes back, in the user's addon order.
@MainActor
final class StreamLoader: ObservableObject {
    enum State: Equatable {
        case idle
        case loading
        case loaded([Stream])
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// Addons that errored or had nothing, so a missing source can be told from a quiet one.
    @Published private(set) var notes: [String] = []

    private var inFlight: Task<Void, Never>?

    /// `id` is the meta id for a movie and the `series:season:episode` video
    /// id for an episode.
    func load(type: String, id: String, from baseURLs: [String]) {
        inFlight?.cancel()
        state = .loading

        inFlight = Task { [weak self] in
            let (ordered, failures) = await Self.fetchReport(type: type, id: id, from: baseURLs)

            guard !Task.isCancelled else { return }

            self?.notes = failures
            if !ordered.isEmpty {
                self?.state = .loaded(ordered)
            } else if failures.isEmpty {
                self?.state = .failed("No streams for this title. Add a streaming addon and try again.")
            } else {
                // The addons didn't say "nothing" — they errored. Say so.
                self?.state = .failed("Couldn't get streams: " + failures.joined(separator: "; ") + ". Try again.")
            }
        }
    }

    func cancel() {
        inFlight?.cancel()
        inFlight = nil
        state = .idle
    }

    /// Asks every addon and returns what came back, deduplicated and in the
    /// user's own addon order.
    ///
    /// Split out of `load` because the player needs the same fan-out on its
    /// own account: when a link dies of old age, the way to get a live one is
    /// to ask the addons again, exactly as the picker first did.
    nonisolated static func fetch(type: String, id: String, from baseURLs: [String]) async -> [Stream] {
        await fetchReport(type: type, id: id, from: baseURLs).streams
    }

    /// Like `fetch`, but also names each addon that errored (timeout, HTTP
    /// failure, bad JSON) so an error isn't shown as "no streams".
    nonisolated static func fetchReport(type: String, id: String, from accountURLs: [String]) async -> (streams: [Stream], failures: [String]) {
        // Torrentio is always asked as well, with no key: it only names
        // torrents, which NuviOS then checks against Torbox (read-only) or
        // streams peer-to-peer. It goes last so the viewer's own addons lead.
        var baseURLs = accountURLs
        if !baseURLs.contains(where: { $0.contains("torrentio.strem.fun") }) {
            baseURLs.append("https://torrentio.strem.fun")
        }
        let client = AddonClient()
        let failureBox = FailureBox()
        // Every addon is asked at once; the results are put back in the
        // user's own addon order so their preferred source leads.
        let answers: [Int: [Stream]] = await withTaskGroup(of: (Int, [Stream]).self) { group in
            for (index, baseURL) in baseURLs.enumerated() {
                group.addTask {
                    let streams: [Stream]
                    do {
                        streams = try await client.streams(baseURL: baseURL, type: type, id: id)
                    } catch {
                        if Task.isCancelled { return (index, []) }
                        let host = URL(string: baseURL)?.host ?? baseURL
                        await failureBox.add("\(host): \(error.localizedDescription)")
                        return (index, [])
                    }
                    guard !streams.isEmpty else {
                        let host = URL(string: baseURL)?.host ?? baseURL
                        await failureBox.add("\(host): nothing for this title")
                        return (index, [])
                    }
                    let name = (try? await client.manifest(baseURL: baseURL))?.name ?? ""
                    return (index, streams.map { var copy = $0; copy.addonName = name; return copy })
                }
            }
            // Don't let one slow addon hold the list: once something has
            // answered, the rest get three more seconds and are then dropped.
            // A hard ceiling covers the case where nothing answers at all.
            group.addTask {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                return (-1, [])
            }
            var collected: [Int: [Stream]] = [:]
            var graceStarted = false
            for await (index, streams) in group {
                if index == -1 { group.cancelAll(); break }
                collected[index] = streams
                // Only an answer from the viewer's own addons starts the clock;
                // the built-in Torrentio is quick but only has bare torrents.
                if !streams.isEmpty, index < accountURLs.count, !graceStarted {
                    graceStarted = true
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        return (-1, [])
                    }
                }
            }
            return collected
        }

        var seen = Set<String>()
        let ordered = baseURLs.indices
            .flatMap { answers[$0] ?? [] }
            .filter { seen.insert($0.id).inserted }
            // Anything AVPlayer can open comes first; the rest stay
            // visible so a torrent-only answer isn't silently dropped.
            .sorted { $0.isPlayable && !$1.isPlayable }
        // Nothing playable and no torrent from any addon: only then is Torbox's
        // own index asked (see `TorboxResolver.search` for how lightly).
        if hashes0(ordered).isEmpty,
           !ordered.contains(where: { $0.directURL != nil || $0.clientResolve?.isResolvable == true }) {
            let found = await TorboxResolver.search(type: type, id: id)
            print("[streams] \(type) \(id): addons had no torrent; torbox search gave \(found.count) cached")
            if !found.isEmpty { return (found, await failureBox.items) }
        }
        // Like Nuvio: ask Torbox about every torrent in one go. The ones it
        // already holds become instant, resolvable rows; if there are any,
        // the uncached ones are left out of the list altogether.
        var result = ordered
        let hashes = ordered.filter(\.isTorrentOnly).compactMap { $0.infoHash?.trimmed }.filter { !$0.isEmpty }
        let cachedAnswer = hashes.isEmpty ? nil : await TorboxResolver.cachedHashes(hashes)
        print("[streams] \(type) \(id): \(ordered.count) streams, \(hashes.count) torrents, torbox cached: \(cachedAnswer.map { String($0.count) } ?? "no answer")")
        if !hashes.isEmpty, let cached = cachedAnswer {
            result = result.map { stream in
                guard stream.isTorrentOnly, let hash = stream.infoHash?.trimmed.lowercased(), cached.contains(hash) else { return stream }
                var instant = stream
                var resolve = StreamClientResolve()
                resolve.type = "debrid"
                resolve.service = "torbox"
                resolve.infoHash = hash
                resolve.fileIdx = stream.fileIdx
                resolve.isCached = true
                instant.clientResolve = resolve
                return instant
            }
            if result.contains(where: { $0.clientResolve?.isResolvable == true && $0.url == nil }) {
                result.removeAll { $0.isTorrentOnly }
            }
        }
        return (result, await failureBox.items)
    }

    nonisolated private static func hashes0(_ streams: [Stream]) -> [String] {
        streams.filter(\.isTorrentOnly).compactMap { $0.infoHash?.trimmed }.filter { !$0.isEmpty }
    }

    private actor FailureBox {
        private(set) var items: [String] = []
        func add(_ item: String) { items.append(item) }
    }
}

// MARK: - The player

// MARK: - Picking a stream

/// The sheet that stands between Play and the player: which episode, then
/// which source. A movie skips straight to the source list.
struct StreamPicker: View {
    let selection: MetaSelection
    let detail: MetaDetail?
    /// Preselected when the caller already knows the episode.
    var video: MetaVideo?
    /// Set by Restart: the film opens at zero rather than the resume point.
    var startsFromBeginning = false

    @EnvironmentObject private var addons: AddonScope
    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss

    @StateObject private var loader = StreamLoader()
    @StateObject private var auto = StreamAutoSelector()
    @State private var playback: PlaybackRequest?
    /// One audition per episode: coming back from the player shouldn't launch
    /// the same stream again.
    @State private var auditioned = false
    @State private var chosenVideo: MetaVideo?
    @State private var chosenSeason: Int?
    @State private var externalError: String?
    /// An uncached Torbox source waiting on the viewer's yes.
    @State private var pendingQueue: Stream?
    @State private var queueNotice: String?
    /// A debrid link that isn't known to be cached, waiting on the viewer's yes.
    @State private var pendingUnverified: UnverifiedChoice?
    /// True while a debrid service is being asked for a download link, which
    /// is a few seconds of network before the player can open.
    @State private var resolving = false
    /// What the P2P connection is doing, while it is connecting.
    @State private var torrentStatus: String?
    @State private var torrentStream: Stream?
    @State private var triedTorrents: Set<String> = []
    @State private var autoTorrent = false
    @State private var torboxFallback: StreamClientResolve?
    @State private var torboxRescue: Task<Void, Never>?
    @State private var torboxNote: String?
    @State private var torrentTask: Task<Void, Never>?
    /// The stream is chosen; the first trailer is still downloading.
    @State private var readyingTrailers = false
    /// The source list is only shown when the viewer asks for it — or when
    /// the automatic choice has nothing to offer. Otherwise the app picks.
    @State private var manual = false

    private var item: MetaItem { selection.item }
    private var isSeries: Bool { !(detail?.seasons.isEmpty ?? true) }

    /// The episode whose streams are on screen, if any.
    private var activeVideo: MetaVideo? { video ?? chosenVideo }

    private var streamID: String? {
        if isSeries { return activeVideo?.id }
        return item.id
    }

    private var title: String { detail?.name ?? item.name }

    /// The episode, or the movie — deliberately not the stream, so switching
    /// source next time still resumes where the last one stopped.
    private var resumeKey: String {
        "\(item.type)|\(activeVideo?.id ?? item.id)"
    }

    private var subtitle: String? {
        guard let activeVideo else { return nil }
        return [activeVideo.code, activeVideo.title?.trimmed.nilWhenEmpty]
            .compactMap { $0 }
            .joined(separator: " · ")
            .nilWhenEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if isSeries, activeVideo == nil {
                    episodeList
                } else {
                    streamList
                }
            }
            .background(palette.background.ignoresSafeArea())
            // While a torrent is starting, the overlay's buttons must be the
            // only thing focus can reach (on tvOS the list behind kept it).
            .disabled(torrentStatus != nil)
            #if os(tvOS)
            // The remote's Back leaves; a title and a Close only crowd the panel.
            .navigationTitle(isSeries && activeVideo == nil ? "Episodes" : "")
            #else
            .navigationTitle(isSeries && activeVideo == nil ? "Episodes" : "Play")
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if !os(tvOS)
            .toolbar {
                // `.cancellationAction` is the leading Close on iOS and, on the
                // Mac, a button that Escape also triggers.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            #endif
        }
        .preferredColorScheme(.dark)
        .overlay {
            if resolving || torrentStatus != nil || (readyingTrailers && manual) {
                VStack(spacing: 14) {
                    ProgressView()
                    Text(torrentStatus ?? (readyingTrailers ? "Getting trailers ready…" : "Getting the download link…"))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                    if torrentStatus != nil, let torboxNote {
                        Text("Torbox: \(torboxNote)")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    if torrentStatus != nil {
                        Button("Cancel") {
                            torrentTask?.cancel()
                            torboxRescue?.cancel()
                            torrentStatus = nil
                        }
                    }
                }
                #if os(tvOS)
                .focusSection()
                #endif
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Over the automatic picker's own panel a see-through backdrop
                // lets its title and status print through the text on top.
                .background { if manual { Color.black.opacity(0.6) } else { palette.background } }
                .ignoresSafeArea()
            }
        }
        .task(id: streamID) {
            guard let streamID else { return }
            auto.cancel()
            auditioned = false
            loader.load(type: item.type, id: streamID, from: addons.baseURLs)
            // The trailer reel is found while the sources are being tested,
            // so it's ready the moment one wins.
            if item.type == "movie", PreRollSettings.shared.isActive {
                PreRollPrefetch.shared.start(resumeKey: resumeKey, title: title, genres: item.genres,
                                              fromBeginning: startsFromBeginning)
            }
        }
        .onChange(of: loader.state) { _, state in
            // The audition can only start once the candidates are in.
            guard case .loaded(let streams) = state, !auditioned else { return }
            auditioned = true
            // Nothing but torrents: take the one with the most peers.
            if !streams.contains(where: { $0.isPlayable && !$0.isTorrentOnly }) {
                playBestTorrent(from: streams)
                return
            }
            auto.start(streams: streams) { winner in
                // Anything the viewer does in the meantime cancels the job, so
                // reaching here means they left the choice to the app.
                print("[auto] winner seeds \(winner.seeders.map(String.init) ?? "?") \(winner.advertisedQuality.label) torrent \(winner.isTorrentOnly) \(winner.headline.prefix(60))")
                play(winner)
            }
        }
        .onDisappear { auto.cancel(); torboxRescue?.cancel() }
        .onChange(of: auto.status) { _, status in
            // Every direct source was refused: fall back to the best torrent.
            guard status == .noneUsable, case .loaded(let streams) = loader.state else { return }
            playBestTorrent(from: streams)
        }
        .onChange(of: playback) { old, new in
            // Backing out of the player leaves the title altogether; only
            // "Back to sources" on a failed stream lands on the list.
            guard old != nil, new == nil else { return }
            if PlayerExit.wantsSources {
                PlayerExit.wantsSources = false
                manual = true
            } else {
                dismiss()
            }
        }
        .onChange(of: externalError) { _, error in
            // The automatic pick couldn't open; the list is the way forward.
            if error != nil { manual = true }
        }
        .platformPlayerCover(item: $playback)
        .onChange(of: playback) { _, new in
            // The torrent is only kept while it is being watched.
            if new == nil { TorrentPlayback.shared.stop() }
        }
        .confirmationDialog(
            "Add to Torbox?",
            isPresented: Binding(get: { pendingQueue != nil }, set: { if !$0 { pendingQueue = nil } }),
            titleVisibility: .visible,
            presenting: pendingQueue
        ) { stream in
            Button("Add to my Torbox") {
                guard let resolve = stream.clientResolve else { return }
                Task {
                    switch await TorboxResolver.queue(resolve) {
                    case .queued:
                        queueNotice = "Added to your Torbox account. Once it finishes downloading it will show as cached — come back and pick it again."
                    case .missingKey:
                        externalError = "Torbox isn't set up on this account."
                    case .failed:
                        externalError = "Torbox didn't accept that download. Try again or pick another source."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This source isn't cached, so Torbox would download it to your account. It will appear in your Torbox transfer history, and you're responsible for what you add under Torbox's terms.")
        }
        .confirmationDialog(
            "Get it with Torbox?",
            isPresented: Binding(get: { torboxFallback != nil }, set: { if !$0 { torboxFallback = nil } }),
            titleVisibility: .visible,
            presenting: torboxFallback
        ) { resolve in
            Button("Download to my Torbox") {
                Task {
                    switch await TorboxResolver.queue(resolve) {
                    case .queued:
                        queueNotice = "Added to your Torbox account. Once it finishes downloading it will show as cached — come back and pick it again."
                    case .missingKey:
                        externalError = "Torbox isn't set up on this account."
                    case .failed:
                        externalError = "Torbox didn't accept that download. Try again or pick another source."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Torbox will download this torrent to your account and appear in your transfer history; you're responsible for what you add under Torbox's terms. When it finishes, pick the source again and it will play from Torbox.")
        }
        .confirmationDialog(
            "Open this source?",
            isPresented: Binding(get: { pendingUnverified != nil }, set: { if !$0 { pendingUnverified = nil } }),
            titleVisibility: .visible,
            presenting: pendingUnverified
        ) { choice in
            Button(choice.download ? "Download anyway" : "Play anyway") {
                #if os(macOS)
                if choice.download { download(choice.stream, force: true); return }
                #endif
                play(choice.stream, force: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This debrid source isn't marked as cached. Opening it can make your debrid service start downloading it to your account, which shows in your transfer history, and you're responsible for what you add.")
        }
        .alert("Download started", isPresented: Binding(get: { queueNotice != nil }, set: { if !$0 { queueNotice = nil } })) {
            Button("OK") { queueNotice = nil }
        } message: {
            Text(queueNotice ?? "")
        }
        .alert(
            "Couldn't open that stream",
            isPresented: Binding(
                get: { externalError != nil },
                set: { if !$0 { externalError = nil } }
            ),
            presenting: externalError
        ) { _ in
            Button("OK") { externalError = nil }
        } message: { message in
            Text(message)
        }
    }

    // MARK: Episodes

    private var episodeList: some View {
        let seasons = detail?.seasons ?? []
        let active = chosenSeason ?? seasons.first?.season
        let episodes = seasons.first { $0.season == active }?.episodes ?? []

        return VStack(spacing: 0) {
            if seasons.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(seasons, id: \.season) { season in
                            Button {
                                chosenSeason = season.season
                            } label: {
                                Text(season.season == 0 ? "Specials" : "Season \(season.season)")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            .background {
                                Capsule().fill(
                                    season.season == active
                                        ? palette.accent.opacity(0.85)
                                        : Color.white.opacity(0.10)
                                )
                            }
                            .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }

            List(episodes) { episode in
                Button {
                    chosenVideo = episode
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text([episode.code, episode.title?.trimmed.nilWhenEmpty]
                            .compactMap { $0 }
                            .joined(separator: "  ·  "))
                            .font(.headline)
                            .foregroundStyle(.white)

                        if let overview = episode.overview?.trimmed.nilWhenEmpty {
                            Text(overview)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .listRowBackground(Color.white.opacity(0.05))
            }
            .hidingListBackground()
        }
    }

    // MARK: Sources

    @ViewBuilder
    private var streamList: some View {
        switch loader.state {
        case .idle, .loading:
            VStack(spacing: 14) {
                ProgressView()
                Text("Looking for streams…")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .font(.largeTitle)
                    .foregroundStyle(.white.opacity(0.4))
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loaded(let streams):
            if !manual, auto.status != .noneUsable {
                autoPanel
            } else {
                sourceList(streams)
            }
        }
    }

    /// What stands in for the list while the app chooses: one quiet panel
    /// with a single way out, to the list, for the viewer who wants to pick.
    private var autoPanel: some View {
        VStack(spacing: 22) {
            ProgressView()
                .controlSize(.large)
            VStack(spacing: 8) {
                Text(title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                if let subtitle {
                    Text(subtitle)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            Text(autoStatusText)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .contentTransition(.opacity)
            Button {
                auto.cancel()
                manual = true
            } label: {
                #if os(tvOS)
                Text("Choose stream manually")
                #else
                Label("Choose stream manually", systemImage: "list.bullet")
                #endif
            }
            #if os(tvOS)
            .buttonStyle(NuvioButtonStyle(kind: .glass, icon: "list.bullet", compact: true))
            #else
            .buttonStyle(.glass)
            #endif
            .padding(.top, 10)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var autoStatusText: String {
        if readyingTrailers { return "Getting trailers ready…" }
        return switch auto.status {
        case .idle: "Finding the best stream…"
        case .reaching(let done, let total): "Testing sources… \(done) of \(total)"
        case .measuring: "Checking speed…"
        case .chose(let stream): "Starting \(stream.name ?? "stream")…"
        case .cancelled, .noneUsable: "Finding the best stream…"
        }
    }

    @ViewBuilder
    private func sourceList(_ streams: [Stream]) -> some View {
            List {
                if auto.showsBanner {
                    Section { autoBanner }
                        .listRowBackground(Color.white.opacity(0.05))
                }

                if let subtitle {
                    Section {
                        Text(subtitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .listRowBackground(Color.clear)
                }

                #if os(macOS)
                DownloadsSection()
                #endif

                // The same file listed once per tracker or per cache is one
                // source as far as anyone reading the list is concerned.
                ForEach(addonGroups(StreamAutoSelector.deduplicated(streams)), id: \.name) { group in
                    Section {
                        ForEach(group.streams) { stream in
                            StreamRow(
                                stream: stream,
                                probe: auto.probe(for: stream),
                                isChoice: isAutoChoice(stream)
                            ) { play(stream) }
                                .listRowBackground(Color.white.opacity(0.05))
                                #if os(macOS)
                                .contextMenu {
                                    if stream.isTorbox {
                                        Button("Download", systemImage: "arrow.down.circle") { download(stream) }
                                    }
                                }
                                #endif
                        }
                    } header: {
                        Text(group.name)
                    }
                }
            }
            .hidingListBackground()
    }

    /// The list split by the addon that returned each source, in the user's
    /// addon order (the fetch already sorted them that way).
    private func addonGroups(_ streams: [Stream]) -> [(name: String, streams: [Stream])] {
        var order: [String] = []
        var buckets: [String: [Stream]] = [:]
        for stream in streams {
            let name = stream.addonName.isEmpty ? "Other" : stream.addonName
            if buckets[name] == nil { order.append(name) }
            buckets[name, default: []].append(stream)
        }
        return order.map { name in
            var group = buckets[name] ?? []
            // A torrent is only as good as its swarm: the best-seeded first.
            if group.allSatisfy(\.isTorrentOnly) {
                group = group.enumerated()
                    .sorted { ($0.element.seeders ?? -1, -$0.offset) > ($1.element.seeders ?? -1, -$1.offset) }
                    .map(\.element)
            }
            return (name: name, streams: group)
        }
    }

    /// What the audition is doing, in one row at the top of the list.
    @ViewBuilder
    private var autoBanner: some View {
        switch auto.status {
        case .idle, .cancelled, .chose:
            EmptyView()
        case .reaching(let done, let total):
            autoBannerBody("Testing sources… \(done) of \(total)")
        case .measuring(let name):
            autoBannerBody("Measuring speed — \(name)")
        case .noneUsable:
            Label(
                "Every source here was refused by its host. Pick one to try anyway.",
                systemImage: "exclamationmark.triangle"
            )
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.65))
        }
    }

    private func autoBannerBody(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("The best one plays on its own.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 0)
            Button("Choose myself") { auto.cancel(); manual = true }
                .font(.caption.weight(.semibold))
        }
    }

    private func isAutoChoice(_ stream: Stream) -> Bool {
        if case .chose(let winner) = auto.status { return winner.id == stream.id }
        return false
    }

    /// The fallback queue handed to the player, best first.
    ///
    /// The audition's ranking is used when it produced one, since those sources
    /// are known to answer. A source picked by hand before the audition
    /// finished falls back on the list's own order instead, which is still
    /// better than having nowhere to go.
    private func alternates(excluding chosen: Stream) -> [PlaybackAlternate] {
        var ordered = auto.ranking
        if ordered.isEmpty, case .loaded(let streams) = loader.state {
            ordered = streams.filter(\.isPlayable)
        }
        return ordered
            .filter { $0.id != chosen.id && $0.isSafeToStart }
            .compactMap { stream in
                guard let url = stream.playbackURL else { return nil }
                return PlaybackAlternate(url: url, headers: stream.behaviorHints.requestHeaders)
            }
    }

    /// The addon gave instructions instead of an address, so the download is
    /// asked for now — at the moment of playing, which is the only moment that
    /// produces a link with its full life ahead of it.
    private func resolveThenPlay(_ stream: Stream, using override: StreamClientResolve? = nil) {
        guard let resolve = override ?? stream.clientResolve else { return }
        resolving = true
        Task {
            let result = await DebridResolver.resolve(
                resolve,
                season: activeVideo?.season ?? resolve.season,
                episode: activeVideo?.episode ?? resolve.episode
            )
            resolving = false
            switch result {
            case .resolved(let url, _):
                handOff(request(for: stream, url: url, headers: [:], mintedAt: Date()))
            case .missingKey:
                externalError = "\(resolve.debridService?.displayName ?? "That service") isn't set up on this account."
            case .notCached:
                externalError = "\(resolve.debridService?.displayName ?? "That service") doesn't have this ready to stream. Try a different source."
            case .unavailable, .failed:
                externalError = "Couldn't get a download link for that source. Try a different one."
            }
        }
    }

    private func request(
        for stream: Stream,
        url: URL,
        headers: [String: String],
        mintedAt: Date? = nil
    ) -> PlaybackRequest {
        PlaybackRequest(
            url: url,
            title: title,
            subtitle: subtitle,
            headers: headers,
            resumeKey: resumeKey,
            startsFromBeginning: startsFromBeginning,
            alternates: alternates(excluding: stream),
            refresh: streamID.map { id in
                StreamRefresh(
                    type: item.type,
                    id: id,
                    addonURLs: addons.baseURLs,
                    chosen: StreamFingerprint(stream),
                    resolve: stream.clientResolve,
                    season: activeVideo?.season,
                    episode: activeVideo?.episode
                )
            },
            mintedAt: mintedAt,
            isFeature: item.type == "movie",
            genres: item.genres
        )
    }

    /// Opens the player, but only once the first trailer of the reel is on
    /// disk: it downloads alongside the source testing, and the loading screen
    /// waits for it so the tape never buffers.
    private func handOff(_ next: PlaybackRequest) {
        Task { @MainActor in
            readyingTrailers = true
            await PreRollPrefetch.shared.firstClipReady(for: next)
            readyingTrailers = false
            playback = next
        }
    }

    #if os(macOS)
    /// Saves a source to Downloads/NuviOS. Cached debrid sources are asked for
    /// a fresh link first; an uncached Torbox one goes through the same
    /// confirmation as playing it. Nothing is downloaded without a tap.
    private func download(_ stream: Stream, force: Bool = false) {
        auto.cancel()

        guard stream.isSafeToStart || force else {
            if let resolve = stream.clientResolve, resolve.canQueueUncached {
                pendingQueue = stream
            } else if stream.playbackURL != nil, stream.isTorbox {
                pendingUnverified = UnverifiedChoice(stream: stream, download: true)
            } else {
                externalError = "This source isn't cached on your debrid service, so there's nothing to download."
            }
            return
        }

        if stream.needsResolve, let resolve = stream.clientResolve {
            resolving = true
            Task {
                let result = await DebridResolver.resolve(
                    resolve,
                    season: activeVideo?.season ?? resolve.season,
                    episode: activeVideo?.episode ?? resolve.episode
                )
                resolving = false
                switch result {
                case .resolved(let url, let filename):
                    StreamDownloader.shared.start(
                        url: url, headers: [:],
                        filename: filename ?? stream.behaviorHints.filename ?? title
                    )
                case .missingKey:
                    externalError = "\(resolve.debridService?.displayName ?? "That service") isn't set up on this account."
                case .notCached:
                    externalError = "\(resolve.debridService?.displayName ?? "That service") doesn't have this ready yet. Try a different source."
                case .unavailable, .failed:
                    externalError = "Couldn't get a download link for that source. Try a different one."
                }
            }
            return
        }

        if let url = stream.playbackURL {
            StreamDownloader.shared.start(
                url: url,
                headers: stream.behaviorHints.requestHeaders,
                filename: stream.behaviorHints.filename ?? (url.lastPathComponent.isEmpty ? title : url.lastPathComponent)
            )
        } else {
            externalError = "This source didn't give a downloadable address."
        }
    }
    #endif

    /// A torrent-only source. Torbox is used only if it already holds the
    /// torrent; otherwise NuviOS streams it peer-to-peer itself.
    private func playTorrent(_ stream: Stream) {
        guard let magnet = TorrentPlayback.magnet(for: stream) else { return }
        let season = activeVideo?.season
        let episode = activeVideo?.episode
        torrentStatus = "Checking…"
        torrentStream = stream
        torrentTask = Task {
            if let hash = stream.infoHash?.trimmed, !hash.isEmpty,
               await TorboxResolver.isCached(infoHash: hash) == true {
                var resolve = StreamClientResolve()
                resolve.type = "debrid"
                resolve.service = "torbox"
                resolve.infoHash = hash
                resolve.fileIdx = stream.fileIdx
                resolve.isCached = true
                resolve.season = season
                resolve.episode = episode
                torrentStatus = nil
                resolveThenPlay(stream, using: resolve)
                return
            }
            // Torbox joins in by itself: the torrent is added to the viewer's
            // account in the background, and playback moves over to it if the
            // peer-to-peer stream is not coming (or stalls).
            torboxRescue?.cancel()
            // Without a Torbox key there is nothing to wait for: a rescue that
            // can't start must not look like one that is working.
            let hasKey = await DebridCredentials.shared.key(for: .torbox) != nil
            let rescue = hasKey ? startTorboxRescue(stream, season: season, episode: episode) : nil
            torboxRescue = rescue
            do {
                let result = try await TorrentPlayback.shared.open(
                    magnet: magnet, fileIndex: stream.fileIdx, season: season, episode: episode
                ) { text in Task { @MainActor in if torrentStatus != nil { torrentStatus = text } } }
                torrentStatus = nil
                handOff(request(for: stream, url: result.url, headers: [:]))
            } catch is CancellationError {
                torrentStatus = nil
            } catch {
                if rescue != nil, !(rescue?.isCancelled ?? true) {
                    // Torbox is on it; the rescue plays it when it is ready.
                    torrentStatus = "Torbox is fetching it…"
                    return
                }
                torrentStatus = nil
                // Automatic pick that went nowhere: try the next best one.
                if autoTorrent, case .loaded(let all) = loader.state,
                   all.contains(where: { $0.isTorrentOnly && !triedTorrents.contains($0.id) }), triedTorrents.count < 4 {
                    playBestTorrent(from: all)
                    return
                }
                // No peers or no data: offer Torbox, with the usual confirmation.
                if let resolve = torboxResolve(for: stream) { torboxFallback = resolve }
                else { externalError = error.localizedDescription }
            }
        }
    }

    /// Adds the torrent to the viewer's Torbox account (they asked for this to
    /// happen automatically) and polls until Torbox has it, then swaps playback
    /// over if the peer-to-peer stream isn't healthy.
    private func startTorboxRescue(_ stream: Stream, season: Int?, episode: Int?) -> Task<Void, Never>? {
        guard var resolve = torboxResolve(for: stream), let hash = resolve.infoHash else { return nil }
        return Task {
            guard await DebridCredentials.shared.key(for: .torbox) != nil else { return }
            torboxNote = "adding to your account…"
            let (outcome, detail) = await TorboxResolver.queueReporting(resolve)
            guard case .queued = outcome else { torboxNote = detail; return }
            torboxNote = "added, waiting for it"
            var slowChecks = 0
            let deadline = Date().addingTimeInterval(900)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                if let progress = await TorboxResolver.progress(infoHash: hash) { torboxNote = progress }
                guard await TorboxResolver.isCached(infoHash: hash) == true else { continue }
                // A peer-to-peer stream that is playing is left alone, unless it has
                // been starved for a good while (three checks running) — then the
                // copy Torbox now holds is the better bet.
                if torrentStatus == nil, let rate = TorrentPlayback.shared.downloadRate {
                    slowChecks = rate < 250_000 ? slowChecks + 1 : 0
                    if slowChecks < 3 { continue }
                }
                torrentTask?.cancel()
                TorrentPlayback.shared.stop()
                torrentStatus = nil
                playback = nil
                try? await Task.sleep(nanoseconds: 700_000_000)
                resolve.isCached = true
                resolveThenPlay(stream, using: resolve)
                return
            }
            if torrentStatus != nil, !Task.isCancelled {
                torrentStatus = nil
                externalError = "Torbox hasn't finished fetching it yet. It will show as cached on your account when it does."
            }
        }
    }

    /// The torrent with the most peers that hasn't been tried yet.
    private func playBestTorrent(from streams: [Stream]) {
        guard !manual else { return }
        // Fast start over sharpness: 720p and 1080p are equally welcome, 480p
        // and below never are, and a 1440p/4K file only wins on a swarm several
        // times bigger — those are the ones that sit on "Starting stream".
        func startScore(_ stream: Stream) -> Double {
            let weight: Double
            switch stream.advertisedQuality {
            case .hd720, .hd1080: weight = 1
            case .unknown: weight = 0.8
            case .qhd1440, .uhd2160: weight = 0.25
            case .sd: weight = 0
            }
            return Double(stream.seeders ?? 0) * weight - stream.qualityPenalty / 10
        }
        let ranked = streams
            .filter { $0.isTorrentOnly && !triedTorrents.contains($0.id) && $0.advertisedQuality != .sd }
            .sorted { startScore($0) > startScore($1) }
        guard !ranked.isEmpty else { return }
        for s in ranked.prefix(6) {
            print("[pick] seeds \(s.seeders.map(String.init) ?? "?") \(s.advertisedQuality.label) score \(Int(startScore(s))) \(s.headline.prefix(70))")
        }
        autoTorrent = true
        torrentStatus = "Finding the best source…"
        torrentTask = Task {
            // A torrent Torbox already holds starts at once, so look for one
            // among the best-seeded before settling for peer-to-peer.
            let top = Array(ranked.prefix(8))
            var cached: Stream?
            await withTaskGroup(of: (Int, Bool).self) { group in
                for (i, s) in top.enumerated() {
                    guard let hash = s.infoHash?.trimmed, !hash.isEmpty else { continue }
                    group.addTask { (i, await TorboxResolver.isCached(infoHash: hash) == true) }
                }
                var hits: [Int] = []
                for await (i, hit) in group where hit { hits.append(i) }
                if let first = hits.min() { cached = top[first] }
            }
            guard !Task.isCancelled else { torrentStatus = nil; return }
            let next = cached ?? top[0]
            triedTorrents.insert(next.id)
            torrentStatus = nil
            playTorrent(next)
        }
    }

    /// What Torbox would be asked to fetch for a torrent-only source.
    private func torboxResolve(for stream: Stream?) -> StreamClientResolve? {
        guard let stream, let hash = stream.infoHash?.trimmed, !hash.isEmpty else { return nil }
        var resolve = StreamClientResolve()
        resolve.type = "debrid"
        resolve.service = "torbox"
        resolve.infoHash = hash
        resolve.magnetUri = TorrentPlayback.magnet(for: stream)
        resolve.fileIdx = stream.fileIdx
        resolve.season = activeVideo?.season
        resolve.episode = activeVideo?.episode
        return resolve.canQueueUncached ? resolve : nil
    }

    private func play(_ stream: Stream, force: Bool = false) {
        // A deliberate tap ends the audition, whatever it was about to decide.
        auto.cancel()
        autoTorrent = false

        if stream.isTorrentOnly {
            playTorrent(stream)
            return
        }

        // An uncached debrid link asks the host to fetch the release, which
        // lands in the viewer's own transfer history. So it is never opened
        // on NuviOS's say-so: the viewer is asked first.
        guard stream.isSafeToStart || force else {
            if let resolve = stream.clientResolve, resolve.canQueueUncached {
                pendingQueue = stream
            } else if stream.playbackURL != nil, stream.isTorbox {
                pendingUnverified = UnverifiedChoice(stream: stream, download: false)
            } else {
                externalError = stream.cacheState == .notReady
                    ? "This source isn't cached on your debrid service, and NuviOS only plays cached sources from services other than Torbox. Pick one marked ⚡ or +."
                    : "This debrid source doesn't say whether it's cached, so NuviOS won't open it in case it starts a download on your account. Pick one marked ⚡ or +."
            }
            return
        }

        if stream.needsResolve {
            resolveThenPlay(stream)
            return
        }

        if let url = stream.playbackURL {
            handOff(request(for: stream, url: url, headers: stream.behaviorHints.requestHeaders))
            return
        }

        // Torrents need a torrent client and YouTube needs its own player;
        // anything carrying a web address is handed to the system rather than
        // failing silently.
        if let external = stream.openableURL {
            #if os(iOS)
            UIApplication.shared.open(external)
            #else
            externalError = "This source opens in a browser, which the TV app can't do."
            #endif
            return
        }
        externalError = stream.infoHash == nil
            ? "This source didn't give a playable address."
            : "This is a torrent source, which this build can't play."
    }
}

/// One row in the source list. A result that can't be played is dimmed rather
/// than hidden, so a torrent-only title explains itself.
private struct StreamRow: View {
    let stream: Stream
    /// What dialling this source found, once it has been dialled.
    var probe: StreamProbe?
    var isChoice: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: glyph)
                    .font(.title2)
                    .foregroundStyle(glyphTint)

                VStack(alignment: .leading, spacing: 3) {
                    Text(stream.headline)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(stream.isPlayable ? 1 : 0.6))
                        .lineLimit(2)

                    if let detail = stream.detailLine {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                    }

                    HStack(spacing: 8) {
                        if isChoice {
                            Text("BEST")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(.green.opacity(0.25)))
                                .foregroundStyle(.green)
                        }

                        // A row that has no address yet says which service
                        // will be asked for one, so a viewer can see why it
                        // takes a moment longer to open than its neighbours.
                        if stream.needsResolve,
                           let service = stream.clientResolve?.debridService {
                            Text(service.displayName)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(.blue.opacity(0.22)))
                                .foregroundStyle(.blue)
                        }

                        if !stream.addonName.isEmpty {
                            Text(stream.addonName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.4))
                        }

                        // Naming the container on the row saves opening a
                        // stream only to be told the system can't read it.
                        if let container = stream.container {
                            Text(container)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.4))
                        }

                        // What the test found, so a dead 4K link says so on
                        // the row instead of after being opened.
                        if let summary = probe?.summary {
                            Text(summary)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(probeTint)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var glyph: String {
        guard stream.isPlayable else { return "link.circle" }
        switch probe?.verdict {
        case .reachable: return "checkmark.circle.fill"
        case .unreachable: return "xmark.circle"
        // An untested source is an ordinary source: it looks like every other
        // row you can press, because pressing it is very likely to work.
        default: return "play.circle.fill"
        }
    }

    private var glyphTint: Color {
        guard stream.isPlayable else { return .white.opacity(0.4) }
        switch probe?.verdict {
        case .reachable: return .green.opacity(0.85)
        case .unreachable: return .orange.opacity(0.7)
        default: return .white.opacity(0.9)
        }
    }

    /// Only a host's own refusal is worth colouring as a problem. "Untested"
    /// is the quietest thing on the row.
    private var probeTint: Color {
        switch probe?.verdict {
        case .reachable: .green.opacity(0.75)
        case .unreachable: .orange.opacity(0.8)
        default: .white.opacity(0.4)
        }
    }
}


private extension View {
    /// tvOS lists have no material background to hide, and the modifier that
    /// hides one isn't available there.
    @ViewBuilder
    func hidingListBackground() -> some View {
        #if os(tvOS)
        self
        #else
        scrollContentBackground(.hidden)
        #endif
    }
}

/// One opening of the source list, carrying whether Restart asked for it.
/// Handed to the sheet as its item so the choice can't arrive stale.
struct StreamOpen: Identifiable {
    let id = UUID()
    let fromStart: Bool
}

/// Set by the player's "Back to sources" so the picker shows its list instead
/// of closing with the player.
@MainActor
enum PlayerExit {
    static var wantsSources = false
}


#if os(macOS)
import AppKit

/// Progress for files being saved, shown at the top of the source list.
private struct DownloadsSection: View {
    @ObservedObject private var downloader = StreamDownloader.shared

    var body: some View {
        if !downloader.items.isEmpty {
            Section {
                ForEach(downloader.items) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            switch item.state {
                            case .running(let fraction):
                                if let fraction { ProgressView(value: fraction) } else { ProgressView().controlSize(.small) }
                            case .finished:
                                Text("Saved to Downloads/NuviOS").font(.caption).foregroundStyle(.green)
                            case .failed(let message):
                                Text(message).font(.caption).foregroundStyle(.red)
                            }
                        }
                        Spacer(minLength: 0)
                        switch item.state {
                        case .running:
                            Button("Cancel") { downloader.cancel(item) }
                        case .finished(let url):
                            Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        case .failed:
                            Button("Dismiss") { downloader.cancel(item) }
                        }
                    }
                }
            } header: {
                Text("Downloads")
            }
            .listRowBackground(Color.white.opacity(0.05))
        }
    }
}
#endif
