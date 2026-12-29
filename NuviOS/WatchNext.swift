import AVFoundation
import Combine
import SwiftUI

/// The profile's "Post-play Recommendations" switch from the account's TV
/// settings, kept on the device so the end of a film never waits for it.
@MainActor
enum PostPlaySetting {
    static let feature = "player_settings"
    static let key = "post_play_recommendations_enabled"
    private static let storageKey = "postPlayRecommendationsEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: storageKey) as? Bool ?? true
    }

    static func remember(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: storageKey)
    }
}

/// A title picked on the Watch Next screen, addressed to the page the film
/// was played from, so no other open page answers.
struct WatchNextChoice {
    static let picked = Notification.Name("nuvioWatchNextPicked")

    let pageID: UUID
    let selection: MetaSelection
}

/// What to offer when a film ends.
@MainActor
enum WatchNext {
    static let limit = 5

    /// TMDB's recommendations for the film, or its neighbours from the row it
    /// was opened from when TMDB has none or there is no key.
    static func titles(for request: PlaybackRequest) async -> [MetaItem] {
        let filmID = request.resumeKey.split(separator: "|", maxSplits: 1).last.map(String.init) ?? ""
        var found: [MetaItem] = []
        if filmID.hasPrefix("tt") {
            found = await UpcomingTitles.shared.similar(
                toIMDb: filmID, media: "movie",
                apiKey: TmdbSettings.shared.effectiveAPIKey,
                limit: limit, releasedOnly: true, withLogos: true
            )
        }
        if found.isEmpty {
            let genres = Set(request.genres.map { $0.lowercased() })
            let films = request.relatedTitles.filter { $0.type == "movie" && $0.background?.isEmpty == false }
            let matching = films.filter { $0.genres.contains { genres.contains($0.lowercased()) } }
            found = matching.isEmpty ? films : matching
        }
        return Array(found.filter { $0.id != filmID }.prefix(limit))
    }
}

/// Runs the Watch Next carousel: a title's artwork, then its trailer, then the
/// next title, and out after the last.
@MainActor
final class WatchNextReel: ObservableObject {
    @Published private(set) var index = 0
    @Published private(set) var player: AVPlayer?
    /// The trailer's first frame is up, so the artwork can give way to it.
    @Published private(set) var isShowingTrailer = false
    /// How far through the title's turn the carousel is, 0 to 1.
    @Published private(set) var progress: Double = 0
    @Published var isMuted: Bool { didSet { player?.isMuted = isMuted || runsInSimulator } }

    let items: [MetaItem]
    private let onEnd: () -> Void
    private var turn: Task<Void, Never>?

    /// The artwork's moment before the trailer comes in over it.
    private static let stillTime: Double = 1.5
    /// How long a title with no trailer is held.
    private static let holdTime: Double = 8
    /// How long a trailer has to show its first frame, or move again after it
    /// stalls, before the carousel stops waiting for it.
    private static let patience: Double = 12

    init(items: [MetaItem], startsMuted: Bool, onEnd: @escaping () -> Void) {
        self.items = items
        self.isMuted = startsMuted
        self.onEnd = onEnd
    }

    func start() { show(0) }

    func next() {
        if index + 1 < items.count { show(index + 1) } else { stop(); onEnd() }
    }

    func previous() { show(max(index - 1, 0)) }

    func show(_ newIndex: Int) {
        guard items.indices.contains(newIndex) else { return }
        stop()
        withAnimation(.easeInOut(duration: 0.5)) { index = newIndex }
        let item = items[newIndex]
        turn = Task { [weak self] in await self?.run(item) }
    }

    func stop() {
        turn?.cancel()
        turn = nil
        clearPlayer()
        progress = 0
    }

    func trailerDidAppear(_ shown: AVPlayer) {
        guard shown === player, !isShowingTrailer else { return }
        withAnimation(.easeInOut(duration: 0.8)) { isShowingTrailer = true }
    }

    private func clearPlayer() {
        player?.pause()
        player = nil
        isShowingTrailer = false
    }

    private func run(_ item: MetaItem) async {
        async let found = TrailerioClient.shared.trailers(
            imdbID: item.id, type: item.type,
            bases: TmdbSettings.shared.trailerBases, purpose: .preview
        )
        try? await Task.sleep(for: .seconds(Self.stillTime))
        let trailers = await found
        guard !Task.isCancelled else { return }

        // The first that plays; the second is there for a dead link.
        for trailer in trailers.prefix(2) {
            if await play(trailer.url) {
                if !Task.isCancelled { next() }
                return
            }
            guard !Task.isCancelled else { return }
        }

        let began = Date()
        while !Task.isCancelled, progress < 1 {
            progress = min(Date().timeIntervalSince(began) / Self.holdTime, 1)
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !Task.isCancelled { next() }
    }

    /// Plays a trailer through. False when it never got going.
    private func play(_ url: URL) async -> Bool {
        let playerItem = AVPlayerItem(url: url)
        let current = AVPlayer(playerItem: playerItem)
        current.isMuted = isMuted || runsInSimulator
        player = current
        current.play()

        var lastTime = 0.0
        var lastMoved = Date()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return true }
            let time = current.currentTime().seconds
            if time > lastTime {
                lastTime = time
                lastMoved = Date()
            }
            let length = playerItem.duration.seconds
            if length.isFinite, length > 0 {
                progress = min(time / length, 1)
                if time >= length - 0.25 { return true }
            }
            // Another app or the system can pause it; that isn't a dead link.
            if current.timeControlStatus == .paused, playerItem.status == .readyToPlay { current.play() }
            if playerItem.status == .failed || Date().timeIntervalSince(lastMoved) > Self.patience {
                let hadStarted = lastTime > 1
                clearPlayer()
                progress = 0
                return hadStarted
            }
        }
        return true
    }
}

/// Fills the player once a film is over: a carousel of what to watch next,
/// each title's trailer playing across the whole screen in turn.
struct WatchNextScreen: View {
    let addonBaseURL: String
    let open: (MetaItem) -> Void
    let close: () -> Void

    @StateObject private var reel: WatchNextReel
    @FocusState private var detailsFocused: Bool

    init(
        items: [MetaItem], addonBaseURL: String, startsMuted: Bool,
        open: @escaping (MetaItem) -> Void, close: @escaping () -> Void
    ) {
        self.addonBaseURL = addonBaseURL
        self.open = open
        self.close = close
        _reel = StateObject(wrappedValue: WatchNextReel(items: items, startsMuted: startsMuted, onEnd: close))
    }

    private var item: MetaItem { reel.items[reel.index] }
    private var isLast: Bool { reel.index == reel.items.count - 1 }

    var body: some View {
        GeometryReader { proxy in
            let isShort = proxy.size.height < 520
            let inset = max(24, proxy.size.width * 0.05)

            ZStack(alignment: .bottomLeading) {
                stage
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()

                Text("Watch Next")
                    .font(.title3.weight(.semibold))
                    .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
                    .padding(.leading, inset)
                    .padding(.top, 48)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                VStack(alignment: .leading, spacing: isShort ? 12 : 22) {
                    // One title's copy leaves before the next one's arrives.
                    ZStack(alignment: .bottomLeading) {
                        about(isShort: isShort)
                            .id(item.id)
                            .transition(.asymmetric(
                                insertion: .opacity.animation(.easeIn(duration: 0.3).delay(0.25)),
                                removal: .opacity.animation(.easeOut(duration: 0.2))
                            ))
                    }
                    .frame(maxWidth: min(proxy.size.width * 0.6, 900), alignment: .leading)
                    controls
                    turns
                }
                .padding(.horizontal, inset)
                .padding(.bottom, isShort ? 20 : 44)
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) { closeButton }
        .foregroundStyle(.white)
        .onAppear {
            reel.start()
            detailsFocused = true
        }
        .onDisappear { reel.stop() }
        #if os(iOS)
        .highPriorityGesture(
            DragGesture(minimumDistance: 30).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                if value.translation.width < 0 { reel.next() } else { reel.previous() }
            }
        )
        #endif
    }

    // MARK: Picture

    private var stage: some View {
        ZStack {
            RemoteImage(url: AddonClient.resolve(item.background ?? item.poster, relativeTo: addonBaseURL)) {
                Color.black
            }
            .id(item.id)
            .transition(.opacity)

            if let player = reel.player {
                HeroVideoSurface(player: player) { reel.trailerDidAppear(player) }
                    .id(ObjectIdentifier(player))
                    .opacity(reel.isShowingTrailer ? 1 : 0)
                    .allowsHitTesting(false)
            }

            // Lighter once the trailer is up: the picture is the point then.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.35),
                    .init(color: .black.opacity(0.85), location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .leading, endPoint: .center)
                .opacity(reel.isShowingTrailer ? 0.35 : 1)
        }
    }

    // MARK: Copy

    private func about(isShort: Bool) -> some View {
        VStack(alignment: .leading, spacing: isShort ? 4 : 10) {
            title(isShort: isShort)
            HStack(spacing: 14) {
                if let year = item.releaseInfo?.trimmed.nilWhenEmpty { Text(year) }
                if let rating = item.imdbRating?.trimmed.nilWhenEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "star.fill").imageScale(.small)
                        Text(rating)
                    }
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.white.opacity(0.8))
            // Steps aside for the trailer, as the copy on Home does.
            if !isShort, !reel.isShowingTrailer, let text = item.description?.trimmed.nilWhenEmpty {
                Text(text)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(3)
                    .transition(.opacity)
            }
        }
        .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
    }

    /// The film's own logo, or its name in type when it has none.
    @ViewBuilder
    private func title(isShort: Bool) -> some View {
        if let logo = item.logo?.trimmed.nilWhenEmpty,
           let url = AddonClient.resolve(logo, relativeTo: addonBaseURL) {
            let height = (isShort ? 0.55 : 1) * (reel.isShowingTrailer ? 0.7 : 1) * Self.logoHeight
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else if phase.error != nil {
                    typedTitle(isShort: isShort)
                } else {
                    Color.clear
                }
            }
            .id(url)
            .frame(width: height * 3.2, height: height, alignment: .bottomLeading)
            .accessibilityLabel(item.name)
        } else {
            typedTitle(isShort: isShort)
        }
    }

    private func typedTitle(isShort: Bool) -> some View {
        Text(item.name)
            .font(isShort ? .title.weight(.bold) : .system(size: Self.titleSize, weight: .bold))
            .lineLimit(2)
            .minimumScaleFactor(0.7)
    }

    private static var logoHeight: CGFloat {
        #if os(tvOS)
        220
        #else
        130
        #endif
    }

    private static var titleSize: CGFloat {
        #if os(tvOS)
        84
        #else
        48
        #endif
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 12) {
            Button { open(item) } label: {
                WatchNextPill(isProminent: true) { Label("Details", systemImage: "info.circle.fill") }
            }
            .focused($detailsFocused)

            if reel.index > 0 {
                Button { reel.previous() } label: {
                    WatchNextPill { Image(systemName: "backward.end.fill") }
                }
                .accessibilityLabel("Previous film")
                .modifier(ArrowShortcut(key: .leftArrow))
            }

            Button { reel.next() } label: {
                WatchNextPill { Image(systemName: isLast ? "xmark" : "forward.end.fill") }
            }
            .accessibilityLabel(isLast ? "Finish" : "Next film")
            .modifier(ArrowShortcut(key: .rightArrow))

            Button { reel.isMuted.toggle() } label: {
                WatchNextPill {
                    Image(systemName: reel.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
            }
            .accessibilityLabel(reel.isMuted ? "Unmute trailer" : "Mute trailer")
        }
        .buttonStyle(.pressable)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    /// One bar a title, filling as its trailer plays.
    private var turns: some View {
        HStack(spacing: 8) {
            ForEach(reel.items.indices, id: \.self) { position in
                let fill = position < reel.index ? 1 : (position == reel.index ? reel.progress : 0)
                Capsule()
                    .fill(.white.opacity(0.28))
                    .overlay(alignment: .leading) {
                        GeometryReader { bar in
                            Capsule().fill(.white).frame(width: bar.size.width * fill)
                        }
                    }
                    .clipShape(.capsule)
                    .frame(width: 56, height: 4)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Film \(reel.index + 1) of \(reel.items.count)")
    }

    /// The television's remote has Back.
    @ViewBuilder
    private var closeButton: some View {
        #if !os(tvOS)
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(.black.opacity(0.45), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Close")
        .padding(24)
        .padding(.top, 16)
        #endif
    }
}

/// A control on the Watch Next screen, turning white under focus like the
/// player's own.
private struct WatchNextPill<Content: View>: View {
    var isProminent = false
    @ViewBuilder let content: Content
    @Environment(\.isFocused) private var isFocused

    private var isLit: Bool {
        #if os(tvOS)
        isFocused
        #else
        isProminent
        #endif
    }

    private static var height: CGFloat {
        #if os(tvOS)
        66
        #else
        44
        #endif
    }

    var body: some View {
        content
            .font(.callout.weight(.semibold))
            .foregroundStyle(isLit ? .black : .white)
            .padding(.horizontal, isProminent ? Self.height * 0.5 : 0)
            .frame(minWidth: Self.height, minHeight: Self.height)
            .background(isLit ? Color.white : .black.opacity(0.4), in: .capsule)
            .contentShape(.capsule)
    }
}

private struct ArrowShortcut: ViewModifier {
    let key: KeyEquivalent

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
        #else
        content.keyboardShortcut(key, modifiers: [])
        #endif
    }
}
