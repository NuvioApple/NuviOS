import SwiftUI
import Combine
import ImageIO

/// A stream that is still being opened while the player is already on screen.
///
/// It travels with the request rather than living in the source picker,
/// because the picker can be gone (on the Mac it always is) by the time the
/// stream is ready. Trailers play over it; without any, the player shows the
/// loading screen until it is done.
@MainActor
final class StreamOpening: ObservableObject {
    enum State {
        case working
        case ready(PlaybackRequest)
        case failed(String)
    }

    /// One source to try, with the request it becomes once it has an address.
    struct Candidate {
        let stream: Stream
        let request: PlaybackRequest
    }

    @Published private(set) var state: State = .working
    private var task: Task<Void, Never>?

    /// Peer-to-peer: each candidate in turn until one starts sending.
    static func torrents(_ candidates: [Candidate], season: Int?, episode: Int?) -> StreamOpening {
        let opening = StreamOpening()
        opening.task = Task { [weak opening] in
            for candidate in candidates {
                guard !Task.isCancelled, let magnet = TorrentPlayback.magnet(for: candidate.stream) else { continue }
                let kind = LoadChance.kind(of: candidate.stream)
                LoadingMeter.shared.enter(.connecting)
                do {
                    let result = try await TorrentPlayback.shared.open(
                        magnet: magnet, fileIndex: candidate.stream.fileIdx, season: season, episode: episode
                    ) { text in
                        guard let fraction = LoadingStatus.fraction(in: text) else { return }
                        Task { @MainActor in
                            if opening?.isWorking == true { LoadingMeter.shared.enter(.buffering(fraction)) }
                        }
                    }
                    guard !Task.isCancelled, let opening else {
                        TorrentPlayback.shared.stop()
                        return
                    }
                    opening.finish(candidate.request, url: result.url, mintedAt: nil, kind: kind)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    LoadChance.shared.record(kind, started: false)
                    print("[torrent] gave up: \(error.localizedDescription)")
                }
            }
            guard !Task.isCancelled else { return }
            opening?.state = .failed("This title wouldn't load. Try a different source.")
        }
        return opening
    }

    /// A debrid source, whose link is minted at the moment of playing.
    static func debrid(_ candidate: Candidate, resolve: StreamClientResolve, season: Int?, episode: Int?) -> StreamOpening {
        let opening = StreamOpening()
        LoadingMeter.shared.enter(.connecting)
        let service = resolve.debridService?.displayName ?? "That service"
        opening.task = Task { [weak opening] in
            let result = await DebridResolver.resolve(
                resolve, season: season ?? resolve.season, episode: episode ?? resolve.episode
            )
            guard !Task.isCancelled, let opening else { return }
            switch result {
            case .resolved(let url, _):
                opening.finish(candidate.request, url: url, mintedAt: Date(), kind: .ready)
            case .missingKey:
                opening.state = .failed("\(service) isn't set up on this account.")
            case .notCached:
                opening.state = .failed("\(service) doesn't have this ready to stream. Try a different source.")
            case .unavailable, .failed:
                opening.state = .failed("Couldn't get a download link for that source. Try a different one.")
            }
        }
        return opening
    }

    /// The viewer left. Whatever was being opened is let go.
    func cancel() {
        task?.cancel()
        task = nil
    }

    private var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    private func finish(_ request: PlaybackRequest, url: URL, mintedAt: Date?, kind: LoadChance.Kind) {
        var ready = request
        ready.url = url
        ready.mintedAt = mintedAt
        ready.opening = nil
        LoadChance.shared.begin(url: url, kind: kind)
        LoadingMeter.shared.enter(.starting)
        state = .ready(ready)
    }
}

nonisolated extension StreamOpening: Equatable {
    static func == (a: StreamOpening, b: StreamOpening) -> Bool { a === b }
}

// MARK: - The percentage

/// One number for the whole wait, from looking for a source to first picture.
///
/// Buffering is a real measurement. The other stages have nothing to measure,
/// so the number eases towards that stage's end and waits there. It never
/// goes backwards, and never reads 100 before there is a picture.
@MainActor
final class LoadingMeter {
    static let shared = LoadingMeter()

    enum Stage: Equatable {
        case searching, connecting, buffering(Double), starting

        var words: String {
            switch self {
            case .searching: "Finding the best stream"
            case .connecting: "Connecting"
            case .buffering: "Loading"
            case .starting: "Almost ready"
            }
        }
        /// Where the number is heading, and how many seconds it takes to get
        /// most of the way there.
        var target: (end: Double, pace: Double) {
            switch self {
            case .searching: (0.30, 5)
            case .connecting: (0.50, 9)
            case .buffering(let fraction): (0.50 + 0.40 * min(max(fraction, 0), 1), 0.6)
            case .starting: (0.99, 5)
            }
        }
    }

    private(set) var stage: Stage = .searching
    /// The loading screen has been up during this wait, so the next one to
    /// take over carries on instead of fading in again.
    var isShowing = false
    private var from = 0.0
    private var since = Date()

    func restart() {
        stage = .searching
        from = 0
        since = Date()
    }

    func enter(_ next: Stage) {
        guard next != stage else { return }
        let now = Date()
        from = value(at: now)
        since = now
        stage = next
    }

    func value(at date: Date) -> Double {
        let (end, pace) = stage.target
        guard end > from else { return from }
        return from + (end - from) * (1 - exp(-max(0, date.timeIntervalSince(since)) / pace))
    }
}

// MARK: - The screen

/// The full-screen wait: the title's own artwork, and a thin ring that fills
/// around the percentage. One number, one line of words, nothing else.
struct CinemaLoadingScreen: View {
    let title: String
    var subtitle: String?
    var artwork: URL?
    var logo: URL?
    var buttonTitle = "Cancel"
    var action: (() -> Void)?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = LoadingMeter.shared.isShowing

    #if os(tvOS)
    private let unit: CGFloat = 1.75
    #else
    private let unit: CGFloat = 1
    #endif
    private var ringSize: CGFloat { 104 * unit }
    private var lineWidth: CGFloat { 3.5 * unit }

    var body: some View {
        ZStack {
            Color.black
            backdrop
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                heading
                TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                    let meter = LoadingMeter.shared
                    VStack(spacing: 18 * unit) {
                        ring(meter.value(at: timeline.date), at: timeline.date)
                        Text(meter.stage.words)
                            .font(.system(size: 14 * unit, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .contentTransition(.opacity)
                            .animation(.easeInOut(duration: 0.3), value: meter.stage.words)
                    }
                }
                .padding(.top, 36 * unit)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 40 * unit)
            // Clear of the button, and still centred on the screen.
            .padding(.vertical, 84 * unit)
            .opacity(appeared ? 1 : 0)

            if let action {
                VStack {
                    Spacer()
                    button(action)
                }
                .padding(.bottom, 34 * unit)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear {
            LoadingMeter.shared.isShowing = true
            withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.6)) { appeared = true }
        }
    }

    @ViewBuilder
    private func button(_ action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        Button(buttonTitle, action: action)
            .buttonStyle(NuvioButtonStyle(kind: .glass, compact: true))
        #else
        Button(action: action) {
            Text(buttonTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
                .background(.white.opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(EscapeCloses(isOn: buttonTitle == "Cancel"))
        #endif
    }

    @ViewBuilder
    private var backdrop: some View {
        if let artwork {
            // Sized by the screen, not by the picture, so wide art can't push
            // the ring off centre.
            Color.clear
                .overlay { HeldImage(url: artwork, fills: true) { Color.black } }
                .clipped()
                .overlay(Color.black.opacity(0.35))
                // Darkest behind the words, so any artwork stays readable.
                .overlay {
                    GeometryReader { space in
                        RadialGradient(colors: [.black.opacity(0.6), .clear], center: .center,
                                       startRadius: 0, endRadius: max(space.size.width, space.size.height) * 0.5)
                    }
                }
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.35), location: 0),
                        .init(color: .clear, location: 0.35),
                        .init(color: .black.opacity(0.75), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .accessibilityHidden(true)
        }
    }

    private var heading: some View {
        VStack(spacing: 10 * unit) {
            if let logo {
                HeldImage(url: logo, fills: false) { name }
                .frame(width: 300 * unit, height: 100 * unit)
                .accessibilityLabel(title)
            } else {
                name
            }
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 15 * unit, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 14 * unit)
    }

    private var name: some View {
        Text(title)
            .font(.system(size: 32 * unit, weight: .semibold))
            .tracking(-0.4 * unit)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.6)
    }

    private func ring(_ value: Double, at date: Date) -> some View {
        // A soft pulse, so a slow source never looks like a frozen app.
        let beat = reduceMotion ? 1 : 0.5 + 0.5 * sin(date.timeIntervalSinceReferenceDate * 2.4)
        let percent = Int(value * 100)
        return ZStack {
            Circle().stroke(.white.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(value, 0.005))
                .stroke(palette.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: palette.accent.opacity(0.25 + 0.4 * beat), radius: 7 * unit)
            HStack(alignment: .firstTextBaseline, spacing: 1 * unit) {
                Text("\(percent)")
                    .font(.system(size: 32 * unit, weight: .medium).monospacedDigit())
                Text("%")
                    .font(.system(size: 15 * unit, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .foregroundStyle(.white)
        }
        .frame(width: ringSize, height: ringSize)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
        .accessibilityValue("\(percent) percent")
    }
}

#if !os(tvOS)
/// Escape presses Cancel; the picker's own Close already answers it there.
private struct EscapeCloses: ViewModifier {
    let isOn: Bool
    func body(content: Content) -> some View {
        if isOn { content.keyboardShortcut(.cancelAction) } else { content }
    }
}
#endif

/// A picture that stays in memory, so each loading screen that takes over from
/// the last draws it at once instead of blinking while it loads again.
private struct HeldImage<Failed: View>: View {
    let url: URL
    let fills: Bool
    @ViewBuilder var failed: () -> Failed

    @State private var loaded: CGImage?
    @State private var hasFailed = false

    var body: some View {
        Group {
            if let picture = loaded ?? HeldImages.kept[url] {
                Image(decorative: picture, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: fills ? .fill : .fit)
                    .transition(.opacity)
            } else if hasFailed {
                failed()
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            guard HeldImages.kept[url] == nil else { return }
            let picture = await HeldImages.load(url)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                loaded = picture
                hasFailed = picture == nil
            }
        }
    }
}

@MainActor
private enum HeldImages {
    static var kept: [URL: CGImage] = [:]

    static func load(_ url: URL) async -> CGImage? {
        guard let picture = await decode(url) else { return nil }
        // One title's artwork and logo, and the one before it.
        if kept.count >= 4 { kept.removeAll() }
        kept[url] = picture
        return picture
    }

    /// Decoded away from the main thread, no bigger than a screen needs.
    @concurrent
    nonisolated private static func decode(_ url: URL) async -> CGImage? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560,
        ] as CFDictionary)
    }
}

/// What the player shows until the stream it was opened with is ready.
struct StreamOpeningGate: View {
    let request: PlaybackRequest
    @ObservedObject var opening: StreamOpening
    let close: () -> Void

    var body: some View {
        switch opening.state {
        case .ready(let ready):
            NuvioPlayerScreen(request: ready)
        case .working:
            CinemaLoadingScreen(
                title: request.title, subtitle: request.subtitle,
                artwork: request.artwork, logo: request.logo,
                action: close
            )
        case .failed(let message):
            VStack(spacing: 20) {
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .frame(maxWidth: 520)
                #if os(macOS)
                // The Mac's picker has already closed behind the player.
                Button("Close", action: close).buttonStyle(.glass)
                #else
                Button("Back to sources") {
                    PlayerExit.wantsSources = true
                    close()
                }
                .buttonStyle(.glass)
                #endif
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
        }
    }
}
