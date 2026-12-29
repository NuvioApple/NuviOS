#if os(iOS) || os(macOS) || os(tvOS)
import SwiftUI
import Combine

/// One tab's worth of catalogs.
///
/// Home opens on a full-bleed billboard — the shape Netflix, Disney+ and the
/// Apple TV app all open with — and everything below it is rows of artwork.
/// The Movies and Series tabs are the same data narrowed to one content type,
/// with a genre bar instead of a billboard.
struct BrowseScreen: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var library: LibraryStore
    #if os(tvOS)
    @EnvironmentObject private var tmdb: TmdbSettings
    #endif
    @ObservedObject var model: HomeViewModel

    /// Which destination this screen is, so a press on that destination in
    /// the shell's bar can bring it back to its root.
    let tab: RootTab
    /// `nil` on Home; a Stremio content type on the other tabs.
    let filter: String?
    let title: String
    let showsHero: Bool

    @Environment(\.palette) private var palette
    @Environment(\.shellBarPress) private var barPress

    @State private var selected: MetaSelection?
    @State private var openFolder: OpenFolder?
    @State private var scrollProgress: Double = 0
    @State private var genre: String?
    #if os(tvOS)
    @State private var heroFocus = HeroFocus()
    /// Bumped when focus returns to the hero, to scroll back up to it.
    @State private var heroReturn = 0
    /// Home only: focus has gone down into the rows, so the carousel has
    /// folded into the fixed hero. Up past the first row unfolds it again.
    @State private var inRows = false
    @Namespace private var focusSpace
    #endif

    private var hasBillboard: Bool { showsHero && !showsPinnedStage && !model.heroItems.isEmpty }

    /// Whether the fixed stage is up: always on Movies and Series, and on Home
    /// once focus has left the carousel for the rows.
    private var showsPinnedStage: Bool {
        #if os(tvOS)
        usesPinnedHero && (!showsHero || inRows)
        #else
        false
        #endif
    }

    /// The "fixed hero" setting: a stage pinned above the shelves that shows
    /// whatever poster has focus. TV only; on Home it replaces the carousel.
    private var usesPinnedHero: Bool {
        #if os(tvOS)
        tmdb.pinnedHero
        #else
        false
        #endif
    }

    #if os(tvOS)
    /// How much of the shelves' top edge is covered under the fixed stage:
    /// enough to hide the row above, short of where any row's title starts.
    static let pinnedRowGap: CGFloat = 14

    private static func isMovingToTabBar(_ note: Notification) -> Bool {
        let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
        var view = context?.nextFocusedView
        while let current = view {
            // Matched by name: the bar is a private class on recent systems.
            if current is UITabBar || String(describing: Swift.type(of: current)).contains("TabBar") { return true }
            if current is UIScrollView { return false }
            view = current.superview
        }
        return false
    }

    /// What the pinned stage shows before any card has focus: the featured
    /// titles, narrowed to this tab's type, or else the first row's titles.
    private var pinnedFallback: [HeroItem] {
        let featured = model.heroItems.filter { filter == nil || $0.item.type == filter }
        if !featured.isEmpty { return featured }
        guard let row = rows.first else { return [] }
        return row.items.prefix(8).map { HeroItem(item: $0, addonBaseURL: row.addonBaseURL) }
    }
    #endif

    /// The TV hero is laid out in `LayoutMetrics`, which are derived from the
    /// space a screen actually has — the same measurement `Phone` reads.
    private var heroMetrics: LayoutMetrics {
        LayoutMetrics(width: Phone.width, height: Phone.height)
    }

    private var rows: [CatalogRow] {
        model.rows(matching: filter).map { row in
            guard let genre else { return row }
            var narrowed = row
            narrowed.content = .loaded(row.items.filter { item in
                item.genres.contains { $0.caseInsensitiveCompare(genre) == .orderedSame }
            })
            return narrowed
        }
        .filter { !$0.isEmptyAfterLoading && !(showsHero && $0.isInCollection) }
    }

    /// Home's rows picked for the viewer, recommendations first. The addon's
    /// own order holds within each kind.
    private var personalRows: [CatalogRow] {
        rows.filter { $0.personal == .recommendations }
            + rows.filter { $0.personal == .becauseYouWatched }
    }

    /// The addon's name, only where two rows would otherwise read the same.
    private func subtitle(for row: CatalogRow) -> String? {
        rows.contains { $0.id != row.id && $0.title == row.title } ? row.addonName : nil
    }

    /// The genres actually present in this tab's titles, most common first, so
    /// the bar never offers a filter that empties the screen.
    private var genres: [String] {
        var counts: [String: Int] = [:]
        for row in model.rows(matching: filter) {
            for item in row.items {
                for genre in item.genres where !genre.trimmed.isEmpty {
                    counts[genre.trimmed, default: 0] += 1
                }
            }
        }
        return counts
            .filter { $0.value >= 3 }
            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
            .prefix(14)
            .map(\.key)
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                // Flat, not the ambient glow: the billboard fades into the
                // page, and a tinted backdrop leaves a seam where it ends.
                palette.background.ignoresSafeArea()

                // Collections alone are enough to fill Home, even when the
                // addons' own catalogs came back empty.
                if rows.isEmpty, !(showsHero && !model.collections.isEmpty) {
                    placeholderOrEmpty
                } else {
                    content
                }

                topBar
            }
            .platformHiddenNavigationBar()
            .navigationDestination(item: $selected) { selection in
                TitleDetail(selection: selection)
            }
            .navigationDestination(item: $openFolder) { open in
                FolderScreen(open: open, addons: model.addons)
            }
            // Pressing Home while a folder is open goes home, rather than
            // leaving the folder sitting on top of the destination you just
            // asked for.
            .onChange(of: barPress) { _, press in
                guard press.tab == tab else { return }
                openFolder = nil
                selected = nil
            }
        }
        #if os(macOS)
        .withoutTopBarBlur()
        #endif
    }

    // MARK: Chrome

    /// Home carries no chrome at all: Nuvio doesn't put its name over the
    /// artwork, and the profile lives in the tab bar's trailing corner rather
    /// than up here. Movies and Series keep a plain title because they open on
    /// a row rather than on a billboard.
    @ViewBuilder
    private var topBar: some View {
        if !showsHero, !usesPinnedHero {
            FloatingTopBar(progress: 1) {
                AnyView(
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        #if os(macOS)
                        // Gone before the rows reach it, with no bar behind it.
                        .opacity(1 - min(1, scrollProgress * 6))
                        #endif
                )
            } trailing: {
                EmptyView()
            }
        }
    }

    // MARK: Content

    private var content: some View {
        #if os(tvOS)
        // One hero, pinned above the shelves — Peacock's TV layout. It shows
        // whichever title focus is on, trailer included, while the rows
        // scroll beneath it. Laid out by hand, edge to edge: the hero starts
        // at the top of the screen (its copy sits at the bottom, clear of the
        // tab bar) and the shelves run to the bottom edge.
        Group {
            // One VStack either way, so the shelves keep their identity (and
            // focus) when Home's carousel folds into the fixed stage.
            VStack(spacing: 0) {
                if showsPinnedStage {
                    // The fixed hero: it never scrolls, the shelves move under it.
                    PinnedHero(
                        items: pinnedFallback,
                        metrics: heroMetrics,
                        onFocus: showsHero ? {
                            inRows = false
                            heroReturn += 1
                        } : nil
                    )
                    .transition(.opacity)
                }
                // tvOS scroll views don't clip, so a row scrolled up past the
                // stage would still draw a sliver beneath it.
                shelves
                    .clipShape(Rectangle().inset(by: showsPinnedStage ? 0 : -4000))
                    // The focus engine parks a row a little below the stage, and
                    // the bottom edge of the row above showed in that gap.
                    .overlay(alignment: .top) {
                        if showsPinnedStage {
                            LinearGradient(
                                stops: [
                                    .init(color: palette.background, location: 0),
                                    .init(color: palette.background, location: 0.7),
                                    .init(color: palette.background.opacity(0), location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: Self.pinnedRowGap)
                            .allowsHitTesting(false)
                        }
                    }
            }
            .animation(.easeInOut(duration: 0.35), value: showsPinnedStage)
            .onChange(of: heroFocus.tick) { _, _ in
                if usesPinnedHero, showsHero, !inRows { inRows = true }
            }
            // Back jumps from the rows straight to the tab bar, past the stage
            // that would have handed focus to the carousel, so unfold it here.
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                guard inRows, selected == nil, openFolder == nil, Self.isMovingToTabBar(note) else { return }
                inRows = false
                heroReturn += 1
                // Again once the carousel has been laid out: the first scroll
                // lands short of the top, which leaves the tab bar off screen.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    if !inRows { heroReturn += 1 }
                }
            }
        }
        .focusScope(focusSpace)
        .ignoresSafeArea(edges: [.top, .bottom])
        .environment(heroFocus)
        // Play/Pause is the remote's one mute button.
        .onPlayPauseCommand { tmdb.trailerSound.toggle() }
        #else
        shelves
        #endif
    }

    private var shelves: some View {
        ScrollViewReader { proxy in
            shelfScroll
            #if os(tvOS)
                // The system parks a focused row wherever its own rules say,
                // which left the row's title half under the hero. Say where
                // instead: the row's top, just beneath the hero.
                .onChange(of: heroFocus.row) { _, row in
                    guard let row else { return }
                    // After the focus engine's own scroll, so ours is the one
                    // that sticks; otherwise its margin leaves the row parked
                    // low with the row above peeking under the hero.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        withAnimation(.easeOut(duration: 0.3)) {
                            proxy.scrollTo(row, anchor: .top)
                        }
                    }
                }
                // Home's carousel just folded away: the offset it left would
                // carry the focused row off the top, so put the row back.
                .onChange(of: inRows) { _, folded in
                    guard folded, let row = heroFocus.row else { return }
                    Task { @MainActor in
                        proxy.scrollTo(row, anchor: .top)
                        // And once more when it has finished folding: quick
                        // presses move focus mid-way, and the row was left
                        // with its title under the hero.
                        try? await Task.sleep(for: .milliseconds(450))
                        guard inRows, let row = heroFocus.row else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(row, anchor: .top)
                        }
                    }
                }
                .onChange(of: heroReturn) { _, _ in
                    withAnimation(.easeOut(duration: 0.3)) {
                        proxy.scrollTo("hero", anchor: .top)
                    }
                }
            #endif
        }
    }

    private var shelfScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Phone.shelfSpacing) {
                #if os(tvOS)
                if hasBillboard {
                    // The first page: a carousel of its own, with the top of
                    // the next row peeking beneath it.
                    HomeHero(
                        items: model.heroItems,
                        metrics: heroMetrics,
                        onOpen: { hero in
                            selected = MetaSelection(item: hero.item, addonBaseURL: hero.addonBaseURL)
                        },
                        onFocus: { heroReturn += 1 },
                        focusSpace: focusSpace
                    )
                    .id("hero")
                } else if !usesPinnedHero {
                    // Clears the floating bar, which is opaque on these tabs.
                    Color.clear.frame(height: 40)
                }
                #else
                if hasBillboard {
                    // A thumb gets the paging billboard with its muted trailer.
                    Billboard(items: model.heroItems, isOnScreen: scrollProgress < 0.4) { hero in
                        selected = MetaSelection(item: hero.item, addonBaseURL: hero.addonBaseURL)
                    }
                    .padding(.bottom, 2)
                } else {
                    // Clears the floating bar, which is opaque on these tabs.
                    Color.clear.frame(height: 40)
                }
                #endif

                if !showsHero, !genres.isEmpty {
                    GenreBar(genres: genres, selection: $genre)
                }

                // Where the viewer got to comes first: it is the row most
                // likely to be what they opened the app for.
                if showsHero, !model.continueWatching.isEmpty {
                    Shelf(title: "Continue Watching", items: model.continueWatching) { resume, _ in
                        ContinueWatchingCard(
                            item: resume,
                            width: (Phone.posterWidth * 1.62).rounded(),
                            cornerRadius: Phone.posterRadius
                        ) {
                            selected = MetaSelection(
                                item: resume.item,
                                addonBaseURL: resume.addonBaseURL
                            )
                        }
                        // Hold Select on the TV, long-press on a phone.
                        .contextMenu {
                            Button("Remove from Continue Watching", systemImage: "xmark.circle", role: .destructive) {
                                model.removeFromContinueWatching(resume, session: session, profile: profiles.current)
                            }
                        }
                    }
                }

                // Then what an addon picked for this viewer: recommendations,
                // and the rows built from what they watched.
                if showsHero {
                    ForEach(personalRows) { row in
                        catalogShelf(row, isFeatured: row.personal == .recommendations)
                    }
                }

                // The user's own shelves sit above the rest of the addons'
                // catalogs, the way pinned collections do upstream.
                if showsHero {
                    ForEach(model.collections) { collection in
                        CollectionShelf(collection: collection) { folder in
                            openFolder = OpenFolder(
                                collectionID: collection.id,
                                collectionTitle: collection.title,
                                folder: folder,
                                showAllTab: collection.showAllTab,
                                backdropURL: collection.backdropImageURL
                            )
                        }
                    }
                }

                ForEach(showsHero ? rows.filter { $0.personal == nil } : rows) { row in
                    catalogShelf(row)
                }
            }
            .padding(.bottom, Phone.tabBarClearance)
        }
        // Only the billboard is allowed under the status bar; without one, the
        // first row would slide beneath the top bar.
        // Under the fixed stage too: the tab bar would otherwise inset the
        // scroll view, leaving rows parked low and the first row's title
        // hidden beneath the stage.
        .ignoresSafeArea(edges: hasBillboard || showsPinnedStage ? .top : [])
        .scrollIndicators(.hidden)
        .trackingScrollProgress(over: 220, into: $scrollProgress)
        .refreshable { await model.refresh(session: session, profile: profiles.current) }
        // Coming back from a title is exactly when the shelf is out of date.
        .onChange(of: selected == nil) { _, dismissed in
            guard dismissed else { return }
            model.refreshContinueWatching(session: session, profile: profiles.current)
        }
        // And after playing something reached another way, such as Search.
        .onReceive(NotificationCenter.default.publisher(for: PlayerExit.saved)) { _ in
            guard showsHero else { return }
            model.refreshContinueWatching(session: session, profile: profiles.current)
        }
    }

    @ViewBuilder
    private func catalogShelf(_ row: CatalogRow, isFeatured: Bool = false) -> some View {
        let ranked = Self.isRanked(row.title)
        let landscape = ranked && isLandscapeRanked(row)
        // Ranked cards carry type on the artwork, so they get the larger size.
        let posterWidth = isFeatured || ranked ? Phone.featuredPosterWidth : Phone.posterWidth
        switch row.content {
        case .loading:
            VStack(alignment: .leading, spacing: 10) {
                ShelfHeader(title: row.title, subtitle: subtitle(for: row))
                HStack(spacing: Phone.posterSpacing) {
                    ForEach(0..<5, id: \.self) { _ in PosterPlaceholder(width: posterWidth, isLandscape: landscape) }
                }
                .padding(.horizontal, Phone.pagePadding)
            }
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                ShelfHeader(title: row.title, subtitle: subtitle(for: row))
                Text("This catalog didn't respond.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, Phone.pagePadding)
            }
        case .loaded(let items):
            Shelf(
                title: row.title,
                subtitle: subtitle(for: row),
                items: ranked ? Array(items.prefix(10)) : items
            ) { item, index in
                PosterCard(
                    item: item,
                    addonBaseURL: row.addonBaseURL,
                    rank: ranked ? index + 1 : nil,
                    isLandscape: landscape,
                    width: posterWidth
                ) {
                    selected = MetaSelection(
                        item: item,
                        addonBaseURL: row.addonBaseURL,
                        related: items
                    )
                }
                .contextMenu {
                    Button(
                        library.contains(item) ? "Remove from My List" : "Add to My List",
                        systemImage: library.contains(item) ? "minus.circle" : "plus.circle"
                    ) {
                        library.toggle(item, addonBaseURL: row.addonBaseURL)
                    }
                }
            }
        }
    }

    /// Every second ranked row shows landscape artwork, so a page of them
    /// alternates between posters and backdrops.
    private func isLandscapeRanked(_ row: CatalogRow) -> Bool {
        let ranked = rows.filter { Self.isRanked($0.title) }
        return (ranked.firstIndex { $0.id == row.id } ?? 0) % 2 == 1
    }

    /// Which rows get the glass numerals. A ranked row is one whose name
    /// already claims an order — anything else numbered would be a lie.
    private static func isRanked(_ title: String) -> Bool {
        let lowered = title.lowercased()
        return ["top 10", "top ten", "trending", "most watched"].contains { lowered.contains($0) }
    }

    @ViewBuilder
    private var placeholderOrEmpty: some View {
        if model.isLoading {
            ScrollView {
                VStack(alignment: .leading, spacing: Phone.shelfSpacing) {
                    Color.clear.frame(height: 44)

                    ForEach(0..<3, id: \.self) { _ in ShelfPlaceholder() }
                }
            }
            .allowsHitTesting(false)
        } else {
            EmptyState(
                message: model.loadError
                    ?? (genre.map { "Nothing in your catalogs is tagged \($0)." }
                        ?? "Nothing here yet. Your addons publish no \(title.lowercased()) catalogs.")
            ) {
                Task { await model.refresh(session: session, profile: profiles.current) }
            }
            .padding(.horizontal, Phone.pagePadding)
            .padding(.top, 90)
        }
    }
}

// MARK: - Billboard

/// The full-bleed feature at the top of Home: artwork to the screen edges,
/// the title's own logo, and the two controls every streaming app puts there.
/// It advances on its own so the screen has a pulse, and stops the moment a
/// finger touches it.
private struct Billboard: View {
    let items: [HeroItem]
    /// False once the page has been scrolled past the billboard — a trailer
    /// playing under the rows is just wasted battery.
    let isOnScreen: Bool
    let onSelect: (HeroItem) -> Void

    @State private var index = 0
    @State private var isInteracting = false
    /// Which page, if any, currently has a trailer on screen. The carousel
    /// holds while one plays, the way upstream waits for `onTrailerEnded`.
    @State private var trailerIndex: Int?

    private let advance = Timer.publish(every: 7, on: .main, in: .common).autoconnect()

    /// The hero pager.
    ///
    /// iOS and tvOS get a real paged `TabView`, which is what the style was
    /// written for. On the Mac there is no paged style, and a plain `TabView`
    /// there is not a pager at all but a tabbed *interface*: it draws a row of
    /// tab buttons above its content. These pages are tagged by index and have
    /// no labels to put in that row, so it came out as an empty capsule
    /// floating over the artwork — on top of the app's own dots, which already
    /// say the same thing. The Mac shows the current hero directly instead.
    /// The hero pager: one page at a time, crossfading, on the Mac and the
    /// phone alike. A drag across the artwork pages it by hand.
    private var pages: some View {
        ZStack {
            ForEach(Array(items.enumerated()), id: \.element.id) { offset, hero in
                if offset == index {
                    page(offset: offset, hero: hero)
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.45), value: index)
        #if !os(tvOS)
        .gesture(
            DragGesture(minimumDistance: 20).onEnded { value in
                if value.translation.width < -50 { step(1) } else if value.translation.width > 50 { step(-1) }
            }
        )
        #endif
        #if os(macOS)
        .onHover { isHovering = $0 }
        .onAppear { watchSwipes() }
        .onDisappear { stopWatchingSwipes() }
        #endif
    }

    #if os(macOS)
    /// A two-finger trackpad swipe arrives as horizontal scrolling, not a drag.
    @State private var isHovering = false
    @State private var swipeMonitor: Any?
    @State private var swipeTravel: CGFloat = 0
    @State private var swipeUsed = false

    private func watchSwipes() {
        guard swipeMonitor == nil else { return }
        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard isHovering, event.hasPreciseScrollingDeltas else { return event }
            if event.phase == .began { swipeTravel = 0; swipeUsed = false }
            // Only a mostly sideways gesture pages; vertical scrolling still scrolls.
            guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return event }
            swipeTravel += event.scrollingDeltaX
            if !swipeUsed, abs(swipeTravel) > 60 {
                swipeUsed = true
                step(swipeTravel < 0 ? 1 : -1)
            }
            if event.phase == .ended || event.phase == .cancelled { swipeTravel = 0; swipeUsed = false }
            return nil
        }
    }

    private func stopWatchingSwipes() {
        if let swipeMonitor { NSEvent.removeMonitor(swipeMonitor) }
        swipeMonitor = nil
    }
    #endif

    private func step(_ delta: Int) {
        guard items.count > 1 else { return }
        index = (index + delta + items.count) % items.count
    }

    private func page(offset: Int, hero: HeroItem) -> some View {
        BillboardPage(
            hero: hero,
            isCurrent: offset == index && isOnScreen,
            onTrailerChange: { isPlaying in
                trailerIndex = isPlaying ? offset : (trailerIndex == offset ? nil : trailerIndex)
            }
        ) { onSelect(hero) }
    }

    var body: some View {
        pages
        // Sized against the window, not just its width. A pure aspect ratio
        // fills the top of an iPhone nicely and then runs several screenfuls
        // deep in a wide, short Mac window; `billboardHeight` takes the
        // window's height into account as well.
        .frame(height: Phone.billboardHeight)
        .overlay(alignment: .bottom) {
            if items.count > 1 {
                PageIndicator(count: items.count, index: index)
                    .padding(.bottom, 10)
            }
        }
        // A stretchy header: pulling down grows the artwork rather than
        // exposing the background behind it.
        .visualEffect { view, geometry in
            let minY = geometry.frame(in: .scrollView).minY
            let height = max(geometry.size.height, 1)
            return view
                .scaleEffect(minY > 0 ? 1 + minY / height : 1, anchor: .bottom)
                .offset(y: minY > 0 ? -minY / 2 : 0)
        }
        .onReceive(advance) { _ in
            guard items.count > 1, !isInteracting, trailerIndex == nil else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                index = (index + 1) % items.count
            }
        }
        // A finger on the artwork stops the rotation until it lets go. A
        // remote has no drag to offer, and `DragGesture` doesn't exist there.
        #if !os(tvOS)
        .simultaneousGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { _ in isInteracting = true }
                .onEnded { _ in isInteracting = false }
        )
        #endif
    }
}

private struct BillboardPage: View {
    let hero: HeroItem
    /// The visible page. Only this one is allowed to fetch or play anything.
    let isCurrent: Bool
    let onTrailerChange: (Bool) -> Void
    let onTap: () -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var tmdb: TmdbSettings
    @Environment(\.palette) private var palette
    @Environment(\.scenePhase) private var scenePhase

    @State private var youTubeKey: String?
    @State private var isTrailerVisible = false
    @State private var isMuted = true

    private var backdropURL: URL? {
        AddonClient.resolve(hero.item.background ?? hero.item.poster, relativeTo: hero.addonBaseURL)
    }

    private var logoURL: URL? {
        guard let logo = hero.item.logo?.trimmed, !logo.isEmpty else { return nil }
        return AddonClient.resolve(logo, relativeTo: hero.addonBaseURL)
    }

    private var isSaved: Bool { library.contains(hero.item) }

    var body: some View {
        // The copy drives the layout and the artwork goes behind it: a `.fill`
        // image reports an enormous ideal size, so as a ZStack sibling it
        // would stretch the page instead of being cropped by it.
        VStack(spacing: 10) {
            Spacer(minLength: 0)

            HeroTag(hero: hero, size: (11 * min(Phone.scale, 1.3)).rounded())

            titleTreatment

            if !tagline.isEmpty, !isTrailerVisible {
                Text(tagline)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.7), radius: 4)
                    .lineLimit(1)
                    .padding(.horizontal, 20)
                    .transition(.opacity)
            }

            controls
                .padding(.top, 4)
                .padding(.bottom, Phone.billboardBottomInset)
        }
        .frame(maxWidth: Phone.billboardContentWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .background { backdrop }
        .overlay(alignment: .topTrailing) { muteButton }
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task(id: trailerTaskID) { await manageTrailer() }
        .onDisappear { stopTrailer() }
    }

    // MARK: Backdrop

    private var backdrop: some View {
        ZStack {
            RemoteImage(url: backdropURL)
                .opacity(isTrailerVisible ? 0 : 1)

            // tvOS has no WebKit, so the TV keeps the still backdrop.
            #if os(iOS) || os(macOS)
            if let youTubeKey {
                YouTubeTrailerView(
                    videoID: youTubeKey,
                    isMuted: isMuted,
                    onReady: {
                        withAnimation(.easeInOut(duration: 0.8)) { isTrailerVisible = true }
                        onTrailerChange(true)
                    },
                    onEnded: { stopTrailer() }
                )
                .opacity(isTrailerVisible ? 1 : 0)
                // The embed is 16:9 and the billboard is taller, so the
                // player is blown up and centre-cropped the way a backdrop
                // would be rather than squashed to fit.
                .aspectRatio(16 / 9, contentMode: .fill)
                .allowsHitTesting(false)
            }
            #endif

            // Two stops: one that keeps the type legible, one that melts the
            // artwork into the page rather than ending on a hard edge.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.15), location: 0.42),
                    .init(color: .black.opacity(0.72), location: 0.72),
                    .init(color: palette.background.opacity(0.96), location: 0.93),
                    .init(color: palette.background, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    @ViewBuilder
    private var muteButton: some View {
        if isTrailerVisible {
            Button {
                isMuted.toggle()
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .glassEffect(.regular, in: .circle)
            }
            .buttonStyle(.pressable)
            .padding(.top, 58)
            .padding(.trailing, Phone.pagePadding)
            .transition(.opacity)
            .accessibilityLabel(isMuted ? "Unmute trailer" : "Mute trailer")
        }
    }

    // MARK: Trailer

    /// Re-runs whenever anything that should start or stop a trailer changes.
    private var trailerTaskID: String {
        "\(isCurrent)|\(scenePhase == .active)|\(tmdb.canFetchTrailers)|\(tmdb.effectiveAPIKey.isEmpty)|\(hero.item.id)"
    }

    private func manageTrailer() async {
        // Trailer playback rides on a WebKit YouTube embed, and tvOS has no
        // WebKit at all, so there is nothing to manage there.
        #if os(tvOS)
        return
        #else
        guard isCurrent, scenePhase == .active, tmdb.canFetchTrailers else {
            stopTrailer()
            return
        }

        // The lookup goes first and the beat of stillness runs alongside it,
        // not after it. The round trips took longer than the carousel's
        // dwell, so the task was cancelled by the page turning before it ever
        // produced an id — the same race on every page, so no trailer ever
        // played. Overlapping them spends the pause we wanted anyway.
        async let resolved = TrailerService.shared.youTubeKey(
            for: hero.item,
            addonBaseURL: hero.addonBaseURL,
            apiKey: tmdb.effectiveAPIKey
        )
        async let beat: Void = Task.sleep(for: .seconds(0.8))

        let key = await resolved
        try? await beat
        guard !Task.isCancelled, isCurrent, let key else { return }

        isMuted = true
        youTubeKey = key
        // Claims the carousel now rather than once the embed reports playing:
        // loading the iframe API is itself a network round trip, and a page
        // turn in the middle of it throws the trailer away.
        onTrailerChange(true)

        // ...and releases it if the embed never actually starts. A video that
        // is age-gated, region-blocked or has embedding disabled would
        // otherwise hold the carousel on one page for good.
        try? await Task.sleep(for: .seconds(8))
        guard !Task.isCancelled, !isTrailerVisible else { return }
        stopTrailer()
        #endif
    }

    private func stopTrailer() {
        guard youTubeKey != nil || isTrailerVisible else { return }
        withAnimation(.easeInOut(duration: 0.4)) { isTrailerVisible = false }
        youTubeKey = nil
        isMuted = true
        onTrailerChange(false)
    }

    // MARK: Copy

    private var shareText: String {
        hero.item.id.hasPrefix("tt")
            ? "\(hero.item.name) — https://www.imdb.com/title/\(hero.item.id)/"
            : hero.item.name
    }

    private var tagline: String {
        var parts: [String] = []
        if let year = hero.item.releaseInfo?.trimmed, !year.isEmpty { parts.append(year) }
        parts.append(HomeViewModel.typeLabel(hero.item.type))
        parts.append(contentsOf: hero.item.genres.prefix(2))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var titleTreatment: some View {
        if let logoURL {
            AsyncImage(url: logoURL) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    typeset
                }
            }
            // Steps back while the trailer plays, so the picture carries the
            // stage — WatchGuide's hero does the same.
            .frame(
                maxWidth: Phone.billboardLogoWidth * (isTrailerVisible ? 0.6 : 1),
                maxHeight: Phone.billboardLogoHeight * (isTrailerVisible ? 0.6 : 1)
            )
            .animation(.easeInOut(duration: 0.5), value: isTrailerVisible)
        } else {
            typeset
        }
    }

    private var typeset: some View {
        Text(hero.item.name)
            .font(.system(size: Phone.billboardTitleSize, weight: .heavy, design: .rounded))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 24)
            .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
    }

    /// Details, My List and Share, in the same gliding row as a title's page.
    private var controls: some View {
        #if os(tvOS)
        EmptyView()
        #else
        GlidingActions(actions: [
            GlidingAction(id: "details", title: "Details", icon: "info.circle.fill", isProminent: true, perform: onTap),
            GlidingAction(
                id: "list", title: isSaved ? "In My List" : "My List", icon: isSaved ? "checkmark" : "plus"
            ) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                    library.toggle(hero.item, addonBaseURL: hero.addonBaseURL)
                }
            },
            GlidingAction(id: "share", title: "Share", icon: "square.and.arrow.up") {
                SharePresenter.share(shareText)
            },
        ])
        #endif
    }
}

private struct PageIndicator: View {
    let count: Int
    let index: Int

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<count, id: \.self) { position in
                Capsule()
                    .fill(.white.opacity(position == index ? 0.9 : 0.28))
                    .frame(width: position == index ? 16 : 5, height: 5)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: index)
    }
}

// MARK: - Genre bar

/// The chip row Netflix puts at the top of its Movies and TV tabs. Tapping the
/// active chip clears the filter.
private struct GenreBar: View {
    let genres: [String]
    @Binding var selection: String?

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(genres, id: \.self) { genre in
                    let isOn = selection == genre
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selection = isOn ? nil : genre
                        }
                    } label: {
                        Text(genre)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isOn ? palette.onAccent : .white.opacity(0.85))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassPill(tint: isOn ? palette.accent : nil)
                    }
                    .buttonStyle(.pressable)
                }
            }
            .padding(.horizontal, Phone.pagePadding)
        }
    }
}

// MARK: - Profile switcher

/// The short sheet behind the avatar in the top bar. The full "who's
/// watching" screen belongs to launch; this is the one-tap version.
struct ProfileSwitcherSheet: View {
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Who's watching?")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.top, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(profiles.profiles) { profile in
                        Button {
                            profiles.select(profile)
                            library.activate(profile: profile)
                            PlaybackProgress.activate(profile: profile)
                            dismiss()
                        } label: {
                            VStack(spacing: 8) {
                                ProfileAvatar(
                                    profile: profile,
                                    size: 66,
                                    isActive: profile.index == profiles.currentIndex
                                )
                                Text(profile.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(
                                        .white.opacity(profile.index == profiles.currentIndex ? 0.95 : 0.55)
                                    )
                                    .lineLimit(1)
                            }
                            .frame(width: 82)
                        }
                        .buttonStyle(.pressable)
                    }
                }
                .padding(.horizontal, 20)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}
#endif
