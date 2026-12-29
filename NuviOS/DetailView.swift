#if os(iOS) || os(macOS)
import SwiftUI

/// A title's page on the phone.
///
/// The TV keeps `MetaDetailView`, which is laid out in TV metrics; this is the
/// same information in the shape the streaming apps use on a phone: artwork to
/// every edge, the title's own logo over it, a row of round actions, then the
/// facts, the cast, and more like it.
struct DetailView: View {
    let selection: MetaSelection

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var profiles: ProfileStore
    /// Bumped when progress is cleared here, so Resume and Restart re-read it.
    @State private var progressVersion = 0
    @EnvironmentObject private var tmdb: TmdbSettings
    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var detail: MetaDetail?
    @State private var failed = false
    @State private var synopsisExpanded = false
    @State private var trailerMuted = true
    @State private var isTrailerPlaying = false
    @State private var scrollProgress: Double = 0
    @State private var related: MetaSelection?
    /// Which page a Watch Next pick belongs to.
    @State private var pageID = UUID()
    @State private var pickingStream: StreamOpen?
    /// The episode the viewer tapped in the row, if any.
    @State private var playingVideo: MetaVideo?
    @State private var chosenSeason: Int?
    /// Photos for the cast row, keyed by name — see `loadCastPhotos`.
    @State private var castPhotos: [String: URL] = [:]
    /// The cast as TMDB knows them, which is what makes a face lead anywhere.
    @State private var people: [CastMember] = []
    @State private var openPerson: CastMember?
    #if os(macOS)
    @State private var showsCast = false
    #endif

    #if !os(macOS)
    @Namespace private var seasonRow
    #endif

    private var item: MetaItem { selection.item }

    #if os(macOS)
    private var sidePadding: CGFloat { Phone.pagePadding }
    #else
    private let sidePadding: CGFloat = 20
    #endif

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

    private var synopsis: String? {
        (detail?.description ?? item.description)?.trimmed.nilWhenEmpty
    }

    private var isSaved: Bool { library.contains(item) }

    /// Titles from the same row that share a genre — the ordinary "because you
    /// opened this" row, computed from what is already in memory.
    private var moreLikeThis: [MetaItem] {
        let genres = Set((detail?.genres.isEmpty == false ? detail!.genres : item.genres)
            .map { $0.lowercased() })
        let others = selection.related.filter { $0.id != item.id }
        guard !genres.isEmpty else { return Array(others.prefix(12)) }
        let matching = others.filter { candidate in
            candidate.genres.contains { genres.contains($0.lowercased()) }
        }
        return Array((matching.isEmpty ? others : matching).prefix(12))
    }

    var body: some View {
        ZStack(alignment: .top) {
            palette.background.ignoresSafeArea()

            #if os(macOS)
            // An overlay, so a trailer filling a tall window, and wider than
            // it, can't stretch the page with it.
            Color.clear
                .overlay { backdrop }
                .clipped()
                .ignoresSafeArea()
                .allowsHitTesting(false)
            #endif

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    artwork
                    actions
                    synopsisBlock
                    // What there is to watch comes before facts about it.
                    episodesBlock
                    castBlock
                    moreLikeThisBlock
                    factSheet
                }
                .padding(.bottom, 48)
            }
            .ignoresSafeArea(edges: .top)
            .scrollIndicators(.hidden)
            .trackingScrollProgress(over: 260, into: $scrollProgress)

            // Our own bar: the system one can't be transparent over artwork and
            // then solid over the facts without fighting the scroll edge effect.
            // The Mac has the window's own back button, and no strip to put a
            // title on.
            #if !os(macOS)
            navigationBar
            #endif
        }
        .platformHiddenNavigationBar()
        .navigationDestination(item: $openPerson) { PersonScreen(member: $0) }
        #if os(macOS)
        .navigationDestination(isPresented: $showsCast) {
            CastListScreen(title: detail?.name ?? item.name, people: people)
        }
        #endif
        .navigationDestination(item: $related) { selection in
            DetailView(selection: selection)
        }
        .platformPickerCover(item: $pickingStream, detail: detail) { open in
            StreamPicker(selection: selection, detail: detail, startsFromBeginning: open.fromStart, pageID: pageID)
        }
        .onReceive(NotificationCenter.default.publisher(for: WatchNextChoice.picked)) { note in
            guard let choice = note.object as? WatchNextChoice, choice.pageID == pageID else { return }
            related = choice.selection
        }
        .onReceive(NotificationCenter.default.publisher(for: PlayerExit.saved)) { _ in progressVersion += 1 }
        .onReceive(NotificationCenter.default.publisher(for: PlayerExit.playNext)) { note in
            guard let id = note.object as? String,
                  let next = detail?.seasons.flatMap(\.episodes).first(where: { $0.id == id }) else { return }
            chosenSeason = next.season
            playingVideo = next
        }
        .platformPickerCover(item: $playingVideo, detail: detail) { video in
            StreamPicker(selection: selection, detail: detail, video: video)
        }
        .task {
            do {
                detail = try await AddonClient().meta(
                    baseURL: selection.addonBaseURL,
                    type: item.type,
                    id: item.id
                )
            } catch {
                failed = true
            }
            await loadCastPhotos()
        }
    }

    /// The addon's cast is just names, so photos have to be matched back onto
    /// those names from elsewhere. TMDB's credits (via `TmdbSettings
    /// .effectiveAPIKey` — a compiled-in key if one's set up, see
    /// Secrets.swift, else whatever the viewer typed into Settings) are the
    /// real, unambiguous match, so they're authoritative whenever they're
    /// available at all: a title TMDB matched is trusted as-is, gaps for
    /// individual background actors included, rather than patched with a
    /// noisier, sometimes-wrong Wikipedia guess. Wikipedia only steps in when
    /// TMDB found nothing whatsoever for the title — no key configured, or no
    /// match — so the row still isn't empty with no key at all. See Cast.swift.
    private func loadCastPhotos() async {
        if let members = await CastService.shared.cast(for: item, apiKey: tmdb.effectiveAPIKey),
           !members.isEmpty {
            people = members
            return
        }

        let names = detail?.cast.prefix(12) ?? []
        guard !names.isEmpty else { return }

        var byName: [String: URL] = [:]
        await withTaskGroup(of: (String, URL?).self) { group in
            for name in names {
                group.addTask { (name, await WikipediaCastService.shared.photo(forName: name)) }
            }
            for await (name, url) in group {
                if let url { byName[name.lowercased()] = url }
            }
        }
        castPhotos = byName
    }

    // MARK: Chrome

    private var navigationBar: some View {
        FloatingTopBar(progress: scrollProgress) {
            AnyView(
                HStack(spacing: 10) {
                    // The Mac already has a back button, in the window's own
                    // toolbar, and `platformHiddenNavigationBar` cannot take it
                    // away there — it hides an iOS navigation bar. Drawing this
                    // one too put two back chevrons on screen, one above the
                    // other. The Mac keeps the system button, which is where a
                    // Mac user looks for it, and this bar carries the title.
                    #if !os(macOS)
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .glassEffect(.regular, in: .circle)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("Back")
                    #endif

                    Text(detail?.name ?? item.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .opacity(scrollProgress)
                }
            )
        } trailing: {
            EmptyView()
        }
    }

    // MARK: Artwork

    /// The picture or trailer, dimming as the page is scrolled so what is being
    /// read stands clear of it. On the Mac it stays put and the page slides
    /// over it.
    private var backdrop: some View {
        ZStack {
            // Held to the block's own size. A filled image is taller than
            // that, and stretched the gradient with it, so the dark end was
            // cut off and the picture stopped at a hard line. From the top,
            // so it is feet that get cropped and not faces.
            Color.clear.overlay(alignment: .top) {
                RemoteImage(url: backdropURL) {
                    AnyView(Color.white.opacity(0.05))
                }
            }
            .clipped()
            #if os(macOS)
            // The still only: live video blinks when a blur is put on it.
            .blur(radius: scrollProgress * 10, opaque: true)
            #endif

            #if os(iOS) || os(macOS)
            // Off once the page scrolls past the artwork, so a trailer
            // never plays unseen under the facts.
            Color.clear.overlay {
                TrailerClip(
                    item: item,
                    addonBaseURL: selection.addonBaseURL,
                    isActive: scrollProgress < 0.8,
                    isMuted: trailerMuted,
                    onPlayingChange: { isTrailerPlaying = $0 }
                )
                // Widescreen trailers have black bars in the video itself. A
                // 2.39:1 film in a 16:9 frame needs this much to lose them.
                .scaleEffect(1.35)
            }
            .clipped()
            #endif

            // The solid dark end gives way on the Mac as the page scrolls, or
            // the picture would be hidden wherever the list passes over it.
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.30), location: 0),
                        .init(color: .black.opacity(0.05), location: 0.32),
                        .init(color: .black.opacity(0.62), location: 0.7),
                        .init(color: palette.background.opacity(0.94), location: 0.92),
                        .init(color: palette.background, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: Phone.detailArtworkHeight)
                #if os(macOS)
                palette.background
                #endif
            }
            #if os(macOS)
            .opacity(1 - scrollProgress * 0.9)
            #endif
        }
        .overlay { palette.background.opacity(scrollProgress * 0.7) }
    }

    /// The backdrop, the title treatment in its dark lower third, and the
    /// facts line under it — one composed block that melts into the page.
    private var artwork: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)

            titleTreatment

            Text(factsLine)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .padding(.bottom, 16)
        .frame(maxWidth: Phone.readableWidth)
        .frame(maxWidth: .infinity)
        .frame(height: Phone.detailArtworkHeight)
        #if !os(macOS)
        .background { backdrop }
        #endif
        // The artwork is the only thing allowed past the safe area; the clip
        // keeps a `.fill` image from widening the page.
        .clipped()
        #if os(iOS) || os(macOS)
        .overlay(alignment: .bottomTrailing) {
            if isTrailerPlaying {
                Button {
                    trailerMuted.toggle()
                } label: {
                    Image(systemName: trailerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .glassEffect(.regular, in: .circle)
                }
                .buttonStyle(.pressable)
                .padding(16)
                .transition(.opacity)
                .accessibilityLabel(trailerMuted ? "Unmute trailer" : "Mute trailer")
            }
        }
        #endif
        .visualEffect { view, geometry in
            let minY = geometry.frame(in: .scrollView).minY
            let height = max(geometry.size.height, 1)
            return view
                .scaleEffect(minY > 0 ? 1 + minY / height : 1, anchor: .bottom)
                .offset(y: minY > 0 ? -minY / 2 : 0)
        }
    }

    /// BingeCat draws the scores into the title logo itself, so a star under
    /// it would say the same thing twice.
    private var logoShowsRating: Bool {
        guard let logoURL, let host = logoURL.host()?.lowercased() else { return false }
        return (host == "bingecat.com" || host.hasSuffix(".bingecat.com"))
            && logoURL.path().contains("logo-stremio")
    }

    private var factsLine: String {
        var parts: [String] = []
        if let year = (detail?.releaseInfo ?? item.releaseInfo)?.trimmed.nilWhenEmpty {
            parts.append(year)
        }
        parts.append(HomeViewModel.typeLabel(item.type))
        if let runtime = detail?.runtime?.trimmed.nilWhenEmpty { parts.append(runtime) }
        if !logoShowsRating, let rating = (detail?.imdbRating ?? item.imdbRating)?.trimmed.nilWhenEmpty {
            parts.append("★ \(rating)")
        }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private var titleTreatment: some View {
        if let logoURL {
            AsyncImage(url: logoURL) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    typesetTitle
                }
            }
            .frame(
                maxWidth: min((isTrailerPlaying ? 210 : 300) * Phone.scale, Phone.readableWidth),
                maxHeight: (isTrailerPlaying ? 84 : 120) * Phone.scale
            )
            .animation(.smooth(duration: 0.55, extraBounce: 0.0), value: isTrailerPlaying)
        } else {
            typesetTitle
        }
    }

    private var typesetTitle: some View {
        Text(detail?.name ?? item.name)
            .font(.system(size: 34, weight: .heavy, design: .rounded))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .lineLimit(3)
            .minimumScaleFactor(0.6)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
            .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
    }

    // MARK: Actions

    /// The action row, led by Play for a film.
    private var actions: some View {
        VStack(spacing: 16) {
            if let progress = watchedProgress {
                WatchedBar(progress: progress, compact: true)
            }
            GlidingActions(actions: titleActions, openWidth: isSeries ? 196 : 146)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    private var titleActions: [GlidingAction] {
        var actions: [GlidingAction] = []

        if isSeries {
            // Straight to the episode being watched, or the first.
            if let next = resumeEpisode ?? firstEpisode {
                let verb = upNext?.isResume == true ? "Resume" : "Play"
                actions.append(GlidingAction(
                    id: "play", title: [verb, next.code].compactMap { $0 }.joined(separator: " "),
                    icon: "play.fill", isProminent: true
                ) {
                    playingVideo = next
                })
            }
        } else {
            // A film part-watched says so: a bare Play there read as "starts
            // over", and viewers went hunting for their place.
            let isPartWatched = movieResumePoint != nil
            actions.append(GlidingAction(
                id: "play", title: isPartWatched ? "Resume" : "Play", icon: "play.fill", isProminent: true
            ) {
                pickingStream = StreamOpen(fromStart: false)
            })
            if isPartWatched {
                actions.append(GlidingAction(id: "restart", title: "Restart", icon: "backward.end.fill") {
                    pickingStream = StreamOpen(fromStart: true)
                })
                // Takes the film off Continue Watching here and on the account.
                actions.append(GlidingAction(id: "clear", title: "Clear", icon: "minus.circle") {
                    let id = item.id
                    PlaybackProgress.clear(contentID: id)
                    withAnimation { progressVersion += 1 }
                    Task { await ContinueWatchingLoader.remove(contentID: id, session: session, profile: profiles.current) }
                })
            }
        }

        actions.append(GlidingAction(
            id: "list", title: isSaved ? "In My List" : "My List", icon: isSaved ? "checkmark" : "plus"
        ) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                library.toggle(item, addonBaseURL: selection.addonBaseURL)
            }
        })
        #if os(macOS)
        if !people.isEmpty {
            actions.append(GlidingAction(
                id: "cast", title: "Cast", icon: "person.2.fill",
                people: Array(people.prefix(6)), openPerson: { openPerson = $0 }
            ) {
                showsCast = true
            })
        }
        #endif
        actions.append(GlidingAction(id: "share", title: "Share", icon: "square.and.arrow.up") {
            SharePresenter.share(shareText)
        })
        return actions
    }

    /// How far into the film, or the episode Play resumes, the viewer is.
    private var watchedProgress: PlaybackProgress.Entry? {
        _ = progressVersion
        let id: String
        if isSeries {
            guard let resumeEpisode else { return nil }
            id = resumeEpisode.id
        } else {
            guard movieResumePoint != nil else { return nil }
            id = item.id
        }
        return PlaybackProgress.inProgress().first { $0.key == "\(item.type)|\(id)" }?.entry
    }

    /// Known before the episodes are, so a show never offers a film's Play.
    private var isSeries: Bool { detail?.seasons.isEmpty == false || item.type.lowercased() == "series" }

    private var firstEpisode: MetaVideo? {
        let seasons = detail?.seasons ?? []
        return (seasons.first { $0.season > 0 } ?? seasons.first)?.episodes.first
    }

    /// The episode this viewer carries on with: the one left part-way, or the
    /// one after the last they finished.
    private var upNext: (episode: MetaVideo, isResume: Bool)? {
        _ = progressVersion
        guard let seasons = detail?.seasons, !seasons.isEmpty else { return nil }
        return PlaybackProgress.upNext(type: item.type, seasons: seasons)
    }

    private var resumeEpisode: MetaVideo? { upNext?.episode }

    /// Where a part-watched film was left, keyed exactly as the player records
    /// it. Nil for a film never started, or one barely begun.
    private var movieResumePoint: Double? {
        _ = progressVersion
        guard let seconds = PlaybackProgress.position(for: "\(item.type)|\(item.id)"),
              seconds > 5 else { return nil }
        return seconds
    }

    private var shareText: String {
        let name = detail?.name ?? item.name
        if item.id.hasPrefix("tt") {
            return "\(name) — https://www.imdb.com/title/\(item.id)/"
        }
        return name
    }

    // MARK: Blocks

    @ViewBuilder
    private var synopsisBlock: some View {
        if let synopsis {
            let lines = 4
            #if os(macOS)
            let isLong = synopsis.count > 340
            #else
            let isLong = synopsis.count > 170
            #endif

            VStack(spacing: 8) {
                Text(synopsis)
                    #if os(macOS)
                    .font(.system(size: 16))
                    .multilineTextAlignment(.center)
                    #else
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #endif
                    .lineSpacing(3)
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(synopsisExpanded || !isLong ? nil : lines)
                    .fixedSize(horizontal: false, vertical: true)

                if isLong {
                    Button(synopsisExpanded ? "Less" : "More") {
                        withAnimation(.easeInOut(duration: 0.2)) { synopsisExpanded.toggle() }
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
                }
            }
            .frame(maxWidth: Phone.readableWidth)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 20)
        } else if failed {
            Text("Couldn't load details for this title.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 20)
        }
    }

    /// The episode row, above the cast: on a series page this is the main
    /// thing to act on, so it sits on the page rather than behind a sheet.
    @ViewBuilder
    private var episodesBlock: some View {
        let seasons = detail?.seasons ?? []

        if !seasons.isEmpty {
            let active = chosenSeason ?? resumeEpisode?.season
                ?? (seasons.first { $0.season > 0 } ?? seasons.first)?.season
            let episodes = seasons.first { $0.season == active }?.episodes ?? []
            let progress = Dictionary(
                PlaybackProgress.inProgress().map { ($0.key, $0.entry.seconds / $0.entry.duration) },
                uniquingKeysWith: { first, _ in first }
            )

            VStack(alignment: .leading, spacing: 14) {
                Text("Episodes")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, sidePadding)

                #if os(macOS)
                EpisodeListMac(
                    item: item, seasons: seasons, active: active, resume: resumeEpisode,
                    baseURL: selection.addonBaseURL, progress: progress,
                    choose: { chosenSeason = $0 }, play: { playingVideo = $0 }
                )
                .padding(.horizontal, sidePadding)
                #else
                if seasons.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(seasons, id: \.season) { season in
                                seasonButton(season.season, isActive: season.season == active)
                            }
                        }
                        .padding(.horizontal, sidePadding)
                        .padding(.vertical, 2)
                    }
                }

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(episodes) { episode in
                                EpisodeCard(
                                    episode: episode,
                                    addonBaseURL: selection.addonBaseURL,
                                    progress: progress["\(item.type)|\(episode.id)"]
                                ) {
                                    playingVideo = episode
                                }
                                .id(episode.id)
                            }
                        }
                        .padding(.horizontal, sidePadding)
                        .padding(.vertical, 6)
                    }
                    .onAppear {
                        guard let resumeEpisode, resumeEpisode.id != episodes.first?.id,
                              episodes.contains(where: { $0.id == resumeEpisode.id }) else { return }
                        proxy.scrollTo(resumeEpisode.id, anchor: .center)
                    }
                }
                // A fresh row per season, so each opens at its own start.
                .id(active)
                .transition(.opacity)
                #endif
            }
        }
    }

    #if !os(macOS)
    /// Glass, with one white highlight that glides to the open season.
    private func seasonButton(_ season: Int, isActive: Bool) -> some View {
        Button {
            withAnimation(.smooth(duration: 0.28)) { chosenSeason = season }
        } label: {
            Text(season == 0 ? "Specials" : "Season \(season)")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isActive ? .black : .white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background {
                    if isActive {
                        Capsule().fill(.white).matchedGeometryEffect(id: "season", in: seasonRow)
                    } else {
                        Color.clear
                            .glassEffect(.regular, in: .capsule)
                            .overlay { Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1) }
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
    #endif

    @ViewBuilder
    private var castBlock: some View {
        let names = detail?.cast ?? []
        if !people.isEmpty || !names.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Cast")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, sidePadding)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        if people.isEmpty {
                            // Bare names, from the addon: nobody to look up.
                            ForEach(names.prefix(12), id: \.self) { name in
                                CastChip(name: name, photoURL: castPhotos[name.lowercased()])
                            }
                        } else {
                            ForEach(people.prefix(20)) { member in
                                Button { openPerson = member } label: {
                                    CastChip(name: member.name, photoURL: member.profileURL)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.pressable)
                                .accessibilityLabel(member.name)
                                .accessibilityHint("Shows their films and series")
                            }
                        }
                    }
                    .padding(.horizontal, sidePadding)
                }
                // A face grows past the row's edge under the cursor.
                .scrollClipDisabled()
            }
        }
    }

    @ViewBuilder
    private var moreLikeThisBlock: some View {
        let items = moreLikeThis
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("More Like This")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, sidePadding)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Phone.posterSpacing) {
                        ForEach(items) { candidate in
                            PosterCard(
                                item: candidate,
                                addonBaseURL: selection.addonBaseURL,
                                width: (Phone.posterWidth * 0.88).rounded()
                            ) {
                                related = MetaSelection(
                                    item: candidate,
                                    addonBaseURL: selection.addonBaseURL,
                                    related: selection.related
                                )
                            }
                        }
                    }
                    .padding(.horizontal, sidePadding)
                }
            }
        }
    }

    @ViewBuilder
    private var factSheet: some View {
        let entries = factEntries
        if !entries.isEmpty {
            #if os(macOS)
            let layout = AnyLayout(HStackLayout(alignment: .top, spacing: 56))
            #else
            let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            #endif

            layout {
                ForEach(entries, id: \.label) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.label)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.5))

                        Text(entry.value)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, sidePadding)
            .padding(.top, 8)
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
        if let release = (detail?.releaseInfo ?? item.releaseInfo)?.trimmed.nilWhenEmpty {
            entries.append(("Released", release))
        }
        return entries
    }
}

// MARK: - Pieces

/// Addons send cast as plain names with no photos — `photoURL`, when TMDB or
/// Wikipedia has matched one (see `DetailView.loadCastPhotos`), is what turns
/// this from a monogram into an actual portrait.
private struct CastChip: View {
    @Environment(\.palette) private var palette
    let name: String
    #if os(macOS)
    static let face: CGFloat = 84
    static let nameFont = Font.system(size: 13, weight: .medium)
    #else
    static let face: CGFloat = 56
    static let nameFont = Font.caption2
    #endif
    var photoURL: URL?
    @State private var isHovered = false

    private var initials: String {
        name.split(separator: " ").prefix(2)
            .compactMap { $0.first.map(String.init) }
            .joined()
            .uppercased()
    }

    @ViewBuilder private var monogram: some View {
        Text(initials)
            .font(.headline)
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: Self.face, height: Self.face)
            .background {
                LinearGradient(
                    colors: [
                        palette.accent.opacity(0.35),
                        palette.accentVariant.opacity(0.2),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
    }

    var body: some View {
        VStack(spacing: 6) {
            Group {
                // `AsyncImage(url: nil)` reports `.empty`, not `.failure`, so
                // the monogram fallback only fires on a real load failure —
                // no photo at all has to be handled up front instead.
                if let photoURL {
                    RemoteImage(url: photoURL, contentMode: .fill) { AnyView(monogram) }
                } else {
                    monogram
                }
            }
            .frame(width: Self.face, height: Self.face)
            .clipShape(Circle())
            .overlay { Circle().stroke(.white.opacity(isHovered ? 0.9 : 0.16), lineWidth: isHovered ? 2 : 1) }
            .scaleEffect(isHovered ? 1.08 : 1)
            .animation(.smooth(duration: 0.2), value: isHovered)

            Text(name)
                .font(Self.nameFont)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(width: Self.face + 20)
        }
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
    }
}

#if !os(macOS)
/// One episode in the row: the still, the number and title, a line of synopsis.
private struct EpisodeCard: View {
    let episode: MetaVideo
    let addonBaseURL: String
    let progress: Double?
    let action: () -> Void

    private let width: CGFloat = 232
    private let headingFont = Font.subheadline.weight(.semibold)
    private let overviewFont = Font.caption

    private var thumbnailURL: URL? {
        guard let thumbnail = episode.thumbnail?.trimmed, !thumbnail.isEmpty else { return nil }
        return AddonClient.resolve(thumbnail, relativeTo: addonBaseURL)
    }

    private var heading: String {
        guard let number = episode.episode else { return episode.displayTitle }
        return "\(number). \(episode.title?.trimmed.nilWhenEmpty ?? "Episode \(number)")"
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RemoteImage(url: thumbnailURL) {
                        AnyView(
                            ZStack {
                                Color.white.opacity(0.05)
                                Image(systemName: "play.rectangle")
                                    .font(.title)
                                    .foregroundStyle(.white.opacity(0.25))
                            }
                        )
                    }
                    .frame(width: width, height: (width * 9 / 16).rounded())
                    .clipped()

                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(radius: 8)
                }
                .frame(width: width, height: (width * 9 / 16).rounded())
                .overlay(alignment: .bottomLeading) {
                    if let progress {
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.black.opacity(0.5))
                            Rectangle().fill(.white).frame(width: width * min(max(progress, 0), 1))
                        }
                        .frame(height: 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 1)
                }

                Text(heading)
                    .font(headingFont)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let overview = episode.overview?.trimmed.nilWhenEmpty {
                    Text(overview)
                        .font(overviewFont)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
#endif
