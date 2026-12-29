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
        // Runs after whichever branch below filled the list.
        defer {
            baseURLs = ImportedLinks.merging(into: baseURLs, profileID: profile.effectiveAddonProfileID)
        }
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
    var url: URL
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
    /// The torrents to try next, best first, when this one is a torrent that
    /// won't play. They come before `alternates`.
    var nextTorrents: [Stream] = []
    var season: Int?
    var episode: Int?
    /// How to ask for this title again. A queue of alternates only helps while
    /// one of them is still alive; when a list has sat long enough for the
    /// chosen link to expire, its neighbours are usually just as stale, and
    /// re-requesting is the only thing that produces a live address.
    var refresh: StreamRefresh?
    /// When this address was minted by a client-side resolve, if it was. An
    /// address seconds old cannot have expired, so the player skips its
    /// pre-open link check and saves the viewer that round trip.
    var mintedAt: Date?
    /// A channel from the Live page. It has no start or end worth counting,
    /// even when the stream reports a rewind window, so no timer is shown.
    var isLiveChannel = false
    /// Names the episode that follows this one, when there is one to play.
    var nextEpisode: String?
    var nextEpisodeID: String?
    /// A movie the viewer chose to watch, which is what earns a pre-roll.
    var isFeature = false
    /// The title's genres, so the trailer reel can match them.
    var genres: [String] = []
    /// Set while the stream is still being found an address. `url` is only a
    /// placeholder until this is ready.
    var opening: StreamOpening?
    /// The title's artwork, for the loading screen.
    var artwork: URL?
    var logo: URL?
    /// A film or episode, which gets the full loading screen.
    var usesCinemaLoading = false
    /// Finds the episode's intro and recap times; nil for anything else.
    var skipLookup: SkipLookup?
    /// The title page this was played from, which opens whatever is picked on
    /// the Watch Next screen. Without one, that screen isn't shown.
    var pageID: UUID?
    var addonBaseURL = ""
    /// The row the film was opened from, for when TMDB has nothing to suggest.
    var relatedTitles: [MetaItem] = []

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

    /// The source picker, drawn over the whole window like the player. A sheet
    /// would put the loading screen in a small box over the library.
    @Published private(set) var picker: AnyView?
    private var pickerDismissal: (() -> Void)?

    /// Something is drawn over the window's own content.
    var isCovering: Bool { picker != nil || request != nil }

    private init() {}

    func presentPicker(_ view: AnyView, onClose: @escaping () -> Void) {
        picker = view
        pickerDismissal = onClose
    }

    func closePicker() {
        guard picker != nil else { return }
        picker = nil
        let closed = pickerDismissal
        pickerDismissal = nil
        closed?()
    }

    func present(_ request: PlaybackRequest, onClose: @escaping () -> Void) {
        self.request = request
        dismissal = onClose
    }

    func close() {
        request?.opening?.cancel()
        TorrentPlayback.shared.stop()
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
/// Handing the stream over is the end of
/// the picker's job, so it closes on the way.
private struct MacPlayerHandoff: ViewModifier {
    @Binding var item: PlaybackRequest?

    func body(content: Content) -> some View {
        content.onChange(of: item) { _, new in
            guard let new else { return }
            PlayerPresenter.shared.present(new) { item = nil }
            PlayerPresenter.shared.closePicker()
        }
    }
}

/// Opens the source picker over the whole window.
private struct MacPickerCover<Item: Identifiable, Picker: View>: ViewModifier {
    @Binding var item: Item?
    let detail: MetaDetail?
    @ViewBuilder let picker: (Item) -> Picker

    func body(content: Content) -> some View {
        content
            .onChange(of: item.map { AnyHashable($0.id) }) { _, _ in show() }
            // The title's details can arrive after Play was pressed.
            .onChange(of: detail) { _, _ in show() }
    }

    private func show() {
        guard let item else { return }
        if PlayerPresenter.shared.picker == nil {
            // A new wait: from zero, not from where the last title ended.
            LoadingMeter.shared.restart()
            LoadingMeter.shared.isShowing = false
        }
        PlayerPresenter.shared.presentPicker(AnyView(picker(item))) { self.item = nil }
    }
}
#endif

extension View {
    /// Presents the source picker: over the window on a Mac, a sheet elsewhere.
    @ViewBuilder
    func platformPickerCover<Item: Identifiable, Picker: View>(
        item: Binding<Item?>, detail: MetaDetail?,
        @ViewBuilder picker: @escaping (Item) -> Picker
    ) -> some View {
        #if os(macOS)
        modifier(MacPickerCover(item: item, detail: detail, picker: picker))
        #else
        sheet(item: item, content: picker)
        #endif
    }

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
        // torrents, which NuviOS streams peer-to-peer. It goes last so the
        // viewer's own addons lead.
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
            .filter { !$0.isTorbox && seen.insert($0.id).inserted }
            // Anything AVPlayer can open comes first; the rest stay
            // visible so a torrent-only answer isn't silently dropped.
            .sorted { $0.isPlayable && !$1.isPlayable }
        print("[streams] \(type) \(id): \(ordered.count) streams, \(ordered.filter(\.isTorrentOnly).count) torrents")
        return (ordered, await failureBox.items)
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
    /// The page presenting this, told what was picked on Watch Next.
    var pageID: UUID?

    @EnvironmentObject private var addons: AddonScope
    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.platformCoverDismiss) private var coverDismiss

    @StateObject private var loader = StreamLoader()
    @StateObject private var auto = StreamAutoSelector()
    @State private var playback: PlaybackRequest?
    /// One audition per episode: coming back from the player shouldn't launch
    /// the same stream again.
    @State private var auditioned = false
    @State private var chosenVideo: MetaVideo?
    @State private var chosenSeason: Int?
    @State private var externalError: String?
    /// The source list is only shown when the viewer asks for it — or when
    /// the automatic choice has nothing to offer. Otherwise the app picks.
    @State private var manual = false

    private var item: MetaItem { selection.item }
    private var isSeries: Bool { !(detail?.seasons.isEmpty ?? true) }

    /// The episode whose streams are on screen, if any.
    private var activeVideo: MetaVideo? { chosenVideo ?? video }

    /// The episode after this one, in season order. Specials don't follow
    /// regular seasons, and an episode that hasn't aired isn't offered.
    private var followingVideo: MetaVideo? {
        guard let current = activeVideo else { return nil }
        let episodes = (detail?.seasons ?? []).flatMap(\.episodes)
        guard let index = episodes.firstIndex(where: { $0.id == current.id }),
              index + 1 < episodes.count else { return nil }
        let next = episodes[index + 1]
        if next.season == 0, current.season != 0 { return nil }
        return next.isUpcoming ? nil : next
    }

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
        framed {
            if isSeries, activeVideo == nil {
                episodeList
            } else {
                streamList
            }
        }
        .preferredColorScheme(.dark)
        .task(id: streamID) {
            guard let streamID else { return }
            auto.cancel()
            auditioned = false
            LoadingMeter.shared.restart()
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
            // They asked for the list while it was still loading.
            guard !manual else { return }
            // Nothing but torrents: take the one with the most peers.
            if !streams.contains(where: { $0.isPlayable && !$0.isTorrentOnly }) {
                playBestTorrent(from: streams)
                return
            }
            auto.start(streams: streams) { winner in
                // Anything the viewer does in the meantime cancels the job, so
                // reaching here means they left the choice to the app.
                print("[auto] winner seeds \(winner.seeders.map(String.init) ?? "?") \(winner.advertisedQuality.label) torrent \(winner.isTorrentOnly) \(winner.headline.prefix(60))")
                // The app's own pick, so if it fails the app picks again.
                if winner.isTorrentOnly {
                    // A torrent won over the direct links; which one is
                    // decided by seeds alone.
                    openTorrents(streams.bestSeededTorrents)
                } else {
                    play(winner)
                }
            }
        }
        .onDisappear { auto.cancel() }
        .onChange(of: auto.status) { _, status in
            // Every direct source was refused: fall back to the best torrent.
            guard status == .noneUsable, case .loaded(let streams) = loader.state else { return }
            playBestTorrent(from: streams)
        }
        .onChange(of: playback) { old, new in
            // Backing out of the player leaves the title altogether; only
            // "Back to sources" on a failed stream lands on the list.
            guard old != nil, new == nil else { return }
            if PlayerExit.wantsNext {
                PlayerExit.wantsNext = false
                // A new episode id restarts the search and the automatic pick.
                if let next = followingVideo {
                    manual = false
                    chosenSeason = next.season
                    chosenVideo = next
                } else {
                    leave()
                }
            } else if PlayerExit.wantsSources {
                PlayerExit.wantsSources = false
                manual = true
            } else {
                leave()
            }
        }
        .onChange(of: externalError) { _, error in
            // The automatic pick couldn't open; the list is the way forward.
            if error != nil { manual = true }
        }
        .platformPlayerCover(item: $playback)
        .onChange(of: playback) { old, new in
            // The torrent is only kept while it is being watched.
            if new == nil {
                old?.opening?.cancel()
                TorrentPlayback.shared.stop()
            }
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
        if isChoosing { autoPanel } else { sources }
    }

    /// The app is finding and testing sources itself, behind the loading screen.
    private var isChoosing: Bool {
        guard !manual else { return false }
        switch loader.state {
        case .idle, .loading: return true
        case .loaded: return auto.status != .noneUsable
        case .failed: return false
        }
    }

    private func leave() {
        if let coverDismiss { coverDismiss() } else { dismiss() }
    }

    /// The bar around the picker. The Mac's covers the whole window, whose own
    /// toolbar is hidden meanwhile, so it draws its title and Close itself.
    @ViewBuilder
    private func framed(@ViewBuilder _ content: () -> some View) -> some View {
        let isEpisodes = isSeries && activeVideo == nil
        #if os(macOS)
        let isLoading = !isEpisodes && isChoosing
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                if !isLoading {
                    Text(isEpisodes ? "Episodes" : "Choose a stream")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 60)
                }
                Group(content: content)
                    .frame(maxWidth: isLoading ? .infinity : 900, maxHeight: .infinity)
            }
            .padding(.top, isLoading ? 0 : WindowStrip.clearance - 14)
            Button { leave() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
            .padding(14)
            .padding(.top, WindowStrip.clearance - 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        #else
        NavigationStack {
            Group(content: content)
                .background(palette.background.ignoresSafeArea())
                #if os(tvOS)
                // The remote's Back leaves; a title and a Close only crowd the panel.
                .navigationTitle(isEpisodes ? "Episodes" : "")
                #else
                .navigationTitle(isEpisodes ? "Episodes" : "Play")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { leave() }
                    }
                }
                #endif
        }
        #endif
    }

    @ViewBuilder
    private var sources: some View {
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
            sourceList(streams)
        }
    }

    /// What stands in for the list while the app chooses: one quiet panel
    /// with a single way out, to the list, for the viewer who wants to pick.
    private var autoPanel: some View {
        CinemaLoadingScreen(
            title: title, subtitle: subtitle, artwork: artworkURL, logo: logoURL,
            buttonTitle: "Choose stream manually",
            action: {
                auto.cancel()
                manual = true
            }
        )
    }

    private var artworkURL: URL? {
        guard let art = (detail?.background ?? item.background)?.trimmed.nilWhenEmpty else { return nil }
        return AddonClient.resolve(art, relativeTo: selection.addonBaseURL)
    }

    private var logoURL: URL? {
        guard let logo = (detail?.logo ?? item.logo)?.trimmed.nilWhenEmpty else { return nil }
        return AddonClient.resolve(logo, relativeTo: selection.addonBaseURL)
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
            // A good torrent is never swapped for a poor copy: only links that
            // are as good a kind as the one being replaced.
            .filter { !chosen.isTorrentOnly || $0.lastResort <= chosen.lastResort }
            .compactMap { stream in
                guard let url = stream.playbackURL else { return nil }
                return PlaybackAlternate(url: url, headers: stream.behaviorHints.requestHeaders)
            }
    }

    /// The addon gave instructions instead of an address, so the download is
    /// asked for now — at the moment of playing, which is the only moment that
    /// produces a link with its full life ahead of it.
    private func resolveThenPlay(_ stream: Stream) {
        guard let resolve = stream.clientResolve else { return }
        let candidate = StreamOpening.Candidate(stream: stream, request: request(for: stream, url: Self.placeholder, headers: [:]))
        present(candidate, opening: .debrid(
            candidate, resolve: resolve, season: activeVideo?.season, episode: activeVideo?.episode
        ))
    }

    /// Stands in for the address until the stream has one.
    private static let placeholder = URL(string: "nuvios-opening://stream")!

    /// Opens the player at once, with the stream still on its way: the
    /// trailers play in the meantime, or the player shows the loading screen.
    private func present(_ candidate: StreamOpening.Candidate, opening: StreamOpening) {
        var next = candidate.request
        next.url = URL(string: "nuvios-opening://\(UUID().uuidString)")!
        next.opening = opening
        playback = next
    }

    private func request(
        for stream: Stream,
        url: URL,
        headers: [String: String]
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
            nextEpisode: followingVideo.map { next in
                [next.code, next.title?.trimmed.nilWhenEmpty].compactMap { $0 }.joined(separator: " · ")
            },
            nextEpisodeID: followingVideo?.id,
            isFeature: item.type == "movie",
            genres: item.genres,
            artwork: artworkURL,
            logo: logoURL,
            usesCinemaLoading: true,
            skipLookup: activeVideo.flatMap {
                SkipLookup(itemID: item.id, videoID: $0.id, season: $0.season, episode: $0.episode)
            },
            pageID: pageID,
            addonBaseURL: selection.addonBaseURL,
            relatedTitles: item.type == "movie" ? selection.related : []
        )
    }

    /// Torrent-only sources, streamed peer-to-peer: the first that works plays.
    private func openTorrents(_ streams: [Stream]) {
        let chosen = Array(streams.prefix(4))
        let candidates = chosen.enumerated().map { index, stream in
            var next = request(for: stream, url: Self.placeholder, headers: [:])
            next.nextTorrents = Array(chosen.dropFirst(index + 1))
            next.season = activeVideo?.season
            next.episode = activeVideo?.episode
            // The address is this device's own and never goes stale. Asking
            // the addons again would only bring back web links.
            next.refresh = nil
            return StreamOpening.Candidate(stream: stream, request: next)
        }
        guard let first = candidates.first else { return }
        present(first, opening: .torrents(
            candidates, season: activeVideo?.season, episode: activeVideo?.episode
        ))
    }

    private func playBestTorrent(from streams: [Stream]) {
        guard !manual else { return }
        let ranked = streams.bestSeededTorrents
        // Nothing the app would pick itself: the list is the way forward.
        guard !ranked.isEmpty else { manual = true; return }
        for s in ranked.prefix(4) {
            print("[pick] seeds \(s.seeders.map(String.init) ?? "?") \(s.advertisedQuality.label) \(s.headline.prefix(70))")
        }
        openTorrents(ranked)
    }

    private func play(_ stream: Stream) {
        // A deliberate tap ends the audition, whatever it was about to decide.
        auto.cancel()
        // Picked by hand, so the wait starts here.
        if manual { LoadingMeter.shared.restart() }

        if stream.isTorrentOnly {
            openTorrents([stream])
            return
        }

        // An uncached debrid link asks the host to fetch the release, which
        // lands in the viewer's own transfer history. So it is never opened
        // from here.
        guard stream.isSafeToStart else {
            externalError = stream.cacheState == .notReady
                ? "This source isn't cached on your debrid service. Pick one marked ⚡ or +."
                : "This debrid source doesn't say whether it's cached, so NuviOS won't open it in case it starts a download on your account. Pick one marked ⚡ or +."
            return
        }

        if stream.needsResolve {
            resolveThenPlay(stream)
            return
        }

        if let url = stream.playbackURL {
            LoadChance.shared.begin(url: url, kind: LoadChance.kind(of: stream, probe: auto.probe(for: stream)))
            LoadingMeter.shared.enter(.starting)
            playback = request(for: stream, url: url, headers: stream.behaviorHints.requestHeaders)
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

                        if stream.isPlayable {
                            Text("\(LoadChance.shared.percent(for: LoadChance.kind(of: stream, probe: probe)))% chance")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.6))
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
    /// The Mac's picker is gone once its player is up, so the series page is
    /// told which episode to open next.
    static let playNext = Notification.Name("nuvioPlayNext")
    /// Playback stopped and its place is saved.
    static let saved = Notification.Name("nuvioPlaybackSaved")
    static var wantsSources = false
    static var wantsNext = false
    /// Episodes started by the countdown since the viewer last did anything.
    static var autoAdvances = 0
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
