import NaturalLanguage
import SwiftUI

/// Where a title opens: the television's own page on tvOS, laid out in TV
/// metrics, and the phone's page everywhere else.
struct TitleDetail: View {
    let selection: MetaSelection

    var body: some View {
        #if os(tvOS)
        MetaDetailView(selection: selection)
        #else
        DetailView(selection: selection)
        #endif
    }
}

/// A title's page: full-bleed backdrop, title treatment, the facts, and the
/// long-form detail underneath — the shape every streaming service uses.
struct MetaDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @EnvironmentObject private var tmdb: TmdbSettings
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var profiles: ProfileStore
    /// Bumped when progress is cleared here, so the resume buttons re-read it.
    @State private var progressVersion = 0
    /// The title's actions, for moving one highlight between them.
    private enum TitleAction: Hashable { case play, restart, clear, trailer, list, cast }
    @FocusState private var focusedAction: TitleAction?
    /// The focus has reached the actions since the page opened.
    @State private var hasLanded = false
    /// The action drawn open. The system only places the focus once the page
    /// has slid in, so until then this is where it is about to land: Play is
    /// open from the first frame rather than popping open a moment later.
    private var openAction: TitleAction? { focusedAction ?? (hasLanded ? nil : .play) }
    @Namespace private var actionRow
    @State private var isScrolled = false
    /// The viewer is in the episode list, which then has the screen to itself.
    @State private var isBrowsing = false

    let selection: MetaSelection

    @State private var detail: MetaDetail?
    @State private var failed = false
    @State private var pickingStream: StreamOpen?
    /// Picked on the Watch Next screen after a film played from this page.
    @State private var watchNext: MetaSelection?
    @State private var pageID = UUID()
    /// The episode the viewer picked from the inline list, if any.
    @State private var playingVideo: MetaVideo?
    @State private var chosenSeason: Int?
    #if os(tvOS)
    /// The viewer's own trailer, played in the full player.
    @State private var trailerRequest: PlaybackRequest?
    @State private var isFindingTrailer = false
    @State private var hasTrailer = false
    #endif
    /// The whole cast, lead first. Empty until it has been looked up.
    @State private var people: [CastMember] = []
    #if os(tvOS)
    @State private var castRoute: CastRoute?
    #endif

    private var item: MetaItem { selection.item }

    private var backdropURL: URL? {
        AddonClient.resolve(
            detail?.background ?? item.background ?? detail?.poster ?? item.poster,
            relativeTo: selection.addonBaseURL
        )
    }

    private var logoURL: URL? {
        guard let logo = (detail?.logo ?? item.logo)?.trimmed, !logo.isEmpty else { return nil }
        return AddonClient.resolve(logo, relativeTo: selection.addonBaseURL)
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = LayoutMetrics(width: proxy.size.width, height: proxy.size.height)

            ZStack(alignment: .top) {
                NuvioBackground(intensity: 0.7)

                backdrop(metrics)

                ScrollViewReader { page in
                ScrollView {
                    VStack(alignment: .leading, spacing: metrics.isCompact ? 22 : 34) {
                        VStack(alignment: .leading, spacing: metrics.isCompact ? 22 : 34) {
                            // Pushes the copy down so it sits in the dark half of
                            // the backdrop rather than across the artwork.
                            Color.clear
                                .frame(height: metrics.detailBackdropHeight * 0.52)

                            titleTreatment(metrics)
                            facts(metrics)
                            actions(metrics)
                            synopsis(metrics)
                        }
                        // A series fills the screen with its title, so none of
                        // the episode list shows until the viewer goes down.
                        .frame(
                            minHeight: detail?.seasons.isEmpty == false
                                ? proxy.size.height + proxy.safeAreaInsets.bottom : nil,
                            alignment: .top
                        )
                        episodes(metrics, page: page)
                        factSheet(metrics)
                    }
                    .padding(.horizontal, metrics.pagePadding)
                    .padding(.bottom, metrics.isCompact ? 48 : 100)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollClipDisabled()
                #if os(tvOS)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 120
                } action: { _, scrolled in
                    withAnimation(.easeInOut(duration: 0.3)) { isScrolled = scrolled }
                }
                #endif
                }
            }
        }
        .preferredColorScheme(.dark)
        .navigationDestination(item: $watchNext) { MetaDetailView(selection: $0) }
        .onReceive(NotificationCenter.default.publisher(for: WatchNextChoice.picked)) { note in
            guard let choice = note.object as? WatchNextChoice, choice.pageID == pageID else { return }
            watchNext = choice.selection
        }
        .platformFullScreenCover(item: $pickingStream) { open in
            StreamPicker(selection: selection, detail: detail, startsFromBeginning: open.fromStart, pageID: pageID)
        }
        .platformFullScreenCover(item: $playingVideo) { video in
            StreamPicker(selection: selection, detail: detail, video: video)
        }
        .onChange(of: playingVideo == nil && pickingStream == nil) { _, closed in
            guard closed else { return }
            // Back from the player: the button is where the viewer left off,
            // not the tab bar. Its label waits for the player's last save.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                progressVersion += 1
                focusedAction = .play
            }
        }
        #if os(tvOS)
        .onExitCommand { dismiss() }
        .platformPlayerCover(item: $trailerRequest)
        .navigationDestination(item: $castRoute) { route in
            switch route {
            case .everyone: CastListScreen(title: detail?.name ?? item.name, people: people)
            case .person(let member): PersonScreen(member: member)
            }
        }
        .task(id: tmdb.trailerioURL) {
            // Only offer the button once an addon is known to have the title.
            hasTrailer = await !TrailerioClient.shared.trailers(
                imdbID: item.id,
                type: item.type,
                bases: tmdb.trailerBases,
                purpose: .feature
            ).isEmpty
        }
        #endif
        .task {
            async let members = CastService.shared.cast(for: item, apiKey: tmdb.effectiveAPIKey)
            do {
                detail = try await AddonClient().meta(
                    baseURL: selection.addonBaseURL,
                    type: item.type,
                    id: item.id
                )
            } catch {
                failed = true
            }
            await loadCast(found: members)
        }
    }

    /// TMDB's credits come first: they are the whole cast, with photos and
    /// characters. Without a match there, the addon's few names are used, with
    /// photos from a key-free Wikipedia search.
    private func loadCast(found: [CastMember]?) async {
        if let found, !found.isEmpty {
            people = found
            return
        }
        // Negative ids: these people are not TMDB's.
        var named = (detail?.cast ?? []).prefix(12).enumerated().map { index, name in
            CastMember(id: -(index + 1), name: name, character: nil, profileURL: nil)
        }
        people = named
        await withTaskGroup(of: (Int, URL?).self) { group in
            for (index, member) in named.enumerated() {
                group.addTask { (index, await WikipediaCastService.shared.photo(forName: member.name)) }
            }
            for await (index, url) in group { named[index].profileURL = url }
        }
        people = named
    }

    // MARK: Backdrop

    private func backdrop(_ metrics: LayoutMetrics) -> some View {
        RemoteImage(url: backdropURL) {
            AnyView(Color.white.opacity(0.04))
        }
        #if os(tvOS)
        // The whole screen, at the artwork's own 16:9: a shorter band crops a
        // 16:9 still top and bottom, which is where the faces are.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        .frame(height: metrics.detailBackdropHeight)
        .frame(maxWidth: .infinity)
        #endif
        .clipped()
        .overlay {
            ZStack {
                #if os(tvOS)
                // Light at the top so the picture reads; dark only where the
                // copy sits, bottom-left.
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.2), location: 0),
                        .init(color: .clear, location: 0.18),
                        .init(color: .clear, location: 0.42),
                        .init(color: palette.background.opacity(0.8), location: 0.78),
                        .init(color: palette.background, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                LinearGradient(
                    stops: [
                        .init(color: palette.background.opacity(0.7), location: 0),
                        .init(color: .clear, location: 0.55),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                // Further down, the page is all text: the artwork steps back.
                palette.background.opacity(isBrowsing ? 0.92 : isScrolled ? 0.82 : 0)
                #else
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.5), location: 0),
                        .init(color: .black.opacity(0.15), location: 0.22),
                        .init(color: palette.background.opacity(0.75), location: 0.66),
                        .init(color: palette.background, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                LinearGradient(
                    colors: [palette.background.opacity(0.85), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                #endif
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        #if os(tvOS)
        .ignoresSafeArea(edges: [.top, .horizontal])
        #else
        .ignoresSafeArea(edges: .top)
        #endif
    }

    // MARK: Blocks

    @ViewBuilder
    private func titleTreatment(_ metrics: LayoutMetrics) -> some View {
        if let logoURL {
            AsyncImage(url: logoURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            maxWidth: metrics.heroLogoMaxWidth,
                            maxHeight: metrics.heroLogoMaxHeight,
                            alignment: .leading
                        )
                default:
                    typesetTitle(metrics)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overArtwork()
        } else {
            typesetTitle(metrics)
        }
    }

    private func typesetTitle(_ metrics: LayoutMetrics) -> some View {
        Text(detail?.name ?? item.name)
            .font(.system(size: metrics.isCompact ? 34 : 72, weight: .black))
            .tracking(-1.4)
            .foregroundStyle(.white)
            .lineLimit(3)
            .minimumScaleFactor(0.55)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: metrics.isCompact ? .infinity : metrics.width * 0.72, alignment: .leading)
            .overArtwork()
    }

    private func facts(_ metrics: LayoutMetrics) -> some View {
        HStack(spacing: metrics.isCompact ? 8 : 12) {
            MetaChip(text: HomeViewModel.typeLabel(item.type), emphasised: true)

            if let year = (detail?.releaseInfo ?? item.releaseInfo)?.trimmed, !year.isEmpty {
                MetaChip(text: year)
            }
            if let runtime = detail?.runtime?.trimmed, !runtime.isEmpty {
                MetaChip(text: runtime)
            }
            if let rating = (detail?.imdbRating ?? item.imdbRating)?.trimmed, !rating.isEmpty {
                RatingChip(rating: rating)
            }
            Spacer(minLength: 0)
        }
        .scaleEffect(metrics.isCompact ? 0.8 : 1, anchor: .leading)
    }

    private func actions(_ metrics: LayoutMetrics) -> some View {
        // Round icons that open up to their word under focus: with every
        // action spelled out, a part-watched film needed two rows.
        VStack(alignment: .leading, spacing: metrics.isCompact ? 12 : 22) {
            if let progress = watchedProgress {
                WatchedBar(progress: progress, compact: metrics.isCompact)
            }

            HStack(spacing: metrics.isCompact ? 12 : 20) {
                Button(playLabel) {
                    // Series pick up where the inline list leaves off: the
                    // button plays, it no longer opens a picker.
                    if let next = resumeEpisode ?? firstEpisode {
                        playingVideo = next
                    } else {
                        pickingStream = StreamOpen(fromStart: false)
                    }
                }
                .buttonStyle(
                    NuvioExpandingButtonStyle(kind: .prominent, icon: "play.fill", isOpen: isOpen(.play), compact: metrics.isCompact)
                )
                .accessibilityLabel(playLabel)
                .focused($focusedAction, equals: .play)
                .geometryGroup()
                .matchedGeometryEffect(id: TitleAction.play, in: actionRow)

                // A part-watched film says so, and offers the top as well: a
                // bare Play read as "starts over".
                if movieResumePoint != nil {
                    Button("Restart") {
                        pickingStream = StreamOpen(fromStart: true)
                    }
                    .buttonStyle(
                        NuvioExpandingButtonStyle(icon: "backward.end.fill", isOpen: isOpen(.restart), compact: metrics.isCompact)
                    )
                    .accessibilityLabel("Restart")
                    .focused($focusedAction, equals: .restart)
                    .geometryGroup()
                    .matchedGeometryEffect(id: TitleAction.restart, in: actionRow)

                    // Takes the film off Continue Watching here and on the account.
                    Button("Clear") {
                        let id = item.id
                        PlaybackProgress.clear(contentID: id)
                        progressVersion += 1
                        Task { await ContinueWatchingLoader.remove(contentID: id, session: session, profile: profiles.current) }
                    }
                    .buttonStyle(
                        NuvioExpandingButtonStyle(icon: "minus.circle", isOpen: isOpen(.clear), compact: metrics.isCompact)
                    )
                    .accessibilityLabel("Clear Progress")
                    .focused($focusedAction, equals: .clear)
                    .geometryGroup()
                    .matchedGeometryEffect(id: TitleAction.clear, in: actionRow)
                }

                #if os(tvOS)
                if hasTrailer {
                    Button(isFindingTrailer ? "Finding trailer…" : "Trailer") {
                        playTrailer()
                    }
                    .buttonStyle(
                        NuvioExpandingButtonStyle(icon: "film", isOpen: isOpen(.trailer), compact: metrics.isCompact)
                    )
                    .accessibilityLabel("Trailer")
                    .focused($focusedAction, equals: .trailer)
                    .geometryGroup()
                    .matchedGeometryEffect(id: TitleAction.trailer, in: actionRow)
                }
                #endif

                Button {
                    library.toggle(item, addonBaseURL: selection.addonBaseURL)
                } label: {
                    Text(library.contains(item) ? "In My List" : "My List")
                }
                .buttonStyle(
                    NuvioExpandingButtonStyle(
                        icon: library.contains(item) ? "checkmark" : "plus",
                        isOpen: isOpen(.list),
                        compact: metrics.isCompact
                    )
                )
                .accessibilityLabel(library.contains(item) ? "In My List" : "My List")
                .focused($focusedAction, equals: .list)
                .geometryGroup()
                .matchedGeometryEffect(id: TitleAction.list, in: actionRow)

                #if os(tvOS)
                castButton
                #endif

                #if !os(tvOS)
                // The remote's Back button already does this on a TV.
                Button("Back to browsing") { dismiss() }
                    .buttonStyle(
                        NuvioButtonStyle(kind: .glass, icon: "chevron.left", compact: metrics.isCompact)
                    )
                #endif
            }
            #if os(tvOS)
            .background {
                if let openAction {
                    NuvioRowHighlight(isProminent: openAction == .play)
                        .matchedGeometryEffect(id: openAction, in: actionRow, isSource: false)
                        .transition(.opacity)
                }
            }
            // One spring for everything: the highlight's glide, the button
            // opening under it, the one closing behind it, and the rest making
            // room.
            .animation(.spring(duration: 0.3, bounce: 0.18), value: openAction)
            .onChange(of: focusedAction) { _, action in
                if action != nil { hasLanded = true }
            }
            // Coming back to the row lands on Play, not on whichever button
            // happens to be nearest now that Play is a small icon.
            .focusSection()
            .defaultFocus($focusedAction, .play, priority: .userInitiated)
            #endif
        }
    }

    private func isOpen(_ action: TitleAction) -> Bool {
        #if os(tvOS)
        openAction == action
        #else
        // Nothing takes focus here, so the words would never show.
        true
        #endif
    }

    /// How far into the film, or the episode Play resumes, the viewer is.
    private var watchedProgress: PlaybackProgress.Entry? {
        _ = progressVersion
        let key: String
        if let episode = resumeEpisode {
            key = "\(item.type)|\(episode.id)"
        } else if movieResumePoint != nil {
            key = "\(item.type)|\(item.id)"
        } else {
            return nil
        }
        return PlaybackProgress.inProgress().first { $0.key == key }?.entry
    }

    #if os(tvOS)
    @ViewBuilder
    private var castButton: some View {
        if !people.isEmpty {
            CastButton(people: people, isHighlighted: openAction == .cast) { castRoute = $0 }
                .focused($focusedAction, equals: .cast)
                .geometryGroup()
                .matchedGeometryEffect(id: TitleAction.cast, in: actionRow)
        }
    }
    #endif

    @ViewBuilder
    private func synopsis(_ metrics: LayoutMetrics) -> some View {
        let text = (detail?.description ?? item.description)?.trimmed

        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: metrics.isCompact ? 15 : 25))
                .lineSpacing(metrics.isCompact ? 3 : 7)
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: metrics.isCompact ? .infinity : min(metrics.width * 0.62, 1250), alignment: .leading)
        } else if failed {
            Text("Couldn't load details for this title.")
                .font(.system(size: metrics.isCompact ? 15 : 22))
                .foregroundStyle(.white.opacity(0.5))
        } else if detail == nil {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(0..<3, id: \.self) { row in
                    SkeletonBlock(cornerRadius: 6)
                        .frame(
                            width: metrics.isCompact ? (row == 2 ? 180 : 300) : (row == 2 ? 500 : 900),
                            height: metrics.isCompact ? 12 : 20
                        )
                }
            }
        }
    }

    #if os(tvOS)
    private func playTrailer() {
        // Guarded rather than disabled: a button that disables itself loses
        // the focus.
        guard !isFindingTrailer else { return }
        isFindingTrailer = true
        Task {
            trailerRequest = await TrailerioClient.shared.playbackRequest(
                for: item,
                bases: tmdb.trailerBases
            )
            isFindingTrailer = false
        }
    }
    #endif

    private var firstEpisode: MetaVideo? {
        detail?.seasons.first?.episodes.first
    }

    /// The episode this viewer carries on with: the one left part-way, or the
    /// one after the last they finished.
    private var upNext: (episode: MetaVideo, isResume: Bool)? {
        _ = progressVersion
        guard let seasons = detail?.seasons, !seasons.isEmpty else { return nil }
        return PlaybackProgress.upNext(type: item.type, seasons: seasons)
    }

    private var resumeEpisode: MetaVideo? { upNext?.episode }

    private var playLabel: String {
        if let upNext, let code = upNext.episode.code { return "\(upNext.isResume ? "Resume" : "Play") \(code)" }
        if let code = firstEpisode?.code { return "Play \(code)" }
        if movieResumePoint != nil { return "Resume" }
        return "Play"
    }

    /// Where a part-watched film was left, keyed exactly as the player
    /// records it. Nil for a series, a film never started, or one finished.
    private var movieResumePoint: Double? {
        _ = progressVersion
        guard firstEpisode == nil else { return nil }
        return PlaybackProgress.position(for: "\(item.type)|\(item.id)")
    }

    // MARK: Episodes

    /// The episode list lives on the page, above the cast, rather than behind
    /// a modal: picking an episode is the main thing a series page is for.
    @ViewBuilder
    private func episodes(_ metrics: LayoutMetrics, page: ScrollViewProxy) -> some View {
        let seasons = detail?.seasons ?? []

        if !seasons.isEmpty {
            let active = chosenSeason ?? resumeEpisode?.season ?? seasons.first?.season
            let list = seasons.first { $0.season == active }?.episodes ?? []

            VStack(alignment: .leading, spacing: 18) {
                SectionLabel(text: "Episodes", metrics: metrics)
                EpisodeBrowser(
                    item: item, seasons: seasons, active: active, list: list,
                    resume: resumeEpisode, baseURL: selection.addonBaseURL,
                    progressVersion: progressVersion,
                    entered: {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            isBrowsing = true
                            page.scrollTo("episodes", anchor: .top)
                        }
                    },
                    left: { withAnimation(.easeInOut(duration: 0.25)) { isBrowsing = false } },
                    choose: { chosenSeason = $0 },
                    play: { playingVideo = $0 }
                )
            }
            // The page scrolls to a point just inside the list: its own top
            // stops below the tab bar's space, which left the last row cut off.
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 100)
                    Color.clear.frame(height: 1).id("episodes")
                }
                .allowsHitTesting(false)
            }
            // Keeps the details off the screen while the list is in use.
            .padding(.bottom, 90)
        }
    }

    @ViewBuilder
    private func factSheet(_ metrics: LayoutMetrics) -> some View {
        let entries = factEntries

        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: metrics.isCompact ? 10 : 18) {
                SectionLabel(text: "Details", metrics: metrics)

                VStack(alignment: .leading, spacing: metrics.isCompact ? 8 : 14) {
                    ForEach(entries, id: \.label) { entry in
                        HStack(alignment: .top, spacing: metrics.isCompact ? 12 : 28) {
                            Text(entry.label.uppercased())
                                .font(.system(size: metrics.isCompact ? 10 : 15, weight: .heavy))
                                .tracking(1.1)
                                .foregroundStyle(.white.opacity(0.4))
                                .frame(width: metrics.isCompact ? 78 : 190, alignment: .leading)

                            Text(entry.value)
                                .font(.system(size: metrics.isCompact ? 13 : 20, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(metrics.isCompact ? 18 : 32)
                .frame(maxWidth: metrics.isCompact ? .infinity : min(metrics.width * 0.66, 1250), alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(.white.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(.white.opacity(0.08), lineWidth: 1)
                )
                #if os(tvOS)
                // Reachable by focus, so the page can scroll to the end.
                .focusable()
                #endif
            }
        }
    }

    private var factEntries: [(label: String, value: String)] {
        var entries: [(String, String)] = []

        let genres = detail?.genres.isEmpty == false ? detail!.genres : item.genres
        if !genres.isEmpty {
            entries.append(("Genres", genres.joined(separator: " · ")))
        }
        if let director = detail?.director, !director.isEmpty {
            entries.append((director.count > 1 ? "Directors" : "Director", director.joined(separator: ", ")))
        }
        if let runtime = detail?.runtime?.trimmed, !runtime.isEmpty {
            entries.append(("Runtime", runtime))
        }
        if let release = (detail?.releaseInfo ?? item.releaseInfo)?.trimmed, !release.isEmpty {
            entries.append(("Released", release))
        }
        return entries
    }
}

/// A section heading with the accent rule streaming apps use to break up a
/// long page.
private struct SectionLabel: View {
    @Environment(\.palette) private var palette
    let text: String
    let metrics: LayoutMetrics

    var body: some View {
        HStack(spacing: 12) {
            Capsule()
                .fill(palette.accentBrush)
                .frame(width: metrics.isCompact ? 3 : 5, height: metrics.isCompact ? 18 : 30)

            Text(text)
                .font(.system(size: metrics.isCompact ? 18 : 30, weight: .bold))
                .foregroundStyle(.white)
        }
    }
}

/// A thin bar of how much has been watched, with the time left beside it.
struct WatchedBar: View {
    @Environment(\.palette) private var palette
    let progress: PlaybackProgress.Entry
    let compact: Bool

    private var timeLeft: String {
        let minutes = max(1, Int(((progress.duration - progress.seconds) / 60).rounded()))
        return minutes < 60 ? "\(minutes)m left" : "\(minutes / 60)h \(minutes % 60)m left"
    }

    var body: some View {
        let width: CGFloat = compact ? 160 : 300
        let fraction = min(max(progress.seconds / progress.duration, 0), 1)

        HStack(spacing: compact ? 10 : 16) {
            Capsule()
                .fill(.white.opacity(0.25))
                .frame(width: width, height: compact ? 4 : 6)
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: max(width * fraction, 6))
                }
            Text(timeLeft)
                .font(.system(size: compact ? 13 : 21, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
        }
        .overArtwork()
        .accessibilityElement(children: .combine)
    }
}

/// Seasons down the left, the open one's episodes down the right. Both scroll
/// inside one fixed-height pane, so a long season never pushes the season list
/// off the screen.
private struct EpisodeBrowser: View {
    @EnvironmentObject private var tmdb: TmdbSettings

    let item: MetaItem
    let seasons: [(season: Int, episodes: [MetaVideo])]
    let active: Int?
    let list: [MetaVideo]
    let resume: MetaVideo?
    let baseURL: String
    let progressVersion: Int
    let entered: () -> Void
    let left: () -> Void
    let choose: (Int) -> Void
    let play: (MetaVideo) -> Void

    private enum Spot: Hashable {
        case season(Int)
        case episode(String)
    }

    @FocusState private var focus: Spot?
    @State private var holding: Task<Void, Never>?
    @State private var networkLogo: URL?
    @State private var runtimes: [Int: Int] = [:]

    private static let edge: CGFloat = 10

    /// Where a season's list opens: the episode being watched, or its first.
    private var landing: MetaVideo? {
        list.first { $0.id == resume?.id } ?? list.first
    }

    private var progress: [String: Double] {
        _ = progressVersion
        return Dictionary(
            PlaybackProgress.inProgress().map { ($0.key, $0.entry.seconds / $0.entry.duration) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        HStack(alignment: .top, spacing: 36) {
            if seasons.count > 1 { seasonColumn }
            episodeColumn
        }
        .frame(height: EpisodeRow.height * 4 + 3 * 12 + 2 * Self.edge)
        .onChange(of: focus) { old, new in moved(from: old, to: new) }
        .task(id: item.id) {
            networkLogo = await CastService.shared.networkLogo(for: item, apiKey: tmdb.effectiveAPIKey)
        }
        .task(id: active) {
            runtimes = [:]
            guard let active else { return }
            let found = await CastService.shared.runtimes(for: item, season: active, apiKey: tmdb.effectiveAPIKey)
            if !Task.isCancelled { runtimes = found }
        }
    }

    private var seasonColumn: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 16) {
                    ForEach(seasons, id: \.season) { season in
                        SeasonPill(
                            label: season.season == 0 ? "Specials" : "Season \(season.season)",
                            selected: season.season == active
                        ) { choose(season.season) }
                        .focused($focus, equals: .season(season.season))
                        .id(season.season)
                    }
                }
                .padding(Self.edge)
            }
            .onAppear { if let active { proxy.scrollTo(active, anchor: .center) } }
        }
        .frame(width: 250)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private var episodeColumn: some View {
        ScrollViewReader { proxy in
            let progress = progress
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 12) {
                    ForEach(list) { episode in
                        EpisodeRow(
                            episode: episode, baseURL: baseURL, networkLogo: networkLogo,
                            minutes: episode.episode.flatMap { runtimes[$0] },
                            progress: progress["\(item.type)|\(episode.id)"]
                        ) { play(episode) }
                        .focused($focus, equals: .episode(episode.id))
                        .id(episode.id)
                    }
                }
                .padding(Self.edge)
            }
            .onAppear {
                if let landing, landing.id != list.first?.id { proxy.scrollTo(landing.id, anchor: .top) }
            }
            // A fresh list per season, so each opens at its own place.
            .id(active)
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    /// Focus lands on whatever is level with it, so crossing between the
    /// columns is steered: into the open season, or its landing episode.
    private func moved(from old: Spot?, to new: Spot?) {
        // The system scrolls the page to chase focus; hold it on the list, and
        // again once that scroll has settled.
        holding?.cancel()
        if new != nil {
            entered()
            holding = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { entered() }
            }
        } else {
            left()
        }
        switch (old, new) {
        case (.season, .season(let season)):
            choose(season)
        case (_, .season(let season)):
            if let active, season != active { focus = .season(active) }
        case (.season, .episode(let id)):
            if let landing, landing.id != id { focus = .episode(landing.id) }
        default:
            break
        }
    }
}

private struct SeasonPill: View {
    let label: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FocusReader { isFocused in
                Text(label)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(isFocused ? .black : .white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .modifier(SeasonGlass(filled: isFocused, selected: selected))
                    .overlay {
                        // The outline marks every season; the open one's is
                        // brighter and thicker.
                        Capsule().strokeBorder(
                            .white.opacity(selected || isFocused ? 0.95 : 0.4),
                            lineWidth: selected ? 3 : 1.5
                        )
                    }
                    .contentShape(Capsule())
            }
        }
        .buttonStyle(FlatRowStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// No system bezel and no growth under focus, so rows can sit close together
/// without ever touching.
private struct FlatRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Liquid Glass at rest, solid white under focus, as the app's other buttons.
private struct SeasonGlass: ViewModifier {
    let filled: Bool
    let selected: Bool

    func body(content: Content) -> some View {
        if filled {
            content.background(.white, in: .capsule)
        } else {
            content.glassEffect(selected ? .regular.tint(.white.opacity(0.22)) : .regular, in: .capsule)
        }
    }
}

/// One episode. Every row is the same height whatever its description says, so
/// the pictures always line up.
private struct EpisodeRow: View {
    let episode: MetaVideo
    let baseURL: String
    let networkLogo: URL?
    let minutes: Int?
    let progress: Double?
    let action: () -> Void

    private static let picture = CGSize(width: 320, height: 180)
    static let height: CGFloat = picture.height + 20

    private var thumbnailURL: URL? {
        guard let thumbnail = episode.thumbnail?.trimmed.nilWhenEmpty else { return nil }
        return AddonClient.resolve(thumbnail, relativeTo: baseURL)
    }

    private var heading: String {
        guard let number = episode.episode else { return episode.displayTitle }
        return "\(number). \(episode.title?.trimmed.nilWhenEmpty ?? "Episode \(number)")"
    }

    var body: some View {
        Button(action: action) {
            FocusReader { isFocused in
                HStack(spacing: 28) {
                    still(isFocused)

                    VStack(alignment: .leading, spacing: 10) {
                        Text(heading)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if let line = episode.overview?.firstSentence {
                            Text(line)
                                .font(.system(size: 23))
                                .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.7))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let minutes {
                        Text("\(minutes)m")
                            .font(.system(size: 21, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 28)
                .frame(height: Self.height)
                .background(
                    .white.opacity(isFocused ? 0.14 : 0),
                    in: .rect(cornerRadius: 24, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(.white.opacity(isFocused ? 0.95 : 0), lineWidth: 3)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(FlatRowStyle())
    }

    private func still(_ isFocused: Bool) -> some View {
        RemoteImage(url: thumbnailURL) {
            AnyView(
                ZStack {
                    Color.white.opacity(0.05)
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 44))
                        .foregroundStyle(.white.opacity(0.25))
                }
            )
        }
        .frame(width: Self.picture.width, height: Self.picture.height)
        .overlay(alignment: .bottomTrailing) {
            if let networkLogo {
                AsyncImage(url: networkLogo) { image in
                    // Many network logos are black, so all are drawn white.
                    image.resizable().renderingMode(.template)
                        .aspectRatio(contentMode: .fit)
                        .foregroundStyle(.white)
                } placeholder: { Color.clear }
                .frame(width: 70, height: 28, alignment: .bottomTrailing)
                .shadow(color: .black.opacity(0.7), radius: 5, y: 1)
                .padding(14)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let progress {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.black.opacity(0.5))
                    Rectangle().fill(.white).frame(width: Self.picture.width * min(max(progress, 0), 1))
                }
                .frame(height: 6)
            }
        }
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
    }
}

private extension String {
    /// The opening sentence, for places with room for just one.
    var firstSentence: String? {
        guard let text = trimmed.nilWhenEmpty else { return nil }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let first = tokenizer.tokenRange(at: text.startIndex)
        return String(text[first]).trimmed.nilWhenEmpty ?? text
    }
}
